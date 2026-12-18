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

# Full restore with re-apply. If the restored configuration implies different
# dedicated ports on a managed endpoint, the endpoint is reconfigured by the
# same coordinated two-server transaction (with rollback of both servers).
backup_restore() {
    local id="$1" pre e want dep
    acquire_lock 30 || return "$E_LOCK"
    backup_validate "$id" || { log_error "Backup $id is missing or invalid."; return "$E_CONFIG"; }
    endpoints_load >/dev/null 2>&1; tunnels_load >/dev/null 2>&1
    local -A before=(); for ((e=0;e<${#E_NAME[@]};e++)); do before[${E_NAME[e]}]="$(_pset "$(ep_ports "$e")")"; done
    pre="$(backup_create pre-restore)" || return 1
    backup_restore_files "$id" || return
    if ! { cfg_load && endpoints_load && tunnels_load; }; then
        backup_restore_files "$pre"; log_error "Backup $id does not load; nothing changed."; return "$E_CONFIG"
    fi
    local -a aff=(); declare -gA COORD_SAVED=(); COORD_FORCE=" "
    for ((e=0;e<${#E_NAME[@]};e++)); do
        want="$(_pset "$(ep_ports "$e")")"; dep="$(state_get "e_${E_NAME[e]}" ports)"
        COORD_SAVED[${E_NAME[e]}]="${before[${E_NAME[e]}]:-}"
        if [[ "$want" != "${before[${E_NAME[e]}]:-}" ]] || [[ -n "$dep" && "$want" != "$dep" ]]; then aff+=("$e"); fi
    done
    if (( ${#aff[@]} )); then
        note "The restored configuration changes managed endpoint port(s): applying it to both servers."
        _coord_txn restore "$pre" "${aff[@]}" || return
        log_info "Restored configuration from backup $id (both servers)."
        return 0
    fi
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

# --- Managed endpoint ports --------------------------------------------------------------------
# The dedicated sshd of a managed endpoint listens on its primary tunnel port
# (E_TPORT, used by tunnels whose dest_port is "-") plus every explicit
# destination port of the managed tunnels that target it. Any change of that
# set is applied to BOTH servers by one coordinated transaction (_coord_txn);
# it is never a local NAT-only operation.
ep_ports() {   # ep_ports INDEX -> "primary [extra...]"
    local e="$1" name="${E_NAME[$1]}" i p; local -a out=("${E_TPORT[$1]}")
    for ((i=0;i<${#T_NAME[@]};i++)); do
        [[ "${T_TARGET[i]}" == "@$name" && "${T_DPORT[i]}" != "-" ]] || continue
        p="${T_DPORT[i]}"; [[ " ${out[*]} " == *" $p "* ]] || out+=("$p")
    done
    echo "${out[*]}"
}
# Ports of endpoint NAME according to the configuration files on disk.
ep_ports_saved() { ( endpoints_load && tunnels_load && e="$(endpoint_index "$1")" && ep_ports "$e" ) 2>/dev/null; }
# Tunnels of endpoint INDEX whose effective destination port is PORT.
ep_port_users() {
    local e="$1" port="$2" i eff; local -a r=()
    for ((i=0;i<${#T_NAME[@]};i++)); do
        [[ "${T_TARGET[i]}" == "@${E_NAME[e]}" ]] || continue
        eff="${T_DPORT[i]}"; [[ "$eff" == "-" ]] && eff="${E_TPORT[e]}"
        [[ "$eff" == "$port" ]] && r+=("${T_NAME[i]}")
    done
    echo "${r[*]}"
}
ep_tunnels() { local i; local -a r=(); for ((i=0;i<${#T_NAME[@]};i++)); do [[ "${T_TARGET[i]}" == "@${E_NAME[$1]}" ]] && r+=("${T_NAME[i]}"); done; echo "${r[*]}"; }
# Last port set successfully applied to the endpoint by a coordinated change.
ep_deployed() { [[ -n "$(state_get "e_${E_NAME[$1]}" ports)" ]]; }
_pset()  { tr ' ,' '\n\n' <<<"$*" | grep -E '^[0-9]+$' | sort -un | paste -sd' ' -; }
_pdiff() { local a b out=(); for a in $1; do [[ " $2 " == *" $a "* ]] || out+=("$a"); done; echo "${out[*]}"; }   # A minus B
_csv_extras() { local p out=(); for p in $2; do [[ "$p" == "$1" ]] || out+=("$p"); done; local IFS=,; echo "${out[*]}"; }  # PRIMARY SET

# coordinated_commit REASON [FORCE_ENDPOINT...]
# Persist the in-memory T_*/E_*/CFG change. If the port set of any managed
# endpoint changes (or the endpoint is forced: deploy/configure/sync), the
# change runs as a two-server transaction; otherwise as a local transaction.
coordinated_commit() {
    local reason="$1"; shift
    acquire_lock 30 || return "$E_LOCK"
    tunnels_check_conflicts || return "$E_VALIDATION"
    local force=" $* " e want saved; local -a aff=()
    declare -gA COORD_SAVED=()
    for ((e=0;e<${#E_NAME[@]};e++)); do
        want="$(ep_ports "$e")"; saved="$(ep_ports_saved "${E_NAME[e]}")"
        COORD_SAVED[${E_NAME[e]}]="$saved"
        if [[ "$(_pset "$want")" != "$(_pset "$saved")" || "$force" == *" ${E_NAME[e]} "* ]]; then aff+=("$e"); fi
    done
    COORD_FORCE="$force"
    (( ${#aff[@]} )) || { commit_local "$reason"; return; }
    _coord_txn "$reason" "" "${aff[@]}"
}

# _coord_txn REASON PRESAVED_BACKUP ENDPOINT_INDEX...
#   PRESAVED_BACKUP empty : in-memory config is saved in step 6 (rollback = previous files)
#   PRESAVED_BACKUP id    : config is already on disk (restore); rollback = that local backup
#  1 management connection   4 configure remote sshd (validate,    7 verify complete path(s)
#  2 remote port checks        firewall, reload) on old+new ports  8 drop obsolete ports remotely
#  3 back up both servers    5 verify new ports from this server   9 commit
#                            6 update kernel NAT here
# Any failure in 1-8 rolls back both servers; established sessions survive (reload, not restart).
_coord_txn() {
    local reason="$1" lbid="$2"; shift 2
    local presaved=0 local_saved=0; [[ -n "$lbid" ]] && presaved=1
    local -a aff=("$@") active=()
    local -A RB=() CUR=() WANT=() TOUCHED=() RNAME=()
    local e name want cur v st p pc i ip b res
    _step() { note "[$1/9] $2"; }
    _coord_close() { local x; for x in "${aff[@]}"; do rssh_close "$x"; done; }
    _coord_rollback() {
        log_error "Coordinated change failed; rolling back both servers."
        local x rb
        for x in "${!TOUCHED[@]}"; do
            rb="${RB[$x]:-}"
            if [[ "$rb" == none ]]; then
                rssh "$x" deconfigure >/dev/null && log_warn "Endpoint '${RNAME[$x]}': first deployment removed again." \
                    || log_error "Endpoint '${RNAME[$x]}': could not remove the partial deployment. Recovery: ssh-manager endpoint configure ${RNAME[$x]}"
            elif [[ -n "$rb" ]]; then
                rssh "$x" restore "$rb" >/dev/null && log_warn "Endpoint '${RNAME[$x]}': restored to remote backup $rb." \
                    || log_error "Endpoint '${RNAME[$x]}': remote rollback failed. Recovery: ssh-manager endpoint restore ${RNAME[$x]} $rb"
            fi
            remote_cache_invalidate "$x"
        done
        if (( local_saved || presaved )); then
            backup_restore_files "$lbid" || log_error "Local rollback failed. Recovery: ssh-manager backup restore $lbid"
            SSHM_RECONCILE_REASON=change reconcile --no-probe || log_error "Local rollback apply failed: run 'ssh-manager doctor'."
            log_warn "Local configuration restored from backup $lbid."
        else
            cfg_load; endpoints_load; tunnels_load
            note "Local configuration was not changed."
        fi
        _coord_close
    }

    for e in "${aff[@]}"; do
        RNAME[$e]="${E_NAME[e]}"; WANT[$e]="$(ep_ports "$e")"
        note "Endpoint '${E_NAME[e]}': dedicated tunnel port(s) will be: ${WANT[$e]// /, }   (tunnels: $(ep_tunnels "$e" | sed 's/^$/none/'))"
    done

    for e in "${aff[@]}"; do
        name="${E_NAME[e]}"; want="${WANT[$e]}"
        _step 1 "Management connection to '$name' (${E_USER[e]}@${E_HOST[e]}:${E_APORT[e]}, dedicated key)..."
        if ! v="$(rssh "$e" version)"; then
            if [[ "$COORD_FORCE" != *" $name "* && -z "$(_pdiff "$want" "${COORD_SAVED[$name]:-}")" ]]; then
                log_warn "'$name' is unreachable; this change only removes port(s) there. Applying it locally now;"
                log_warn "the obsolete port(s) are closed on '$name' by: ssh-manager endpoint configure $name"
                continue
            fi
            log_error "Change aborted: nothing was modified on either server."
            _coord_close; return "$E_REMOTE"
        fi
        if ! helper_version_ok "$v"; then
            log_error "Endpoint '$name' runs '${v}', older than $SSHM_HELPER_MIN (needed for coordinated port management)."
            log_error "Upgrade it once with: ssh-manager endpoint enroll $name   - nothing was changed."
            _coord_close; return "$E_REMOTE"
        fi
        st="$(rssh "$e" status)" || { log_error "Change aborted; nothing was modified."; _coord_close; return "$E_REMOTE"; }
        local -A S=(); kv_parse "$st" S
        cur=""; [[ "${S[configured]:-no}" == yes ]] && cur="${S[config_ports]:-${S[config_port]:-}}"
        cur="${cur//,/ }"; CUR[$e]="$cur"
        _step 2 "Checking port(s) ${want// /, } on '$name' (currently: ${cur:-not deployed})..."
        local -a wl; read -r -a wl <<<"$want"
        if (( ${#wl[@]} > 15 )); then log_error "'$name' would need ${#wl[@]} ports (max 15)."; _coord_close; return "$E_VALIDATION"; fi
        for p in $want; do
            if [[ "$p" == "${E_APORT[e]}" ]]; then
                log_error "Port $p is the administrative SSH port of '$name'; it is never used for tunnels. Nothing was changed."
                _coord_close; return "$E_VALIDATION"
            fi
        done
        for p in $(_pdiff "$want" "$cur"); do
            pc="$(rssh "$e" port-check "$p")" || { log_error "Change aborted; nothing was modified."; _coord_close; return "$E_REMOTE"; }
            case "$pc" in
                free|ours) ;;
                admin) log_error "Port $p is an administrative SSH port of '$name'. Nothing was changed."; _coord_close; return "$E_VALIDATION" ;;
                *)     log_error "Port $p is already used by another service on '$name'. Nothing was changed."; _coord_close; return "$E_VALIDATION" ;;
            esac
        done
        if [[ "${S[configured]:-no}" != yes ]]; then
            rssh "$e" deps >/dev/null || { log_error "Could not install openssh-server on '$name'. Nothing was changed."; _coord_close; return "$E_REMOTE"; }
            epc_load "$name" || { _coord_close; return "$E_CONFIG"; }
            local g; for g in $(epc_get ALLOW_GROUPS | tr ',' ' '); do
                [[ "$(rssh "$e" ensure-group "$g")" == created ]] && note "      created empty group '$g' on '$name' (add tunnel accounts: usermod -aG $g USER)"
            done
        fi
        active+=("$e")
    done

    _step 3 "Backing up the configuration on both servers..."
    for e in "${active[@]}"; do
        RB[$e]="$(rssh "$e" backup)" || { log_error "Remote backup on '${E_NAME[e]}' failed; nothing was modified."; _coord_close; return "$E_REMOTE"; }
        note "      remote backup on '${E_NAME[e]}': ${RB[$e]}"
    done
    if (( ! presaved )); then
        lbid="$(backup_create "$reason")" || { log_error "Local backup failed; nothing was modified."; _coord_close; return "$E_GENERIC"; }
    fi
    note "      local backup: $lbid"

    for e in "${active[@]}"; do
        local stage; stage="$(_pset "${WANT[$e]} ${CUR[$e]}")"
        _step 4 "Configuring the dedicated sshd on '${E_NAME[e]}' (validate, firewall, reload) on port(s) ${stage// /, }..."
        TOUCHED[$e]=1
        remote_apply "$e" "${E_TPORT[e]}" "$(_csv_extras "${E_TPORT[e]}" "$stage")" || { _coord_rollback; return "$E_ROLLBACK"; }
        note "      ${SSHM_RAPPLY_OUT//$'\n'/; }"
    done

    for e in "${active[@]}"; do
        ip="$(_endpoint_ip "$e")"
        _step 5 "Verifying port(s) ${WANT[$e]// /, } on '${E_NAME[e]}' (${ip:-unresolved}) from this server..."
        for p in ${WANT[$e]}; do
            b="$(ssh_banner "${ip:-${E_HOST[e]}}" "$p" 6)"
            if [[ "$b" != SSH-* ]]; then
                log_error "Port $p on '${E_NAME[e]}' answers on the endpoint but is not reachable from this server"
                log_error "(provider/cloud firewall, or a host firewall SSH Manager does not manage)."
                _coord_rollback; return "$E_ROLLBACK"
            fi
        done
    done

    _step 6 "Updating kernel NAT forwarding on this server..."
    if (( ! presaved )); then
        if ! { cfg_save && endpoints_save && tunnels_save; }; then
            log_error "Could not write the local configuration."; local_saved=1; _coord_rollback; return "$E_ROLLBACK"
        fi
    fi
    local_saved=1
    if ! SSHM_RECONCILE_REASON=change reconcile --force-dns --no-probe; then _coord_rollback; return "$E_ROLLBACK"; fi

    if [[ "$(desired_state)" == stopped ]]; then
        _step 7 "Forwarding is stopped by the administrator: path test skipped."
    else
        _step 7 "Testing the complete forwarding path(s)..."
        local tested=0
        for e in "${aff[@]}"; do
            for ((i=0;i<${#T_NAME[@]};i++)); do
                [[ "${T_TARGET[i]}" == "@${RNAME[$e]}" && "${T_EN[i]}" == yes ]] || continue
                if res="$(tunnel_test_path "$i")"; then note "      ${T_NAME[i]}: $res"; tested=$((tested+1))
                else log_error "Tunnel '${T_NAME[i]}' failed the end-to-end test through the new NAT rule."; _coord_rollback; return "$E_ROLLBACK"; fi
            done
        done
        (( tested )) || note "      (no enabled tunnel uses the changed endpoint(s))"
    fi

    for e in "${active[@]}"; do
        local obsolete; obsolete="$(_pdiff "${CUR[$e]}" "${WANT[$e]}")"
        [[ -n "$obsolete" ]] || continue
        _step 8 "Closing obsolete port(s) ${obsolete// /, } on '${E_NAME[e]}'..."
        remote_apply "$e" "${E_TPORT[e]}" "$(_csv_extras "${E_TPORT[e]}" "${WANT[$e]}")" || { _coord_rollback; return "$E_ROLLBACK"; }
    done

    _step 9 "Committing."
    for e in "${active[@]}"; do state_set "e_${E_NAME[e]}" ports "$(_pset "${WANT[$e]}")"; done
    _coord_close
    log_info "Coordinated change '$reason' committed on this server and endpoint(s): $(for e in "${active[@]}"; do printf '%s[%s] ' "${E_NAME[e]}" "${WANT[$e]// /,}"; done)"
    return 0
}

# Coordinated change of an endpoint's primary tunnel port (all tunnels using it follow).
change_endpoint_port() {   # INDEX NEW_PORT
    local e="$1" new="$2" old="${E_TPORT[$1]}" name="${E_NAME[$1]}"
    is_port "$new" || { log_error "Invalid port."; return "$E_VALIDATION"; }
    [[ "$new" == "$old" ]] && { note "Port unchanged."; return 0; }
    [[ "$new" == "${E_APORT[e]}" ]] && { log_error "Port $new is the endpoint's administrative SSH port."; return "$E_VALIDATION"; }
    local users; users="$(ep_port_users "$e" "$old")"
    note "Foreign server '$name': dedicated tunnel port $old -> $new"
    note "Affected tunnels: ${users:-none}"
    local w; read -r -a w <<<"$users"
    if (( ${#w[@]} > 1 )); then confirm "Change the shared destination port of these ${#w[@]} tunnels?" n || { note "Cancelled."; return 0; }; fi
    E_TPORT[e]="$new"
    local i; for ((i=0;i<${#T_NAME[@]};i++)); do
        [[ "${T_TARGET[i]}" == "@$name" && "${T_DPORT[i]}" == "$new" ]] && T_DPORT[i]="-"
    done
    coordinated_commit endpoint-port "$name" || return
    log_info "Endpoint '$name' tunnel port changed $old -> $new; tunnels verified."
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
