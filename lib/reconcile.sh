#!/bin/bash
# shellcheck shell=bash
# =============================================================================
# reconcile.sh - DNS monitoring and self-healing of the data plane.
#
# Run by ssh-manager-reconcile.timer (short-lived process, no daemon) and
# after every configuration change. Under the global lock it:
#   1. resolves tunnel destinations when due (bounded timeout, deterministic
#      choice, exponential backoff, last known IP kept on failure);
#   2. computes the desired NAT rule set and applies it ONLY if the live
#      rules differ (missing rules are repaired, nothing else is touched);
#   3. probes destination health on a schedule and, if enabled, asks an
#      unhealthy endpoint's helper to restart its dedicated tunnel service
#      (with bounded exponential backoff; never the admin sshd).
# Routine checks write only to tmpfs (/run); disk state changes only on events.
# =============================================================================

declare -gA ST   # (defined in config.sh; re-declared for static analysis, keeps contents)

# resolve_ipv4 HOST TIMEOUT -> sorted unique IPv4 list (one per line)
resolve_ipv4() {
    local host="$1" to="$2"
    timeout "$to" getent ahostsv4 -- "$host" 2>/dev/null | awk '{print $1}' \
        | while read -r a; do is_ipv4 "$a" && echo "$a"; done | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n -u
}

# Is IP acceptable as a forwarding destination?
dest_ip_allowed() {
    local ip="$1" l
    ip_is_forbidden "$ip" && return 1
    if ip_is_private "$ip" && [[ "$(cfg_get ALLOW_PRIVATE_DEST)" != yes ]]; then return 1; fi
    for l in $(local_ipv4s); do [[ "$l" == "$ip" ]] && return 1; done
    return 0
}

# choose_ip CURRENT CANDIDATES... : keep the current IP if still published
# (no flapping with round-robin DNS), otherwise the lowest address.
choose_ip() {
    local cur="$1"; shift
    local c; for c in "$@"; do [[ "$c" == "$cur" ]] && { echo "$cur"; return; }; done
    echo "$1"
}

# Per-host resolution cache for one reconcile run.
declare -gA RES_CACHE=()

# resolve_tunnel INDEX FORCE -> updates tunnel state; sets RT_IP (may be empty).
# Not run in a subshell so the per-run resolution cache is shared.
RT_IP=""
resolve_tunnel() {
    local i="$1" force="${2:-0}" name="${T_NAME[$1]}" host port
    read -r host port < <(tunnel_dest "$i") || { log_error "Tunnel '$name' references a missing endpoint ${T_TARGET[i]}."; return 1; }
    local sk="t_$name"
    state_load "$sk"; local -A P=(); local k; for k in "${!ST[@]}"; do P[$k]="${ST[$k]}"; done
    vstate_load "$sk"; local -A Vs=(); for k in "${!ST[@]}"; do Vs[$k]="${ST[$k]}"; done
    local cur="${P[ip]:-}" t; t="$(now)"
    local interval="${T_INT[i]}"; [[ "$interval" == "-" ]] && interval="$(cfg_get DNS_INTERVAL)"

    if is_ipv4 "$host"; then
        if ! dest_ip_allowed "$host"; then
            log_error "Tunnel '$name': destination $host is not allowed (loopback/local/private)."
            RT_IP=""; return 0
        fi
        if [[ "$cur" != "$host" ]]; then P[ip]="$host"; P[ip_ts]="$t"; P[host]="$host"; fi
        _save_assoc "$sk" P
        RT_IP="$host"; return 0
    fi

    # Host changed since last resolution -> force a lookup, drop stale IP.
    if [[ "${P[host]:-}" != "$host" ]]; then force=1; cur=""; P[ip]=""; fi
    local due="${Vs[next_dns]:-0}"
    if (( force == 0 )) && [[ -n "$cur" ]] && (( t < due )); then RT_IP="$cur"; return 0; fi

    local -a cands=()
    if [[ -n "${RES_CACHE[$host]+x}" ]]; then
        read -r -a cands <<<"${RES_CACHE[$host]}"
    else
        mapfile -t cands < <(resolve_ipv4 "$host" "$(cfg_get DNS_TIMEOUT)")
        local -a okc=(); local c
        for c in "${cands[@]}"; do dest_ip_allowed "$c" && okc+=("$c"); done
        if (( ${#cands[@]} > 0 && ${#okc[@]} == 0 )); then
            log_error "Tunnel '$name': $host resolves only to disallowed addresses (${cands[*]})."
        fi
        cands=("${okc[@]}")
        RES_CACHE[$host]="${cands[*]}"
    fi

    if (( ${#cands[@]} == 0 )); then
        local fails=$(( ${Vs[dns_fail]:-0} + 1 )) back
        back=$(( 30 * (1 << (fails > 10 ? 10 : fails - 1)) ))
        (( back > $(cfg_get DNS_BACKOFF_MAX) )) && back="$(cfg_get DNS_BACKOFF_MAX)"
        Vs[dns_fail]="$fails"; Vs[next_dns]=$(( t + back )); Vs[dns_error]="resolution_failed"
        _vsave_assoc "$sk" Vs
        if [[ -n "$cur" ]]; then
            log_warn "Tunnel '$name': DNS lookup of $host failed (attempt $fails); keeping last known IP $cur; retry in ${back}s."
        else
            log_error "Tunnel '$name': DNS lookup of $host failed (attempt $fails) and no previous IP is known; retry in ${back}s."
        fi
        RT_IP="$cur"; return 0
    fi

    local new; new="$(choose_ip "$cur" "${cands[@]}")"
    if [[ "$new" != "$cur" ]]; then
        if [[ -n "$cur" ]]; then log_info "Tunnel '$name': $host changed $cur -> $new."
        else log_info "Tunnel '$name': $host resolved to $new."; fi
        P[ip]="$new"
    fi
    P[host]="$host"; P[ip_ts]="$t"
    # ip_ts is updated at most once per DNS interval (bounded disk writes).
    _save_assoc "$sk" P
    Vs[dns_fail]=0; Vs[next_dns]=$(( t + interval )); Vs[dns_error]=""
    _vsave_assoc "$sk" Vs
    RT_IP="$new"
}

_save_assoc()  { local n="$1"; local -n _a="$2"; ST=(); local k; for k in "${!_a[@]}"; do ST[$k]="${_a[$k]}"; done; state_save "$n"; }
_vsave_assoc() { local n="$1"; local -n _a="$2"; ST=(); local k; for k in "${!_a[@]}"; do ST[$k]="${_a[$k]}"; done; vstate_save "$n"; }

desired_state() { local s; s="$(state_get global desired)"; echo "${s:-running}"; }

# Build FW_* from loaded tunnels. FORCE=1 forces DNS lookups.
build_desired() {
    local force="${1:-0}" i ip host port
    fw_reset_desired
    FW_ALL_NAMES=("${T_NAME[@]}")
    for ((i=0;i<${#T_NAME[@]};i++)); do
        [[ "${T_EN[i]}" == yes ]] || continue
        read -r host port < <(tunnel_dest "$i") || continue
        resolve_tunnel "$i" "$force" || continue
        ip="$RT_IP"
        [[ -n "$ip" ]] || continue
        fw_add_desired "${T_NAME[i]}" "${T_PROTO[i]}" "${T_LADDR[i]}" "${T_LPORT[i]}" "$ip" "$port"
    done
}

# reconcile [--force-dns] [--quiet] [--no-probe]
reconcile() {
    local force=0 probe=1 a
    for a in "$@"; do case "$a" in --force-dns) force=1 ;; --no-probe) probe=0 ;; esac; done
    if [[ "${SSHM_RECONCILE_REASON:-timer}" == timer && "$SSHM_LOCK_HELD" != 1 ]]; then
        if ! SSHM_LOG_LEVEL=error acquire_lock 60 2>/dev/null; then
            log_info "Reconcile skipped: an administrative operation holds the lock (next run will catch up)."
            return 0
        fi
    else
        acquire_lock 60 || return "$E_LOCK"
    fi
    cfg_load || { log_error "Configuration invalid; live forwarding left unchanged."; return "$E_CONFIG"; }
    endpoints_load && tunnels_load || { log_error "Tunnel/endpoint configuration invalid; live forwarding left unchanged."; return "$E_CONFIG"; }
    if [[ "$(desired_state)" == stopped ]]; then log_debug "Forwarding is stopped by the administrator."; return 0; fi
    fw_ensure_ip_forward || return "$E_FIREWALL"
    build_desired "$force"
    if ! fw_in_sync; then
        local before; before="$(fw_live_signature 2>/dev/null | wc -l)"
        if [[ -n "$(vstate_get fw canon)" && "$(vstate_get fw desired)" == "$(fw_desired_digest)" \
              && "$(fw_live_signature)" == "$(fw_desired_signature)" ]]; then
            log_warn "Forwarding rules were modified outside SSH Manager (rule content differs; comments intact). Restoring them."
        fi
        if fw_apply; then
            local t; t="$(now)"
            state_set global last_fw_change "$t"
            if [[ "$before" -eq 0 && "${#FW_NAME[@]}" -gt 0 && "${SSHM_RECONCILE_REASON:-timer}" == timer ]]; then
                state_set global last_recovery "$t"
                log_warn "Forwarding rules were missing and have been restored (${#FW_NAME[@]} tunnel(s))."
            else
                log_info "Forwarding rules updated (${#FW_NAME[@]} active tunnel(s))."
            fi
            local i; for ((i=0;i<${#FW_NAME[@]};i++)); do state_set "t_${FW_NAME[i]}" applied_ts "$t"; done
        else
            log_error "Applying forwarding rules failed; previous live rules were not modified by nft (atomic)."
            return "$E_FIREWALL"
        fi
    fi
    (( probe )) && [[ "$(cfg_get HEALTH_PROBE)" == yes ]] && health_probe_due
    (( probe )) && [[ "${SSHM_RECONCILE_REASON:-timer}" == timer ]] && pending_sync_due
    return 0
}

# --- Health probing / remote auto-repair -----------------------------------------------------
# probe_tunnel INDEX -> sets health (ssh-banner|tcp|endpoint-stopped|down|no-ip|disabled); prints it.
# NOTE: ssh-banner means the dedicated sshd answers; it does not prove that a login or
# a forward works (see tunnel_verify for authenticated end-to-end checks).
probe_tunnel() {
    local i="$1" name="${T_NAME[$1]}" host port ip h ms=""
    read -r host port < <(tunnel_dest "$i") || { echo "no-endpoint"; return; }
    if [[ "${T_EN[i]}" != yes ]]; then h=disabled
    else
        ip="$(state_get "t_$name" ip)"
        if [[ -z "$ip" ]]; then h=no-ip
        elif [[ "${T_TARGET[i]}" == @* ]]; then
            local b; b="$(ssh_banner "$ip" "$port" 5)"
            if [[ "$b" == SSH-* ]]; then h=ssh-banner
            elif [[ "$(state_get "e_${T_TARGET[i]#@}" desired)" == stopped ]]; then h=endpoint-stopped
            else h=down; fi
        elif ms="$(tcp_probe "$ip" "$port" 5)"; then h=tcp
        else h=down; fi
    fi
    vstate_load "t_$name"
    local prev="${ST[health]:-}"
    ST[health]="$h"; ST[health_ts]="$(now)"
    if [[ "$h" == down ]]; then ST[down_count]=$(( ${ST[down_count]:-0} + 1 )); else ST[down_count]=0; fi
    vstate_save "t_$name"
    if [[ "$prev" != "$h" && -n "$prev" ]]; then
        if [[ "$h" == down ]]; then log_warn "Tunnel '$name': destination $ip:$port is not reachable."
        elif [[ "$prev" == down ]]; then log_info "Tunnel '$name': destination $ip:$port reachable again ($h)."; fi
    fi
    echo "$h"
}

health_probe_due() {
    local i t name next h; t="$(now)"
    local -A repair_ep=()
    for ((i=0;i<${#T_NAME[@]};i++)); do
        [[ "${T_EN[i]}" == yes ]] || continue
        name="${T_NAME[i]}"
        next="$(vstate_get "t_$name" next_probe)"
        [[ -n "$next" ]] && (( t < next )) && continue
        h="$(probe_tunnel "$i")"
        local interval="${T_INT[i]}"; [[ "$interval" == "-" ]] && interval="$(cfg_get DNS_INTERVAL)"
        # Healthy: probe once per DNS interval. Unhealthy: every run (fast recovery detection).
        if [[ "$h" == down ]]; then vstate_set "t_$name" next_probe 0; else vstate_set "t_$name" next_probe $(( t + interval )); fi
        if [[ "$h" == down && "${T_TARGET[i]}" == @* ]]; then
            local dc; dc="$(vstate_get "t_$name" down_count)"
            (( dc >= $(cfg_get REMOTE_REPAIR_AFTER) )) && repair_ep[${T_TARGET[i]#@}]=1
        fi
    done
    [[ "$(cfg_get REMOTE_REPAIR)" == yes && "$(cfg_get AUTO_RECOVERY)" == yes ]] || return 0
    local ep e
    for ep in "${!repair_ep[@]}"; do
        e="$(endpoint_index "$ep")" || continue
        remote_auto_repair "$e"
    done
}

# Bounded exponential backoff for remote repair attempts.
remote_auto_repair() {
    local e="$1" n="e_${E_NAME[$1]}" t; t="$(now)"
    # Intentionally stopped by the administrator: never restart it.
    if [[ "$(state_get "$n" desired)" == stopped ]]; then
        log_debug "Endpoint '${E_NAME[e]}' is stopped by the administrator; no automatic repair."
        return 0
    fi
    vstate_load "$n"
    local next="${ST[next_repair]:-0}" fails="${ST[repair_fail]:-0}"
    (( t < next )) && return 0
    log_warn "Endpoint '${E_NAME[e]}': tunnel service unreachable; requesting remote repair."
    local out rc
    out="$(rssh "$e" repair)"; rc=$?
    rssh_close "$e"
    if (( rc == 0 )) && [[ "$out" == stopped-by-admin ]]; then
        state_set "$n" desired stopped
        log_info "Endpoint '${E_NAME[e]}': tunnel service is stopped by the administrator (recorded on the endpoint); not restarted."
        return 0
    fi
    vstate_load "$n"
    if (( rc == 0 )); then
        ST[repair_fail]=0; ST[next_repair]=$(( t + 300 ))
        state_set global last_recovery "$t"
        log_info "Endpoint '${E_NAME[e]}': remote repair result: $out"
    else
        fails=$((fails+1))
        local back=$(( 120 * (1 << (fails > 5 ? 5 : fails - 1)) ))
        ST[repair_fail]="$fails"; ST[next_repair]=$(( t + back ))
        log_error "Endpoint '${E_NAME[e]}': remote repair failed (attempt $fails); next attempt in ${back}s. Forwarding rules are kept."
    fi
    vstate_save "$n"
}

# Endpoints that still expose ports removed while they were unreachable are
# re-synchronised by the reconcile timer (no extra process), with backoff.
pending_sync_due() {
    [[ "${SSHM_IN_SYNC:-0}" == 1 ]] && return 0
    local e n t next fails; t="$(now)"
    for ((e=0;e<${#E_NAME[@]};e++)); do
        n="e_${E_NAME[e]}"
        [[ "$(state_get "$n" pending_sync)" == 1 ]] || continue
        next="$(vstate_get "$n" next_sync)"; [[ -n "$next" ]] && (( t < next )) && continue
        log_info "Endpoint '${E_NAME[e]}': closing port(s) removed while it was unreachable."
        if SSHM_IN_SYNC=1 coordinated_commit endpoint-sync "${E_NAME[e]}" >/dev/null 2>&1; then
            log_info "Endpoint '${E_NAME[e]}': obsolete port(s) closed; endpoint in sync."
        else
            fails="$(vstate_get "$n" sync_fail)"; fails=$(( ${fails:-0} + 1 ))
            vstate_set "$n" sync_fail "$fails"
            vstate_set "$n" next_sync $(( t + 60 * (1 << (fails > 6 ? 6 : fails)) ))
            log_warn "Endpoint '${E_NAME[e]}': re-sync failed (attempt $fails); obsolete port(s) may still be open there."
        fi
        endpoints_load >/dev/null 2>&1; tunnels_load >/dev/null 2>&1
    done
}
