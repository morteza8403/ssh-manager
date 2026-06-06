#!/bin/bash
# =============================================================================
# install.sh  –  Deploy port-forward-5566 to a server
#
# Usage (run as root on the target Ubuntu server):
#   bash install.sh
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Colour helpers
red()   { echo -e "\e[31m$*\e[0m"; }
green() { echo -e "\e[32m$*\e[0m"; }
info()  { echo -e "\e[36m[install]\e[0m $*"; }

[[ "$(id -u)" -eq 0 ]] || { red "Run as root."; exit 1; }

# --- 1. Dependencies ---------------------------------------------------------
info "Checking dependencies..."
MISSING=()
for pkg in dnsutils iptables iptables-persistent netfilter-persistent; do
    dpkg -s "$pkg" &>/dev/null || MISSING+=("$pkg")
done
if [[ "${#MISSING[@]}" -gt 0 ]]; then
    info "Installing: ${MISSING[*]}"
    # Suppress interactive iptables-persistent prompt
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${MISSING[@]}"
fi

# --- 2. Copy main script to /root/ -------------------------------------------
info "Installing /root/port-forward-5566.sh"
cp -v "$SCRIPT_DIR/port-forward-5566.sh" /root/port-forward-5566.sh
chmod 700 /root/port-forward-5566.sh
chown root:root /root/port-forward-5566.sh

# --- 3. systemd unit files ---------------------------------------------------
info "Installing systemd service and timer..."
cp -v "$SCRIPT_DIR/port-forward-5566.service" /etc/systemd/system/port-forward-5566.service
cp -v "$SCRIPT_DIR/port-forward-5566.timer"   /etc/systemd/system/port-forward-5566.timer
chmod 644 /etc/systemd/system/port-forward-5566.service
chmod 644 /etc/systemd/system/port-forward-5566.timer

# --- 4. Enable & start -------------------------------------------------------
info "Enabling and starting timer..."
systemctl daemon-reload
systemctl enable  port-forward-5566.timer
systemctl start   port-forward-5566.timer

# Run the script once right now so rules are installed immediately.
info "Running script once now..."
systemctl start port-forward-5566.service

green "======================================================"
green " Installation complete."
green " Timer will re-check DNS every 5 minutes."
green ""
green " Useful commands:"
green "   systemctl status  port-forward-5566.timer"
green "   journalctl -u port-forward-5566.service -f"
green "   iptables -t nat -L -n --line-numbers"
green "======================================================"
