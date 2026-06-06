#!/bin/bash
# =============================================================================
# /root/port-forward-5566.sh
# TCP Port Forward: port 5566 on this host -> 3.v2qwe.ir:5566
# Managed by systemd timer (every 5 min). Requires root.
# =============================================================================

set -uo pipefail

# --- Configuration -----------------------------------------------------------
readonly DEST_DOMAIN="3.v2qwe.ir"
readonly PORT="5566"
readonly COMMENT="auto-forward-5566"
readonly STATE_FILE="/root/.port-forward-5566.ip"
readonly LOG_FILE="/root/port-forward-5566.log"
readonly SYSCTL_CONF="/etc/sysctl.d/99-port-forward-5566.conf"

# Known old IPs from manual setup — will be cleaned if found.
readonly -a LEGACY_IPS=("46.225.88.100")

# --- Logging -----------------------------------------------------------------
_log() {
    local level="$1"; shift
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $*"
    echo "$msg" | tee -a "$LOG_FILE"
}
log()  { _log "INFO " "$@"; }
warn() { _log "WARN " "$@"; }
err()  { _log "ERROR" "$@"; }

# --- Preflight ---------------------------------------------------------------
preflight_check() {
    if [[ "$(id -u)" -ne 0 ]]; then
        err "Must be run as root."
        exit 1
    fi
    for cmd in iptables sysctl; do
        if ! command -v "$cmd" &>/dev/null; then
            err "Required command not found: $cmd"
            exit 1
        fi
    done
}

# --- IP forwarding -----------------------------------------------------------
ensure_ip_forwarding() {
    if [[ ! -f "$SYSCTL_CONF" ]] || ! grep -qx "net.ipv4.ip_forward=1" "$SYSCTL_CONF" 2>/dev/null; then
        echo "net.ipv4.ip_forward=1" > "$SYSCTL_CONF"
        sysctl -p "$SYSCTL_CONF" >/dev/null 2>&1
        log "IP forwarding enabled persistently: $SYSCTL_CONF"
    fi
    if [[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" != "1" ]]; then
        sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
        log "IP forwarding activated (runtime)."
    fi
}

# --- DNS resolution ----------------------------------------------------------
resolve_domain() {
    local domain="$1"
    local ip=""

    if command -v dig &>/dev/null; then
        ip=$(dig +short +time=5 +tries=3 "$domain" A 2>/dev/null \
             | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' | head -1 || true)
    fi

    if [[ -z "$ip" ]] && command -v host &>/dev/null; then
        ip=$(host -t A -W 5 "$domain" 2>/dev/null \
             | awk '/has address/ {print $NF; exit}' || true)
    fi

    if [[ -z "$ip" ]]; then
        ip=$(getent hosts "$domain" 2>/dev/null | awk '{print $1; exit}' || true)
    fi

    echo "$ip"
}

# --- iptables helpers --------------------------------------------------------

# Check whether a PREROUTING DNAT rule exists for given IP (exit 0 if yes).
rule_pre_exists() {
    local ip="$1"
    iptables -t nat -C PREROUTING \
        -p tcp --dport "$PORT" \
        -m comment --comment "$COMMENT" \
        -j DNAT --to-destination "${ip}:${PORT}" 2>/dev/null
}

# Check whether a POSTROUTING MASQUERADE rule exists for given IP.
rule_post_exists() {
    local ip="$1"
    iptables -t nat -C POSTROUTING \
        -p tcp -d "$ip" --dport "$PORT" \
        -m comment --comment "$COMMENT" \
        -j MASQUERADE 2>/dev/null
}

# Remove every rule in CHAIN that carries our comment.
# Deletes by re-querying line numbers each iteration so renumbering is safe.
remove_commented_rules() {
    local chain="$1"
    while true; do
        local line
        line=$(iptables -t nat -L "$chain" --line-numbers -n 2>/dev/null \
               | grep -F "$COMMENT" | head -1 | awk '{print $1}')
        [[ -z "$line" ]] && break
        if iptables -t nat -D "$chain" "$line" 2>/dev/null; then
            log "Removed $chain rule (line $line) tagged '$COMMENT'."
        else
            warn "Could not delete $chain line $line — stopping loop."
            break
        fi
    done
}

# Remove old manual PREROUTING rule for IP (no comment, exact match).
remove_legacy_prerouting() {
    local ip="$1"
    while iptables -t nat -D PREROUTING \
          -p tcp --dport "$PORT" \
          -j DNAT --to-destination "${ip}:${PORT}" 2>/dev/null; do
        log "Removed legacy PREROUTING rule for $ip."
    done
}

# Remove old manual POSTROUTING rule for IP (no comment, exact match).
remove_legacy_postrouting() {
    local ip="$1"
    while iptables -t nat -D POSTROUTING \
          -p tcp -d "$ip" --dport "$PORT" \
          -j MASQUERADE 2>/dev/null; do
        log "Removed legacy POSTROUTING rule for $ip."
    done
}

# Install managed PREROUTING + POSTROUTING rules for IP.
add_rules() {
    local ip="$1"
    iptables -t nat -A PREROUTING \
        -p tcp --dport "$PORT" \
        -m comment --comment "$COMMENT" \
        -j DNAT --to-destination "${ip}:${PORT}"

    iptables -t nat -A POSTROUTING \
        -p tcp -d "$ip" --dport "$PORT" \
        -m comment --comment "$COMMENT" \
        -j MASQUERADE

    log "Installed rules: *:$PORT -> $ip:$PORT"
}

# Persist rules so they survive reboots.
save_rules() {
    if command -v netfilter-persistent &>/dev/null; then
        netfilter-persistent save >/dev/null 2>&1
        log "Rules persisted via netfilter-persistent."
    elif command -v iptables-save &>/dev/null; then
        local save_file="/etc/iptables/rules.v4"
        mkdir -p "$(dirname "$save_file")"
        iptables-save > "$save_file"
        log "Rules persisted to $save_file."
    else
        warn "iptables-persistent not found; rules will not survive reboot."
        warn "Install with: apt install iptables-persistent"
    fi
}

# --- Main --------------------------------------------------------------------
main() {
    log "======== port-forward-5566 START ========"

    preflight_check
    ensure_ip_forwarding

    # 1. Resolve destination domain.
    local new_ip
    new_ip=$(resolve_domain "$DEST_DOMAIN")

    if [[ -z "$new_ip" ]]; then
        err "DNS resolution failed for '$DEST_DOMAIN'. Existing rules unchanged."
        log "======== port-forward-5566 END (no change) ========"
        exit 1
    fi
    log "Resolved $DEST_DOMAIN -> $new_ip"

    # 2. Read last known IP.
    local stored_ip=""
    if [[ -f "$STATE_FILE" ]]; then
        stored_ip=$(tr -d '[:space:]' < "$STATE_FILE" 2>/dev/null || true)
    fi

    # 3. Decide whether an update is needed.
    if rule_pre_exists "$new_ip" && rule_post_exists "$new_ip" \
       && [[ "$new_ip" == "$stored_ip" ]]; then
        log "Rules already correct for $new_ip — nothing to do."
        log "======== port-forward-5566 END (no change) ========"
        exit 0
    fi

    if [[ -n "$stored_ip" && "$stored_ip" != "$new_ip" ]]; then
        log "IP changed: $stored_ip -> $new_ip. Updating rules."
    else
        log "Rules missing or incomplete. Installing rules for $new_ip."
    fi

    # 4. Remove managed rules (covers IP-change scenario).
    remove_commented_rules "PREROUTING"
    remove_commented_rules "POSTROUTING"

    # 5. Remove legacy manual rules for all known old IPs.
    local clean_ips=("${LEGACY_IPS[@]}")
    if [[ -n "$stored_ip" ]]; then
        # Avoid duplicate entries
        local already=0
        for oi in "${LEGACY_IPS[@]}"; do
            [[ "$oi" == "$stored_ip" ]] && already=1 && break
        done
        [[ "$already" -eq 0 ]] && clean_ips+=("$stored_ip")
    fi

    for ip in "${clean_ips[@]}"; do
        [[ -z "$ip" ]] && continue
        remove_legacy_prerouting  "$ip"
        remove_legacy_postrouting "$ip"
    done

    # 6. Install new rules.
    add_rules "$new_ip"

    # 7. Persist state and iptables rules.
    echo "$new_ip" > "$STATE_FILE"
    save_rules

    log "======== port-forward-5566 END (updated) ========"
}

main "$@"
