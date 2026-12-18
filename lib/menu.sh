#!/bin/bash
# shellcheck shell=bash
# =============================================================================
# menu.sh - interactive hierarchical terminal menu (plain bash, no TUI deps).
# Every action runs in a subshell: errors return to the menu, never exit it.
# =============================================================================

_hdr() {
    [[ -t 1 ]] && printf '\e[H\e[2J'
    local svc; svc="$(unit_state "$SSHM_MAIN_UNIT")"
    [[ "$SSHM_NO_SYSTEMD" == 1 ]] && svc="$(desired_state)"
    local en=0 i; tunnels_load >/dev/null 2>&1; endpoints_load >/dev/null 2>&1
    for ((i=0;i<${#T_EN[@]};i++)); do [[ "${T_EN[i]}" == yes ]] && en=$((en+1)); done
    printf '%s==============================================%s\n' "$C_CYN" "$C_RST"
    printf '%s  SSH MANAGER v%s%s   %s\n' "$C_BLD" "$SSHM_VERSION" "$C_RST" "${1:-}"
    printf '  Role: controller (Iran)   Service: %s\n' "$svc"
    printf '  Active tunnels: %d   Foreign servers: %d\n' "$en" "${#E_NAME[@]}"
    printf '%s==============================================%s\n' "$C_CYN" "$C_RST"
}

# _choose VAR TITLE ITEM... ; VAR = selected number (0 = back/exit)
_choose() {
    local __v="$1" title="$2"; shift 2
    local -a items=("$@") n
    _hdr "$title"
    local i; for ((i=0;i<${#items[@]};i++)); do printf '  %2d) %s\n' $((i+1)) "${items[i]}"; done
    printf '   0) %s\n' "$( [[ "$title" == "Main menu" ]] && echo Exit || echo Back)"
    while true; do
        read -r -p "Select: " n || { printf -v "$__v" 0; return; }
        if [[ "$n" =~ ^[0-9]{1,2}$ ]] && (( n <= ${#items[@]} )); then printf -v "$__v" '%s' "$n"; return; fi
        echo "Enter a number between 0 and ${#items[@]}."
    done
}

_run() { ( "$@" ); local rc=$?; (( rc == 0 )) || echo "${C_YEL}(operation ended with code $rc)${C_RST}"; pause; return 0; }

_pick_tunnel() {   # _pick_tunnel VAR
    tunnels_load >/dev/null 2>&1
    (( ${#T_NAME[@]} )) || { echo "No tunnels configured."; return 1; }
    local i; for ((i=0;i<${#T_NAME[@]};i++)); do printf '  %2d) %s (%s:%s -> %s)\n' $((i+1)) "${T_NAME[i]}" "${T_LADDR[i]}" "${T_LPORT[i]}" "${T_TARGET[i]}"; done
    local n; read -r -p "Tunnel number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#T_NAME[@]} )) || { echo "Invalid choice."; return 1; }
    printf -v "$1" '%s' "${T_NAME[n-1]}"
}

_pick_endpoint() {
    endpoints_load >/dev/null 2>&1
    (( ${#E_NAME[@]} )) || { echo "No foreign servers configured."; return 1; }
    tunnels_load >/dev/null 2>&1
    local i; for ((i=0;i<${#E_NAME[@]};i++)); do printf '  %2d) %s (%s, tunnel port(s) %s, admin %s)\n' $((i+1)) "${E_NAME[i]}" "${E_HOST[i]}" "$(ep_ports "$i" | tr ' ' ',')" "${E_APORT[i]}"; done
    local n; read -r -p "Foreign server number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#E_NAME[@]} )) || { echo "Invalid choice."; return 1; }
    printf -v "$1" '%s' "${E_NAME[n-1]}"
}

v_host() { is_ipv4 "$1" || is_domain "$1"; }
v_port_or_dash() { [[ "$1" == "-" ]] || is_port "$1"; }
v_proto() { [[ "$1" =~ ^(tcp|udp|both)$ ]]; }
v_any() { return 0; }

menu_main() {
    local c
    while true; do
        _choose c "Main menu" "System Dashboard" "Tunnel Management" "Foreign Server Management" "Service Management" \
            "DNS Management" "Security Settings" "Network Diagnostics" "Resource Monitoring" "Automatic Recovery" \
            "Backup and Restore" "Application Settings" "Update Manager" "Uninstall"
        case "$c" in
            0) return 0 ;;
            1) _hdr "Dashboard"; ( dashboard ); pause ;;
            2) menu_tunnels ;;
            3) menu_endpoints ;;
            4) menu_service ;;
            5) menu_dns ;;
            6) menu_security ;;
            7) menu_diag ;;
            8) _hdr "Resources"; ( resources --remote ); pause ;;
            9) menu_recovery ;;
            10) menu_backup ;;
            11) menu_settings ;;
            12) menu_update ;;
            13) _hdr "Uninstall"; confirm "Uninstall SSH Manager from this server?" n && cmd_uninstall ;;
        esac
    done
}

menu_tunnels() {
    local c t v
    while true; do
        _choose c "Tunnel Management" "List tunnels" "Add tunnel" "Edit tunnel" "Delete tunnel" "Change incoming port" \
            "Change destination port" "Change destination domain or IP" "Enable / disable tunnel" "Test tunnel"
        case "$c" in
            0) return ;;
            1) _hdr "Tunnels"; ( load_all; tunnels_table ); pause ;;
            2) _hdr "Add tunnel"; _run menu_tunnel_add ;;
            3) _hdr "Edit tunnel"; _pick_tunnel t || { pause; continue; }
               local f; ask f "Field (port|listen|proto|dest|dest-port|endpoint|dns-interval)" "" v_any
               ask v "New value" "" v_any; _run cmd_tunnel set "$t" "$f" "$v" ;;
            4) _hdr "Delete tunnel"; _pick_tunnel t && _run cmd_tunnel delete "$t" ;;
            5) _hdr "Change incoming port"; _pick_tunnel t || { pause; continue; }; ask v "New incoming port" "" is_port; _run cmd_tunnel set "$t" port "$v" ;;
            6) _hdr "Change destination port"; _pick_tunnel t || { pause; continue; }
               _show_dest_port "$t"; ask v "New destination port" "" is_port; _run cmd_tunnel set "$t" dest-port "$v" ;;
            7) _hdr "Change destination"; _pick_tunnel t || { pause; continue; }; ask v "New destination domain or IPv4" "" v_host; _run cmd_tunnel set "$t" dest "$v" ;;
            8) _hdr "Enable / disable"; _pick_tunnel t || { pause; continue; }
               local i; i="$(tunnel_index "$t")"
               if [[ "${T_EN[i]}" == yes ]]; then _run cmd_tunnel disable "$t"; else _run cmd_tunnel enable "$t"; fi ;;
            9) _hdr "Test tunnel"; _pick_tunnel t && _run cmd_tunnel test "$t" ;;
        esac
    done
}

# Explain what a destination port change will touch before asking for the port.
_show_dest_port() {
    ( load_all; local i e cur; i="$(tunnel_index "$1")" || exit 0
      if [[ "${T_TARGET[i]}" == @* ]]; then
          e="$(endpoint_index "${T_TARGET[i]#@}")" || exit 0
          cur="${T_DPORT[i]}"; [[ "$cur" == "-" ]] && cur="${E_TPORT[e]}"
          echo "  Managed tunnel: destination is foreign server '${E_NAME[e]}', dedicated port $cur."
          echo "  Tunnels using that port: $(ep_port_users "$e" "$cur")"
          echo "  The foreign server is reconfigured automatically (checked, backed up, verified,"
          echo "  rolled back on both servers if anything fails). Admin SSH is never touched."
      else
          echo "  Unmanaged destination ${T_TARGET[i]}:${T_DPORT[i]}: only this server's NAT rule changes."
      fi )
}

menu_tunnel_add() {
    load_all
    local name port mode ep dest dport proto listen
    ask name "Tunnel name (a-z 0-9 _ -)" "" is_route_name
    ask port "Incoming port on this server" "" is_port
    if (( ${#E_NAME[@]} )); then
        echo "Destination: 1) a managed foreign server   2) any host:port"
        ask mode "Choice" 1 v_any
    else mode=2; fi
    proto=tcp; listen="*"
    ask proto "Protocol (tcp|udp|both)" tcp v_proto
    ask listen "Listen address (* = all)" "*" v_listen_addr
    if [[ "$mode" == 1 ]]; then
        _pick_endpoint ep || return 1
        local e; e="$(endpoint_index "$ep")"
        echo "  Foreign destination port: the dedicated tunnel sshd on '$ep' is configured to listen on it"
        echo "  automatically (coordinated change on both servers). Current port(s): $(ep_ports "$e" | tr ' ' ',')"
        ask dport "Foreign destination port ('-' = the server's tunnel port ${E_TPORT[e]})" "-" v_port_or_dash
        local -a extra=(); [[ "$dport" != "-" ]] && extra=(--dest-port "$dport")
        cmd_tunnel add "$name" --port "$port" --endpoint "$ep" --proto "$proto" --listen "$listen" "${extra[@]}"
    else
        ask dest "Destination domain or IPv4" "" v_host
        ask dport "Destination port" "" is_port
        cmd_tunnel add "$name" --port "$port" --dest "$dest" --dest-port "$dport" --proto "$proto" --listen "$listen"
    fi
}

menu_endpoints() {
    local c ep v
    while true; do
        _choose c "Foreign Server Management" "List foreign servers" "Add foreign server" "Edit foreign server" "Remove foreign server" \
            "Test management SSH connection" "Configure dedicated tunnel service" "Change remote tunnel port" \
            "Start remote tunnel service" "Stop remote tunnel service" "Restart remote tunnel service" \
            "View remote service status" "View remote logs" "Back up remote configuration" "Restore remote configuration" \
            "Tunnel service settings" "Re-enrol (upgrade helper / re-authorise key)" "Re-pin host key" \
            "Close all established tunnels (keep service running)"
        case "$c" in
            0) return ;;
            1) _hdr "Foreign servers"; ( load_all; endpoints_table ); pause ;;
            2) _hdr "Add foreign server"; _run menu_endpoint_add ;;
            3) _hdr "Edit foreign server"; _pick_endpoint ep || { pause; continue; }
               local f; ask f "Field (host|admin-port|user)" "" v_any
               ask v "New value" "" v_any; _run cmd_endpoint "set-$f" "$ep" "$v" ;;
            4) _hdr "Remove"; _pick_endpoint ep || { pause; continue; }
               if confirm "Also uninstall the remote tunnel service and helper?" n; then _run cmd_endpoint remove "$ep" --purge; else _run cmd_endpoint remove "$ep"; fi ;;
            5) _hdr "Test"; _pick_endpoint ep && _run cmd_endpoint test "$ep" ;;
            6) _hdr "Configure"; _pick_endpoint ep && _run cmd_endpoint configure "$ep" ;;
            7) _hdr "Change remote tunnel port"; _pick_endpoint ep || { pause; continue; }; ask v "New tunnel port" "" is_port; _run cmd_endpoint set-port "$ep" "$v" ;;
            8) _pick_endpoint ep && _run cmd_endpoint start "$ep" ;;
            9) _hdr "Stop remote tunnel service"; _pick_endpoint ep || { pause; continue; }
               echo "  1) drain     - stop accepting new tunnels; established tunnels continue (default)"
               echo "  2) terminate - stop and close every established tunnel now"
               echo "  The service stays stopped across reboots and automatic recovery until started again."
               local sm; ask sm "Choice" 1 v_any
               if [[ "$sm" == 2 ]]; then _run cmd_endpoint stop "$ep" --terminate; else _run cmd_endpoint stop "$ep" --drain; fi ;;
            10) _pick_endpoint ep && _run cmd_endpoint restart "$ep" ;;
            11) _hdr "Remote status"; _pick_endpoint ep && _run cmd_endpoint status "$ep" ;;
            12) _hdr "Remote logs"; _pick_endpoint ep && _run cmd_endpoint logs "$ep" 80 ;;
            13) _pick_endpoint ep && _run cmd_endpoint backup "$ep" ;;
            14) _hdr "Restore remote"; _pick_endpoint ep || { pause; continue; }
                ( load_all; e="$(endpoint_index "$ep")"; rssh "$e" list-backups )
                ask v "Backup id" "" v_any; _run cmd_endpoint restore "$ep" "$v" ;;
            15) _hdr "Tunnel service settings"; _pick_endpoint ep || { pause; continue; }
                ( epc_load "$ep"; epc_render | sed 's/^/  /' )
                echo "  Keys: LISTEN USE_PAM PASSWORD_AUTH SESSION_MODE PERMIT_OPEN"
                echo "        ALLOWED_SOURCES BLOCK_PRIVATE_EGRESS MAX_STARTUPS CLIENT_ALIVE_INTERVAL ..."
                local k; ask k "Setting (empty = cancel)" "-" v_any; [[ "$k" == "-" ]] && continue
                ask v "Value" "" v_any
                _run cmd_endpoint set "$ep" "$k" "$v" ;;
            16) _pick_endpoint ep && _run cmd_endpoint enroll "$ep" ;;
            17) _hdr "Re-pin host key"; _pick_endpoint ep || { pause; continue; }
                ask v "Expected fingerprint (SHA256:..., empty = compare interactively)" "-" v_any
                if [[ "$v" == "-" ]]; then _run cmd_endpoint repin "$ep"; else _run cmd_endpoint repin "$ep" "$v"; fi ;;
            18) _pick_endpoint ep && _run cmd_endpoint drop-sessions "$ep" ;;
        esac
    done
}

menu_endpoint_add() {
    load_all
    local name host tp ap user
    echo "The foreign server has TWO different SSH ports:"
    echo "  * administrative SSH port - your existing sshd, used ONLY for management"
    echo "  * dedicated tunnel port   - a separate sshd instance that carries client tunnels"
    ask name "Foreign server name" "" is_route_name
    ask host "Domain or IPv4 address" "" v_host
    ask ap "Administrative SSH port" 22 is_port
    while true; do ask tp "Dedicated tunnel port" 8443 is_port; [[ "$tp" != "$ap" ]] && break; echo "Must differ from the administrative port."; done
    ask user "Remote administrator username" root is_remote_user
    local auth bk=""
    echo "Authentication for the one-time enrolment: 1) password (typed at the SSH prompt, never stored)  2) existing private key"
    ask auth "Choice" 1 v_any
    [[ "$auth" == 2 ]] && ask bk "Path to your private key" "$HOME/.ssh/id_ed25519" is_key_path
    local -a extra=(); [[ -n "$bk" ]] && extra=(--boot-key "$bk")
    # Enrolment is followed by the coordinated deployment of the tunnel service.
    cmd_endpoint add "$name" --host "$host" --tunnel-port "$tp" --admin-port "$ap" --user "$user" "${extra[@]}"
}

menu_service() {
    local c
    while true; do
        _choose c "Service Management" "Status" "Start forwarding" "Stop forwarding" "Restart (re-apply) forwarding" \
            "View logs (last 100)" "Follow logs (Ctrl-C to stop)" "Timer status"
        case "$c" in
            0) return ;;
            1) _hdr "Status"; ( cmd_status ); pause ;;
            2) _run cmd_start ;;
            3) confirm "Stop ALL forwarding?" n && _run cmd_stop ;;
            4) _run cmd_restart ;;
            5) ( cmd_logs -n 100 ) | less -R 2>/dev/null || true ;;
            6) ( cmd_logs -f ) || true ;;
            7) _hdr "Timer"; ( systemctl list-timers "$SSHM_TIMER_UNIT" --no-pager 2>/dev/null || echo "systemd not available" ); pause ;;
        esac
    done
}

menu_dns() {
    local c v t
    while true; do
        _choose c "DNS Management" "Show resolutions" "Force DNS refresh now" "Set default DNS interval" \
            "Set per-tunnel DNS interval" "Set DNS timeout"
        case "$c" in
            0) return ;;
            1) _hdr "DNS"; ( load_all; local i; for ((i=0;i<${#T_NAME[@]};i++)); do
                   printf '  %-14s %-28s ip=%-15s resolved=%s fails=%s\n' "${T_NAME[i]}" "$(tunnel_dest "$i")" \
                       "$(state_get "t_${T_NAME[i]}" ip)" "$(fmt_age "$(state_get "t_${T_NAME[i]}" ip_ts)")" "$(vstate_get "t_${T_NAME[i]}" dns_fail)"; done ); pause ;;
            2) _run cmd_reconcile --force-dns ;;
            3) ask v "Default DNS interval seconds (30-86400)" "$(cfg_get DNS_INTERVAL)" v_dns_interval; _run cmd_config set DNS_INTERVAL "$v" ;;
            4) _pick_tunnel t || { pause; continue; }; ask v "Interval seconds or '-' for default" "-" v_any; _run cmd_tunnel set "$t" dns-interval "$v" ;;
            5) ask v "DNS timeout seconds (1-30)" "$(cfg_get DNS_TIMEOUT)" v_dns_timeout; _run cmd_config set DNS_TIMEOUT "$v" ;;
        esac
    done
}

menu_security() {
    local c v
    while true; do
        _choose c "Security Settings" "Allow private destination addresses (now: $(cfg_get ALLOW_PRIVATE_DEST))" \
            "FORWARD compatibility for UFW/Docker (now: $(cfg_get FORWARD_COMPAT))" "Firewall backend (now: $(cfg_get FW_BACKEND))" \
            "Show pinned endpoint host keys" "Show management public key" "Management SSH timeout (now: $(cfg_get SSH_CONNECT_TIMEOUT)s)"
        case "$c" in
            0) return ;;
            1) ask v "yes/no" "$(cfg_get ALLOW_PRIVATE_DEST)" is_yesno; _run cmd_config set ALLOW_PRIVATE_DEST "$v" ;;
            2) ask v "auto/always/never" "$(cfg_get FORWARD_COMPAT)" v_fwd_compat; _run cmd_config set FORWARD_COMPAT "$v" ;;
            3) ask v "auto/nftables/iptables" "$(cfg_get FW_BACKEND)" v_backend
               _run bash -c '"$0" stop && "$0" config set FW_BACKEND "$1" && "$0" start' "$SSHM_BIN" "$v" ;;
            4) _hdr "Pinned host keys"; ( ssh-keygen -lf "$SSHM_KNOWN_HOSTS" 2>/dev/null || echo "none" ); pause ;;
            5) _hdr "Management key"; ( cat "$SSHM_MGMT_KEY_DEFAULT.pub" 2>/dev/null || echo "not generated yet" ); pause ;;
            6) ask v "Seconds (3-60)" "$(cfg_get SSH_CONNECT_TIMEOUT)" v_ssh_timeout; _run cmd_config set SSH_CONNECT_TIMEOUT "$v" ;;
        esac
    done
}

menu_diag() {
    local c t ep
    while true; do
        _choose c "Network Diagnostics" "Full doctor (local + endpoints)" "Local checks only" "Test a tunnel" "Test a foreign server"
        case "$c" in
            0) return ;;
            1) _hdr "Doctor"; ( doctor ); pause ;;
            2) _hdr "Doctor"; ( doctor --local ); pause ;;
            3) _pick_tunnel t && _run cmd_tunnel test "$t" ;;
            4) _pick_endpoint ep && _run cmd_endpoint test "$ep" ;;
        esac
    done
}

menu_recovery() {
    local c v
    while true; do
        _choose c "Automatic Recovery" "Run reconcile / repair now" "Health check interval (now: $(cfg_get HEALTH_INTERVAL)s)" \
            "Automatic recovery (now: $(cfg_get AUTO_RECOVERY))" "Remote auto-repair of tunnel services (now: $(cfg_get REMOTE_REPAIR))" \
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

menu_backup() {
    local c v
    while true; do
        _choose c "Backup and Restore" "Create backup" "List backups" "Restore a backup" "Roll back to last backup"
        case "$c" in
            0) return ;;
            1) _run cmd_backup create ;;
            2) _hdr "Backups"; ( backup_list ); pause ;;
            3) ( backup_list ); ask v "Backup id" "" v_any; _run cmd_backup restore "$v" ;;
            4) _run cmd_backup rollback ;;
        esac
    done
}

menu_settings() {
    local c v
    while true; do
        _choose c "Application Settings" "Show configuration" "Log level (now: $(cfg_get LOG_LEVEL))" \
            "Backups to keep (now: $(cfg_get BACKUP_KEEP))" "Remote status cache TTL (now: $(cfg_get STATUS_CACHE_TTL)s)" \
            "Manage IPv4 forwarding sysctl (now: $(cfg_get MANAGE_IP_FORWARD))" "Validate configuration"
        case "$c" in
            0) return ;;
            1) _hdr "Configuration"; ( cmd_config show ); pause ;;
            2) ask v "debug/info/warning/error" "$(cfg_get LOG_LEVEL)" v_loglevel; _run cmd_config set LOG_LEVEL "$v" ;;
            3) ask v "1-100" "$(cfg_get BACKUP_KEEP)" v_backup_keep; _run cmd_config set BACKUP_KEEP "$v" ;;
            4) ask v "0-3600" "$(cfg_get STATUS_CACHE_TTL)" v_cache_ttl; _run cmd_config set STATUS_CACHE_TTL "$v" ;;
            5) ask v "yes/no" "$(cfg_get MANAGE_IP_FORWARD)" is_yesno; _run cmd_config set MANAGE_IP_FORWARD "$v" ;;
            6) _run cmd_config validate ;;
        esac
    done
}

menu_update() {
    local c v s
    while true; do
        _choose c "Update Manager" "Show version" "Update from local source directory or tarball" "Roll back to previous version" "List stored versions"
        case "$c" in
            0) return ;;
            1) echo "ssh-manager $SSHM_VERSION"; pause ;;
            2) ask v "Path to source directory or .tar.gz" "" v_any; ask s "SHA-256 of tarball (empty for directory)" "-" v_any
               if [[ "$s" == "-" ]]; then _run cmd_update "$v"; else _run cmd_update "$v" --sha256 "$s"; fi ;;
            3) _run cmd_update rollback ;;
            4) _hdr "Versions"; ( cmd_update list ); pause ;;
        esac
    done
}
