#!/bin/bash
# shellcheck shell=bash
# =============================================================================
# remote.sh - control plane: on-demand management of foreign endpoints over
# native OpenSSH. Never carries tunnel traffic; no persistent connection
# (a ControlMaster socket lives at most CONTROL_PERSIST seconds so that one
# batch of operations reuses a single TCP/SSH handshake).
#
# Security:
#   * dedicated ed25519 management key per controller (/etc/ssh-manager/keys)
#   * the key is authorised on the endpoint ONLY for the sshm-remote helper
#     (forced command + "restrict"); no shell, no forwarding, no pty
#   * host keys are pinned in /etc/ssh-manager/known_hosts during enrolment
#     (fingerprint shown and confirmed); StrictHostKeyChecking=yes afterwards
#   * passwords are never stored: during enrolment OpenSSH prompts for them
# =============================================================================

SSHM_MGMT_KEY_DEFAULT="$SSHM_KEYDIR/mgmt_ed25519"
SSHM_CM_DIR="$SSHM_RUN/cm"
SSHM_CONTROL_PERSIST=30

# Base OpenSSH options for every management connection.
_ssh_opts() {   # _ssh_opts PORT KEY [batch]
    local port="$1" key="$2" batch="${3:-yes}" to; to="$(cfg_get SSH_CONNECT_TIMEOUT)"
    mkdir -p -m 0700 "$SSHM_CM_DIR"
    printf '%s\n' -p "$port" -F /dev/null \
        -o "UserKnownHostsFile=$SSHM_KNOWN_HOSTS" -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null \
        -o "ConnectTimeout=$to" -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
        -o ForwardAgent=no -o ForwardX11=no -o ClearAllForwardings=yes -o PermitLocalCommand=no \
        -o UpdateHostKeys=no -o LogLevel=ERROR -o "ControlPath=$SSHM_CM_DIR/%C" \
        -o ControlMaster=auto -o "ControlPersist=$SSHM_CONTROL_PERSIST"
    if [[ "$batch" == yes ]]; then
        printf '%s\n' -o BatchMode=yes -o IdentitiesOnly=yes -o PasswordAuthentication=no \
            -o KbdInteractiveAuthentication=no -i "$key"
    fi
}

# Safe argument check for anything sent to the helper.
_rarg_ok() { [[ "$1" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; }

# rssh ENDPOINT_INDEX VERB [ARGS...]  (stdin forwarded; output on stdout)
# Returns the helper's exit status, or E_REMOTE for connection failures.
SSHM_RSSH_ERR=""
rssh() {
    local i="$1"; shift
    local a; for a in "$@"; do _rarg_ok "$a" || { log_error "Refusing unsafe remote argument."; return "$E_VALIDATION"; }; done
    local -a o; mapfile -t o < <(_ssh_opts "${E_APORT[i]}" "${E_KEY[i]}")
    local errf rc; errf="$(mktemp)"
    ssh "${o[@]}" -- "${E_USER[i]}@${E_HOST[i]}" "$*" 2>"$errf" 200>&-
    rc=$?
    SSHM_RSSH_ERR="$(tr -d '\r' <"$errf" | grep -v '^$' | tail -n 5)"
    rm -f -- "$errf"
    if (( rc == 255 )); then
        if grep -q 'REMOTE HOST IDENTIFICATION HAS CHANGED\|Host key verification failed' <<<"$SSHM_RSSH_ERR"; then
            log_error "SECURITY: host key of endpoint '${E_NAME[i]}' (${E_HOST[i]}:${E_APORT[i]}) does not match the pinned key."
            log_error "Possible man-in-the-middle or server reinstall. Verify out-of-band, then re-pin via Foreign Server Management."
        else
            log_error "Management connection to '${E_NAME[i]}' failed: ${SSHM_RSSH_ERR:-unreachable}"
        fi
        return "$E_REMOTE"
    fi
    return "$rc"
}

# Close a batch's shared connection immediately.
rssh_close() {
    local i="$1"; local -a o; mapfile -t o < <(_ssh_opts "${E_APORT[i]}" "${E_KEY[i]}")
    ssh "${o[@]}" -O exit -- "${E_USER[i]}@${E_HOST[i]}" >/dev/null 2>&1 200>&- || true
}

# Parse "key=value" helper output into an associative array named $2.
kv_parse() {
    local -n _kv="$2"; _kv=()
    local line
    while IFS= read -r line; do [[ "$line" =~ ^([a-z_]+)=(.*)$ ]] && _kv[${BASH_REMATCH[1]}]="${BASH_REMATCH[2]}"; done <<<"$1"
}

# --- Host key pinning ------------------------------------------------------------------------------
# Prints fingerprints of the endpoint's admin-port host keys.
remote_scan_hostkeys() {   # HOST PORT OUTFILE
    local host="$1" port="$2" out="$3" to; to="$(cfg_get SSH_CONNECT_TIMEOUT)"
    ssh-keyscan -T "$to" -p "$port" -t ed25519,ecdsa,rsa -- "$host" 2>/dev/null | grep -v '^#' >"$out"
    [[ -s "$out" ]]
}

# pin_host_key HOST PORT [EXPECTED_SHA256]
pin_host_key() {
    local host="$1" port="$2" expect="${3:-}" scan fp
    scan="$(mktemp)"
    if ! remote_scan_hostkeys "$host" "$port" "$scan"; then
        rm -f "$scan"; log_error "Could not read SSH host keys from $host:$port (unreachable or not SSH)."; return "$E_REMOTE"
    fi
    fp="$(ssh-keygen -lf "$scan" 2>/dev/null)"
    if [[ -n "$expect" ]]; then
        if ! grep -qF -- "$expect" <<<"$fp"; then
            rm -f "$scan"; log_error "Host key fingerprint mismatch for $host:$port. Expected $expect."; return "$E_VALIDATION"
        fi
    else
        echo "Host keys presented by $host (admin port $port):"
        sed 's/^/    /' <<<"$fp"
        echo "Compare with the server's real fingerprint (on the server: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub)."
        confirm "Trust and pin these host keys?" n || { rm -f "$scan"; log_warn "Host key not trusted; aborted."; return "$E_VALIDATION"; }
    fi
    touch "$SSHM_KNOWN_HOSTS"; chmod 0644 "$SSHM_KNOWN_HOSTS"
    local entry; [[ "$port" == 22 ]] && entry="$host" || entry="[$host]:$port"
    ssh-keygen -R "$entry" -f "$SSHM_KNOWN_HOSTS" >/dev/null 2>&1 || true
    rm -f "$SSHM_KNOWN_HOSTS.old"
    cat "$scan" >>"$SSHM_KNOWN_HOSTS"
    rm -f "$scan"
    log_info "Pinned host keys for $entry."
}

ensure_mgmt_key() {
    local key="${1:-$SSHM_MGMT_KEY_DEFAULT}"
    mkdir -p -m 0700 "$(dirname "$key")"
    if [[ ! -f "$key" ]]; then
        ssh-keygen -q -t ed25519 -N '' -C "ssh-manager-mgmt@$(hostname -s 2>/dev/null || echo controller)" -f "$key" </dev/null \
            || { log_error "Could not generate management key."; return "$E_GENERIC"; }
        log_info "Generated management key $key."
    fi
    chmod 0600 "$key"
}

# --- Enrolment (bootstrap) -----------------------------------------------------------------------
# remote_bootstrap INDEX [ADMIN_AUTH_KEY]
# Uses the administrator's existing access (password typed at the OpenSSH
# prompt, or an existing private key) exactly once, to install the helper and
# authorise the dedicated management key. Sudo passwords are typed on a tty.
remote_bootstrap() {
    local i="$1" bootkey="${2:-}" from="${3:-}"
    local host="${E_HOST[i]}" port="${E_APORT[i]}" user="${E_USER[i]}" key="${E_KEY[i]}"
    if [[ -n "$from" ]] && ! v_sources "$from"; then log_error "Invalid management source list."; return "$E_VALIDATION"; fi
    ensure_mgmt_key "$key" || return
    local -a o; mapfile -t o < <(_ssh_opts "$port" "$key" no)
    # A separate control socket for the admin session (different credentials).
    o=("${o[@]/ControlPath=*/ControlPath=$SSHM_CM_DIR/boot-%C}")
    # shellcheck disable=SC2054
    o+=(-o PreferredAuthentications=publickey,keyboard-interactive,password -o NumberOfPasswordPrompts=3)
    [[ -n "$bootkey" ]] && o+=(-o IdentitiesOnly=yes -i "$bootkey")
    [[ "${SSHM_BOOT_BATCH:-0}" == 1 ]] && o+=(-o BatchMode=yes)
    local tdir
    note "Connecting to $user@$host:$port with your existing administrator credentials (used once, never stored)..."
    tdir="$(ssh "${o[@]}" -- "$user@$host" 'umask 077; mktemp -d /tmp/sshm-boot.XXXXXXXX' 200>&-)" \
        || { log_error "Administrator SSH login to $host:$port failed."; return "$E_REMOTE"; }
    [[ "$tdir" =~ ^/tmp/sshm-boot\.[A-Za-z0-9]{8}$ ]] || { log_error "Unexpected remote response."; return "$E_REMOTE"; }
    # Upload the bundle (helper, bootstrap script, public key) as one tar stream.
    local bundle; bundle="$(mktemp -d)"
    cp "$SSHM_LIB/remote/sshm-remote" "$SSHM_LIB/remote/bootstrap.sh" "$bundle/"
    cp "$key.pub" "$bundle/mgmt.pub"
    if ! tar -C "$bundle" -cf - sshm-remote bootstrap.sh mgmt.pub | ssh "${o[@]}" -- "$user@$host" "tar -C $tdir -xf -"; then
        rm -rf -- "$bundle"; log_error "Upload to $host failed."; return "$E_REMOTE"
    fi
    rm -rf -- "$bundle"
    local sudo="" tty=()
    if [[ "$user" != root ]]; then sudo="sudo"; [[ -t 0 ]] && tty=(-t); fi
    if ! ssh "${o[@]}" "${tty[@]}" -- "$user@$host" \
        "$sudo bash $tdir/bootstrap.sh $user $tdir/mgmt.pub $tdir/sshm-remote ${from}; rc=\$?; rm -rf $tdir; exit \$rc"; then
        log_error "Remote enrolment failed on $host."; return "$E_REMOTE"
    fi
    ssh "${o[@]}" -O exit -- "$user@$host" >/dev/null 2>&1 || true
    # Verify the restricted management key now works.
    local v
    v="$(rssh "$i" version)" || { log_error "Management key verification failed."; return "$E_REMOTE"; }
    log_info "Endpoint '${E_NAME[i]}' enrolled ($v)."
}

# --- Cached status (avoids repeated remote connections) ---------------------------------------------
remote_status_cached() {   # INDEX -> prints helper status (cache up to STATUS_CACHE_TTL)
    local i="$1" ttl f now_ts; ttl="$(cfg_get STATUS_CACHE_TTL)"
    f="$SSHM_RUN/cache/status-${E_NAME[i]}"
    now_ts="$(now)"
    if [[ "$ttl" -gt 0 && -f "$f" ]] && (( now_ts - $(stat -c %Y "$f") < ttl )); then cat "$f"; return 0; fi
    local out; out="$(rssh "$i" status)" || return
    mkdir -p -m 0700 "$SSHM_RUN/cache"
    printf '%s\n' "$out" | atomic_write "$f" 0600
    printf '%s\n' "$out"
}
remote_cache_invalidate() { rm -f -- "$SSHM_RUN/cache/status-${E_NAME[$1]}"; }

# Push the endpoint's tunnel-service configuration. remote_apply INDEX PORT [EXTRA_PORT]
remote_apply() {
    local i="$1" port="$2" extra="${3:-}"
    epc_load "${E_NAME[i]}" || return "$E_CONFIG"
    local -a args=(apply); [[ -n "$extra" ]] && args+=("$extra")
    local outp
    outp="$( { printf 'PORT=%s\n' "$port"; epc_render; } | rssh "$i" "${args[@]}")"
    local rc=$?
    remote_cache_invalidate "$i"
    if (( rc != 0 )); then
        log_error "Remote apply on '${E_NAME[i]}' failed: ${SSHM_RSSH_ERR:-exit $rc}"
        return "$E_REMOTE"
    fi
    log_info "Endpoint '${E_NAME[i]}': $outp"
}
