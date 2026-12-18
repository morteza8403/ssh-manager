#!/bin/bash
# shellcheck shell=bash
# =============================================================================
# common.sh - shared helpers: paths, logging, validation, locking, atomic I/O.
# Part of SSH Manager. Sourced only by trusted code under SSHM_LIB.
# =============================================================================

# --- Paths (overridable for tests via environment) -------------------------
: "${SSHM_ETC:=/etc/ssh-manager}"
: "${SSHM_VAR:=/var/lib/ssh-manager}"
: "${SSHM_RUN:=/run/ssh-manager}"
: "${SSHM_LIB:=/usr/local/lib/ssh-manager}"
: "${SSHM_BIN:=/usr/local/bin/ssh-manager}"
: "${SSHM_UNIT_DIR:=/etc/systemd/system}"
: "${SSHM_NO_SYSTEMD:=0}"   # 1 = never call systemctl (tests / containers)

SSHM_CONF="$SSHM_ETC/ssh-manager.conf"
SSHM_TUNNELS="$SSHM_ETC/tunnels.conf"
SSHM_ENDPOINTS="$SSHM_ETC/endpoints.conf"
SSHM_EPD="$SSHM_ETC/endpoints.d"          # per-endpoint tunnel-service settings
SSHM_KEYDIR="$SSHM_ETC/keys"              # management SSH keys (0700)
SSHM_KNOWN_HOSTS="$SSHM_ETC/known_hosts"  # pinned foreign admin host keys
SSHM_STATE_DIR="$SSHM_VAR/state"
SSHM_BACKUP_DIR="$SSHM_VAR/backups"
SSHM_VERSIONS_DIR="$SSHM_VAR/versions"
# Stored code snapshots (VERSION-TIMESTAMP), newest first by their timestamp, not by version.
versions_newest_first() {
    [[ -d "$SSHM_VERSIONS_DIR" ]] || return 0
    local d; for d in "$SSHM_VERSIONS_DIR"/*-*; do [[ -d "$d" ]] && { d="${d##*/}"; printf '%s %s\n' "${d##*-}" "$d"; }; done \
        | sort -r -k1,1 | cut -d' ' -f2
}
SSHM_LOCK="$SSHM_RUN/ssh-manager.lock"

SSHM_NFT_TABLE="ssh_manager"          # nft table (family ip)
SSHM_IPT_PREFIX="SSHM"                 # iptables chain prefix
SSHM_TAG="ssh-manager"                 # comment tag for owned rules
SSHM_MAIN_UNIT="ssh-manager.service"
SSHM_TIMER_UNIT="ssh-manager-reconcile.timer"
SSHM_RECONCILE_UNIT="ssh-manager-reconcile.service"

SSHM_VERSION="$(cat "$SSHM_LIB/VERSION" 2>/dev/null || echo "2.0.0")"

# --- Exit codes ---------------------------------------------------------------
E_OK=0; E_GENERIC=1; E_USAGE=2; E_PERM=3; E_CONFIG=4; E_FIREWALL=5
E_DNS=6; E_SERVICE=7; E_LOCK=8; E_VALIDATION=9; E_ROLLBACK=10; E_REMOTE=11
# 12: a change failed AND its automatic rollback did not complete - manual recovery needed.
E_ROLLBACK_FAILED=12

# --- Terminal / logging ------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YEL=$'\e[33m'; C_CYN=$'\e[36m'
    C_BLD=$'\e[1m'; C_DIM=$'\e[2m'; C_RST=$'\e[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_BLD=""; C_DIM=""; C_RST=""
fi

# Running under systemd: stdout is the journal; use <N> priority prefixes.
_sshm_journal_stream() { [[ -n "${JOURNAL_STREAM:-}" && ! -t 2 ]]; }

_lvl_num() {
    case "$1" in debug) echo 7 ;; info) echo 6 ;; warning) echo 4 ;; error) echo 3 ;; *) echo 6 ;; esac
}

# _log LEVEL MESSAGE...  -> journald (always for warn/error or when interactive
# changes are made) and the terminal. Never pass secrets to these functions.
_log() {
    local level="$1"; shift
    local want; want="$(_lvl_num "${SSHM_LOG_LEVEL:-info}")"
    local n; n="$(_lvl_num "$level")"
    (( n <= want )) || return 0
    local msg="$*"
    msg="${msg//$'\n'/ }"
    if _sshm_journal_stream; then
        printf '<%d>%s\n' "$n" "$msg" >&2
    else
        case "$level" in
            error)   printf '%s[ERROR]%s %s\n' "$C_RED" "$C_RST" "$msg" >&2 ;;
            warning) printf '%s[WARN]%s  %s\n' "$C_YEL" "$C_RST" "$msg" >&2 ;;
            debug)   printf '%s[DEBUG] %s%s\n' "$C_DIM" "$msg" "$C_RST" >&2 ;;
            *)       printf '%s[INFO]%s  %s\n' "$C_CYN" "$C_RST" "$msg" >&2 ;;
        esac
        # Interactive/CLI operations are also recorded in the journal.
        if [[ "${SSHM_AUDIT:-1}" == 1 ]] && command -v logger >/dev/null 2>&1 && [[ "$level" != debug ]]; then
            logger -t ssh-manager -p "daemon.$( [[ $level == warning ]] && echo warning || echo "$level")" -- "$msg" 2>/dev/null || true
        fi
    fi
}
log_debug() { _log debug "$@"; }
log_info()  { _log info "$@"; }
log_warn()  { _log warning "$@"; }
log_error() { _log error "$@"; }

die() { local rc="${2:-$E_GENERIC}"; log_error "$1"; exit "$rc"; }

ok()   { printf '%s[ OK ]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
bad()  { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RST" "$*"; }
warnp(){ printf '%s[WARN]%s %s\n' "$C_YEL" "$C_RST" "$*"; }
note() { printf '%s[INFO]%s %s\n' "$C_CYN" "$C_RST" "$*"; }

require_root() {
    [[ "$(id -u)" -eq 0 ]] || die "This command requires root privileges (try: sudo ssh-manager $*)." "$E_PERM"
}

have() { command -v "$1" >/dev/null 2>&1; }

now() { printf '%(%s)T' -1; }

fmt_ts() {
    local ts="${1:-}"
    [[ "$ts" =~ ^[0-9]+$ && "$ts" -gt 0 ]] || { echo "never"; return; }
    printf '%(%Y-%m-%d %H:%M:%S)T' "$ts"
}

fmt_age() {
    local ts="${1:-}"
    [[ "$ts" =~ ^[0-9]+$ && "$ts" -gt 0 ]] || { echo "never"; return; }
    local d=$(( $(now) - ts ))
    (( d < 0 )) && d=0
    if   (( d < 120 ));   then echo "${d}s ago"
    elif (( d < 7200 ));  then echo "$((d/60))m ago"
    elif (( d < 172800 ));then echo "$((d/3600))h ago"
    else echo "$((d/86400))d ago"; fi
}

fmt_bytes() {
    local b="${1:-0}"
    [[ "$b" =~ ^[0-9]+$ ]] || b=0
    if   (( b >= 1099511627776 )); then awk -v b="$b" 'BEGIN{printf "%.2f TiB", b/1099511627776}'
    elif (( b >= 1073741824 ));    then awk -v b="$b" 'BEGIN{printf "%.2f GiB", b/1073741824}'
    elif (( b >= 1048576 ));       then awk -v b="$b" 'BEGIN{printf "%.1f MiB", b/1048576}'
    elif (( b >= 1024 ));          then awk -v b="$b" 'BEGIN{printf "%.1f KiB", b/1024}'
    else echo "${b} B"; fi
}

# --- Validation ----------------------------------------------------------------
# Strict dotted-quad IPv4: no leading zeros (avoids octal ambiguity), 0-255.
is_ipv4() {
    local ip="$1" o
    [[ "$ip" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do (( o <= 255 )) || return 1; done
    return 0
}

is_ipv4_cidr() {
    local v="$1"
    if [[ "$v" == */* ]]; then
        local ip="${v%/*}" len="${v#*/}"
        is_ipv4 "$ip" && [[ "$len" =~ ^(0|[1-9]|[12][0-9]|3[0-2])$ ]]
    else
        is_ipv4 "$v"
    fi
}

ip_to_int() {
    local IFS=. a b c d
    read -r a b c d <<<"$1"
    echo $(( (a<<24) | (b<<16) | (c<<8) | d ))
}

# ip_in_cidr IP CIDR
ip_in_cidr() {
    local ip="$1" net="${2%/*}" len="${2#*/}"
    [[ "$2" == */* ]] || len=32
    local i n mask
    i=$(ip_to_int "$ip"); n=$(ip_to_int "$net")
    if (( len == 0 )); then return 0; fi
    mask=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
    (( (i & mask) == (n & mask) ))
}

# Addresses that must never be a forwarding destination.
SSHM_FORBIDDEN_NETS=(0.0.0.0/8 127.0.0.0/8 224.0.0.0/4 240.0.0.0/4 255.255.255.255/32)
# Private / internal ranges - forbidden unless ALLOW_PRIVATE_DEST=yes.
SSHM_PRIVATE_NETS=(10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 192.0.0.0/24 198.18.0.0/15)

ip_is_forbidden() {
    local ip="$1" n
    for n in "${SSHM_FORBIDDEN_NETS[@]}"; do ip_in_cidr "$ip" "$n" && return 0; done
    return 1
}
ip_is_private() {
    local ip="$1" n
    for n in "${SSHM_PRIVATE_NETS[@]}"; do ip_in_cidr "$ip" "$n" && return 0; done
    return 1
}

# RFC 1123 hostname, at least two labels, no trailing dot, max 253 chars.
is_domain() {
    local d="$1"
    (( ${#d} >= 3 && ${#d} <= 253 )) || return 1
    [[ "$d" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || return 1
    # A purely numeric dotted name is an (invalid) IP, not a domain.
    [[ "$d" =~ ^[0-9.]+$ ]] && return 1
    return 0
}

is_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 ))
}

is_uint() { [[ "$1" =~ ^[0-9]{1,15}$ ]]; }

is_int_range() { is_uint "$1" && (( $1 >= $2 && $1 <= $3 )); }

is_route_name() { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]; }

# Linux user names managed by SSH Manager (conservative).
is_username() { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] && [[ "$1" != root ]]; }

is_yesno() { [[ "$1" == yes || "$1" == no ]]; }

is_date() {
    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && date -d "$1" +%s >/dev/null 2>&1
}

# --- Atomic file I/O -------------------------------------------------------------
# atomic_write PATH MODE [OWNER:GROUP]  (content from stdin)
atomic_write() {
    local path="$1" mode="$2" owner="${3:-}"
    local dir tmp
    dir="$(dirname -- "$path")"
    mkdir -p -- "$dir"
    tmp="$(mktemp -- "$dir/.$(basename -- "$path").XXXXXX")" || return 1
    if ! cat >"$tmp"; then rm -f -- "$tmp"; return 1; fi
    chmod "$mode" -- "$tmp" || { rm -f -- "$tmp"; return 1; }
    if [[ -n "$owner" ]]; then chown "$owner" -- "$tmp" 2>/dev/null || true; fi
    sync -- "$tmp" 2>/dev/null || true
    mv -f -- "$tmp" "$path" || { rm -f -- "$tmp"; return 1; }
}

# Write only when content differs (minimises disk writes). stdin = content.
write_if_changed() {
    local path="$1" mode="$2" owner="${3:-}" content
    content="$(cat)"
    if [[ -f "$path" ]] && [[ "$(cat -- "$path")" == "$content" ]]; then return 0; fi
    printf '%s\n' "$content" | atomic_write "$path" "$mode" "$owner"
}

# --- Locking ---------------------------------------------------------------------
# with_lock TIMEOUT CMD...  - serialises every mutating operation.
SSHM_LOCK_HELD=0
acquire_lock() {
    local timeout="${1:-30}"
    [[ "$SSHM_LOCK_HELD" == 1 ]] && return 0
    mkdir -p -- "$SSHM_RUN"
    # Fixed descriptor 200: closed explicitly (200>&-) for long-lived children
    # such as the ssh ControlMaster, which would otherwise keep the lock.
    exec 200>"$SSHM_LOCK" || return 1
    if ! flock -w "$timeout" 200; then
        log_error "Another SSH Manager operation is in progress (lock: $SSHM_LOCK)."
        return "$E_LOCK"
    fi
    SSHM_LOCK_HELD=1
}
release_lock() {
    [[ "$SSHM_LOCK_HELD" == 1 ]] || return 0
    flock -u 200 2>/dev/null || true
    exec 200>&- 2>/dev/null || true
    SSHM_LOCK_HELD=0
}

# --- systemd wrappers -----------------------------------------------------------
sysd() {
    [[ "$SSHM_NO_SYSTEMD" == 1 ]] && return 0
    systemctl "$@"
}
unit_active() {
    [[ "$SSHM_NO_SYSTEMD" == 1 ]] && return 1
    systemctl is-active --quiet "$1" 2>/dev/null
}
unit_state() {
    [[ "$SSHM_NO_SYSTEMD" == 1 ]] && { echo "n/a"; return; }
    local s; s="$(systemctl is-active "$1" 2>/dev/null)"; echo "${s:-unknown}"
}
unit_since() {
    [[ "$SSHM_NO_SYSTEMD" == 1 ]] && { echo ""; return; }
    systemctl show -p ActiveEnterTimestamp --value "$1" 2>/dev/null
}

# --- Interactive prompts -----------------------------------------------------------
# ask VAR "Prompt" [default] [validator-function]
ask() {
    local __var="$1" prompt="$2" def="${3:-}" validator="${4:-}" __ans
    while true; do
        if [[ -n "$def" ]]; then
            read -r -p "$prompt [$def]: " __ans || return 1
            __ans="${__ans:-$def}"
        else
            read -r -p "$prompt: " __ans || return 1
        fi
        __ans="${__ans#"${__ans%%[![:space:]]*}"}"; __ans="${__ans%"${__ans##*[![:space:]]}"}"
        if [[ -z "$validator" ]] || "$validator" "$__ans"; then
            printf -v "$__var" '%s' "$__ans"
            return 0
        fi
        printf '%sInvalid value: %q%s\n' "$C_RED" "$__ans" "$C_RST"
    done
}

confirm() {
    local prompt="$1" def="${2:-n}" a
    if [[ "${SSHM_ASSUME_YES:-0}" == 1 ]]; then return 0; fi
    if [[ "$def" == y ]]; then read -r -p "$prompt [Y/n]: " a || return 1; a="${a:-y}"
    else read -r -p "$prompt [y/N]: " a || return 1; a="${a:-n}"; fi
    [[ "$a" =~ ^[Yy]([Ee][Ss])?$ ]]
}

pause() { [[ -t 0 ]] && read -r -p "Press Enter to continue..." _ || true; }

# --- Misc ------------------------------------------------------------------------
# TCP connect test with bounded timeout; prints milliseconds on success.
tcp_probe() {
    local host="$1" port="$2" to="${3:-5}" t0 t1
    t0="$(date +%s%N)"
    if timeout "$to" bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$host" "$port" 2>/dev/null; then
        t1="$(date +%s%N)"
        echo $(( (t1 - t0) / 1000000 ))
        return 0
    fi
    return 1
}

# Read the SSH identification banner (distinguishes "port open" from "SSH up").
ssh_banner() {
    local host="$1" port="$2" to="${3:-5}"
    timeout "$to" bash -c 'exec 3<>"/dev/tcp/$0/$1"; IFS= read -r -t "$2" l <&3 && printf "%s" "${l%$'"'\r'"'}"' \
        "$host" "$port" "$to" 2>/dev/null
}

# Local IPv4 addresses of this host.
local_ipv4s() {
    if have ip; then
        ip -4 -o addr show 2>/dev/null | awk '{split($4,a,"/"); print a[1]}'
    else
        hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9.]+$'
    fi
}

# Ports the administrative sshd listens on (best effort, never fails).
admin_ssh_ports() {
    local p=""
    if have sshd; then
        p="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}')"
    fi
    if [[ -z "$p" && -r /etc/ssh/sshd_config ]]; then
        p="$(awk 'tolower($1)=="port"{print $2}' /etc/ssh/sshd_config 2>/dev/null)"
    fi
    # Ports of sshd processes that are actually listening (covers ssh.socket).
    if have ss; then
        p+=$'\n'"$(ss -Htlnp 2>/dev/null | awk '/"sshd"|"systemd"/ && /ssh/ {n=split($4,a,":"); print a[n]}')"
    fi
    [[ -z "$p" ]] && p=22
    printf '%s\n' "$p" | grep -E '^[0-9]+$' | sort -un
}

# Is something listening locally on TCP port? Prints owner if known.
local_listener() {
    local port="$1"
    have ss || return 1
    ss -Htlnp "sport = :$port" 2>/dev/null | awk '{print $4, $6}' | head -n1 | grep .
}
