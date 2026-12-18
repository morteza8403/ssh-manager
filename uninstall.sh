#!/bin/bash
# =============================================================================
# uninstall.sh - remove SSH Manager from the controller (Iran) server.
#
#   sudo ssh-manager uninstall [--yes] [--purge-endpoints]
#   sudo bash uninstall.sh      [--yes] [--purge-endpoints]
#
# Removes ONLY application-owned objects: the ssh_manager nft table / SSHM-*
# iptables chains and their tagged jump rules, the three systemd units, the
# sysctl drop-in, /usr/local/lib/ssh-manager, /usr/local/bin/ssh-manager,
# /etc/ssh-manager, /var/lib/ssh-manager and /run/ssh-manager.
# With --purge-endpoints the dedicated tunnel service and helper are also
# removed from every enrolled foreign server (its admin sshd is untouched).
# A final configuration archive is left in /root unless --no-archive is given.
# =============================================================================
set -uo pipefail
export LC_ALL=C
: "${SSHM_LIB:=/usr/local/lib/ssh-manager}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "$HERE/lib/common.sh" ]] && LIBROOT="$HERE" || LIBROOT="$SSHM_LIB"
for m in common config firewall remote; do
    # shellcheck source=/dev/null
    source "$LIBROOT/lib/$m.sh" || { echo "cannot load $m.sh" >&2; exit 1; }
done

PURGE=0 ARCHIVE=1 FORCE=0
: "${SSHM_ASSUME_YES:=0}"
for a in "$@"; do
    case "$a" in
        -y|--yes) SSHM_ASSUME_YES=1 ;;
        --purge-endpoints) PURGE=1 ;;
        --no-archive) ARCHIVE=0 ;;
        --force) FORCE=1 ;;
        *) die "Unknown option: $a" "$E_USAGE" ;;
    esac
done
require_root
confirm "Remove SSH Manager and all forwarding it manages from this server?" n || exit 0

cfg_load >/dev/null 2>&1 || true
endpoints_load >/dev/null 2>&1 || true

if (( ARCHIVE )) && [[ -d "$SSHM_ETC" ]]; then
    arc="/root/ssh-manager-config-$(date +%Y%m%d-%H%M%S).tar.gz"
    tar -czf "$arc" --exclude='keys' -C / "${SSHM_ETC#/}" 2>/dev/null && chmod 0600 "$arc" && note "Configuration archived to $arc (management keys excluded)."
fi

PURGE_FAIL=0
if (( PURGE )); then
    for ((e=0; e<${#E_NAME[@]}; e++)); do
        note "Removing remote components from ${E_NAME[e]}..."
        if rssh "$e" uninstall; then ok "${E_NAME[e]} cleaned."; else PURGE_FAIL=1; bad "${E_NAME[e]}: remote cleanup failed; remove /usr/local/sbin/sshm-remote, /etc/sshm-endpoint and sshm-tunnel.service manually."; fi
        rssh_close "$e"
    done
    if (( PURGE_FAIL && ! FORCE )); then
        die "Remote cleanup failed on at least one endpoint; SSH Manager was NOT uninstalled from this server (the management key is still needed to retry). Re-run, or add --force to uninstall anyway." "$E_REMOTE"
    fi
elif (( ${#E_NAME[@]} )); then
    note "Foreign servers keep their dedicated tunnel service (use --purge-endpoints to remove it)."
fi

if [[ "$SSHM_NO_SYSTEMD" != 1 ]] && have systemctl; then
    systemctl disable --now ssh-manager-reconcile.timer >/dev/null 2>&1
    systemctl stop ssh-manager-reconcile.service >/dev/null 2>&1
    systemctl disable --now ssh-manager.service >/dev/null 2>&1
fi
fw_down
ok "Firewall objects owned by SSH Manager removed (other rules untouched)."

rm -f "$SSHM_UNIT_DIR/ssh-manager.service" "$SSHM_UNIT_DIR/ssh-manager-reconcile.service" "$SSHM_UNIT_DIR/ssh-manager-reconcile.timer"
rm -rf "$SSHM_UNIT_DIR/ssh-manager-reconcile.timer.d"
[[ "$SSHM_NO_SYSTEMD" != 1 ]] && have systemctl && systemctl daemon-reload

if [[ -f "$SSHM_SYSCTL_FILE" ]]; then
    rm -f "$SSHM_SYSCTL_FILE"
    if [[ "$(state_get global ip_forward_before)" == 0 ]]; then
        if confirm "IPv4 forwarding was off before SSH Manager. Turn it off now (may affect Docker/VPNs that rely on it)?" n; then
            sysctl -qw net.ipv4.ip_forward=0 && note "IPv4 forwarding disabled."
        fi
    fi
fi

rm -rf -- "${SSHM_RUN:?}" "${SSHM_VAR:?}" "${SSHM_ETC:?}"
rm -f -- "$SSHM_BIN"
rm -rf -- "${SSHM_LIB:?}"
logger -t ssh-manager -p daemon.notice "SSH Manager uninstalled" 2>/dev/null || true
if (( PURGE_FAIL )); then
    bad "SSH Manager uninstalled from this server, but remote cleanup failed on at least one endpoint (see above)."
    exit "$E_REMOTE"
fi
ok "SSH Manager uninstalled."
