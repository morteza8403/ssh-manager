#!/bin/bash
# shellcheck shell=bash
# =============================================================================
# ops.sh - transactional operations: backup -> validate -> apply -> verify ->
# automatic rollback; coordinated changes spanning controller and endpoint.
# =============================================================================

# --- Local backups -------------------------------------------------------------------------------
# Configuration only (management private keys are excluded on purpose).
backup_create() {   # backup_create REASON -> prints backup id
    local reason="${1:-manual}" id d
    reason="${reason//[^a-z0-9-]/}"
    id="$(date +%Y%m%d-%H%M%S)-$reason"
    d="$SSHM_BACKUP_DIR/$id"
    [[ -e "$d" ]] && { id="$id-$$"; d="$SSHM_BACKUP_DIR/$id"; }
    mkdir -p -m 0700 "$d" || return 1
    local f
    for f in "$SSHM_CONF" "$SSHM_TUNNELS" "$SSHM_ENDPOINTS" "$SSHM_KNOWN_HOSTS"; do
        [[ -f "$f" ]] && cp -p -- "$f" "$d/"
    done
    [[ -d "$SSHM_EPD" ]] && cp -rp -- "$SSHM_EPD" "$d/endpoints.d"
    for f in "$SSHM_STATE_DIR"/t_*.state; do [[ -f "$f" ]] && { mkdir -p "$d/state"; cp -p -- "$f" "$d/state/"; }; done
    state_set global last_backup "$(now)"
    backup_prune
    echo "$id"
}

backup_prune() {
    local keep; keep="$(cfg_get BACKUP_KEEP)"
    local -a all; mapfile -t all < <(backup_list)
    local i
    for ((i=keep; i<${#all[@]}; i++)); do
        [[ "${all[i]}" =~ ^[0-9]{8}-[0-9]{6}-[a-z0-9-]+$ ]] && rm -rf -- "${SSHM_BACKUP_DIR:?}/${all[i]}"
    done
}

backup_list() { find "$SSHM_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}-' | sort -r; }

# Validate a backup's files with the same parsers used at runtime.
backup_validate() {
    local d="$SSHM_BACKUP_DIR/$1"
    [[ -d "$d" && -f "$d/ssh-manager.conf" ]] || return 1
    ( cfg_load "$d/ssh-manager.conf" && endpoints_load "$d/endpoints.conf" && tunnels_load "$d/tunnels.conf" ) >/dev/null 2>&1
}

# backup_restore_files ID : put files back (no apply)
backup_restore_files() {
    local d="$SSHM_BACKUP_DIR/$1" f
    backup_validate "$1" || { log_error "Backup $1 is missing or invalid."; return "$E_CONFIG"; }
    for f in ssh-manager.conf tunnels.conf endpoints.conf known_hosts; do
        if [[ -f "$d/$f" ]]; then atomic_write "$SSHM_ETC/$f" 0640 root:root <"$d/$f"
        elif [[ "$f" != known_hosts ]]; then rm -f -- "${SSHM_ETC:?}/$f"; fi
    done
    [[ -f "$SSHM_KNOWN_HOSTS" ]] && chmod 0644 "$SSHM_KNOWN_HOSTS"
    rm -rf -- "${SSHM_EPD:?}"
    [[ -d "$d/endpoints.d" ]] && cp -rp -- "$d/endpoints.d" "$SSHM_EPD"
    if [[ -d "$d/state" ]]; then mkdir -p "$SSHM_STATE_DIR"; cp -p -- "$d/state/"*.state "$SSHM_STATE_DIR/" 2>/dev/null || true; fi
    return 0
}

# Full restore with re-apply; rolls forward to the pre-restore state on failure.
backup_restore() {
    local id="$1" pre
    acquire_lock 30 || return "$E_LOCK"
    pre="$(backup_create pre-restore)" || return 1
    backup_restore_files "$id" || return
    if SSHM_RECONCILE_REASON=change reconcile --force-dns --no-probe; then
        log_info "Restored configuration from backup $id."
        return 0
    fi
    log_error "Restored configuration failed to apply; reverting to the previous configuration."
    backup_restore_files "$pre" && SSHM_RECONCILE_REASON=change reconcile --no-probe
    return "$E_ROLLBACK"
}

# --- Transactional local change ------------------------------------------------------------------
# commit_local REASON : persist in-memory T_*/E_*/CFG, apply, verify, roll back on failure.
commit_local() {
    local reason="$1" bid
    acquire_lock 30 || return "$E_LOCK"
    tunnels_check_conflicts || return "$E_VALIDATION"
    bid="$(backup_create "$reason")" || { log_error "Backup failed; change aborted."; return "$E_GENERIC"; }
    cfg_save && endpoints_save && tunnels_save || { log_error "Could not write configuration."; backup_restore_files "$bid"; return "$E_CONFIG"; }
    if SSHM_RECONCILE_REASON=change reconcile --force-dns --no-probe; then
        return 0
    fi
    log_error "Change could not be applied; rolling back to backup $bid."
    backup_restore_files "$bid"
    if SSHM_RECONCILE_REASON=change reconcile --no-probe; then
        log_warn "Previous working configuration restored."
    else
        log_error "Rollback apply failed too. Recovery: 'ssh-manager doctor', then 'ssh-manager backup restore $bid'."
    fi
    return "$E_ROLLBACK"
}

# --- Port conflict checks on the controller --------------------------------------------------------
# check_incoming_port PORT PROTO LADDR [IGNORE_TUNNEL]
check_incoming_port() {
    local port="$1" proto="$2" laddr="$3" ignore="${4:-}" p i
    is_port "$port" || { log_error "Invalid port: $port"; return "$E_VALIDATION"; }
    for p in $(admin_ssh_ports); do
        if [[ "$p" == "$port" && "$proto" != udp ]]; then
            log_error "Port $port is this server's administrative SSH port; forwarding it would lock you out."
            return "$E_VALIDATION"
        fi
    done
    for ((i=0;i<${#T_NAME[@]};i++)); do
        [[ "${T_NAME[i]}" == "$ignore" ]] && continue
        if [[ "${T_LPORT[i]}" == "$port" ]] && _proto_overlap "${T_PROTO[i]}" "$proto" \
           && [[ "${T_LADDR[i]}" == "*" || "$laddr" == "*" || "${T_LADDR[i]}" == "$laddr" ]]; then
            log_error "Incoming port $port is already used by tunnel '${T_NAME[i]}'."
            return "$E_VALIDATION"
        fi
    done
    if [[ "$proto" != udp ]]; then
        local l; l="$(local_listener "$port" || true)"
        if [[ -n "$l" ]]; then
            log_error "A local service already listens on TCP port $port ($l); NAT would hijack its traffic."
            return "$E_VALIDATION"
        fi
    fi
    local other; other="$(fw_foreign_rules_on_port "$port")"
    if [[ -n "$other" ]]; then
        log_warn "Other software already has NAT rules for port $port:"
        printf '    %s\n' "$other" >&2
        confirm "Continue anyway?" n || return "$E_VALIDATION"
    fi
    return 0
}

# --- Coordinated change of an endpoint's dedicated tunnel port ------------------------------------
# change_endpoint_port INDEX NEW_PORT
#   1 verify management connection     6 switch controller NAT to new port
#   2 check remote port availability   7 test full forwarding path through NAT
#   3 back up remote + local config    8 finalize remote (drop the old port)
#   4 stage & validate dual-port conf  9 on failure: roll back both servers
#   5 verify the new port from here
change_endpoint_port() {
    local e="$1" new="$2" old="${E_TPORT[$1]}" name="${E_NAME[$1]}"
    is_port "$new" || { log_error "Invalid port."; return "$E_VALIDATION"; }
    [[ "$new" == "$old" ]] && { note "Port unchanged."; return 0; }
    [[ "$new" == "${E_APORT[e]}" ]] && { log_error "Port $new is the endpoint's administrative SSH port."; return "$E_VALIDATION"; }
    acquire_lock 30 || return "$E_LOCK"

    note "[1/8] Verifying management connection to '$name'..."
    rssh "$e" version >/dev/null || return "$E_REMOTE"
    note "[2/8] Checking port $new on the endpoint..."
    local pc; pc="$(rssh "$e" port-check "$new")" || { rssh_close "$e"; return "$E_REMOTE"; }
    case "$pc" in
        free|ours) ;;
        admin) log_error "Port $new is the endpoint's administrative SSH port."; rssh_close "$e"; return "$E_VALIDATION" ;;
        *) log_error "Port $new is already in use on the endpoint."; rssh_close "$e"; return "$E_VALIDATION" ;;
    esac
    note "[3/8] Backing up remote and local configuration..."
    local rbid lbid
    rbid="$(rssh "$e" backup)" || { rssh_close "$e"; return "$E_REMOTE"; }
    lbid="$(backup_create port-change)" || { rssh_close "$e"; return "$E_GENERIC"; }
    note "      remote backup: $rbid   local backup: $lbid"

    _rollback_remote() {
        if [[ "$rbid" != none && -n "$rbid" ]]; then
            rssh "$e" restore "$rbid" >/dev/null && log_warn "Endpoint '$name' restored to backup $rbid." \
                || log_error "Remote rollback failed. Recovery: ssh-manager endpoint restore $name $rbid"
        fi
    }

    note "[4/8] Staging dual-port configuration (old $old + new $new)..."
    if ! remote_apply "$e" "$new" "$old"; then
        _rollback_remote; rssh_close "$e"; return "$E_ROLLBACK"
    fi
    note "[5/8] Verifying the new endpoint port from this server..."
    local ip; ip="$(_endpoint_ip "$e")"
    local b; b="$(ssh_banner "$ip" "$new" 6)"
    if [[ "$b" != SSH-* ]]; then
        log_error "New port $new on $ip is not reachable from this server (provider firewall?)."
        _rollback_remote; rssh_close "$e"; return "$E_ROLLBACK"
    fi
    note "[6/8] Switching controller forwarding to port $new..."
    E_TPORT[e]="$new"
    endpoints_save && SSHM_RECONCILE_REASON=change reconcile --no-probe
    local rc=$?
    if (( rc == 0 )); then
        note "[7/8] Testing complete forwarding path(s)..."
        local i fail=0
        for ((i=0;i<${#T_NAME[@]};i++)); do
            [[ "${T_TARGET[i]}" == "@$name" && "${T_EN[i]}" == yes ]] || continue
            if ! tunnel_test_path "$i" >/dev/null; then fail=1; log_error "Tunnel '${T_NAME[i]}' failed the end-to-end test."; fi
        done
        (( fail )) && rc=1
    fi
    if (( rc != 0 )); then
        log_error "Coordinated change failed; rolling back both servers."
        backup_restore_files "$lbid"; endpoints_load; tunnels_load
        SSHM_RECONCILE_REASON=change reconcile --no-probe || log_error "Local rollback apply failed: run 'ssh-manager doctor'."
        _rollback_remote; rssh_close "$e"
        return "$E_ROLLBACK"
    fi
    note "[8/8] Removing the obsolete port $old from the endpoint..."
    if ! remote_apply "$e" "$new"; then
        log_warn "Forwarding works on port $new, but the endpoint still also listens on $old."
        log_warn "Recovery: Foreign Server Management -> Configure dedicated tunnel service (re-applies port $new only)."
    fi
    rssh_close "$e"
    log_info "Endpoint '$name' tunnel port changed $old -> $new; all tunnels verified."
    return 0
}

_endpoint_ip() {
    local e="$1" h="${E_HOST[$1]}"
    if is_ipv4 "$h"; then echo "$h"; return; fi
    resolve_ipv4 "$h" "$(cfg_get DNS_TIMEOUT)" | head -n1
}

# End-to-end test through the real NAT rule: connect to this host's own
# address on the incoming port (nat OUTPUT chain applies the same DNAT).
tunnel_test_path() {
    local i="$1" name="${T_NAME[$1]}" addr host port ms b
    read -r host port < <(tunnel_dest "$i") || return 1
    addr="${T_LADDR[i]}"
    if [[ "$addr" == "*" ]]; then addr="$(local_ipv4s | grep -v '^127\.' | head -n1)"; fi
    [[ -n "$addr" ]] || { log_error "No local IPv4 address for testing."; return 1; }
    if [[ "${T_PROTO[i]}" == udp ]]; then echo "udp-untestable"; return 0; fi
    if [[ "${T_TARGET[i]}" == @* ]]; then
        local t0 t1; t0="$(date +%s%N)"
        b="$(ssh_banner "$addr" "${T_LPORT[i]}" 6)"; t1="$(date +%s%N)"
        [[ "$b" == SSH-* ]] || return 1
        echo "ok ssh-banner=\"$b\" time_ms=$(( (t1-t0)/1000000 ))"
    else
        ms="$(tcp_probe "$addr" "${T_LPORT[i]}" 6)" || return 1
        echo "ok tcp-connect time_ms=$ms"
    fi
}
