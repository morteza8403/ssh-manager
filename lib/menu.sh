#!/bin/bash
# shellcheck shell=bash
# =============================================================================
# menu.sh - interactive terminal menu (plain bash, no TUI dependencies).
#
# * Every action runs in a subshell: an error returns to the menu, never exits it.
# * Opening the menu or redrawing the header NEVER contacts a foreign server: the
#   header is built from local configuration, the local service state and the
#   health state cached by the reconcile timer. Remote operations run only when chosen.
# * Everyday tasks are in the first levels; specialised remote operations are
#   under Advanced Settings.
# =============================================================================

# --- header (cached / local information only) ----------------------------------------------
_svc_state() {
    if [[ "$SSHM_NO_SYSTEMD" == 1 ]]; then
        [[ "$(desired_state)" == running ]] && echo running || echo stopped
    else
        unit_state "$SSHM_MAIN_UNIT"
    fi
}

# Remote connectivity, from the health state the reconcile timer last recorded.
_conn_summary() {
    local i h ts newest=0 ok=0 down=0 stopped=0 unknown=0 total=0
    for ((i=0;i<${#T_NAME[@]};i++)); do
        [[ "${T_EN[i]}" == yes ]] || continue
        total=$((total+1))
        h="$(vstate_get "t_${T_NAME[i]}" health)"; ts="$(vstate_get "t_${T_NAME[i]}" health_ts)"
        [[ "$ts" =~ ^[0-9]+$ ]] && (( ts > newest )) && newest="$ts"
        case "$h" in
            ssh-banner|tcp) ok=$((ok+1)) ;;
            down|no-ip) down=$((down+1)) ;;
            endpoint-stopped) stopped=$((stopped+1)) ;;
            *) unknown=$((unknown+1)) ;;
        esac
    done
    (( total )) || { echo "no active tunnels"; return; }
    (( ok + down + stopped )) || { echo "not checked yet (first check within $(cfg_get HEALTH_INTERVAL)s)"; return; }
    local age; age="checked $(fmt_age "$newest")"
    if (( down )); then echo "${C_RED}PROBLEM${C_RST}: $down of $total destination(s) unreachable ($age)"
    elif (( stopped )); then echo "${C_YEL}$stopped stopped by administrator${C_RST}, $ok reachable ($age)"
    elif (( unknown )); then echo "${C_GRN}OK${C_RST}: $ok reachable, $unknown not checked yet ($age)"
    else echo "${C_GRN}OK${C_RST}: all $ok reachable ($age)"; fi
}

_recovery_summary() {
    local s
    if [[ "$(cfg_get AUTO_RECOVERY)" == yes ]]; then
        s="enabled (local"; [[ "$(cfg_get REMOTE_REPAIR)" == yes ]] && s+=" + remote"; s+=", every $(cfg_get HEALTH_INTERVAL)s)"
        if [[ "$SSHM_NO_SYSTEMD" != 1 ]]; then
            [[ "$(unit_state "$SSHM_TIMER_UNIT")" == active ]] || s+=" ${C_YEL}[timer not active]${C_RST}"
        fi
    else
        s="${C_YEL}disabled${C_RST}"
    fi
    echo "$s"
}

_hdr() {   # _hdr TITLE [full]
    [[ -t 1 ]] && printf '\e[H\e[2J'
    cfg_load >/dev/null 2>&1; tunnels_load >/dev/null 2>&1; endpoints_load >/dev/null 2>&1
    local svc en=0 i; svc="$(_svc_state)"
    for ((i=0;i<${#T_EN[@]};i++)); do [[ "${T_EN[i]}" == yes ]] && en=$((en+1)); done
    printf '%s================================================================%s\n' "$C_CYN" "$C_RST"
    printf '%s  SSH MANAGER v%s%s   %s\n' "$C_BLD" "$SSHM_VERSION" "$C_RST" "${1:-}"
    if [[ "${2:-}" == full ]]; then
        local sc="$C_GRN" boot=n/a
        [[ "$svc" == running || "$svc" == active ]] || sc="$C_YEL"
        if [[ "$SSHM_NO_SYSTEMD" != 1 ]]; then
            if systemctl is-enabled --quiet "$SSHM_MAIN_UNIT" 2>/dev/null; then boot=yes; else boot=no; fi
        fi
        printf '  Service       : %s%s%s   (start at boot: %s)\n' "$sc" "$svc" "$C_RST" "$boot"
        printf '  Tunnels       : %d active of %d   Foreign servers: %d\n' "$en" "${#T_NAME[@]}" "${#E_NAME[@]}"
        local shown=0 host port st
        for ((i=0;i<${#T_NAME[@]} && shown<6;i++)); do
            read -r host port < <(tunnel_dest "$i") || { host="?"; port="?"; }
            st=""; [[ "${T_EN[i]}" == yes ]] || st=" ${C_DIM}(disabled)${C_RST}"
            printf '    %-12s %s:%s/%s -> %s:%s%s\n' "${T_NAME[i]}" "${T_LADDR[i]/\*/0.0.0.0}" "${T_LPORT[i]}" "${T_PROTO[i]}" "$host" "$port" "$st"
            shown=$((shown+1))
        done
        (( ${#T_NAME[@]} > shown )) && printf '    ... %d more (Manage Tunnels -> List)\n' $(( ${#T_NAME[@]} - shown ))
        printf '  Connectivity  : %s\n' "$(_conn_summary)"
        printf '  Auto-recovery : %s\n' "$(_recovery_summary)"
    fi
    printf '%s================================================================%s\n' "$C_CYN" "$C_RST"
}

# _choose VAR TITLE ITEM...  -> VAR = selected number (0 = back)
# The main menu lists "Exit" as its own last item instead of "0) Back".
_choose() {
    local __v="$1" title="$2"; shift 2
    local -a items=("$@"); local n i
    if [[ "$title" == "Main menu" ]]; then _hdr "$title" full; else _hdr "$title"; fi
    for ((i=0;i<${#items[@]};i++)); do printf '  %2d) %s\n' $((i+1)) "${items[i]}"; done
    [[ "$title" == "Main menu" ]] || printf '   0) Back\n'
    while true; do
        read -r -p "Select: " n || { printf -v "$__v" 0; return; }
        if [[ "$n" =~ ^[0-9]{1,2}$ ]] && (( 10#$n <= ${#items[@]} )); then printf -v "$__v" '%s' "$((10#$n))"; return; fi
        echo "Enter a number between 0 and ${#items[@]}."
    done
}

_run() { ( "$@" ); local rc=$?; (( rc == 0 )) || echo "${C_YEL}(operation ended with code $rc)${C_RST}"; pause; return 0; }

_pick_tunnel() {   # _pick_tunnel VAR
    load_all >/dev/null 2>&1
    (( ${#T_NAME[@]} )) || { echo "No tunnels configured."; return 1; }
    local i host port
    for ((i=0;i<${#T_NAME[@]};i++)); do
        read -r host port < <(tunnel_dest "$i") || true
        printf '  %2d) %-12s port %s -> %s:%s%s\n' $((i+1)) "${T_NAME[i]}" "${T_LPORT[i]}" "$host" "$port" "$( [[ "${T_EN[i]}" == yes ]] || echo '  (disabled)')"
    done
    local n; read -r -p "Tunnel number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#T_NAME[@]} )) || { echo "Invalid choice."; return 1; }
    printf -v "$1" '%s' "${T_NAME[n-1]}"
}

_pick_endpoint() {
    load_all >/dev/null 2>&1
    (( ${#E_NAME[@]} )) || { echo "No foreign servers configured."; return 1; }
    local i; for ((i=0;i<${#E_NAME[@]};i++)); do printf '  %2d) %s (%s, tunnel port(s) %s, admin %s port %s)\n' $((i+1)) "${E_NAME[i]}" "${E_HOST[i]}" "$(ep_ports "$i" | tr ' ' ',')" "${E_USER[i]}" "${E_APORT[i]}"; done
    local n; read -r -p "Foreign server number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#E_NAME[@]} )) || { echo "Invalid choice."; return 1; }
    printf -v "$1" '%s' "${E_NAME[n-1]}"
}

v_host() { is_ipv4 "$1" || is_domain "$1"; }
v_port_or_dash() { [[ "$1" == "-" ]] || is_port "$1"; }
v_proto() { [[ "$1" =~ ^(tcp|udp|both)$ ]]; }
v_int_or_dash() { [[ "$1" == "-" ]] || v_dns_interval "$1"; }
v_12() { [[ "$1" == 1 || "$1" == 2 ]]; }
v_any() { return 0; }

# --- main menu --------------------------------------------------------------------------------
menu_main() {
    local c
    while true; do
        _choose c "Main menu" "Manage Tunnels" "Manage Foreign Servers" "Start / Stop / Restart" "Test & Diagnostics" \
            "Update SSH Manager" "Advanced Settings" "Uninstall" "Exit"
        case "$c" in
            0|8) return 0 ;;
            1) menu_tunnels ;;
            2) menu_endpoints ;;
            3) menu_service ;;
            4) menu_diag ;;
            5) menu_update ;;
            6) menu_advanced ;;
            7) _hdr "Uninstall"; confirm "Uninstall SSH Manager from this server?" n && ( cmd_uninstall ); pause ;;
        esac
    done
}

# --- 1. tunnels --------------------------------------------------------------------------------
menu_tunnels() {
    local c t
    while true; do
        _choose c "Manage Tunnels" "List tunnels" "Add tunnel" "Edit tunnel" "Enable / disable tunnel" "Delete tunnel" "Test tunnel"
        case "$c" in
            0) return ;;
            1) _hdr "Tunnels"; ( load_all; tunnels_table ); pause ;;
            2) _hdr "Add tunnel"; _run menu_tunnel_add ;;
            3) _hdr "Edit tunnel"; _pick_tunnel t || { pause; continue; }; _run menu_tunnel_edit "$t" ;;
            4) _hdr "Enable / disable"; _pick_tunnel t || { pause; continue; }
               local i; i="$(tunnel_index "$t")"
               if [[ "${T_EN[i]}" == yes ]]; then _run cmd_tunnel disable "$t"; else _run cmd_tunnel enable "$t"; fi ;;
            5) _hdr "Delete tunnel"; _pick_tunnel t && _run cmd_tunnel delete "$t" ;;
            6) _hdr "Test tunnel"; _pick_tunnel t && _run cmd_tunnel test "$t" ;;
        esac
    done
}

# _ask_server VAR DEFAULT : an enrolled foreign server, by name OR by its address
# (domain/IPv4). Anything else is refused: the simple menu never creates NAT-only routes.
_ask_server() {
    local __v="$1" def="$2" a m
    while true; do
        ask a "Foreign server (name, domain or IP)" "$def" v_any
        if m="$(endpoint_by_host "$a")" && [[ -n "$m" ]]; then
            [[ "$m" != "$a" ]] && echo "  -> $a is foreign server '$m'."
            printf -v "$__v" '%s' "$m"; return 0
        fi
        echo "  '$a' is not an enrolled foreign server (${E_NAME[*]:-none enrolled})."
        echo "  Add it under Manage Foreign Servers. NAT-only forwarding to other hosts is under"
        echo "  Advanced Settings -> Unmanaged forwarding."
        [[ -t 0 ]] || return 1
    done
}

menu_tunnel_add() {
    load_all
    (( ${#E_NAME[@]} )) || { echo "No foreign server enrolled yet. Add one under Manage Foreign Servers first"
                             echo "(or use Advanced Settings -> Unmanaged forwarding for a NAT-only route)."; return 1; }
    local name port ep dport
    ask name "Tunnel name (a-z 0-9 _ -)" "" is_route_name
    ask port "Incoming port on this server" "" is_port
    _ask_server ep "${E_NAME[0]}" || return "$E_VALIDATION"
    local e; e="$(endpoint_index "$ep")"
    echo "  The dedicated tunnel sshd on '$ep' is configured to listen on the destination port"
    echo "  automatically (checked, backed up, verified; rolled back on both servers on failure)."
    ask dport "Destination port on $ep" "${E_TPORT[e]}" is_port
    local -a extra=(); [[ "$dport" != "${E_TPORT[e]}" ]] && extra=(--dest-port "$dport")
    cmd_tunnel add "$name" --port "$port" --endpoint "$ep" "${extra[@]}"
}

# Edit Tunnel: incoming port, foreign server, destination port - nothing else.
# A managed tunnel stays managed; every save synchronises the foreign server from
# its actual state (forced coordinated change) before the NAT rule is changed.
menu_tunnel_edit() {
    local t="$1"; load_all
    local i; i="$(tunnel_index "$t")" || return 1
    local host cport cur_ep=""
    read -r host cport < <(tunnel_dest "$i")
    if [[ "${T_TARGET[i]}" == @* ]]; then
        cur_ep="${T_TARGET[i]#@}"
    else
        cur_ep="$(endpoint_by_host "${T_TARGET[i]}")"
        if [[ -z "$cur_ep" ]]; then
            echo "'$t' is an unmanaged NAT-only route to $host:$cport (no foreign server is configured for it)."
            echo "Edit it under Advanced Settings -> Unmanaged forwarding."
            return 0
        fi
        echo "'$t' forwards NAT-only to $host, which is foreign server '$cur_ep'."
        echo "Saving makes it managed by '$cur_ep' again: its dedicated sshd is configured on the port."
    fi
    echo "Press Enter to keep a value."
    local port ep dport
    ask port "Incoming port" "${T_LPORT[i]}" is_port
    _ask_server ep "$cur_ep" || return "$E_VALIDATION"
    local dp_def="$cport"
    if [[ "$ep" != "$cur_ep" ]]; then local e2; e2="$(endpoint_index "$ep")"; dp_def="${E_TPORT[e2]}"; fi
    ask dport "Destination port on $ep" "$dp_def" is_port
    local -a args=()
    [[ "$port" != "${T_LPORT[i]}" ]] && args+=(--port "$port")
    [[ "$ep" != "${T_TARGET[i]#@}" || "${T_TARGET[i]}" != @* ]] && args+=(--endpoint "$ep")
    args+=(--dest-port "$dport")      # always: the foreign server is synchronised and verified
    # A foreign port shared with other tunnels: change it for all, or move only this one?
    if [[ "${T_TARGET[i]}" == "@$ep" && "$dport" != "$cport" ]]; then
        local e users; e="$(endpoint_index "$ep")"; users="$(ep_port_users "$e" "$cport")"
        if [[ "$users" == *" "* ]]; then
            echo "  Foreign port $cport is shared by: $users"
            if confirm "Move ALL of them to port $dport? (no = only '$t')" y; then args+=(--shared); else args+=(--only-this); fi
        fi
    fi
    echo "Applying: ${args[*]}"
    cmd_tunnel edit "$t" "${args[@]}"
}

# --- Advanced: unmanaged NAT-only forwarding --------------------------------------------------
_unmanaged_names() { local i; for ((i=0;i<${#T_NAME[@]};i++)); do [[ "${T_TARGET[i]}" == @* ]] || echo "${T_NAME[i]}"; done; }
_pick_unmanaged() {
    load_all >/dev/null 2>&1
    local -a u; mapfile -t u < <(_unmanaged_names)
    (( ${#u[@]} )) || { echo "No unmanaged routes."; return 1; }
    local k i; for ((k=0;k<${#u[@]};k++)); do i="$(tunnel_index "${u[k]}")"; printf '  %2d) %-12s port %s -> %s:%s\n' $((k+1)) "${u[k]}" "${T_LPORT[i]}" "${T_TARGET[i]}" "${T_DPORT[i]}"; done
    local n; read -r -p "Route number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#u[@]} )) || { echo "Invalid choice."; return 1; }
    printf -v "$1" '%s' "${u[n-1]}"
}
_confirm_unmanaged_host() {   # warn when HOST is an enrolled foreign server
    local m; m="$(endpoint_by_host "$1")" || return 0
    [[ -n "$m" ]] || return 0
    echo "  $1 is foreign server '$m'. A NAT-only route does NOT configure its tunnel sshd;"
    echo "  use Manage Tunnels for a managed tunnel instead."
    confirm "Create a NAT-only route to it anyway?" n
}
menu_unmanaged() {
    local c t
    while true; do
        _choose c "Unmanaged forwarding (NAT only)" "List unmanaged routes" "Add unmanaged route" "Edit unmanaged route" "Delete unmanaged route"
        case "$c" in
            0) return ;;
            1) _hdr "Unmanaged routes"; ( load_all; local n i; while read -r n; do [[ -n "$n" ]] || continue; i="$(tunnel_index "$n")"
                   printf '  %-12s %s:%s/%s -> %s:%s (%s)\n' "$n" "${T_LADDR[i]}" "${T_LPORT[i]}" "${T_PROTO[i]}" "${T_TARGET[i]}" "${T_DPORT[i]}" "$([[ "${T_EN[i]}" == yes ]] && echo enabled || echo disabled)"
                   done < <(_unmanaged_names) ); pause ;;
            2) _hdr "Add unmanaged route"; echo "Only this server's NAT rule is created; no remote server is configured."; _run menu_unmanaged_add ;;
            3) _hdr "Edit unmanaged route"; _pick_unmanaged t || { pause; continue; }; _run menu_unmanaged_edit "$t" ;;
            4) _hdr "Delete unmanaged route"; _pick_unmanaged t && _run cmd_tunnel delete "$t" ;;
        esac
    done
}
menu_unmanaged_add() {
    load_all
    local name port dest dport proto listen
    ask name "Route name (a-z 0-9 _ -)" "" is_route_name
    ask port "Incoming port on this server" "" is_port
    ask dest "Destination domain or IPv4" "" v_host
    _confirm_unmanaged_host "$dest" || return 0
    ask dport "Destination port" "" is_port
    ask proto "Protocol (tcp|udp|both)" tcp v_proto
    ask listen "Listen address (* = all)" "*" v_listen_addr
    cmd_tunnel add "$name" --port "$port" --dest "$dest" --dest-port "$dport" --proto "$proto" --listen "$listen" --unmanaged
}
menu_unmanaged_edit() {
    local t="$1"; load_all
    local i; i="$(tunnel_index "$t")" || return 1
    echo "Press Enter to keep a value. Only this server's NAT rule changes."
    local port dest dport proto listen int
    ask port   "Incoming port" "${T_LPORT[i]}" is_port
    ask dest   "Destination domain or IPv4" "${T_TARGET[i]}" v_host
    [[ "$dest" != "${T_TARGET[i]}" ]] && { _confirm_unmanaged_host "$dest" || return 0; }
    ask dport  "Destination port" "${T_DPORT[i]}" is_port
    ask proto  "Protocol (tcp|udp|both)" "${T_PROTO[i]}" v_proto
    ask listen "Listen address (* = all)" "${T_LADDR[i]}" v_listen_addr
    ask int    "DNS check interval in seconds ('-' = default $(cfg_get DNS_INTERVAL))" "${T_INT[i]}" v_int_or_dash
    local -a args=()
    [[ "$port" != "${T_LPORT[i]}" ]] && args+=(--port "$port")
    [[ "$dest" != "${T_TARGET[i]}" ]] && args+=(--dest "$dest")
    [[ "$dport" != "${T_DPORT[i]}" ]] && args+=(--dest-port "$dport")
    [[ "$proto" != "${T_PROTO[i]}" ]] && args+=(--proto "$proto")
    [[ "$listen" != "${T_LADDR[i]}" ]] && args+=(--listen "$listen")
    [[ "$int" != "${T_INT[i]}" ]] && args+=(--dns-interval "$int")
    (( ${#args[@]} )) || { note "Nothing changed."; return 0; }
    cmd_tunnel edit "$t" "${args[@]}" --unmanaged
}

# --- 2. foreign servers ------------------------------------------------------------------------
menu_endpoints() {
    local c ep
    while true; do
        _choose c "Manage Foreign Servers" "List foreign servers" "Add foreign server" "Edit foreign server" \
            "Test connection" "Remove foreign server"
        case "$c" in
            0) return ;;
            1) _hdr "Foreign servers"; ( load_all; endpoints_table ); pause ;;
            2) _hdr "Add foreign server"; _run menu_endpoint_add ;;
            3) _hdr "Edit foreign server"; _pick_endpoint ep || { pause; continue; }; _run menu_endpoint_edit "$ep" ;;
            4) _hdr "Test connection"; _pick_endpoint ep && _run cmd_endpoint test "$ep" ;;
            5) _hdr "Remove foreign server"; _pick_endpoint ep || { pause; continue; }
               if confirm "Also uninstall the dedicated tunnel service and helper from $ep?" n; then _run cmd_endpoint remove "$ep" --purge; else _run cmd_endpoint remove "$ep"; fi ;;
        esac
    done
}

menu_endpoint_add() {
    load_all
    local name host tp ap user
    echo "The foreign server uses TWO different SSH ports:"
    echo "  * administrative SSH port - your existing sshd, used ONLY for management (never modified)"
    echo "  * dedicated tunnel port   - a separate sshd instance, installed automatically, for client tunnels"
    ask name "Foreign server name" "foreign$(( ${#E_NAME[@]} + 1 ))" is_route_name
    ask host "Domain or IPv4 address" "" v_host
    while true; do ask tp "Dedicated tunnel port" 8443 is_port; ask ap "Administrative SSH port" 22 is_port; [[ "$tp" != "$ap" ]] && break; echo "The ports must differ."; done
    ask user "Administrator username" root is_remote_user
    local auth bk=""
    echo "Authentication for the one-time enrolment: 1) password (typed at the SSH prompt, never stored)  2) existing private key"
    ask auth "Choice" 1 v_12
    [[ "$auth" == 2 ]] && ask bk "Path to your private key" "$HOME/.ssh/id_ed25519" is_key_path
    local -a extra=(); [[ -n "$bk" ]] && extra=(--boot-key "$bk")
    cmd_endpoint add "$name" --host "$host" --tunnel-port "$tp" --admin-port "$ap" --user "$user" "${extra[@]}"
}

menu_endpoint_edit() {
    local ep="$1"; load_all
    local e; e="$(endpoint_index "$ep")" || return 1
    echo "Press Enter to keep a value. Every change is verified before it is saved."
    local host ap user tp
    ask host "Domain or IPv4 address" "${E_HOST[e]}" v_host
    ask ap   "Administrative SSH port" "${E_APORT[e]}" is_port
    ask user "Administrator username" "${E_USER[e]}" is_remote_user
    ask tp   "Dedicated tunnel port" "${E_TPORT[e]}" is_port
    local -a args=()
    [[ "$host" != "${E_HOST[e]}" ]] && args+=(--host "$host")
    [[ "$ap" != "${E_APORT[e]}" ]] && args+=(--admin-port "$ap")
    [[ "$user" != "${E_USER[e]}" ]] && args+=(--user "$user")
    [[ "$tp" != "${E_TPORT[e]}" ]] && args+=(--tunnel-port "$tp")
    (( ${#args[@]} )) || { note "Nothing changed."; return 0; }
    if [[ "$host" != "${E_HOST[e]}" || "$user" != "${E_USER[e]}" ]]; then
        local bk; ask bk "Private key to re-authorise the management key if needed ('-' = password prompt)" "-" v_any
        [[ "$bk" != "-" ]] && args+=(--boot-key "$bk")
    fi
    cmd_endpoint edit "$ep" "${args[@]}"
}

# --- 3. service ---------------------------------------------------------------------------------
menu_service() {
    local c
    while true; do
        _choose c "Start / Stop / Restart" "Status" "Start forwarding" "Stop forwarding" "Restart (re-apply) forwarding"
        case "$c" in
            0) return ;;
            1) _hdr "Status"; ( cmd_status ); pause ;;
            2) _run cmd_start ;;
            3) confirm "Stop ALL forwarding on this server?" n && _run cmd_stop ;;
            4) _run cmd_restart ;;
        esac
    done
}

# --- 4. diagnostics -----------------------------------------------------------------------------
menu_diag() {
    local c t ep
    while true; do
        _choose c "Test & Diagnostics" "Full check (this server + foreign servers)" "Quick check (no management connection)" \
            "Test a tunnel" "Test a foreign server" "Live status dashboard" "Resource usage"
        case "$c" in
            0) return ;;
            1) _hdr "Doctor"; ( doctor ); pause ;;
            2) _hdr "Doctor"; ( doctor --local ); pause ;;
            3) _pick_tunnel t && _run cmd_tunnel test "$t" ;;
            4) _pick_endpoint ep && _run cmd_endpoint test "$ep" ;;
            5) _hdr "Dashboard"; ( dashboard ); pause ;;
            6) _hdr "Resources"; ( resources --remote ); pause ;;
        esac
    done
}

# --- 5. update ----------------------------------------------------------------------------------
menu_update() {
    local c v s
    while true; do
        _choose c "Update SSH Manager" "Check for updates and install (GitHub)" "Check only" "Foreign server helper versions" \
            "Roll back to the previous version" "Offline update from a local copy" "Stored versions"
        case "$c" in
            0) return ;;
            1) _hdr "Update"; _run cmd_update ;;
            2) _hdr "Update check"; _run cmd_update check ;;
            3) _hdr "Helpers"; _run cmd_update helpers ;;
            4) _run cmd_update rollback ;;
            5) ask v "Path to source directory or .tar.gz" "" v_any; ask s "SHA-256 of the tarball ('-' for a directory)" "-" v_any
               if [[ "$s" == "-" ]]; then _run cmd_update from "$v"; else _run cmd_update from "$v" --sha256 "$s"; fi ;;
            6) _hdr "Versions"; ( cmd_update list ); pause ;;
        esac
    done
}

# --- 6. advanced --------------------------------------------------------------------------------
menu_advanced() {
    local c
    while true; do
        _choose c "Advanced Settings" "DNS" "Firewall" "Security" "Authentication (tunnel service)" "Automatic recovery" \
            "Resource monitoring" "Detailed logs" "Backup and restore" "Remote helper maintenance" "Application settings" \
            "Unmanaged forwarding (NAT only)"
        case "$c" in
            0) return ;;
            1) menu_dns ;;
            2) menu_firewall ;;
            3) menu_security ;;
            4) menu_auth ;;
            5) menu_recovery ;;
            6) _hdr "Resources"; ( resources --remote ); pause ;;
            7) menu_logs ;;
            8) menu_backup ;;
            9) menu_helpers ;;
            10) menu_settings ;;
            11) menu_unmanaged ;;
        esac
    done
}

menu_dns() {
    local c v t
    while true; do
        _choose c "DNS" "Show resolutions" "Force DNS refresh now" "Default DNS interval (now: $(cfg_get DNS_INTERVAL)s)" \
            "Per-tunnel DNS interval" "DNS timeout (now: $(cfg_get DNS_TIMEOUT)s)"
        case "$c" in
            0) return ;;
            1) _hdr "DNS"; ( load_all; local i; for ((i=0;i<${#T_NAME[@]};i++)); do
                   printf '  %-14s %-28s ip=%-15s resolved=%s fails=%s\n' "${T_NAME[i]}" "$(tunnel_dest "$i")" \
                       "$(state_get "t_${T_NAME[i]}" ip)" "$(fmt_age "$(state_get "t_${T_NAME[i]}" ip_ts)")" "$(vstate_get "t_${T_NAME[i]}" dns_fail)"; done ); pause ;;
            2) _run cmd_reconcile --force-dns ;;
            3) ask v "Default DNS interval seconds (30-86400)" "$(cfg_get DNS_INTERVAL)" v_dns_interval; _run cmd_config set DNS_INTERVAL "$v" ;;
            4) _pick_tunnel t || { pause; continue; }; ask v "Interval seconds or '-' for default" "-" v_int_or_dash; _run cmd_tunnel edit "$t" --dns-interval "$v" ;;
            5) ask v "DNS timeout seconds (1-30)" "$(cfg_get DNS_TIMEOUT)" v_dns_timeout; _run cmd_config set DNS_TIMEOUT "$v" ;;
        esac
    done
}

menu_firewall() {
    local c v
    while true; do
        _choose c "Firewall" "Backend (now: $(cfg_get FW_BACKEND))" "FORWARD compatibility for UFW/Docker (now: $(cfg_get FORWARD_COMPAT))" \
            "Allow private destination addresses (now: $(cfg_get ALLOW_PRIVATE_DEST))" "Manage IPv4 forwarding sysctl (now: $(cfg_get MANAGE_IP_FORWARD))"
        case "$c" in
            0) return ;;
            1) ask v "auto/nftables/iptables" "$(cfg_get FW_BACKEND)" v_backend
               _run bash -c '"$0" stop && "$0" config set FW_BACKEND "$1" && "$0" start' "$SSHM_BIN" "$v" ;;
            2) ask v "auto/always/never" "$(cfg_get FORWARD_COMPAT)" v_fwd_compat; _run cmd_config set FORWARD_COMPAT "$v" ;;
            3) ask v "yes/no" "$(cfg_get ALLOW_PRIVATE_DEST)" is_yesno; _run cmd_config set ALLOW_PRIVATE_DEST "$v" ;;
            4) ask v "yes/no" "$(cfg_get MANAGE_IP_FORWARD)" is_yesno; _run cmd_config set MANAGE_IP_FORWARD "$v" ;;
        esac
    done
}

menu_security() {
    local c v ep
    while true; do
        _choose c "Security" "Show pinned foreign server host keys" "Re-pin a foreign server host key" "Show management public key" \
            "Management SSH timeout (now: $(cfg_get SSH_CONNECT_TIMEOUT)s)" "Update source (now: $(cfg_get UPDATE_REPO))" \
            "Require signed updates (now: $(cfg_get UPDATE_SIGNED))"
        case "$c" in
            0) return ;;
            1) _hdr "Pinned host keys"; ( ssh-keygen -lf "$SSHM_KNOWN_HOSTS" 2>/dev/null || echo "none" ); pause ;;
            2) _hdr "Re-pin host key"; _pick_endpoint ep || { pause; continue; }
               ask v "Expected fingerprint (SHA256:..., '-' = compare interactively)" "-" v_any
               if [[ "$v" == "-" ]]; then _run cmd_endpoint repin "$ep"; else _run cmd_endpoint repin "$ep" "$v"; fi ;;
            3) _hdr "Management key"; ( cat "$SSHM_MGMT_KEY_DEFAULT.pub" 2>/dev/null || echo "not generated yet" ); pause ;;
            4) ask v "Seconds (3-60)" "$(cfg_get SSH_CONNECT_TIMEOUT)" v_ssh_timeout; _run cmd_config set SSH_CONNECT_TIMEOUT "$v" ;;
            5) ask v "https://github.com/OWNER/REPO" "$(cfg_get UPDATE_REPO)" v_update_repo; _run cmd_config set UPDATE_REPO "$v" ;;
            6) echo "  auto     = verify signatures when a trusted key is configured; otherwise ask"
               echo "  required = refuse any update not signed by a trusted key ($SSHM_ETC/update-signers)"
               ask v "auto/required" "$(cfg_get UPDATE_SIGNED)" v_update_signed; _run cmd_config set UPDATE_SIGNED "$v" ;;
        esac
    done
}

# Dedicated tunnel-service (sshd) authentication and access settings, per foreign server.
menu_auth() {
    local c ep v
    _hdr "Authentication"; _pick_endpoint ep || { pause; return; }
    while true; do
        epc_load "$ep"
        local src; src="$(epc_get ALLOWED_SOURCES)"
        _choose c "Authentication: $ep" "Password authentication (now: $(epc_get PASSWORD_AUTH))" \
            "PAM account checks (now: $(epc_get USE_PAM))" \
            "Allowed client source networks (now: ${src:-any})" \
            "Allowed forwarding targets (now: $(epc_get PERMIT_OPEN))" \
            "Max authentication attempts (now: $(epc_get MAX_AUTH_TRIES))" \
            "Block private-network egress (now: $(epc_get BLOCK_PRIVATE_EGRESS))" \
            "Show all settings" "Change another setting"
        case "$c" in
            0) return ;;
            1) ask v "yes/no" "$(epc_get PASSWORD_AUTH)" is_yesno; _run cmd_endpoint set "$ep" PASSWORD_AUTH "$v" ;;
            2) ask v "yes/no" "$(epc_get USE_PAM)" is_yesno; _run cmd_endpoint set "$ep" USE_PAM "$v" ;;
            3) ask v "Comma-separated IPv4/CIDR ('-' = any)" "${src:--}" v_any
               [[ "$v" == "-" ]] && v=""; _run cmd_endpoint set "$ep" ALLOWED_SOURCES "$v" ;;
            4) ask v "any, or host:port[,host:port...]" "$(epc_get PERMIT_OPEN)" v_permit_open; _run cmd_endpoint set "$ep" PERMIT_OPEN "$v" ;;
            5) ask v "1-10" "$(epc_get MAX_AUTH_TRIES)" v_auth_tries; _run cmd_endpoint set "$ep" MAX_AUTH_TRIES "$v" ;;
            6) ask v "yes/no" "$(epc_get BLOCK_PRIVATE_EGRESS)" is_yesno; _run cmd_endpoint set "$ep" BLOCK_PRIVATE_EGRESS "$v" ;;
            7) _hdr "Settings of $ep"; epc_render | sed 's/^/  /'; pause ;;
            8) echo "  Keys: ${EPC_KEYS[*]}"
               local k; ask k "Setting ('-' = cancel)" "-" v_any; [[ "$k" == "-" ]] && continue
               ask v "Value" "$(epc_get "$k")" v_any; _run cmd_endpoint set "$ep" "$k" "$v" ;;
        esac
    done
}

menu_recovery() {
    local c v
    while true; do
        _choose c "Automatic recovery" "Run check / repair now" "Health check interval (now: $(cfg_get HEALTH_INTERVAL)s)" \
            "Automatic recovery (now: $(cfg_get AUTO_RECOVERY))" "Remote repair of tunnel services (now: $(cfg_get REMOTE_REPAIR))" \
            "Health probes (now: $(cfg_get HEALTH_PROBE))" "Last recovery events"
        case "$c" in
            0) return ;;
            1) _run cmd_reconcile ;;
            2) ask v "Seconds (15-3600)" "$(cfg_get HEALTH_INTERVAL)" v_health_interval; _run cmd_config set HEALTH_INTERVAL "$v" ;;
            3) ask v "yes/no" "$(cfg_get AUTO_RECOVERY)" is_yesno; _run cmd_config set AUTO_RECOVERY "$v" ;;
            4) ask v "yes/no" "$(cfg_get REMOTE_REPAIR)" is_yesno; _run cmd_config set REMOTE_REPAIR "$v" ;;
            5) ask v "yes/no" "$(cfg_get HEALTH_PROBE)" is_yesno; _run cmd_config set HEALTH_PROBE "$v" ;;
            6) _hdr "Recovery"; echo "Last recovery: $(fmt_ts "$(state_get global last_recovery)")"
               ( journalctl -t ssh-manager --no-pager -n 30 -g 'restored|recovery|repair' 2>/dev/null || true ); pause ;;
        esac
    done
}

menu_logs() {
    local c ep v
    while true; do
        _choose c "Detailed logs" "This server: last 100 lines" "This server: follow (Ctrl-C to stop)" "Foreign server logs" \
            "Last update log" "Log level (now: $(cfg_get LOG_LEVEL))" "Timer status"
        case "$c" in
            0) return ;;
            1) ( cmd_logs -n 100 ) | less -R 2>/dev/null || true ;;
            2) ( cmd_logs -f ) || true ;;
            3) _hdr "Remote logs"; _pick_endpoint ep && _run cmd_endpoint logs "$ep" 80 ;;
            4) _hdr "Update log"; ( cat "$SSHM_RUN/update.log" 2>/dev/null || echo "No update has run since the last boot." ); pause ;;
            5) ask v "debug/info/warning/error" "$(cfg_get LOG_LEVEL)" v_loglevel; _run cmd_config set LOG_LEVEL "$v" ;;
            6) _hdr "Timer"; ( systemctl list-timers "$SSHM_TIMER_UNIT" --no-pager 2>/dev/null || echo "systemd not available" ); pause ;;
        esac
    done
}

menu_backup() {
    local c v ep
    while true; do
        _choose c "Backup and restore" "Create backup (this server + foreign servers)" "List backups" "Restore a backup" \
            "Roll back to the last backup" "Backups kept (now: $(cfg_get BACKUP_KEEP))" "Foreign server: list backups" "Foreign server: restore a backup"
        case "$c" in
            0) return ;;
            1) _run cmd_backup create ;;
            2) _hdr "Backups"; ( backup_list ); pause ;;
            3) ( backup_list ); ask v "Backup id" "" v_any; _run cmd_backup restore "$v" ;;
            4) _run cmd_backup rollback ;;
            5) ask v "1-100" "$(cfg_get BACKUP_KEEP)" v_backup_keep; _run cmd_config set BACKUP_KEEP "$v" ;;
            6) _pick_endpoint ep && _run cmd_endpoint backups "$ep" ;;
            7) _pick_endpoint ep || { pause; continue; }; ( cmd_endpoint backups "$ep" )
               ask v "Backup id" "" v_any; _run cmd_endpoint restore "$ep" "$v" ;;
        esac
    done
}

menu_helpers() {
    local c ep
    while true; do
        _choose c "Remote helper maintenance" "Helper versions / upgrade" "Re-enrol (upgrade helper, re-authorise key)" \
            "Re-apply tunnel service configuration" "Tunnel service status" "Start tunnel service" "Stop tunnel service" \
            "Restart tunnel service (keeps established tunnels)" "Close all established tunnels"
        case "$c" in
            0) return ;;
            1) _hdr "Helpers"; _run cmd_update helpers ;;
            2) _pick_endpoint ep && _run cmd_endpoint enroll "$ep" ;;
            3) _pick_endpoint ep && _run cmd_endpoint configure "$ep" ;;
            4) _pick_endpoint ep && _run cmd_endpoint status "$ep" ;;
            5) _pick_endpoint ep && _run cmd_endpoint start "$ep" ;;
            6) _hdr "Stop tunnel service"; _pick_endpoint ep || { pause; continue; }
               echo "  1) drain     - refuse new tunnels; established tunnels continue (default)"
               echo "  2) terminate - stop and close every established tunnel now"
               echo "  It stays stopped across reboots and automatic recovery until started again."
               local sm; ask sm "Choice" 1 v_12
               if [[ "$sm" == 2 ]]; then _run cmd_endpoint stop "$ep" --terminate; else _run cmd_endpoint stop "$ep" --drain; fi ;;
            7) _pick_endpoint ep && _run cmd_endpoint restart "$ep" ;;
            8) _pick_endpoint ep && confirm "Close every established tunnel on $ep?" n && _run cmd_endpoint drop-sessions "$ep" ;;
        esac
    done
}

menu_settings() {
    local c v
    while true; do
        _choose c "Application settings" "Show configuration" "Remote status cache TTL (now: $(cfg_get STATUS_CACHE_TTL)s)" \
            "Validate configuration"
        case "$c" in
            0) return ;;
            1) _hdr "Configuration"; ( cmd_config show ); pause ;;
            2) ask v "0-3600" "$(cfg_get STATUS_CACHE_TTL)" v_cache_ttl; _run cmd_config set STATUS_CACHE_TTL "$v" ;;
            3) _run cmd_config validate ;;
        esac
    done
}
