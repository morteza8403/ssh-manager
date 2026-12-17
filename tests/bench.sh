#!/bin/bash
# =============================================================================
# tests/bench.sh - reproducible micro-benchmarks in the namespace lab.
# Measures: NAT forwarding throughput/latency vs. plain routing, SSH tunnel
# throughput through the dedicated sshd, reconcile run cost, idle footprint.
# Results depend on the host CPU; compare the relative numbers.
# =============================================================================
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAB=/tmp/sshm-lab; export SSHM_LAB="$LAB"
ENVS="SSHM_ETC=$LAB/ctl/etc SSHM_VAR=$LAB/ctl/var SSHM_RUN=$LAB/ctl/run SSHM_LIB=$LAB/ctl/lib SSHM_BIN=$LAB/ctl/bin/ssh-manager SSHM_UNIT_DIR=$LAB/ctl/units SSHM_NO_SYSTEMD=1 SSHM_TEST=1 NO_COLOR=1 SSHM_AUDIT=0"
I()  { ip netns exec sm-iran env $ENVS "$@"; }
SM() { I "$LAB/ctl/bin/ssh-manager" "$@"; }
for t in iperf3 python3; do command -v $t >/dev/null || { echo "missing $t"; exit 2; }; done

bash "$REPO/tests/topology.sh" up >/dev/null
rm -rf "$LAB/ctl"
fp="$(ssh-keygen -lf "$LAB/f1_hostkey.pub" | awk '{print $2}')"
I SSHM_ASSUME_YES=1 bash "$REPO/install.sh" --yes --no-deps --port 5566 --endpoint-host 10.10.2.2 --tunnel-port 8443 \
    --admin-port 22 --user sshmadmin --boot-key "$LAB/admin_key" --fingerprint "$fp" --allow-private-dest >/dev/null 2>&1 || { echo install failed; exit 1; }
SM tunnel add perf --port 6201 --dest 10.10.4.2 --dest-port 5201 >/dev/null 2>&1
SM tunnel add lat --port 6080 --dest 10.10.4.2 --dest-port 7070 >/dev/null 2>&1
ip netns exec sm-web python3 -c '
import socket
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(("0.0.0.0",7070)); s.listen(4096)
while True:
    c,_=s.accept(); c.close()' & echo $! >"$LAB/acc.pid"
ip netns exec sm-web iperf3 -s -D -p 5201 --pidfile "$LAB/iperf.pid"
sleep 0.5

iperf() {   # iperf HOST PORT -> Gbit/s
    ip netns exec sm-client iperf3 -c "$1" -p "$2" -t 5 -J 2>/dev/null \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print("%.2f" % (d["end"]["sum_received"]["bits_per_second"]/1e9))'
}
connect_lat() {   # connect_lat HOST PORT N -> "avg p99" ms
    ip netns exec sm-client python3 - "$1" "$2" "$3" <<'PY'
import socket,sys,time
h,p,n=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]); r=[]
for _ in range(n):
    t=time.perf_counter(); s=socket.create_connection((h,p),3); r.append((time.perf_counter()-t)*1000); s.close()
r.sort(); print("%.3f %.3f" % (sum(r)/len(r), r[int(len(r)*0.99)-1]))
PY
}

echo "## Kernel NAT forwarding (client -> Iran -> web), iperf3 TCP 5s, single stream"
d1="$(iperf 10.10.4.2 5201)"; n1="$(iperf 10.10.1.1 6201)"
d2="$(iperf 10.10.4.2 5201)"; n2="$(iperf 10.10.1.1 6201)"
echo "| path | run 1 Gbit/s | run 2 Gbit/s |"
echo "|---|---|---|"
echo "| plain routing (no NAT) | $d1 | $d2 |"
echo "| SSH Manager DNAT+MASQUERADE | $n1 | $n2 |"
echo
echo "## TCP connection establishment (500 connects)"
read -r da dp < <(connect_lat 10.10.4.2 7070 500)
read -r na np < <(connect_lat 10.10.1.1 6080 500)
echo "| path | avg ms | p99 ms |"
echo "|---|---|---|"
echo "| plain routing | $da | $dp |"
echo "| DNAT path | $na | $np |"
echo
echo "## SSH tunnel through dedicated endpoint sshd (client -L -> Iran NAT -> sshd -> web)"
ip netns exec sm-client bash -c "ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -i $LAB/tuser_key -o LogLevel=ERROR -p 5566 -N -L 15201:10.10.4.2:5201 tuser@10.10.1.1 & echo \$! >$LAB/sshL.pid"
sleep 1.5
s1="$(iperf 127.0.0.1 15201)"
pid="$(cat /run/sshm-tunnel.pid 2>/dev/null)"
rss="$(ps -o rss= -p "$pid" --ppid "$pid" 2>/dev/null | awk '{s+=$1} END{print s}')"
echo "| measure | value |"
echo "|---|---|"
echo "| throughput over SSH (encryption-bound) | $s1 Gbit/s |"
echo "| dedicated sshd RSS with 1 active tunnel session (listener + session procs) | $((rss/1024)) MiB |"
kill "$(cat "$LAB/sshL.pid")" 2>/dev/null; sleep 0.5
rss0="$(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ')"
echo "| dedicated sshd RSS idle (listener only) | $((rss0/1024)) MiB |"
echo
echo "## Controller cost"
for i in 1 2 3; do SM reconcile >/dev/null 2>&1; done
I /usr/bin/time -f '%e %M %U %S' "$LAB/ctl/bin/ssh-manager" reconcile 2>"$LAB/time.txt" >/dev/null
read -r wall rssk ut st <"$LAB/time.txt"
echo "| measure | value |"
echo "|---|---|"
echo "| reconcile run, no change (wall) | ${wall}s |"
echo "| reconcile run CPU (user+sys) | $(awk -v a="$ut" -v b="$st" 'BEGIN{printf "%.2f", a+b}')s |"
echo "| reconcile peak RSS | $((rssk/1024)) MiB |"
I /usr/bin/time -f '%e' "$LAB/ctl/bin/ssh-manager" reconcile --force-dns 2>"$LAB/time2.txt" >/dev/null
echo "| reconcile with forced DNS + rule check | $(cat "$LAB/time2.txt")s |"
I /usr/bin/time -f '%e' "$LAB/ctl/bin/ssh-manager" endpoint status foreign1 2>"$LAB/time3.txt" >/dev/null
echo "| remote status (new management SSH connection) | $(tail -n1 "$LAB/time3.txt")s |"
echo "| resident processes when idle | $(pgrep -fc "$LAB/ctl/(lib|bin)" || true) |"
echo "| installed size (controller code) | $(du -sh "$LAB/ctl/lib" | cut -f1) |"
echo "| configuration + state on disk | $(du -sch "$LAB/ctl/etc" "$LAB/ctl/var" | tail -n1 | cut -f1) |"
echo "| NAT rules per tunnel (nftables) | 4 (prerouting, output, postrouting, forward) |"

kill "$(cat "$LAB/iperf.pid")" "$(cat "$LAB/acc.pid")" 2>/dev/null
SM uninstall --yes --purge-endpoints --no-archive >/dev/null 2>&1
bash "$REPO/tests/topology.sh" down
echo; echo "CPU: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs) ($(nproc) vCPU), kernel $(uname -r)"
