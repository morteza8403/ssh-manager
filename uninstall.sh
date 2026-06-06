#!/bin/bash
# =============================================================================
# uninstall.sh  –  Remove port-forward-5566 completely
#
# Removes:
#   - systemd timer & service
#   - iptables rules tagged "auto-forward-5566"
#   - Legacy manual rules for port 5566 (old IP 46.225.88.100)
#   - /root/port-forward-5566.sh
#   - /root/port-forward-5566.log  (optional – prompts)
#   - /root/.port-forward-5566.ip  (state file)
#   - /etc/sysctl.d/99-port-forward-5566.conf
# =============================================================================
set -uo pipefail

COMMENT="auto-forward-5566"
PORT="5566"
LEGACY_IP="46.225.88.100"

red()   { echo -e "\e[31m$*\e[0m"; }
green() { echo -e "\e[32m$*\e[0m"; }
info()  { echo -e "\e[36m[uninstall]\e[0m $*"; }

[[ "$(id -u)" -eq 0 ]] || { red "Run as root."; exit 1; }

# --- 1. Stop & disable systemd units ----------------------------------------
info "Stopping and disabling systemd units..."
systemctl stop    port-forward-5566.timer   2>/dev/null || true
systemctl stop    port-forward-5566.service 2>/dev/null || true
systemctl disable port-forward-5566.timer   2>/dev/null || true
systemctl disable port-forward-5566.service 2>/dev/null || true

rm -f /etc/systemd/system/port-forward-5566.service
rm -f /etc/systemd/system/port-forward-5566.timer
systemctl daemon-reload
info "systemd units removed."

# --- 2. Remove iptables rules tagged with our comment -----------------------
remove_commented_chain() {
    local chain="$1"
    local removed=0
    while true; do
        local line
        line=$(iptables -t nat -L "$chain" --line-numbers -n 2>/dev/null \
               | grep -F "$COMMENT" | head -1 | awk '{print $1}')
        [[ -z "$line" ]] && break
        if iptables -t nat -D "$chain" "$line" 2>/dev/null; then
            info "Removed $chain rule (line $line)."
            ((removed++)) || true
        else
            red "Failed to remove $chain line $line."
            break
        fi
    done
    [[ $removed -eq 0 ]] && info "No '$COMMENT' rules found in $chain."
}

info "Removing managed iptables rules..."
remove_commented_chain "PREROUTING"
remove_commented_chain "POSTROUTING"

# --- 3. Remove legacy manual rules (no comment) ------------------------------
info "Removing legacy manual rules for $LEGACY_IP..."
while iptables -t nat -D PREROUTING \
      -p tcp --dport "$PORT" \
      -j DNAT --to-destination "${LEGACY_IP}:${PORT}" 2>/dev/null; do
    info "Removed legacy PREROUTING rule for $LEGACY_IP."
done
while iptables -t nat -D POSTROUTING \
      -p tcp -d "$LEGACY_IP" --dport "$PORT" \
      -j MASQUERADE 2>/dev/null; do
    info "Removed legacy POSTROUTING rule for $LEGACY_IP."
done

# --- 4. Persist cleaned rules ------------------------------------------------
if command -v netfilter-persistent &>/dev/null; then
    netfilter-persistent save >/dev/null 2>&1
    info "iptables rules persisted (legacy rules removed from saved ruleset)."
elif [[ -f /etc/iptables/rules.v4 ]]; then
    iptables-save > /etc/iptables/rules.v4
    info "iptables rules saved to /etc/iptables/rules.v4."
fi

# --- 5. Remove files ---------------------------------------------------------
rm -f /root/port-forward-5566.sh
rm -f /root/.port-forward-5566.ip
rm -f /etc/sysctl.d/99-port-forward-5566.conf
sysctl -p /etc/sysctl.d/ >/dev/null 2>&1 || true
info "Script and state file removed."

# Log file – ask before deleting
if [[ -f /root/port-forward-5566.log ]]; then
    read -rp "Delete log file /root/port-forward-5566.log? [y/N] " yn
    case "$yn" in
        [yY]*) rm -f /root/port-forward-5566.log; info "Log file removed." ;;
        *) info "Log file kept at /root/port-forward-5566.log." ;;
    esac
fi

green "======================================================"
green " Uninstall complete. All rules and files removed."
green " Verify with: iptables -t nat -L -n | grep $PORT"
green "======================================================"
