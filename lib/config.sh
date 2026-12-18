#!/bin/bash
# shellcheck shell=bash
# =============================================================================
# config.sh - strict configuration parsing (files are never `source`d),
# validation and atomic persistence.
#
#   ssh-manager.conf     global controller settings          KEY=VALUE
#   endpoints.conf       foreign servers (one per line)
#   endpoints.d/NAME.conf  dedicated tunnel-service settings  KEY=VALUE
#   tunnels.conf         forwarding routes (one per line)
#   /var/lib/.../state/*.state   runtime state                key=value
# =============================================================================

# ---------------------------------------------------------------------------
# Generic KEY=VALUE parser with a validator table.
# kv_load FILE VALIDATOR_ASSOC_NAME TARGET_ASSOC_NAME
# ---------------------------------------------------------------------------
kv_load() {
    local file="$1" vname="$2" tname="$3" line key val n=0 errs=0
    local -n _vt="$vname" _t="$tname"
    _t=()
    [[ -f "$file" ]] || return "$E_CONFIG"
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n+1)); line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
            [[ "$val" =~ ^\"(.*)\"$ ]] && val="${BASH_REMATCH[1]}"
            # Keys removed in 2.0.1 (account restrictions): dropped silently.
            [[ "$key" == ALLOW_GROUPS || "$key" == ALLOW_USERS ]] && continue
            if [[ -z "${_vt[$key]:-}" ]]; then log_warn "$file:$n: unknown key '$key' ignored."; continue; fi
            if ! "${_vt[$key]}" "$val"; then log_error "$file:$n: invalid value for $key."; errs=$((errs+1)); continue; fi
            _t[$key]="$val"
        else
            log_error "$file:$n: malformed line."; errs=$((errs+1))
        fi
    done <"$file"
    (( errs == 0 )) || return "$E_CONFIG"
}

# ---------------------------------------------------------------------------
# Global settings
# ---------------------------------------------------------------------------
declare -gA CFG=()
declare -gA CFG_VALIDATOR=(
    [FW_BACKEND]=v_backend          [LOG_LEVEL]=v_loglevel
    [DNS_INTERVAL]=v_dns_interval   [DNS_TIMEOUT]=v_dns_timeout
    [DNS_BACKOFF_MAX]=v_backoff     [HEALTH_INTERVAL]=v_health_interval
    [HEALTH_PROBE]=is_yesno         [ALLOW_PRIVATE_DEST]=is_yesno
    [FORWARD_COMPAT]=v_fwd_compat   [MANAGE_IP_FORWARD]=is_yesno
    [AUTO_RECOVERY]=is_yesno        [REMOTE_REPAIR]=is_yesno
    [REMOTE_REPAIR_AFTER]=v_repair_after
    [BACKUP_KEEP]=v_backup_keep     [SSH_CONNECT_TIMEOUT]=v_ssh_timeout
    [STATUS_CACHE_TTL]=v_cache_ttl
    [PROBE_USER]=v_probe_user       [PROBE_KEY]=v_probe_key
    [PROBE_TARGET]=v_probe_target
    [UPDATE_REPO]=v_update_repo     [UPDATE_SIGNED]=v_update_signed
)
declare -gA CFG_DEFAULT=(
    [FW_BACKEND]=auto [LOG_LEVEL]=info [DNS_INTERVAL]=300 [DNS_TIMEOUT]=5
    [DNS_BACKOFF_MAX]=3600 [HEALTH_INTERVAL]=60 [HEALTH_PROBE]=yes
    [ALLOW_PRIVATE_DEST]=no [FORWARD_COMPAT]=auto [MANAGE_IP_FORWARD]=yes
    [AUTO_RECOVERY]=yes [REMOTE_REPAIR]=yes [REMOTE_REPAIR_AFTER]=3
    [BACKUP_KEEP]=10 [SSH_CONNECT_TIMEOUT]=10 [STATUS_CACHE_TTL]=60
    [PROBE_USER]="" [PROBE_KEY]="" [PROBE_TARGET]=""
    [UPDATE_REPO]="https://github.com/morteza8403/ssh-manager" [UPDATE_SIGNED]=auto
)
CFG_KEYS=(FW_BACKEND LOG_LEVEL DNS_INTERVAL DNS_TIMEOUT DNS_BACKOFF_MAX HEALTH_INTERVAL HEALTH_PROBE
          ALLOW_PRIVATE_DEST FORWARD_COMPAT MANAGE_IP_FORWARD AUTO_RECOVERY REMOTE_REPAIR
          REMOTE_REPAIR_AFTER BACKUP_KEEP SSH_CONNECT_TIMEOUT STATUS_CACHE_TTL
          PROBE_USER PROBE_KEY PROBE_TARGET UPDATE_REPO UPDATE_SIGNED)

v_update_repo() {
    [[ "$1" =~ ^https://github\.com/[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$ && "$1" != *..* ]] && return 0
    # Local repositories are accepted only by the test suite.
    [[ "${SSHM_TEST:-0}" == 1 && "$1" =~ ^file:///[A-Za-z0-9_./-]+$ && "$1" != *..* ]]
}
v_update_signed()   { [[ "$1" == auto || "$1" == required ]]; }
v_backend()         { [[ "$1" == auto || "$1" == nftables || "$1" == iptables ]]; }
v_loglevel()        { [[ "$1" =~ ^(debug|info|warning|error)$ ]]; }
v_dns_interval()    { is_int_range "$1" 30 86400; }
v_dns_timeout()     { is_int_range "$1" 1 30; }
v_backoff()         { is_int_range "$1" 60 86400; }
v_health_interval() { is_int_range "$1" 15 3600; }
v_fwd_compat()      { [[ "$1" =~ ^(auto|always|never)$ ]]; }
v_backup_keep()     { is_int_range "$1" 1 100; }
v_ssh_timeout()     { is_int_range "$1" 3 60; }
v_cache_ttl()       { is_int_range "$1" 0 3600; }
v_repair_after()    { is_int_range "$1" 1 100; }
# Optional end-to-end probe: a tunnel account (key auth) on the endpoints and a
# destination it may forward to. Without them, checks stop at the SSH banner.
v_probe_user()      { [[ -z "$1" || ( "$1" =~ ^[a-z_][a-z0-9_.-]{0,31}$ && "$1" != root ) ]]; }
v_probe_key()       { [[ -z "$1" ]] || is_key_path "$1"; }
v_probe_target()    { [[ -z "$1" ]] && return 0; [[ "$1" == *:* ]] || return 1; { is_ipv4 "${1%:*}" || is_domain "${1%:*}"; } && is_port "${1##*:}"; }

cfg_get() { local k="$1"; if [[ -v "CFG[$k]" ]]; then printf '%s' "${CFG[$k]}"; else printf '%s' "${CFG_DEFAULT[$k]:-}"; fi; }

cfg_load() {
    local file="${1:-$SSHM_CONF}"
    kv_load "$file" CFG_VALIDATOR CFG || return "$E_CONFIG"
    SSHM_LOG_LEVEL="$(cfg_get LOG_LEVEL)"
}

cfg_set() {
    local k="$1" v="$2"
    [[ -n "${CFG_VALIDATOR[$k]:-}" ]] || { log_error "Unknown setting: $k"; return "$E_VALIDATION"; }
    "${CFG_VALIDATOR[$k]}" "$v" || { log_error "Invalid value for $k: $v"; return "$E_VALIDATION"; }
    CFG[$k]="$v"
}

cfg_save() {
    {
        echo "# SSH Manager controller settings - managed by 'ssh-manager'."
        local k; for k in "${CFG_KEYS[@]}"; do printf '%s=%s\n' "$k" "$(cfg_get "$k")"; done
    } | atomic_write "${1:-$SSHM_CONF}" 0640 root:root
}

# ---------------------------------------------------------------------------
# Endpoints (foreign servers)
#   name host tunnel_port admin_port admin_user key_file
# ---------------------------------------------------------------------------
declare -ga E_NAME=() E_HOST=() E_TPORT=() E_APORT=() E_USER=() E_KEY=()

is_key_path() { [[ "$1" =~ ^/[A-Za-z0-9._/-]{1,200}$ && "$1" != *..* ]]; }

endpoints_load() {
    local file="${1:-$SSHM_ENDPOINTS}" line n=0 errs=0 name host tp ap user key extra
    E_NAME=(); E_HOST=(); E_TPORT=(); E_APORT=(); E_USER=(); E_KEY=()
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n+1))
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        read -r name host tp ap user key extra <<<"$line"
        if [[ -n "$extra" ]] || ! endpoint_validate "$name" "$host" "$tp" "$ap" "$user" "$key"; then
            log_error "$file:$n: invalid endpoint definition."; errs=$((errs+1)); continue
        fi
        E_NAME+=("$name"); E_HOST+=("${host,,}"); E_TPORT+=("$tp"); E_APORT+=("$ap"); E_USER+=("$user"); E_KEY+=("$key")
    done <"$file"
    (( errs == 0 )) || return "$E_CONFIG"
    local i j
    for ((i=0;i<${#E_NAME[@]};i++)); do for ((j=i+1;j<${#E_NAME[@]};j++)); do
        [[ "${E_NAME[i]}" == "${E_NAME[j]}" ]] && { log_error "Duplicate endpoint '${E_NAME[i]}'."; return "$E_CONFIG"; }
    done; done
    return 0
}

is_remote_user() { [[ "$1" =~ ^[a-z_][a-z0-9_.-]{0,31}$ ]]; }

endpoint_validate() {
    local name="$1" host="$2" tp="$3" ap="$4" user="$5" key="$6"
    is_route_name "$name" && { is_ipv4 "$host" || is_domain "$host"; } && is_port "$tp" && is_port "$ap" \
        && is_remote_user "$user" && is_key_path "$key" && [[ "$tp" != "$ap" ]]
}

endpoints_save() {
    {
        echo "# name host tunnel_port admin_port admin_user key_file"
        local i
        for ((i=0;i<${#E_NAME[@]};i++)); do
            printf '%s %s %s %s %s %s\n' "${E_NAME[i]}" "${E_HOST[i]}" "${E_TPORT[i]}" "${E_APORT[i]}" "${E_USER[i]}" "${E_KEY[i]}"
        done
    } | atomic_write "${1:-$SSHM_ENDPOINTS}" 0640 root:root
}

endpoint_index() {
    local i; for ((i=0;i<${#E_NAME[@]};i++)); do [[ "${E_NAME[i]}" == "$1" ]] && { echo "$i"; return 0; }; done
    return 1
}

endpoint_del_index() {
    local i="$1" a
    for a in E_NAME E_HOST E_TPORT E_APORT E_USER E_KEY; do
        # shellcheck disable=SC2178
        local -n _arr="$a"; _arr=("${_arr[@]:0:i}" "${_arr[@]:i+1}"); unset -n _arr
    done
}

# ---------------------------------------------------------------------------
# Per-endpoint dedicated tunnel-service settings (pushed to the endpoint).
# The remote helper validates every key again - it is the trust boundary.
# ---------------------------------------------------------------------------
declare -gA EPC=()
declare -gA EPC_VALIDATOR=(
    [LISTEN]=v_listen_addr       [USE_PAM]=is_yesno
    [PASSWORD_AUTH]=is_yesno     [SESSION_MODE]=v_session_mode
    [PERMIT_OPEN]=v_permit_open  [ALLOWED_SOURCES]=v_sources
    [BLOCK_PRIVATE_EGRESS]=is_yesno [MAX_STARTUPS]=v_max_startups
    [CLIENT_ALIVE_INTERVAL]=v_alive [LOGIN_GRACE]=v_login_grace
    [MAX_AUTH_TRIES]=v_auth_tries [SSH_LOG_LEVEL]=v_ssh_loglevel
    [FIREWALL]=v_fw_mode
)
declare -gA EPC_DEFAULT=(
    [LISTEN]="*" [USE_PAM]=yes [PASSWORD_AUTH]=yes
    [SESSION_MODE]=deny [PERMIT_OPEN]=any [ALLOWED_SOURCES]="" [BLOCK_PRIVATE_EGRESS]=yes
    [MAX_STARTUPS]=10:30:60 [CLIENT_ALIVE_INTERVAL]=30 [LOGIN_GRACE]=30 [MAX_AUTH_TRIES]=3
    [SSH_LOG_LEVEL]=INFO [FIREWALL]=auto
)
EPC_KEYS=(LISTEN USE_PAM PASSWORD_AUTH SESSION_MODE PERMIT_OPEN ALLOWED_SOURCES
          BLOCK_PRIVATE_EGRESS MAX_STARTUPS CLIENT_ALIVE_INTERVAL LOGIN_GRACE MAX_AUTH_TRIES SSH_LOG_LEVEL FIREWALL)

v_fw_mode()      { [[ "$1" == auto || "$1" == no ]]; }
v_listen_addr()  { [[ "$1" == "*" ]] || is_ipv4 "$1"; }
v_session_mode() { [[ "$1" == deny || "$1" == hold ]]; }
v_alive()        { is_int_range "$1" 0 3600; }
v_login_grace()  { is_int_range "$1" 5 600; }
v_auth_tries()   { is_int_range "$1" 1 10; }
v_ssh_loglevel() { [[ "$1" =~ ^(QUIET|FATAL|ERROR|INFO|VERBOSE)$ ]]; }
v_max_startups() {
    [[ "$1" =~ ^([0-9]{1,4})(:([0-9]{1,3}):([0-9]{1,5}))?$ ]] || return 1
    [[ -z "${BASH_REMATCH[2]}" ]] && return 0
    (( BASH_REMATCH[3] <= 100 && BASH_REMATCH[1] <= BASH_REMATCH[4] ))
}
v_sources() {
    local s x; [[ -z "$1" ]] && return 0
    IFS=',' read -r -a s <<<"$1"; (( ${#s[@]} <= 64 )) || return 1
    for x in "${s[@]}"; do is_ipv4_cidr "$x" || return 1; done
}
v_permit_open() {
    local s x h p; [[ "$1" == any ]] && return 0; [[ -n "$1" ]] || return 1
    IFS=',' read -r -a s <<<"$1"; (( ${#s[@]} <= 64 )) || return 1
    for x in "${s[@]}"; do
        [[ "$x" == *:* ]] || return 1
        h="${x%:*}"; p="${x##*:}"
        [[ "$h" == "*" ]] || is_ipv4 "$h" || is_domain "$h" || return 1
        [[ "$p" == "*" ]] || is_port "$p" || return 1
    done
}

epc_file() { printf '%s/%s.conf' "$SSHM_EPD" "$1"; }
epc_get() { local k="$1"; if [[ -v "EPC[$k]" ]]; then printf '%s' "${EPC[$k]}"; else printf '%s' "${EPC_DEFAULT[$k]:-}"; fi; }
epc_load() {
    EPC=()
    local f; f="$(epc_file "$1")"
    [[ -f "$f" ]] || return 0
    kv_load "$f" EPC_VALIDATOR EPC
}
epc_set() {
    local k="$1" v="$2"
    [[ -n "${EPC_VALIDATOR[$k]:-}" ]] || { log_error "Unknown tunnel-service setting: $k"; return "$E_VALIDATION"; }
    "${EPC_VALIDATOR[$k]}" "$v" || { log_error "Invalid value for $k: $v"; return "$E_VALIDATION"; }
    EPC[$k]="$v"
}
epc_render() { local k; for k in "${EPC_KEYS[@]}"; do printf '%s=%s\n' "$k" "$(epc_get "$k")"; done; }
epc_save() { epc_render | atomic_write "$(epc_file "$1")" 0640 root:root; }

# ---------------------------------------------------------------------------
# Tunnels (forwarding routes)
#   name proto listen_addr listen_port target dest_port enabled dns_interval
#   target: @endpoint  (dest = endpoint host, dest_port '-' = endpoint tunnel port)
#           host/IPv4  (unmanaged destination, dest_port required)
# ---------------------------------------------------------------------------
declare -ga T_NAME=() T_PROTO=() T_LADDR=() T_LPORT=() T_TARGET=() T_DPORT=() T_EN=() T_INT=()

tunnels_load() {
    local file="${1:-$SSHM_TUNNELS}" line n=0 errs=0 name proto laddr lport target dport en int extra
    T_NAME=(); T_PROTO=(); T_LADDR=(); T_LPORT=(); T_TARGET=(); T_DPORT=(); T_EN=(); T_INT=()
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n+1))
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        read -r name proto laddr lport target dport en int extra <<<"$line"
        if [[ -n "$extra" ]] || ! tunnel_validate "$name" "$proto" "$laddr" "$lport" "$target" "$dport" "$en" "${int:--}"; then
            log_error "$file:$n: invalid tunnel definition."; errs=$((errs+1)); continue
        fi
        T_NAME+=("$name"); T_PROTO+=("$proto"); T_LADDR+=("$laddr"); T_LPORT+=("$lport")
        T_TARGET+=("${target,,}"); T_DPORT+=("$dport"); T_EN+=("$en"); T_INT+=("${int:--}")
    done <"$file"
    (( errs == 0 )) || return "$E_CONFIG"
    tunnels_check_conflicts || return "$E_CONFIG"
}

tunnel_validate() {
    local name="$1" proto="$2" laddr="$3" lport="$4" target="$5" dport="$6" en="$7" int="$8"
    is_route_name "$name" || return 1
    [[ "$proto" =~ ^(tcp|udp|both)$ ]] || return 1
    v_listen_addr "$laddr" && is_port "$lport" || return 1
    if [[ "$target" == @* ]]; then
        is_route_name "${target#@}" || return 1
        [[ "$dport" == "-" ]] || is_port "$dport" || return 1
    else
        { is_ipv4 "$target" || is_domain "$target"; } && is_port "$dport" || return 1
    fi
    is_yesno "$en" || return 1
    [[ "$int" == "-" ]] || v_dns_interval "$int"
}

_proto_overlap() { [[ "$1" == both || "$2" == both || "$1" == "$2" ]]; }

tunnels_check_conflicts() {
    local i j c=0
    for ((i=0;i<${#T_NAME[@]};i++)); do
        for ((j=i+1;j<${#T_NAME[@]};j++)); do
            if [[ "${T_NAME[i]}" == "${T_NAME[j]}" ]]; then log_error "Duplicate tunnel name '${T_NAME[i]}'."; c=1; continue; fi
            [[ "${T_LPORT[i]}" == "${T_LPORT[j]}" ]] || continue
            _proto_overlap "${T_PROTO[i]}" "${T_PROTO[j]}" || continue
            if [[ "${T_LADDR[i]}" == "*" || "${T_LADDR[j]}" == "*" || "${T_LADDR[i]}" == "${T_LADDR[j]}" ]]; then
                log_error "Tunnels '${T_NAME[i]}' and '${T_NAME[j]}' both use incoming port ${T_LPORT[i]}."; c=1
            fi
        done
    done
    return "$c"
}

tunnels_save() {
    {
        echo "# name proto listen_addr listen_port target dest_port enabled dns_interval"
        local i
        for ((i=0;i<${#T_NAME[@]};i++)); do
            printf '%s %s %s %s %s %s %s %s\n' "${T_NAME[i]}" "${T_PROTO[i]}" "${T_LADDR[i]}" "${T_LPORT[i]}" \
                "${T_TARGET[i]}" "${T_DPORT[i]}" "${T_EN[i]}" "${T_INT[i]}"
        done
    } | atomic_write "${1:-$SSHM_TUNNELS}" 0640 root:root
}

tunnel_index() {
    local i; for ((i=0;i<${#T_NAME[@]};i++)); do [[ "${T_NAME[i]}" == "$1" ]] && { echo "$i"; return 0; }; done
    return 1
}

tunnel_del_index() {
    local i="$1" a
    for a in T_NAME T_PROTO T_LADDR T_LPORT T_TARGET T_DPORT T_EN T_INT; do
        # shellcheck disable=SC2178
        local -n _arr="$a"; _arr=("${_arr[@]:0:i}" "${_arr[@]:i+1}"); unset -n _arr
    done
}

# Resolve a tunnel's effective destination host and port (needs endpoints loaded).
# Prints "host port" ; fails if the referenced endpoint is missing.
tunnel_dest() {
    local i="$1" t="${T_TARGET[$1]}" e
    if [[ "$t" == @* ]]; then
        e="$(endpoint_index "${t#@}")" || return 1
        if [[ "${T_DPORT[i]}" == "-" ]]; then echo "${E_HOST[e]} ${E_TPORT[e]}"; else echo "${E_HOST[e]} ${T_DPORT[i]}"; fi
    else
        echo "$t ${T_DPORT[i]}"
    fi
}

# ---------------------------------------------------------------------------
# State: small key=value files, rewritten only when content changes.
# ---------------------------------------------------------------------------
declare -gA ST=()
state_file() { printf '%s/%s.state' "$SSHM_STATE_DIR" "$1"; }
state_load() {
    local f line; f="$(state_file "$1")"; ST=()
    [[ -f "$f" ]] || return 0
    while IFS= read -r line; do
        [[ "$line" =~ ^([a-z_]+)=([A-Za-z0-9._:/@+,-]*)$ ]] && ST[${BASH_REMATCH[1]}]="${BASH_REMATCH[2]}"
    done <"$f"
}
state_save() {
    local f k; f="$(state_file "$1")"
    mkdir -p -- "$SSHM_STATE_DIR"
    for k in $(printf '%s\n' "${!ST[@]}" | sort); do printf '%s=%s\n' "$k" "${ST[$k]}"; done \
        | write_if_changed "$f" 0640 root:root
}
state_get() { state_load "$1"; printf '%s' "${ST[$2]:-}"; }
state_set() { state_load "$1"; ST[$2]="$3"; state_save "$1"; }

# Volatile state (health, retry timers) lives on tmpfs: no disk writes for
# routine checks, and a reboot naturally triggers an immediate re-check.
vstate_get() { local SSHM_STATE_DIR="$SSHM_RUN/state"; state_get "$@"; }
vstate_set() { local SSHM_STATE_DIR="$SSHM_RUN/state"; state_set "$@"; }
vstate_load() { local SSHM_STATE_DIR="$SSHM_RUN/state"; state_load "$@"; }
vstate_save() { local SSHM_STATE_DIR="$SSHM_RUN/state"; state_save "$@"; }
