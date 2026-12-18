#!/bin/bash
# shellcheck shell=bash
# =============================================================================
# diag.sh - doctor, dashboard and on-demand resource monitoring.
# Nothing here runs in the background; statistics are read from kernel
# counters and /proc only when requested.
# =============================================================================

DOC_FAIL=0 DOC_WARN=0
d_ok()   { ok "$*"; }
d_bad()  { bad "$1"; [[ -n "${2:-}" ]] && printf '       -> %s\n' "$2"; DOC_FAIL=$((DOC_FAIL+1)); }
d_warn() { warnp "$1"; [[ -n "${2:-}" ]] && printf '       -> %s\n' "$2"; DOC_WARN=$((DOC_WARN+1)); }

doctor() {
    local remote=1 a; for a in "$@"; do [[ "$a" == --local ]] && remote=0; done
    DOC_FAIL=0; DOC_WARN=0
    echo "${C_BLD}SSH Manager doctor - $(date '+%F %T')${C_RST}"
    echo "${C_BLD}-- Configuration${C_RST}"
    if cfg_load; then d_ok "ssh-manager.conf valid"; else d_bad "ssh-manager.conf invalid" "Fix the reported line or restore a backup (Backup and Restore menu)."; fi
    if endpoints_load; then d_ok "endpoints.conf valid (${#E_NAME[@]} endpoint(s))"; else d_bad "endpoints.conf invalid"; fi
    if tunnels_load; then d_ok "tunnels.conf valid (${#T_NAME[@]} tunnel(s), no conflicts)"; else d_bad "tunnels.conf invalid or conflicting"; fi
    local i
    for ((i=0;i<${#T_NAME[@]};i++)); do
        if [[ "${T_TARGET[i]}" == @* ]] && ! endpoint_index "${T_TARGET[i]#@}" >/dev/null; then
            d_bad "Tunnel '${T_NAME[i]}' references missing endpoint ${T_TARGET[i]}" "Edit the tunnel or add the endpoint."
        fi
        # A NAT-only route to an enrolled foreign server's address (e.g. detached by the
        # 2.1.0 Edit Tunnel bug): its port is not configured on that server.
        if [[ "${T_TARGET[i]}" != @* ]]; then
            local dm; dm="$(endpoint_by_host "${T_TARGET[i]}" 2>/dev/null)"
            [[ -n "$dm" ]] && d_warn "Tunnel '${T_NAME[i]}' is an unmanaged NAT-only route to foreign server '$dm' (${T_TARGET[i]}:${T_DPORT[i]}); that port is not managed there" \
                "Make it managed again: Manage Tunnels -> Edit, or ssh-manager tunnel edit ${T_NAME[i]} --endpoint $dm --dest-port ${T_DPORT[i]}"
        fi
    done

    echo "${C_BLD}-- System${C_RST}"
    if [[ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" == 1 ]]; then d_ok "IPv4 forwarding enabled"
    else d_bad "IPv4 forwarding disabled" "Run 'ssh-manager restart' (MANAGE_IP_FORWARD=yes) or set net.ipv4.ip_forward=1."; fi
    local b; if b="$(fw_backend 2>/dev/null)"; then d_ok "Firewall backend: $b"; else d_bad "No firewall backend" "Install nftables: apt-get install nftables"; fi
    if [[ "$SSHM_NO_SYSTEMD" != 1 ]]; then
        local u
        for u in "$SSHM_MAIN_UNIT" "$SSHM_TIMER_UNIT"; do
            if unit_active "$u"; then d_ok "$u active"
            elif [[ "$(desired_state)" == stopped ]]; then d_warn "$u inactive (forwarding stopped by administrator)" "ssh-manager start"
            else d_bad "$u not active" "systemctl status $u ; ssh-manager start"; fi
        done
    fi
    local ct cm
    ct="$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)"; cm="$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)"
    if [[ -n "$ct" && -n "$cm" && "$cm" -gt 0 ]]; then
        if (( ct * 100 / cm >= 80 )); then d_warn "Connection tracking table ${ct}/${cm} (>=80%)" "Consider raising net.netfilter.nf_conntrack_max."
        else d_ok "Connection tracking ${ct}/${cm}"; fi
    fi
    if have ufw && ufw status 2>/dev/null | grep -q 'Status: active'; then
        if fw_forward_needs_compat; then
            if fw_compat_present; then d_ok "UFW active; scoped FORWARD accept for tunnels installed"
            else d_warn "UFW active and FORWARD drops traffic; compatibility rule missing" "ssh-manager restart"; fi
        else d_ok "UFW active (forwarding not blocked)"; fi
    fi
    if have nft; then
        local drops
        drops="$(nft list ruleset 2>/dev/null | awk -v t="$SSHM_NFT_TABLE" '/^table/ {cur=$2" "$3} /hook forward/ && /policy drop/ && cur !~ t {print cur}' | sort -u | tr '\n' ' ')"
        if [[ -n "$drops" ]]; then
            if [[ "$drops" == *"ip filter"* ]] && fw_compat_present; then :
            else d_warn "Other nftables forward chain(s) with policy drop: $drops" "Allow forwarded connections to your tunnel destinations in that firewall, or set FORWARD_COMPAT=always if it is iptables-based."; fi
        fi
    fi

    echo "${C_BLD}-- Forwarding rules${C_RST}"
    build_desired 0 >/dev/null 2>&1
    if fw_in_sync; then d_ok "Live NAT rules match configuration (${#FW_NAME[@]} active)"
    else d_bad "Live NAT rules differ from configuration" "Run 'ssh-manager reconcile' (auto-repair runs every $(cfg_get HEALTH_INTERVAL)s)."; fi
    local ap; ap="$(admin_ssh_ports | paste -sd, -)"
    for ((i=0;i<${#T_NAME[@]};i++)); do
        local p; for p in ${ap//,/ }; do [[ "${T_LPORT[i]}" == "$p" ]] && d_bad "Tunnel '${T_NAME[i]}' uses admin SSH port $p" "Change its incoming port immediately."; done
    done

    echo "${C_BLD}-- Connectivity${C_RST}"
    if getent ahostsv4 one.one.one.one >/dev/null 2>&1 || getent ahostsv4 dns.google >/dev/null 2>&1; then d_ok "DNS resolver working"
    else d_warn "System DNS resolution of public names failed" "Check /etc/resolv.conf / systemd-resolved; last known IPs remain in use."; fi
    local host port ip ms
    for ((i=0;i<${#T_NAME[@]};i++)); do
        [[ "${T_EN[i]}" == yes ]] || { note "Tunnel '${T_NAME[i]}' disabled - skipped"; continue; }
        read -r host port < <(tunnel_dest "$i") || continue
        ip="$(state_get "t_${T_NAME[i]}" ip)"
        if ! is_ipv4 "$host"; then
            local r; r="$(resolve_ipv4 "$host" "$(cfg_get DNS_TIMEOUT)" | paste -sd, -)"
            if [[ -n "$r" ]]; then d_ok "${T_NAME[i]}: $host resolves to $r (in use: ${ip:-none})"
            else d_bad "${T_NAME[i]}: $host does not resolve" "Check the domain's DNS records; forwarding keeps last known IP ${ip:-<none>}."; fi
        fi
        [[ -n "$ip" ]] || { d_bad "${T_NAME[i]}: no destination IP known"; continue; }
        if ms="$(tcp_probe "$ip" "$port" 5)"; then
            local extra=""
            if [[ "${T_TARGET[i]}" == @* ]]; then
                local bn; bn="$(ssh_banner "$ip" "$port" 5)"
                if [[ "$bn" == SSH-* ]]; then extra=" - SSH service answers ($bn)"
                else extra=" - port open but no SSH banner"; fi
            fi
            d_ok "${T_NAME[i]}: TCP $ip:$port reachable in ${ms} ms${extra}"
            local tp; if tp="$(tunnel_verify "$i")"; then
                if [[ "$tp" == *"tunnel=ok"* ]]; then d_ok "${T_NAME[i]}: tunnel verified end to end through NAT port ${T_LPORT[i]}: $tp"
                elif [[ "$tp" == *"auth=ok"* ]]; then d_ok "${T_NAME[i]}: authenticated login through NAT port ${T_LPORT[i]} (forwarding not tested): $tp"
                elif [[ "$tp" == *"banner=ok"* ]]; then d_warn "${T_NAME[i]}: SSH banner through NAT port ${T_LPORT[i]} only; login and forwarding NOT verified" "Set PROBE_USER, PROBE_KEY and PROBE_TARGET (ssh-manager config set ...) for an authenticated tunnel test."
                else d_ok "${T_NAME[i]}: path through NAT port ${T_LPORT[i]}: $tp"; fi
            else d_bad "${T_NAME[i]}: test through NAT on port ${T_LPORT[i]} failed: $tp" "Check 'Forwarding rules' above, the endpoint's accounts/keys (for auth) and PERMIT_OPEN (for tunnel)."; fi
        else
            d_bad "${T_NAME[i]}: TCP $ip:$port NOT reachable" "Endpoint down, wrong port, or blocked upstream. Note: TCP reachability is not an SSH login test."
        fi
    done
    echo "  Levels: tcp (port reachable) < banner (sshd answers) < auth (probe login) < tunnel (forwarded"
    echo "          connection to PROBE_TARGET). Only 'tunnel=ok' proves that tunnelling works."

    if (( remote )) && (( ${#E_NAME[@]} > 0 )); then
        echo "${C_BLD}-- Endpoints (management connection)${C_RST}"
        local e out
        for ((e=0;e<${#E_NAME[@]};e++)); do
            # Local record: known even while the endpoint cannot be reached.
            [[ "$(state_get "e_${E_NAME[e]}" pending_sync)" == 1 ]] && d_bad "${E_NAME[e]}: port(s) removed while it was unreachable are still open there" "ssh-manager endpoint configure ${E_NAME[e]} (the reconcile timer also retries)"
            if out="$(rssh "$e" status)"; then
                local -A S=(); kv_parse "$out" S
                d_ok "${E_NAME[e]}: management SSH ${E_USER[e]}@${E_HOST[e]}:${E_APORT[e]} OK (helper ${S[helper_version]:-?})"
                if [[ "${S[state]:-}" == active ]]; then d_ok "${E_NAME[e]}: dedicated tunnel service active, listening on ${S[listening]:-?}"
                else d_bad "${E_NAME[e]}: dedicated tunnel service ${S[state]:-unknown}" "Foreign Server Management -> Start remote tunnel service"; fi
                local p; for p in $(ep_ports "$e"); do
                    [[ ",${S[listening]:-}," == *",$p,"* ]] || d_bad "${E_NAME[e]}: not listening on tunnel port $p (tunnels: $(ep_port_users "$e" "$p"))" "ssh-manager endpoint configure ${E_NAME[e]}"
                done
                [[ "${S[desired]:-running}" == stopped ]] && d_warn "${E_NAME[e]}: tunnel service intentionally stopped by the administrator" "ssh-manager endpoint start ${E_NAME[e]}"
                local eg; eg="$(rssh "$e" egress-check 2>/dev/null)"
                case "$eg" in
                    *=enforced*) d_ok "${E_NAME[e]}: private-network egress policy enforced by the kernel (cgroup BPF verified)" ;;
                    *NOT-ENFORCED*|*missing*) d_bad "${E_NAME[e]}: private-network egress policy NOT enforced ($eg)" "Needs systemd with cgroup v2 + BPF; until then use PERMIT_OPEN to restrict destinations." ;;
                    *unavailable*|*disabled*) d_warn "${E_NAME[e]}: egress policy not verifiable ($eg)" "Requires systemd on the endpoint (BLOCK_PRIVATE_EGRESS=yes)." ;;
                    *) d_warn "${E_NAME[e]}: egress policy check inconclusive (${eg:-no answer})" "" ;;
                esac
                [[ "${S[firewall]:-none}" == failed ]] && d_bad "${E_NAME[e]}: endpoint firewall openings failed" "ssh-manager endpoint configure ${E_NAME[e]}"
                if [[ "${S[legacy_acl]:-}" == yes ]] || ! helper_version_ok "sshm-remote ${S[helper_version]:-0}"; then
                    d_warn "${E_NAME[e]}: obsolete account restrictions (AllowGroups/AllowUsers) may still limit who can tunnel" "ssh-manager endpoint enroll ${E_NAME[e]}  (upgrades the helper and migrates the configuration)"
                fi
                [[ "${S[helper_version]:-}" == "$SSHM_VERSION" ]] || d_warn "${E_NAME[e]}: helper version ${S[helper_version]:-?} differs from controller $SSHM_VERSION" "Re-enrol the endpoint to upgrade its helper."
                rssh_close "$e"
            else
                d_bad "${E_NAME[e]}: management connection failed" "${SSHM_RSSH_ERR:-Check admin port ${E_APORT[e]}, key and pinned host key.} Tunnel forwarding is unaffected."
            fi
        done
    fi
    echo
    if (( DOC_FAIL == 0 )); then echo "${C_GRN}Result: healthy${C_RST} ($DOC_WARN warning(s))"; return 0; fi
    echo "${C_RED}Result: $DOC_FAIL problem(s)${C_RST}, $DOC_WARN warning(s)"; return 1
}

# --- Dashboard --------------------------------------------------------------------------------------
dashboard() {
    cfg_load >/dev/null 2>&1; endpoints_load >/dev/null 2>&1; tunnels_load >/dev/null 2>&1
    local svc; svc="$(unit_state "$SSHM_MAIN_UNIT")"
    [[ "$SSHM_NO_SYSTEMD" == 1 ]] && svc="$( [[ "$(desired_state)" == running ]] && echo running || echo stopped)"
    local active=0 i; for ((i=0;i<${#T_EN[@]};i++)); do [[ "${T_EN[i]}" == yes ]] && active=$((active+1)); done
    printf '%sSSH MANAGER v%s%s  -  controller (Iran)\n' "$C_BLD" "$SSHM_VERSION" "$C_RST"
    printf 'Forwarding service : %s   (desired: %s)\n' "$svc" "$(desired_state)"
    printf 'Firewall backend   : %s\n' "$(fw_backend 2>/dev/null || echo none)"
    printf 'Tunnels            : %d configured, %d enabled   Endpoints: %d\n' "${#T_NAME[@]}" "$active" "${#E_NAME[@]}"
    printf 'Last rule change   : %s   Last recovery: %s   Last backup: %s\n' \
        "$(fmt_age "$(state_get global last_fw_change)")" "$(fmt_age "$(state_get global last_recovery)")" "$(fmt_age "$(state_get global last_backup)")"
    echo
    tunnels_table
}

tunnels_table() {
    local -A CNT_P=() CNT_B=()
    local n p bb
    while read -r n p bb; do [[ -n "$n" ]] && { CNT_P[$n]="$p"; CNT_B[$n]="$bb"; }; done < <(fw_counters 2>/dev/null)
    printf '%s%-14s %-5s %-21s %-26s %-15s %-8s %-10s %-9s%s\n' "$C_BLD" NAME PROTO INCOMING DESTINATION "RESOLVED IP" HEALTH "DNS/UPDATE" TRAFFIC "$C_RST"
    local i host port ip h st
    for ((i=0;i<${#T_NAME[@]};i++)); do
        read -r host port < <(tunnel_dest "$i") || { host="?"; port="?"; }
        ip="$(state_get "t_${T_NAME[i]}" ip)"
        h="$(vstate_get "t_${T_NAME[i]}" health)"
        [[ "${T_EN[i]}" == yes ]] || h="disabled"
        case "$h" in ssh-banner|tcp|tunnel-ok) st="$C_GRN$h$C_RST" ;; down|no-ip) st="$C_RED$h$C_RST" ;; disabled|endpoint-stopped) st="$C_DIM$h$C_RST" ;; *) st="${h:-unknown}" ;; esac
        local tgt="$host:$port"; [[ "${T_TARGET[i]}" == @* ]] && tgt="${T_TARGET[i]}:$port"
        printf '%-14s %-5s %-21s %-26s %-15s %-17b %-10s %-9s\n' "${T_NAME[i]}" "${T_PROTO[i]}" "${T_LADDR[i]}:${T_LPORT[i]}" \
            "${tgt:0:26}" "${ip:--}" "$st" "$(fmt_age "$(state_get "t_${T_NAME[i]}" ip_ts)")" "$(fmt_bytes "${CNT_B[${T_NAME[i]}]:-0}")"
    done
    (( ${#T_NAME[@]} )) || echo "  (no tunnels configured)"
}

# --- Resource monitoring (on demand) ------------------------------------------------------------------
cpu_pct() {
    local a b
    a="$(awk '/^cpu /{print $2+$3+$4+$6+$7+$8, $5}' /proc/stat)"; sleep 0.5
    b="$(awk '/^cpu /{print $2+$3+$4+$6+$7+$8, $5}' /proc/stat)"
    awk -v a="$a" -v b="$b" 'BEGIN{split(a,x," ");split(b,y," "); bu=y[1]-x[1]; bi=y[2]-x[2]; t=bu+bi; printf "%.1f", (t>0?100*bu/t:0)}'
}

resources() {
    local remote=0 a; for a in "$@"; do [[ "$a" == --remote ]] && remote=1; done
    cfg_load >/dev/null 2>&1; endpoints_load >/dev/null 2>&1; tunnels_load >/dev/null 2>&1
    local mt ma
    mt="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"; ma="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)"
    echo "${C_BLD}Controller (this server)${C_RST}"
    printf '  CPU usage          : %s%%  (load %s, %s vCPU)\n' "$(cpu_pct)" "$(cut -d' ' -f1-3 /proc/loadavg)" "$(nproc)"
    printf '  Memory             : %s used / %s total\n' "$(fmt_bytes $(( (mt-ma)*1024 )))" "$(fmt_bytes $((mt*1024)))"
    printf '  System uptime      : %s\n' "$(awk '{d=int($1/86400);h=int(($1%86400)/3600);m=int(($1%3600)/60); printf "%dd %dh %dm", d,h,m}' /proc/uptime)"
    local since; since="$(unit_since "$SSHM_MAIN_UNIT")"
    printf '  Service active since: %s\n' "${since:-n/a}"
    printf '  SSH Manager memory : 0 B resident while idle (no daemon; runs only via timer/CLI)\n'
    printf '  This CLI process   : %s\n' "$(fmt_bytes $(( $(awk '/^VmRSS:/{print $2}' /proc/$$/status) * 1024 )))"
    local tracked; tracked="$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo n/a)"
    printf '  Tracked connections: %s (kernel conntrack, all traffic)\n' "$tracked"
    printf '  Active tunnels     : %s\n' "$(fw_desired_count)"
    printf '  Last DNS update    : %s\n' "$(last_dns_update)"
    printf '  Last recovery      : %s\n' "$(fmt_ts "$(state_get global last_recovery)")"
    printf '  Last backup        : %s\n' "$(fmt_ts "$(state_get global last_backup)")"
    echo "  Traffic per tunnel (kernel counters on forwarded packets, both directions):"
    local n p bb any=0
    while read -r n p bb; do [[ -n "$n" ]] && { any=1; printf '    %-16s %10s packets  %s\n' "$n" "$p" "$(fmt_bytes "$bb")"; }; done < <(fw_counters 2>/dev/null)
    (( any )) || echo "    (no counters)"
    [[ "$(fw_backend 2>/dev/null)" == iptables ]] && echo "    Note: with the iptables backend counters count new connections' first packets only."
    if (( remote )); then
        local e out
        for ((e=0;e<${#E_NAME[@]};e++)); do
            echo "${C_BLD}Endpoint ${E_NAME[e]} (${E_HOST[e]})${C_RST}"
            if out="$(rssh "$e" resources)"; then
                local -A R=(); kv_parse "$out" R
                printf '  CPU %s%%  load %s  mem %s free of %s  tunnel sshd RSS %s  sessions %s  uptime %s\n' \
                    "${R[cpu_pct]:-?}" "${R[load]:-?}" "$(fmt_bytes $(( ${R[mem_avail_kb]:-0}*1024 )))" "$(fmt_bytes $(( ${R[mem_total_kb]:-0}*1024 )))" \
                    "$(fmt_bytes $(( ${R[tunnel_rss_kb]:-0}*1024 )))" "${R[sessions]:-?}" "$(( ${R[uptime_s]:-0}/3600 ))h"
                rssh_close "$e"
            else echo "  unreachable"; fi
        done
    fi
}

fw_desired_count() { local i c=0; for ((i=0;i<${#T_EN[@]};i++)); do [[ "${T_EN[i]}" == yes ]] && c=$((c+1)); done; echo "$c"; }
last_dns_update() {
    local i m=0 t; for ((i=0;i<${#T_NAME[@]};i++)); do t="$(state_get "t_${T_NAME[i]}" ip_ts)"; [[ -n "$t" && "$t" -gt "$m" ]] && m="$t"; done
    fmt_ts "$m"
}
