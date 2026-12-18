#!/bin/bash
# =============================================================================
# tests/vm-integration.sh - integration tests on REAL disposable machines with
# systemd as PID 1 (things the namespace lab in tests/e2e.sh cannot cover):
# reboots, systemd units and timers, automatic recovery, cgroup/BPF egress
# enforcement, password enrolment, UFW / firewalld compatibility, stop timing.
#
# NEVER run this against production servers: it reboots machines, enables host
# firewalls and stops services. Use two throw-away VMs:
#   CONTROLLER  - runs this script as root (the "Iran" server); a checkout of the
#                 repository is in the current directory.
#   ENDPOINT    - fresh Debian/Ubuntu VM (the "foreign" server) with OpenSSH on
#                 its admin port and an administrator account with sudo.
#
# Phases (run in order; reboot the named machine between phases yourself):
#   sudo -E bash tests/vm-integration.sh install        # enrol by password, deploy, checks
#   sudo -E bash tests/vm-integration.sh pre-reboot     # stop endpoint (drain), prepare
#     -> reboot BOTH machines
#   sudo -E bash tests/vm-integration.sh post-reboot    # desired state kept, forwarding back
#   sudo -E bash tests/vm-integration.sh firewall ufw|firewalld
#   sudo -E bash tests/vm-integration.sh cleanup
#
# Required environment:
#   EP_HOST       endpoint address               EP_ADMIN_PORT  admin SSH port (22)
#   EP_USER       endpoint admin user (sudo)     EP_FP          admin host key SHA256:... fingerprint
#   SSHPASS       admin password (password enrolment, needs sshpass) - or BOOT_KEY=path
#                 (with SSHPASS, EP_USER must be root or have passwordless sudo: sshpass
#                  answers one password prompt only)
#   TUN_PORT      dedicated tunnel port (8443)   IN_PORT        incoming port here (5566)
#   PROBE_USER / PROBE_KEY   an account on the endpoint able to tunnel, and its key
#   PROBE_TARGET  host:port reachable from the endpoint (e.g. example.com:80)
# =============================================================================
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0 FAIL=0; declare -a FAILED=()
pass() { PASS=$((PASS+1)); printf '  PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); FAILED+=("$1"); printf '  FAIL %s\n' "$1"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
checknot() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$d"; else pass "$d"; fi; }
need() { local v; for v in "$@"; do [[ -n "${!v:-}" ]] || { echo "missing environment variable $v" >&2; exit 2; }; done; }

: "${EP_ADMIN_PORT:=22}" "${TUN_PORT:=8443}" "${IN_PORT:=5566}"
SM=(ssh-manager)
SMY=(ssh-manager --yes)
# Run a command on the endpoint as the administrator (only for test inspection).
EP() {
    local -a o=(-p "$EP_ADMIN_PORT" -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/ssh-manager/known_hosts -o ConnectTimeout=10)
    if [[ -n "${BOOT_KEY:-}" ]]; then ssh "${o[@]}" -i "$BOOT_KEY" "$EP_USER@$EP_HOST" "sudo -n bash -c $(printf '%q' "$*")"
    else sshpass -e ssh "${o[@]}" "$EP_USER@$EP_HOST" "sudo -S -p '' bash -c $(printf '%q' "$*")" <<<"$SSHPASS"; fi
}
probe_ok() { "${SM[@]}" tunnel test main 2>&1 | grep -q 'tunnel=ok'; }

phase_install() {
    need EP_HOST EP_USER EP_FP PROBE_USER PROBE_KEY PROBE_TARGET
    [[ -n "${SSHPASS:-}${BOOT_KEY:-}" ]] || { echo "set SSHPASS (password enrolment) or BOOT_KEY" >&2; exit 2; }
    [[ "$(ps -p 1 -o comm=)" == systemd ]] || { echo "systemd must be PID 1" >&2; exit 2; }
    local -a auth=(); [[ -n "${BOOT_KEY:-}" ]] && auth=(--boot-key "$BOOT_KEY")
    if [[ -n "${SSHPASS:-}" && -z "${BOOT_KEY:-}" ]]; then
        command -v sshpass >/dev/null || { echo "install sshpass for password enrolment" >&2; exit 2; }
        # The password is typed into OpenSSH's prompt by sshpass; SSH Manager never stores it.
        check "password enrolment + deployment (installer)" sshpass -e -P assword bash "$REPO/install.sh" --yes \
            --port "$IN_PORT" --endpoint-host "$EP_HOST" --tunnel-port "$TUN_PORT" --admin-port "$EP_ADMIN_PORT" \
            --user "$EP_USER" --fingerprint "$EP_FP"
    else
        check "key enrolment + deployment (installer)" bash "$REPO/install.sh" --yes --port "$IN_PORT" \
            --endpoint-host "$EP_HOST" --tunnel-port "$TUN_PORT" --admin-port "$EP_ADMIN_PORT" --user "$EP_USER" \
            --fingerprint "$EP_FP" "${auth[@]}"
    fi
    checknot "admin password not stored anywhere on the controller" grep -rqF -- "${SSHPASS:-__none__}" /etc/ssh-manager /var/lib/ssh-manager
    "${SM[@]}" config set PROBE_USER "$PROBE_USER" >/dev/null; "${SM[@]}" config set PROBE_KEY "$PROBE_KEY" >/dev/null
    "${SM[@]}" config set PROBE_TARGET "$PROBE_TARGET" >/dev/null
    check "controller service active" systemctl is-active --quiet ssh-manager.service
    check "reconcile timer active" systemctl is-active --quiet ssh-manager-reconcile.timer
    check "endpoint unit active and enabled" EP "systemctl is-active --quiet sshm-tunnel.service && systemctl is-enabled --quiet sshm-tunnel.service"
    check "authenticated end-to-end tunnel verified" probe_ok
    check "egress policy enforced by cgroup BPF on the endpoint" bash -c "ssh-manager doctor 2>&1 | grep -q 'egress policy enforced by the kernel'"
    check "kernel blocks a tunnel to the endpoint's loopback admin sshd" bash -c "! ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ExitOnForwardFailure=yes -i '$PROBE_KEY' -p '$IN_PORT' -W 127.0.0.1:'$EP_ADMIN_PORT' '$PROBE_USER@127.0.0.1' </dev/null 2>/dev/null | head -c4 | grep -q SSH-"
    check "admin sshd of the endpoint untouched" EP "systemctl is-active --quiet ssh.service || systemctl is-active --quiet sshd.service"
    # Recovery: crash the dedicated sshd, systemd restarts it (Restart=on-failure).
    EP "systemctl kill -s KILL sshm-tunnel.service"; sleep 8
    check "systemd restarted the crashed dedicated sshd" EP "systemctl is-active --quiet sshm-tunnel.service"
    # Controller-driven repair when systemd gave up (unit stopped by a failure).
    EP "systemctl stop sshm-tunnel.service"
    "${SM[@]}" config set REMOTE_REPAIR_AFTER 1 >/dev/null
    systemctl start ssh-manager-reconcile.service; sleep 3; systemctl start ssh-manager-reconcile.service; sleep 3
    check "reconcile timer repaired the (not intentionally) stopped endpoint" EP "systemctl is-active --quiet sshm-tunnel.service"
    # Lock contention: stop must not deadlock or wait for a lock timeout.
    local t0; t0=$(date +%s)
    check "ssh-manager stop" "${SM[@]}" stop
    check "stop finished within 15 s" test $(( $(date +%s) - t0 )) -le 15
    check "systemctl stop left no forwarding rules" bash -c "! nft list table ip ssh_manager >/dev/null 2>&1"
    t0=$(date +%s); check "ssh-manager start" "${SM[@]}" start
    check "start finished within 15 s" test $(( $(date +%s) - t0 )) -le 15
    t0=$(date +%s); check "ssh-manager restart" "${SM[@]}" restart
    check "restart finished within 20 s" test $(( $(date +%s) - t0 )) -le 20
    t0=$(date +%s); check "systemctl stop ssh-manager.service" systemctl stop ssh-manager.service
    check "systemctl stop finished within 15 s" test $(( $(date +%s) - t0 )) -le 15
    systemctl start ssh-manager.service
    check "forwarding back after restart" probe_ok
}

phase_pre_reboot() {
    check "intentional stop of the endpoint service (drain)" "${SMY[@]}" endpoint stop foreign1 --drain
    check "endpoint unit stopped and disabled" EP "! systemctl is-active --quiet sshm-tunnel.service && ! systemctl is-enabled --quiet sshm-tunnel.service"
    echo "Now reboot BOTH machines, wait until they are up, then run: $0 post-reboot"
}

phase_post_reboot() {
    check "controller service active after reboot" systemctl is-active --quiet ssh-manager.service
    check "forwarding rules restored at boot" nft list table ip ssh_manager
    check "endpoint service still stopped after reboot (desired state kept)" EP "! systemctl is-active --quiet sshm-tunnel.service"
    systemctl start ssh-manager-reconcile.service; sleep 3; systemctl start ssh-manager-reconcile.service; sleep 3
    check "reconcile timer did not restart the intentionally stopped service" EP "! systemctl is-active --quiet sshm-tunnel.service"
    check "timer ran (journal)" bash -c "journalctl -u ssh-manager-reconcile.service -b --no-pager | grep -q ."
    check "endpoint start" "${SM[@]}" endpoint start foreign1
    check "endpoint unit enabled again" EP "systemctl is-enabled --quiet sshm-tunnel.service"
    check "authenticated end-to-end tunnel after reboot" probe_ok
    check "egress policy still enforced after reboot" bash -c "ssh-manager doctor 2>&1 | grep -q 'egress policy enforced by the kernel'"
}

phase_firewall() {
    local fw="${1:-}"
    case "$fw" in
        ufw)
            EP "apt-get install -y ufw >/dev/null && ufw allow $EP_ADMIN_PORT/tcp && ufw --force enable" ;;
        firewalld)
            EP "apt-get install -y firewalld >/dev/null && systemctl enable --now firewalld && firewall-cmd --add-port=$EP_ADMIN_PORT/tcp && firewall-cmd --permanent --add-port=$EP_ADMIN_PORT/tcp" ;;
        *) echo "usage: $0 firewall ufw|firewalld" >&2; exit 2 ;;
    esac
    check "endpoint configure with $fw active" "${SM[@]}" endpoint configure foreign1
    check "status reports the firewall integration" bash -c "ssh-manager endpoint status foreign1 | grep -Eq 'firewall=(iptables|firewalld)'"
    check "tunnel works through $fw" probe_ok
    check "port change updates $fw openings" "${SM[@]}" endpoint set-port foreign1 $((TUN_PORT + 1))
    check "tunnel works on the new port" probe_ok
    check "port back" "${SM[@]}" endpoint set-port foreign1 "$TUN_PORT"
    EP "systemctl restart sshm-tunnel.service"; sleep 3
    check "openings re-created by the unit after a restart" probe_ok
    check "admin SSH still reachable" EP true
}

phase_cleanup() {
    check "uninstall with endpoint purge" "${SM[@]}" uninstall --yes --purge-endpoints
    checknot "endpoint unit removed" EP "systemctl cat sshm-tunnel.service"
}

[[ "$(id -u)" -eq 0 ]] || { echo "run as root"; exit 2; }
case "${1:-}" in
    install) phase_install ;; pre-reboot) phase_pre_reboot ;; post-reboot) phase_post_reboot ;;
    firewall) phase_firewall "${2:-}" ;; cleanup) phase_cleanup ;;
    *) sed -n '2,34p' "$0"; exit 2 ;;
esac
echo; echo "Passed: $PASS  Failed: $FAIL"
(( FAIL == 0 )) || { printf '  - %s\n' "${FAILED[@]}"; exit 1; }
