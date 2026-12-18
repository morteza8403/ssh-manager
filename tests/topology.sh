#!/bin/bash
# =============================================================================
# tests/topology.sh - disposable network-namespace lab for SSH Manager.
#
#   sm-client  10.10.1.2 ──┐
#                          │ 10.10.1.1
#                     sm-iran (controller: ssh-manager)   10.10.4.1 ── sm-web 10.10.4.2/.3
#                          │ 10.10.2.1       │ 10.10.3.1
#   sm-foreign 10.10.2.2 ──┘                 └── sm-foreign2 10.10.3.2
#   (admin sshd :22, user sshmadmin + sudo)       (admin sshd :2200, root login,
#                                                  private mount namespace)
# Never touches the host's real network namespace or firewall.
# Usage: topology.sh up|down
# =============================================================================
set -uo pipefail
LAB="${SSHM_LAB:-/tmp/sshm-lab}"
NS=(sm-client sm-iran sm-foreign sm-foreign2 sm-web)

down() {
    local n p
    for p in "$LAB"/*.pid; do [[ -f "$p" ]] && kill "$(cat "$p")" 2>/dev/null; done
    pkill -f "$LAB/" 2>/dev/null
    pkill -f 'sshm-endpoint/sshd_config' 2>/dev/null
    for n in "${NS[@]}"; do ip netns del "$n" 2>/dev/null; done
    rm -rf /etc/netns/sm-iran
    sleep 0.3
}

link() {   # link NS1 IF1 ADDR1 NS2 IF2 ADDR2
    ip link add "$2" netns "$1" type veth peer name "$5" netns "$4"
    ip -n "$1" addr add "$3/24" dev "$2"; ip -n "$1" link set "$2" up
    ip -n "$4" addr add "$6/24" dev "$5"; ip -n "$4" link set "$5" up
}

mk_sshd_cfg() {   # mk_sshd_cfg FILE PORT HOSTKEY PIDFILE [extra lines]
    local f="$1" port="$2" hk="$3" pid="$4"; shift 4
    {
        echo "Port $port"; echo "HostKey $hk"; echo "PidFile $pid"
        echo "UsePAM no"; echo "PasswordAuthentication no"; echo "KbdInteractiveAuthentication no"
        echo "StrictModes no"; echo "LogLevel VERBOSE"
        printf '%s\n' "$@"
    } >"$f"
}

up() {
    down
    mkdir -p "$LAB"; chmod 0755 "$LAB"
    local n; for n in "${NS[@]}"; do ip netns add "$n"; ip -n "$n" link set lo up; done
    link sm-client c0 10.10.1.2 sm-iran i0 10.10.1.1
    link sm-iran   i1 10.10.2.1 sm-foreign f0 10.10.2.2
    link sm-iran   i2 10.10.3.1 sm-foreign2 g0 10.10.3.2
    link sm-iran   i3 10.10.4.1 sm-web w0 10.10.4.2
    ip -n sm-web addr add 10.10.4.3/24 dev w0
    ip -n sm-client route add default via 10.10.1.1
    ip -n sm-foreign route add default via 10.10.2.1
    ip -n sm-foreign2 route add default via 10.10.3.1
    ip -n sm-web route add default via 10.10.4.1
    # The controller forwards (ssh-manager enables this itself as well).
    ip netns exec sm-iran sysctl -qw net.ipv4.ip_forward=0
    ip netns exec sm-iran sysctl -qw net.ipv4.ip_forward=1   # web <-> foreign routing for tests

    # Accounts on the (shared) container filesystem.
    # Accounts are managed outside SSH Manager: no special group is used anywhere.
    getent group sshtunnel >/dev/null && groupdel sshtunnel 2>/dev/null   # left over from older test runs
    id sshmadmin >/dev/null 2>&1 || useradd -m -s /bin/bash sshmadmin
    id tuser >/dev/null 2>&1 || useradd -m -s /bin/bash tuser
    id outsider >/dev/null 2>&1 || useradd -m -s /bin/bash outsider
    echo 'tuser:Tunnel-Pass-123' | chpasswd
    usermod -p '*' sshmadmin 2>/dev/null; usermod -p '*' outsider 2>/dev/null
    printf 'sshmadmin ALL=(ALL) NOPASSWD: ALL\n' >/etc/sudoers.d/sshm-test-admin; chmod 0440 /etc/sudoers.d/sshm-test-admin

    # Keys: administrator bootstrap key, tunnel user key, outsider key.
    [[ -f "$LAB/admin_key" ]] || ssh-keygen -q -t ed25519 -N '' -f "$LAB/admin_key"
    [[ -f "$LAB/tuser_key" ]] || ssh-keygen -q -t ed25519 -N '' -f "$LAB/tuser_key"
    [[ -f "$LAB/out_key" ]] || ssh-keygen -q -t ed25519 -N '' -f "$LAB/out_key"
    local u k
    for u in sshmadmin tuser outsider root; do
        local h; h="$(getent passwd "$u" | cut -d: -f6)"; mkdir -p "$h/.ssh"
        case "$u" in sshmadmin|root) k="$LAB/admin_key.pub" ;; tuser) k="$LAB/tuser_key.pub" ;; outsider) k="$LAB/out_key.pub" ;; esac
        cp "$k" "$h/.ssh/authorized_keys"
        chown -R "$u:$(id -gn "$u")" "$h/.ssh"; chmod 700 "$h/.ssh"; chmod 600 "$h/.ssh/authorized_keys"
    done

    # Administrative sshd of foreign #1 (port 22) and foreign #2 (port 2200).
    [[ -f "$LAB/f1_hostkey" ]] || ssh-keygen -q -t ed25519 -N '' -f "$LAB/f1_hostkey"
    [[ -f "$LAB/f2_hostkey" ]] || ssh-keygen -q -t ed25519 -N '' -f "$LAB/f2_hostkey"
    mkdir -p /run/sshd; chmod 0755 /run/sshd
    mk_sshd_cfg "$LAB/f1_admin.conf" 22 "$LAB/f1_hostkey" "$LAB/f1_admin.pid" "PermitRootLogin prohibit-password"
    ip netns exec sm-foreign /usr/sbin/sshd -f "$LAB/f1_admin.conf" -E "$LAB/f1_admin.log"
    mk_sshd_cfg "$LAB/f2_admin.conf" 2200 "$LAB/f2_hostkey" "$LAB/f2_admin.pid" "PermitRootLogin prohibit-password"
    # foreign2 gets private copies of the endpoint paths (mount namespace).
    mkdir -p "$LAB/f2/etc" "$LAB/f2/var" "$LAB/f2/sbin" "$LAB/f2/run" /etc/sshm-endpoint /var/lib/sshm-endpoint
    ip netns exec sm-foreign2 unshare -m --propagation private bash -c "
        mount --bind '$LAB/f2/etc' /etc/sshm-endpoint
        mount --bind '$LAB/f2/var' /var/lib/sshm-endpoint
        mount --bind '$LAB/f2/sbin' /usr/local/sbin
        mount -t tmpfs tmpfs /run && mkdir -p -m 0755 /run/sshd
        exec /usr/sbin/sshd -f '$LAB/f2_admin.conf' -E '$LAB/f2_admin.log'"
    # Web server (two addresses: used to simulate DNS changes).
    mkdir -p "$LAB/www"; echo "hello-from-web" >"$LAB/www/index.html"
    ip netns exec sm-web python3 -m http.server 80 --bind 0.0.0.0 --directory "$LAB/www" >/dev/null 2>&1 &
    echo $! >"$LAB/web.pid"
    # Name resolution for the controller namespace (simulated DNS).
    mkdir -p /etc/netns/sm-iran
    printf '127.0.0.1 localhost\n10.10.4.2 web.example.test\n10.10.2.2 f1.example.test\n' >/etc/netns/sm-iran/hosts
    sleep 0.5
}

case "${1:-}" in up) up ;; down) down ;; *) echo "usage: $0 up|down"; exit 2 ;; esac
