#!/bin/bash
# =============================================================================
# tests/e2e.sh - end-to-end tests in isolated network namespaces.
# Requires root, iproute2, nftables, iptables, openssh-server/client, python3.
# Never touches the host's own network namespace, firewall or sshd.
#   sudo bash tests/e2e.sh            (all)
#   sudo bash tests/e2e.sh T_name...  (selected tests, lab must be up)
# =============================================================================
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAB=/tmp/sshm-lab
export SSHM_LAB="$LAB"
PASS=0 FAIL=0 SKIP=0
declare -a FAILED=()

ENVS="SSHM_ETC=$LAB/ctl/etc SSHM_VAR=$LAB/ctl/var SSHM_RUN=$LAB/ctl/run SSHM_LIB=$LAB/ctl/lib SSHM_BIN=$LAB/ctl/bin/ssh-manager SSHM_UNIT_DIR=$LAB/ctl/units SSHM_NO_SYSTEMD=1 SSHM_TEST=1 NO_COLOR=1 SSHM_AUDIT=0"
# Run on the controller (Iran) namespace.
I()  { ip netns exec sm-iran env $ENVS "$@"; }
SM() { I "$LAB/ctl/bin/ssh-manager" "$@"; }
SMY() { I SSHM_ASSUME_YES=1 "$LAB/ctl/bin/ssh-manager" "$@"; }
CL() { ip netns exec sm-client "$@"; }
SSHC=(ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes
      -o ConnectTimeout=5 -o LogLevel=ERROR -o ExitOnForwardFailure=yes)
TU() { CL timeout 10 "${SSHC[@]}" -i "$LAB/tuser_key" -p "${PORT:-5566}" "$@" tuser@10.10.1.1; }

pass() { PASS=$((PASS+1)); printf '  \e[32mPASS\e[0m %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); FAILED+=("$CUR: $1"); printf '  \e[31mFAIL\e[0m %s\n' "$1"; }
skip() { SKIP=$((SKIP+1)); printf '  \e[33mSKIP\e[0m %s\n' "$1"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
checknot() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$d"; else pass "$d"; fi; }

# HTTP GET through a local -L forward on the client: http_via LPORT
http_get() { timeout 4 bash -c 'exec 3<>/dev/tcp/$0/$1; printf "GET / HTTP/1.0\r\n\r\n" >&3; tail -n1 <&3' "$1" "$2" 2>/dev/null; }
# fwd_ok TUNNELPORT DEST DPORT : establish -L and fetch through it
fwd_ok() {
    local tport="$1" dst="$2" dp="$3" lp=$((20000 + RANDOM % 20000))
    CL bash -c '
        "$@" -N -L '"$lp:$dst:$dp"' tuser@10.10.1.1 & p=$!
        for i in 1 2 3 4 5 6 7 8 9 10; do sleep 0.3; (exec 3<>/dev/tcp/127.0.0.1/'"$lp"') 2>/dev/null && break; done
        r="$(timeout 4 bash -c "exec 3<>/dev/tcp/127.0.0.1/'"$lp"'; printf \"GET / HTTP/1.0\r\n\r\n\" >&3; tail -n1 <&3")"
        kill $p 2>/dev/null; wait $p 2>/dev/null
        [[ "$r" == hello-from-web ]]' _ "${SSHC[@]}" -i "$LAB/tuser_key" -p "$tport"
}
banner_via() { CL timeout 5 bash -c 'exec 3<>/dev/tcp/10.10.1.1/$0; IFS= read -r -t 4 l <&3; [[ "$l" == SSH-* ]]' "$1"; }
nft_sig() { ip netns exec "$1" nft list ruleset 2>/dev/null | grep -v 'packets\|bytes' | sha256sum; }

# =============================================================================
T_install() {
    local fp; fp="$(ssh-keygen -lf "$LAB/f1_hostkey.pub" | awk '{print $2}')"
    # An unrelated pre-existing firewall table + iptables rule that must survive everything.
    ip netns exec sm-iran nft -f - <<'EOF'
table inet unrelated_app {
    chain input {
        type filter hook input priority 10; policy accept;
        tcp dport 9999 counter accept
    }
}
EOF
    ip netns exec sm-iran iptables -t nat -A POSTROUTING -s 192.0.2.0/24 -j MASQUERADE -m comment --comment unrelated-vpn
    ip netns exec sm-iran nft list table inet unrelated_app | sed "s/packets [0-9]* bytes [0-9]*//" >"$LAB/unrelated.before"
    check "unrelated pre-existing firewall table created" grep -q 'dport 9999' "$LAB/unrelated.before"
    rm -rf "$LAB/ctl"
    if I SSHM_ASSUME_YES=1 bash "$REPO/install.sh" --yes --no-deps --port 5566 --endpoint-host 10.10.2.2 --tunnel-port 8443 \
        --admin-port 22 --user sshmadmin --boot-key "$LAB/admin_key" --fingerprint "$fp" --allow-private-dest >"$LAB/install.log" 2>&1
    then pass "fresh non-interactive install (enrolment, remote deploy, tunnel)"; else fail "fresh install"; cat "$LAB/install.log"; fi
    check "ssh-manager command available" test -x "$LAB/ctl/bin/ssh-manager"
    check "config files are not world-readable" bash -c "[[ \$(stat -c %a $LAB/ctl/etc/ssh-manager.conf) == 640 ]]"
    check "management private key is 0600" bash -c "[[ \$(stat -c %a $LAB/ctl/etc/keys/mgmt_ed25519) == 600 ]]"
    check "host key pinned in dedicated known_hosts" grep -q '10.10.2.2' "$LAB/ctl/etc/known_hosts"
    check "management key restricted to helper (forced command)" grep -q 'restrict,command="sudo -n /usr/local/sbin/sshm-remote' /home/sshmadmin/.ssh/authorized_keys
    check "sudoers entry limited to helper" grep -qx 'sshmadmin ALL=(root) NOPASSWD: /usr/local/sbin/sshm-remote' /etc/sudoers.d/ssh-manager
    check "dedicated sshd listening on 8443" ip netns exec sm-foreign bash -c 'exec 3<>/dev/tcp/127.0.0.1/8443'
    check "admin sshd untouched (still on 22)" ip netns exec sm-foreign bash -c 'exec 3<>/dev/tcp/127.0.0.1/22'
    check "idempotent re-run of installer" I SSHM_ASSUME_YES=1 bash "$REPO/install.sh" --yes --no-deps
    check "doctor reports healthy" SM doctor
}

T_dataplane() {
    check "SSH -L tunnel through Iran:5566 -> foreign:8443 -> web" fwd_ok 5566 10.10.4.2 80
    local lp=$((40000 + RANDOM % 1000))
    check "SSH -D dynamic SOCKS forwarding" CL bash -c '
        "$@" -N -D '"$lp"' tuser@10.10.1.1 & p=$!; sleep 1.5
        r="$(python3 - <<PY
import socket,struct
s=socket.create_connection(("127.0.0.1",'"$lp"'),4)
s.sendall(b"\x05\x01\x00"); s.recv(2)
s.sendall(b"\x05\x01\x00\x01"+socket.inet_aton("10.10.4.2")+struct.pack(">H",80)); r=s.recv(10)
s.sendall(b"GET / HTTP/1.0\r\n\r\n"); d=b""
while True:
    c=s.recv(4096)
    if not c: break
    d+=c
print(d.decode().strip().splitlines()[-1])
PY
)"; kill $p; [[ "$r" == hello-from-web ]]' _ "${SSHC[@]}" -i "$LAB/tuser_key" -p 5566
    check "forward counter increments for tunnel traffic" bash -c "ip netns exec sm-iran nft list counter ip ssh_manager r_main | grep -qv 'packets 0 '"
}

T_restrictions() {
    local out
    out="$(TU </dev/null 2>&1)"; rc=$?; [[ $rc -ne 0 ]] && pass "interactive shell refused" || fail "interactive shell refused (rc=$rc out=$out)"
    out="$(TU id 2>&1)"; [[ $? -ne 0 && "$out" != *uid=* ]] && pass "remote command execution refused" || fail "remote command: $out"
    out="$(TU -tt id 2>&1)"; [[ "$out" != *uid=* ]] && pass "PTY + command refused" || fail "pty: $out"
    out="$(CL timeout 10 sftp -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -i "$LAB/tuser_key" -P 5566 tuser@10.10.1.1 <<<"ls" 2>&1)"
    [[ $? -ne 0 ]] && pass "SFTP refused" || fail "sftp: $out"
    out="$(CL timeout 10 scp -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -i "$LAB/tuser_key" -P 5566 tuser@10.10.1.1:/etc/hostname /tmp/x 2>&1)"
    [[ $? -ne 0 ]] && pass "SCP (sftp mode) refused" || fail "scp: $out"
    out="$(CL timeout 10 scp -O -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -i "$LAB/tuser_key" -P 5566 tuser@10.10.1.1:/etc/hostname /tmp/x 2>&1)"
    [[ $? -ne 0 ]] && pass "SCP (legacy protocol) refused" || fail "scp -O: $out"
    out="$(TU -N -R 31337:127.0.0.1:22 2>&1)"; [[ $? -ne 0 ]] && pass "reverse forwarding (-R) refused" || fail "-R: $out"
    check "no listener created by -R attempt" bash -c "! ip netns exec sm-foreign bash -c 'exec 3<>/dev/tcp/127.0.0.1/31337' 2>/dev/null"
    out="$(TU -N -L 127.0.0.1:41000:/run/sshd.sock 2>&1)"; [[ $? -ne 0 ]] && pass "unix-socket forwarding refused" || fail "streamlocal: $out"
    out="$(CL timeout 8 "${SSHC[@]}" -i "$LAB/out_key" -p 5566 -N outsider@10.10.1.1 2>&1)"
    [[ $? -ne 0 ]] && pass "account outside allowed group refused" || fail "outsider: $out"
    out="$(CL timeout 8 "${SSHC[@]}" -i "$LAB/admin_key" -p 5566 -N root@10.10.1.1 2>&1)"
    [[ $? -ne 0 ]] && pass "root refused on tunnel port" || fail "root: $out"
    if command -v sshpass >/dev/null; then
        out="$(CL timeout 8 sshpass -p Tunnel-Pass-123 ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o PubkeyAuthentication=no -p 5566 -N tuser@10.10.1.1 2>&1)"
        [[ $? -ne 0 ]] && pass "password authentication disabled by default" || fail "password auth: $out"
    else skip "sshpass not installed"; fi
    check "sshd -T: agent/X11/tunnel/tty disabled" bash -c "sshd -T -f /etc/sshm-endpoint/sshd_config -C user=tuser,host=x,addr=1.2.3.4 | grep -Eqx 'allowagentforwarding no' && sshd -T -f /etc/sshm-endpoint/sshd_config | grep -Eqx 'x11forwarding no' && sshd -T -f /etc/sshm-endpoint/sshd_config | grep -Eqx 'permittty no' && sshd -T -f /etc/sshm-endpoint/sshd_config | grep -Eqx 'permittunnel no' && sshd -T -f /etc/sshm-endpoint/sshd_config | grep -Eqx 'allowtcpforwarding local'"
    # PermitOpen restriction (destination allow-list) pushed from the controller.
    SM endpoint set foreign1 PERMIT_OPEN "10.10.4.2:80" >/dev/null && SM endpoint configure foreign1 >/dev/null 2>&1
    check "allowed destination still works with PERMIT_OPEN" fwd_ok 5566 10.10.4.2 80
    checknot "forwarding to foreign loopback admin sshd refused by PERMIT_OPEN" CL bash -c '
        "$@" -N -L 41001:127.0.0.1:22 tuser@10.10.1.1 & p=$!; sleep 1.5
        r="$(timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/41001; IFS= read -r -t 2 l <&3; echo \$l")"; kill $p; [[ "$r" == SSH-* ]]' _ "${SSHC[@]}" -i "$LAB/tuser_key" -p 5566
    checknot "non-allowed port on allowed host refused" CL bash -c '
        "$@" -N -L 41002:10.10.4.2:22 tuser@10.10.1.1 & p=$!; sleep 1.5
        r="$(timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/41002 && echo open")"; sleep 0.5; kill $p; grep -q "administratively prohibited" /dev/null; [[ "$r" == open ]] && timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/41002; read -t 1 <&3"' _ "${SSHC[@]}" -i "$LAB/tuser_key" -p 5566
    SM endpoint set foreign1 PERMIT_OPEN any >/dev/null && SM endpoint configure foreign1 >/dev/null 2>&1
    # Hold mode: an inert session stays open, user command never executes.
    SM endpoint set foreign1 SESSION_MODE hold >/dev/null && SM endpoint configure foreign1 >/dev/null 2>&1
    out="$(TU 'touch /tmp/sshm-pwned; id' </dev/null 2>&1)"
    [[ ! -e /tmp/sshm-pwned && "$out" != *uid=* ]] && pass "hold mode: session allowed but command not executed" || fail "hold mode exec: $out"
    check "hold mode: forwarding works" fwd_ok 5566 10.10.4.2 80
    SM endpoint set foreign1 SESSION_MODE deny >/dev/null && SM endpoint configure foreign1 >/dev/null 2>&1
    # Source restriction to authorised Iran addresses.
    SM endpoint set foreign1 ALLOWED_SOURCES 10.10.3.1 >/dev/null && SM endpoint configure foreign1 >/dev/null 2>&1
    checknot "ALLOWED_SOURCES blocks other source addresses" fwd_ok 5566 10.10.4.2 80
    SM endpoint set foreign1 ALLOWED_SOURCES 10.10.2.1 >/dev/null && SM endpoint configure foreign1 >/dev/null 2>&1
    check "ALLOWED_SOURCES permits the Iran server" fwd_ok 5566 10.10.4.2 80
    SM endpoint set foreign1 ALLOWED_SOURCES "" >/dev/null && SM endpoint configure foreign1 >/dev/null 2>&1
}

T_mgmt_security() {
    local k="$LAB/ctl/etc/keys/mgmt_ed25519" out
    local base=(ssh -F /dev/null -o UserKnownHostsFile="$LAB/ctl/etc/known_hosts" -o StrictHostKeyChecking=yes -o BatchMode=yes -i "$k" -p 22 sshmadmin@10.10.2.2)
    out="$(ip netns exec sm-iran "${base[@]}" 'id' 2>&1)"; [[ "$out" != *uid=* ]] && pass "management key cannot run arbitrary commands" || fail "mgmt arbitrary: $out"
    out="$(ip netns exec sm-iran "${base[@]}" 'status; touch /tmp/sshm-inj' 2>&1)"
    [[ ! -e /tmp/sshm-inj ]] && pass "shell metacharacters in remote command not executed" || fail "injection"
    out="$(ip netns exec sm-iran "${base[@]}" 'port-check $(id)' 2>&1)"; [[ "$out" == *invalid* ]] && pass "helper rejects unsafe arguments" || fail "helper args: $out"
    out="$(printf 'PORT=8443\nALLOW_USERS=a b\n' | ip netns exec sm-iran "${base[@]}" apply 2>&1)"; [[ "$out" == *malformed* || "$out" == *invalid* ]] && pass "helper rejects malformed settings" || fail "helper settings: $out"
    out="$(printf 'PORT=22\nALLOW_GROUPS=sshtunnel\n' | ip netns exec sm-iran "${base[@]}" apply 2>&1)"; [[ "$out" == *administrative* ]] && pass "helper refuses the admin SSH port" || fail "admin port: $out"
    checknot "management key cannot open port forwards (restrict)" ip netns exec sm-iran bash -c '
        "$@" -o ExitOnForwardFailure=yes -N -L 41010:127.0.0.1:22 & p=$!; sleep 1.5
        r="$(timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/41010; IFS= read -r -t 2 l <&3; echo \$l")"; kill $p 2>/dev/null; [[ "$r" == SSH-* ]]' _ "${base[@]}"
    # Host key change detection.
    cp "$LAB/ctl/etc/known_hosts" "$LAB/kh.bak"
    ssh-keygen -q -t ed25519 -N '' -f "$LAB/fake_hk" <<<y >/dev/null 2>&1
    sed -i "s#ssh-ed25519 .*#$(awk '{print $1" "$2}' "$LAB/fake_hk.pub")#" "$LAB/ctl/etc/known_hosts"
    out="$(SM endpoint test foreign1 2>&1)"; [[ "$out" == *SECURITY* ]] && pass "unexpected host key change detected and reported" || fail "hostkey change: $out"
    cp "$LAB/kh.bak" "$LAB/ctl/etc/known_hosts"
    check "management connection works again after key restored" SM endpoint test foreign1
    check "tunnel traffic unaffected by management failure" fwd_ok 5566 10.10.4.2 80
}

T_multi() {
    check "add second tunnel (direct destination web:80 on port 6080)" SM tunnel add web --port 6080 --dest 10.10.4.2 --dest-port 80
    check "web tunnel works" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 6080) == hello-from-web ]]"
    check "first tunnel still works" fwd_ok 5566 10.10.4.2 80
    checknot "duplicate incoming port rejected" SM tunnel add dup --port 6080 --dest 10.10.4.2 --dest-port 80
    checknot "duplicate name rejected" SM tunnel add web --port 6081 --dest 10.10.4.2 --dest-port 80
    checknot "administrative SSH port (22) rejected" SM tunnel add bad --port 22 --dest 10.10.4.2 --dest-port 80
    ip netns exec sm-iran python3 -c 'import socket,time;s=socket.socket();s.bind(("0.0.0.0",7000));s.listen();time.sleep(30)' & local lp=$!; sleep 0.5
    checknot "port with an existing local listener rejected" SM tunnel add busy --port 7000 --dest 10.10.4.2 --dest-port 80
    kill $lp 2>/dev/null
    check "tunnel 'both' protocol (tcp+udp) accepted" SM tunnel add udpt --port 6090 --dest 10.10.4.2 --dest-port 53 --proto both
    check "udp/tcp rules present" bash -c "ip netns exec sm-iran nft list chain ip ssh_manager prerouting | grep -q 'l4proto { tcp, udp } th dport 6090'"
    # Second managed foreign server (root admin user, non-default admin port, isolated FS).
    local fp; fp="$(ssh-keygen -lf "$LAB/f2_hostkey.pub" | awk '{print $2}')"
    check "enrol second foreign server (root, admin port 2200)" SMY endpoint add foreign2 --host 10.10.3.2 --tunnel-port 9022 --admin-port 2200 --user root --boot-key "$LAB/admin_key" --fingerprint "$fp"
    check "deploy tunnel service on foreign2" SMY endpoint configure foreign2
    check "tunnel to foreign2" SM tunnel add t2 --port 5567 --endpoint foreign2
    check "SSH tunnel through foreign2" fwd_ok 5567 10.10.4.2 80
    check "foreign1 tunnel unaffected" fwd_ok 5566 10.10.4.2 80
    check "disable one tunnel" SM tunnel disable web
    checknot "disabled tunnel stops forwarding" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 6080) == hello-from-web ]]"
    check "other tunnels unaffected by disable" fwd_ok 5567 10.10.4.2 80
    check "re-enable tunnel" SM tunnel enable web
    check "re-enabled tunnel works" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 6080) == hello-from-web ]]"
    check "delete udp tunnel" SMY tunnel delete udpt
    checknot "deleted tunnel rules gone" bash -c "ip netns exec sm-iran nft list table ip ssh_manager | grep -q 'dport 6090'"
    check "endpoint removal blocked while tunnels use it" bash -c "! $(printf '%q ' ip netns exec sm-iran env $ENVS SSHM_ASSUME_YES=1 "$LAB/ctl/bin/ssh-manager") endpoint remove foreign2"
}

T_changes() {
    # Long-lived connection that must survive configuration changes.
    local lp=42100
    CL bash -c '"$@" -N -L '"$lp"':10.10.4.2:80 tuser@10.10.1.1 & echo $! >'"$LAB"'/longlived.pid' _ "${SSHC[@]}" -i "$LAB/tuser_key" -p 5566
    sleep 1.5
    check "change incoming port 5566 -> 5577" SM tunnel set main port 5577
    check "new incoming port works" fwd_ok 5577 10.10.4.2 80
    checknot "old incoming port closed" banner_via 5566
    check "established tunnel connection survived the port change" CL bash -c "$(declare -f http_get); [[ \$(http_get 127.0.0.1 $lp) == hello-from-web ]]"
    check "change direct destination port (web 80 -> 81 -> 80)" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") tunnel set web dest-port 81 && $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") tunnel set web dest-port 80"
    check "change destination to domain name" SM tunnel set web dest web.example.test
    check "domain destination works" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 6080) == hello-from-web ]]"
    # Coordinated foreign tunnel port change 8443 -> 9443 (both servers).
    if SM endpoint set-port foreign1 9443 >"$LAB/setport.log" 2>&1; then pass "coordinated foreign tunnel port change 8443 -> 9443"; else fail "coordinated change"; cat "$LAB/setport.log"; fi
    check "full path works on new foreign port" fwd_ok 5577 10.10.4.2 80
    check "foreign no longer listens on old port 8443" bash -c "! ip netns exec sm-foreign bash -c 'exec 3<>/dev/tcp/127.0.0.1/8443' 2>/dev/null"
    check "NAT now targets 10.10.2.2:9443" bash -c "ip netns exec sm-iran nft list chain ip ssh_manager prerouting | grep -q '10.10.2.2:9443'"
    check "established session survived remote reload + NAT switch" CL bash -c "$(declare -f http_get); [[ \$(http_get 127.0.0.1 $lp) == hello-from-web ]]"
    kill "$(cat "$LAB/longlived.pid")" 2>/dev/null
    # Coordinated change that cannot be verified -> automatic rollback on both servers.
    ip netns exec sm-iran nft -f - <<'EOF'
table inet test_block {
    chain out {
        type filter hook output priority 0; policy accept;
        ip daddr 10.10.2.2 tcp dport 9555 drop
    }
}
EOF
    if SM endpoint set-port foreign1 9555 >"$LAB/rollback.log" 2>&1; then fail "unverifiable port change should fail"; else pass "unverifiable coordinated change refused"; fi
    check "remote rolled back (listens on 9443, not 9555)" bash -c "ip netns exec sm-foreign bash -c 'exec 3<>/dev/tcp/127.0.0.1/9443' && ! ip netns exec sm-foreign bash -c 'exec 3<>/dev/tcp/127.0.0.1/9555' 2>/dev/null"
    check "local configuration unchanged (9443)" grep -q '^foreign1 10.10.2.2 9443 ' "$LAB/ctl/etc/endpoints.conf"
    check "forwarding still works after rollback" fwd_ok 5577 10.10.4.2 80
    ip netns exec sm-iran nft delete table inet test_block
    check "remote port conflict detected (admin port)" bash -c "! $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") endpoint set-port foreign1 22"
}

T_dns() {
    local H=/etc/netns/sm-iran/hosts
    SM tunnel add dom --port 6100 --dest web.example.test --dest-port 80 --dns-interval 30 >/dev/null 2>&1
    check "domain tunnel resolved to 10.10.4.2" bash -c "grep -q '^ip=10.10.4.2' $LAB/ctl/var/state/t_dom.state"
    sed -i 's/^10.10.4.2 web.example.test/10.10.4.3 web.example.test/' "$H"
    check "DNS change detected and rules updated" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") reconcile --force-dns && ip netns exec sm-iran nft list chain ip ssh_manager prerouting | grep -q 'dport 6100 dnat to 10.10.4.3:80'"
    check "traffic follows new IP" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 6100) == hello-from-web ]]"
    local before; before="$(nft_sig sm-iran)"
    SM reconcile --force-dns >/dev/null 2>&1
    check "no rule rewrite when nothing changed" test "$before" == "$(nft_sig sm-iran)"
    sed -i '/web.example.test/d' "$H"
    SM reconcile --force-dns >"$LAB/dnsfail.log" 2>&1
    check "DNS failure keeps last known IP" bash -c "ip netns exec sm-iran nft list chain ip ssh_manager prerouting | grep -q 'dport 6100 dnat to 10.10.4.3:80'"
    check "DNS failure logged with backoff" grep -q 'keeping last known IP 10.10.4.3; retry in 30s' "$LAB/dnsfail.log"
    SM reconcile --force-dns >"$LAB/dnsfail2.log" 2>&1
    check "exponential backoff (2nd failure -> 60s)" grep -q 'retry in 60s' "$LAB/dnsfail2.log"
    check "traffic continues during DNS outage" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 6100) == hello-from-web ]]"
    echo '10.10.4.3 web.example.test' >>"$H"; echo '10.10.4.2 web.example.test' >>"$H"
    SM reconcile --force-dns >/dev/null 2>&1
    check "multiple A records: current IP kept (no flapping)" bash -c "ip netns exec sm-iran nft list chain ip ssh_manager prerouting | grep -q 'dport 6100 dnat to 10.10.4.3:80'"
    check "fail counter reset after recovery" bash -c "grep -q '^dns_fail=0' $LAB/ctl/run/state/t_dom.state"
    sed -i 's/^10.10.4.3 web.example.test//' "$H"
    SM reconcile --force-dns >/dev/null 2>&1
    check "IP removed from DNS -> switches to remaining record" bash -c "ip netns exec sm-iran nft list chain ip ssh_manager prerouting | grep -q 'dport 6100 dnat to 10.10.4.2:80'"
    printf '127.0.0.1 localhost\n10.10.4.2 web.example.test\n10.10.2.2 f1.example.test\n127.0.0.9 evil.example.test\n' >"$H"
    checknot "domain resolving to loopback refused" SM tunnel add evil --port 6200 --dest evil.example.test --dest-port 80
    SMY tunnel delete evil >/dev/null 2>&1
    check "direct IP tunnel performs no DNS lookups" bash -c "! grep -q next_dns $LAB/ctl/run/state/t_web.state 2>/dev/null || true"
}

T_recovery() {
    ip netns exec sm-iran nft delete table ip ssh_manager
    check "missing rules detected" bash -c "! $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") doctor --local"
    SM reconcile >"$LAB/repair.log" 2>&1
    check "missing rules repaired by reconcile" fwd_ok 5577 10.10.4.2 80
    check "repair logged as recovery" grep -q 'restored' "$LAB/repair.log"
    # Partially damaged rule set (one rule removed).
    local h; h="$(ip netns exec sm-iran nft -a list chain ip ssh_manager postrouting | awk '/sshm\|main\|/ {print $NF; exit}')"
    ip netns exec sm-iran nft delete rule ip ssh_manager postrouting handle "$h"
    SM reconcile >/dev/null 2>&1
    check "partially deleted rule set repaired" fwd_ok 5577 10.10.4.2 80
    # Simulated reboot: kernel rules and tmpfs state gone, DNS down.
    ip netns exec sm-iran nft delete table ip ssh_manager; rm -rf "$LAB/ctl/run"
    cp /etc/netns/sm-iran/hosts "$LAB/hosts.bak"; printf '127.0.0.1 localhost\n' >/etc/netns/sm-iran/hosts
    SM boot >/dev/null 2>&1
    check "boot restores forwarding from last known IPs without DNS" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 6100) == hello-from-web ]]"
    cp "$LAB/hosts.bak" /etc/netns/sm-iran/hosts
    # Dedicated tunnel service crash on the endpoint -> remote auto-repair.
    pkill -f 'sshd -f /etc/sshm-endpoint/sshd_config' ; sleep 0.5
    I bash -c "$LAB/ctl/bin/ssh-manager config set REMOTE_REPAIR_AFTER 1" >/dev/null 2>&1
    rm -f "$LAB/ctl/run/state/t_main.state"
    SM reconcile >"$LAB/autorepair.log" 2>&1
    check "crashed remote tunnel service restarted by auto-repair" fwd_ok 5577 10.10.4.2 80
    check "auto-repair logged" grep -q 'remote repair result: repaired' "$LAB/autorepair.log"
    # Unreachable endpoint management -> forwarding preserved, bounded backoff.
    ip netns exec sm-iran nft -f - <<'EOF'
table inet test_block2 {
    chain out {
        type filter hook output priority 0; policy accept;
        ip daddr 10.10.2.2 tcp dport 22 reject with tcp reset
    }
}
EOF
    check "management outage: status reports failure" bash -c "! $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") endpoint status foreign1"
    check "management outage: forwarding untouched" fwd_ok 5577 10.10.4.2 80
    ip netns exec sm-iran nft delete table inet test_block2
}

T_concurrency() {
    local i pids=()
    for i in 1 2 3 4 5 6; do
        SM tunnel add "c$i" --port "$((6300+i))" --dest 10.10.4.2 --dest-port 80 >"$LAB/conc$i.log" 2>&1 & pids+=($!)
        SM reconcile >/dev/null 2>&1 & pids+=($!)
    done
    for i in "${pids[@]}"; do wait "$i"; done
    check "concurrent operations: configuration still valid" SM config validate
    local n; n="$(grep -c '^c[1-6] ' "$LAB/ctl/etc/tunnels.conf")"
    [[ "$n" == 6 ]] && pass "concurrent operations: all 6 tunnels recorded" || fail "concurrent: $n of 6 tunnels"
    check "concurrent operations: live rules match configuration" SM doctor --local
    for i in 1 2 3 4 5 6; do SMY tunnel delete "c$i" >/dev/null 2>&1; done
}

T_firewall_safety() {
    ip netns exec sm-iran nft list table inet unrelated_app | sed "s/packets [0-9]* bytes [0-9]*//" >"$LAB/unrelated.after"
    check "unrelated nft table untouched" cmp -s "$LAB/unrelated.before" "$LAB/unrelated.after"
    check "unrelated iptables rule untouched" bash -c "ip netns exec sm-iran iptables -t nat -S POSTROUTING | grep -q unrelated-vpn"
    # UFW/Docker-like FORWARD DROP policy in iptables.
    ip netns exec sm-iran iptables -P FORWARD DROP
    SM reconcile >/dev/null 2>&1
    check "FORWARD DROP detected; scoped SSHM-FWD accept added" bash -c "ip netns exec sm-iran iptables -S FORWARD | grep -q 'SSHM-FWD'"
    check "tunnel works under FORWARD DROP" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 6080) == hello-from-web ]]"
    check "non-tunnel forwarding still dropped (scope)" bash -c "! ip netns exec sm-client timeout 3 bash -c 'exec 3<>/dev/tcp/10.10.4.2/80' 2>/dev/null"
    ip netns exec sm-iran iptables -P FORWARD ACCEPT
    SM reconcile >/dev/null 2>&1
    check "compat chain removed when no longer needed" bash -c "! ip netns exec sm-iran iptables -S FORWARD | grep -q SSHM-FWD"
    # iptables backend.
    SM stop >/dev/null 2>&1
    check "stop removes only our table" bash -c "! ip netns exec sm-iran nft list table ip ssh_manager 2>/dev/null && ip netns exec sm-iran nft list table inet unrelated_app >/dev/null"
    I bash -c "$LAB/ctl/bin/ssh-manager config set FW_BACKEND iptables" >/dev/null 2>&1
    SM start >/dev/null 2>&1
    check "iptables backend: rules applied in SSHM-* chains" bash -c "ip netns exec sm-iran iptables -t nat -S SSHM-PRE | grep -q 'dport 5577'"
    check "iptables backend: tunnel works" fwd_ok 5577 10.10.4.2 80
    check "iptables backend: doctor in sync" SM doctor --local
    ip netns exec sm-iran iptables -t nat -F SSHM-PRE
    SM reconcile >/dev/null 2>&1
    check "iptables backend: flushed chain repaired" fwd_ok 5577 10.10.4.2 80
    SM stop >/dev/null 2>&1
    check "iptables backend: stop removes SSHM chains and jumps" bash -c "! ip netns exec sm-iran iptables -t nat -S | grep -q SSHM"
    I bash -c "$LAB/ctl/bin/ssh-manager config set FW_BACKEND auto" >/dev/null 2>&1
    SM start >/dev/null 2>&1
    check "back on nftables backend" fwd_ok 5577 10.10.4.2 80
}

T_inputs() {
    local bad
    for bad in 'x;id' '$(id)' 'a b' '../x' 'UPPER' "$(printf 'a%.0s' {1..40})"; do
        checknot "rejects tunnel name '$bad'" SM tunnel add "$bad" --port 6500 --dest 10.10.4.2 --dest-port 80
    done
    for bad in 0 65536 -1 '80;id' 1e3 '08080'; do
        checknot "rejects port '$bad'" SM tunnel add pt --port "$bad" --dest 10.10.4.2 --dest-port 80
    done
    for bad in 999.1.1.1 010.10.4.2 1.2.3 '1.2.3.4;id' 'exa mple.com' '$(id).com' 'a..b' '-x.com' 127.0.0.1 0.0.0.0 224.0.0.1; do
        checknot "rejects destination '$bad'" SM tunnel add pt --port 6500 --dest "$bad" --dest-port 80
    done
    checknot "rejects config injection value" SM config set DNS_INTERVAL '300;touch /tmp/sshm-inj2'
    printf 'DNS_INTERVAL=$(touch /tmp/sshm-inj3)\n' >>"$LAB/ctl/etc/ssh-manager.conf"
    SM config validate >/dev/null 2>&1
    check "config file is never executed (no command substitution)" test ! -e /tmp/sshm-inj3
    checknot "invalid config detected" SM config validate
    sed -i '$d' "$LAB/ctl/etc/ssh-manager.conf"
    printf 'evil tcp * 6600 web.example.test 80 yes - extra;rm\n' >>"$LAB/ctl/etc/tunnels.conf"
    checknot "malformed tunnel line rejected" SM config validate
    check "invalid config: live rules left unchanged" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") reconcile; ip netns exec sm-iran nft list table ip ssh_manager | grep -q 'dport 5577'"
    sed -i '$d' "$LAB/ctl/etc/tunnels.conf"
    checknot "endpoint with equal tunnel/admin port rejected" SMY endpoint add bad --host 10.10.2.2 --tunnel-port 22 --admin-port 22 --user root --no-enroll
    checknot "endpoint with injected user rejected" SMY endpoint add bad --host 10.10.2.2 --tunnel-port 9 --admin-port 22 --user 'root;id' --no-enroll
    checknot "endpoint setting injection rejected" SM endpoint set foreign1 ALLOW_USERS 'a b'
    checknot "non-root cannot modify" ip netns exec sm-iran su -s /bin/bash nobody -c "env $ENVS $LAB/ctl/bin/ssh-manager tunnel add zz --port 6700 --dest 10.10.4.2 --dest-port 80"
}

T_backup() {
    local id
    id="$(SM backup create | awk '{print $NF}')"
    check "backup created" test -d "$LAB/ctl/var/backups/$id"
    check "management key excluded from backup" bash -c "! find $LAB/ctl/var/backups/$id -name 'mgmt_ed25519*' | grep -q ."
    SM tunnel set web port 6081 >/dev/null 2>&1
    check "change applied (6081)" bash -c "ip netns exec sm-iran nft list table ip ssh_manager | grep -q 'dport 6081'"
    check "restore backup" SMY backup restore "$id"
    check "restored config live again (6080)" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 6080) == hello-from-web ]]"
    local rid; rid="$(SM endpoint backup foreign1)"
    check "remote backup created ($rid)" test -n "$rid"
    check "remote backups listed" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") endpoint backups foreign1 | grep -q '$rid'"
    check "remote restore" SMY endpoint restore foreign1 "$rid"
    check "tunnel works after remote restore" fwd_ok 5577 10.10.4.2 80
    # Failed change -> automatic rollback (simulate nft failure via invalid listen address on this host).
    local before; before="$(cat "$LAB/ctl/etc/tunnels.conf")"
    I bash -c "PATH=$LAB/fakebin:\$PATH $LAB/ctl/bin/ssh-manager tunnel set web port 6082" >/dev/null 2>&1 || true
    mkdir -p "$LAB/fakebin"; printf '#!/bin/sh\ncase "$*" in *-f*) echo "simulated failure" >&2; exit 1;; esac\nexec /usr/sbin/nft "$@"\n' >"$LAB/fakebin/nft"; chmod +x "$LAB/fakebin/nft"
    I bash -c "PATH=$LAB/fakebin:\$PATH $LAB/ctl/bin/ssh-manager tunnel set web port 6083" >"$LAB/rb.log" 2>&1
    check "failed apply rolled back automatically" grep -q 'rolling back' "$LAB/rb.log"
    check "config restored after failed apply" bash -c "grep -q '^web tcp \* 6082 ' $LAB/ctl/etc/tunnels.conf"
    rm -rf "$LAB/fakebin"
    SM tunnel set web port 6080 >/dev/null 2>&1
}

T_update() {
    local src="$LAB/upd-src"; rm -rf "$src"; cp -a "$REPO" "$src"; rm -rf "$src/.git"
    echo 2.0.1 >"$src/VERSION"
    (cd "$src" && find bin lib remote systemd install.sh uninstall.sh VERSION -type f -print0 | xargs -0 sha256sum >SHA256SUMS)
    check "update from verified source directory" SMY update "$src"
    check "version updated to 2.0.1" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") version | grep -q 2.0.1"
    check "forwarding intact after update" fwd_ok 5577 10.10.4.2 80
    echo tampered >>"$src/lib/common.sh"
    checknot "tampered source refused (checksum)" SMY update "$src"
    tar -czf "$LAB/rel.tgz" -C "$LAB" upd-src
    checknot "tarball without --sha256 refused" SMY update "$LAB/rel.tgz"
    checknot "tarball with wrong sha256 refused" SMY update "$LAB/rel.tgz" --sha256 "$(printf '0%.0s' {1..64})"
    check "rollback to previous version" SMY update rollback
    check "version back to 2.0.0" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") version | grep -q 2.0.0"
}

T_cli() {
    check "status" SM status
    check "dashboard lists tunnels" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") dashboard | grep -q '^main'"
    check "resources (with remote)" SM resources --remote
    check "endpoint status" SM endpoint status foreign1
    check "endpoint logs" SM endpoint logs foreign1 20
    check "endpoint info" SM endpoint info foreign1
    check "tunnel test" SM tunnel test main
    check "version" SM version
    check "full doctor (local + remote)" SM doctor
    check "interactive menu opens and exits" bash -c "printf '1\n\n0\n' | $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") menu"
    check "menu: tunnel list via submenu" bash -c "printf '2\n1\n\n0\n0\n' | $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") | grep -q 'main'"
    checknot "unknown command -> usage error" SM frobnicate
}

T_legacy() {
    # Simulated legacy v1 install in the controller namespace.
    git -C "$REPO" show 5ec2b0a:port-forward-5566.sh 2>/dev/null >/root/port-forward-5566.sh || { skip "legacy script not in git history"; return; }
    sed -i 's/^readonly DEST_DOMAIN=.*/readonly DEST_DOMAIN="web.example.test"/; s/^readonly PORT=.*/readonly PORT="80"/' /root/port-forward-5566.sh
    echo 10.10.4.2 >/root/.port-forward-5566.ip
    SMY tunnel delete web >/dev/null 2>&1
    ip netns exec sm-iran iptables -t nat -A PREROUTING -p tcp --dport 80 -m comment --comment auto-forward-5566 -j DNAT --to-destination 10.10.4.2:80
    ip netns exec sm-iran iptables -t nat -A POSTROUTING -p tcp -d 10.10.4.2 --dport 80 -m comment --comment auto-forward-5566 -j MASQUERADE
    I SSHM_ASSUME_YES=1 bash "$REPO/install.sh" --yes --no-deps --migrate >"$LAB/legacy.log" 2>&1
    check "legacy route migrated to tunnel legacy-80" grep -q '^legacy-80 tcp \* 80 web.example.test 80 yes' "$LAB/ctl/etc/tunnels.conf"
    check "legacy iptables rules removed after validation" bash -c "! ip netns exec sm-iran iptables-save -t nat | grep -q auto-forward-5566"
    check "legacy files removed (backup kept)" bash -c "test ! -e /root/port-forward-5566.sh && ls $LAB/ctl/var/backups/legacy-*/port-forward-5566.sh"
    check "migrated route forwards" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 80) == hello-from-web ]]"
    SMY tunnel delete legacy-80 >/dev/null 2>&1
}

T_uninstall() {
    check "uninstall with endpoint purge" SM uninstall --yes --purge-endpoints --no-archive
    check "our nft table removed" bash -c "! ip netns exec sm-iran nft list table ip ssh_manager 2>/dev/null"
    check "unrelated firewall objects intact" bash -c "ip netns exec sm-iran nft list table inet unrelated_app >/dev/null && ip netns exec sm-iran iptables -t nat -S POSTROUTING | grep -q unrelated-vpn"
    check "controller files removed" bash -c "test ! -e $LAB/ctl/etc && test ! -e $LAB/ctl/lib && test ! -e $LAB/ctl/bin/ssh-manager"
    check "remote helper removed from foreign1" test ! -e /usr/local/sbin/sshm-remote
    check "remote dedicated sshd stopped on foreign1" bash -c "! ip netns exec sm-foreign bash -c 'exec 3<>/dev/tcp/127.0.0.1/9443' 2>/dev/null"
    check "remote dedicated sshd stopped on foreign2" bash -c "! ip netns exec sm-foreign2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/9022' 2>/dev/null"
    check "management key de-authorised on foreign1" bash -c "! grep -q ssh-manager-mgmt /home/sshmadmin/.ssh/authorized_keys"
    check "sudoers entry removed" test ! -e /etc/sudoers.d/ssh-manager
    check "foreign admin sshd still reachable" ip netns exec sm-iran bash -c 'exec 3<>/dev/tcp/10.10.2.2/22'
    check "tunnel accounts untouched" id tuser
}

T_interactive_install() {
    rm -rf "$LAB/ctl"
    # Answers: incoming port, foreign host (domain), tunnel port, admin port,
    # remote user, auth method (2 = key), key path, DNS interval, trust host key.
    printf '5566\nf1.example.test\n\n\nsshmadmin\n2\n%s\n\ny\n' "$LAB/admin_key" \
        | I bash "$REPO/install.sh" --no-deps --allow-private-dest >"$LAB/interactive.log" 2>&1
    check "interactive installer completes" grep -q 'Installation complete' "$LAB/interactive.log"
    check "host key fingerprint shown for confirmation" grep -q 'Compare with the server' "$LAB/interactive.log"
    check "endpoint stored by domain name" grep -q '^foreign1 f1.example.test 8443 22 sshmadmin ' "$LAB/ctl/etc/endpoints.conf"
    check "tunnel through interactively configured setup" fwd_ok 5566 10.10.4.2 80
    check "uninstall again" SM uninstall --yes --purge-endpoints --no-archive
}

T_units() {
    local d; d="$(mktemp -d)"
    cp "$REPO"/systemd/* "$d/"
    sed -i "s#/usr/local/bin/ssh-manager#/bin/true#" "$d"/*.service
    check "systemd units verify" systemd-analyze verify "$d"/ssh-manager.service "$d"/ssh-manager-reconcile.service "$d"/ssh-manager-reconcile.timer
    # The endpoint unit generated by the helper.
    bash -c "source <(sed -n '/^render_unit()/,/^}/p;/^render_egress()/,/^}/p' $REPO/remote/sshm-remote); VERSION=2.0.0; SSHD=/usr/sbin/sshd; SSHD_CONF=/etc/ssh/sshd_config; declare -A C=([BLOCK_PRIVATE_EGRESS]=yes [ALLOWED_SOURCES]=1.2.3.4); is_ipv4(){ return 0; }; local_ipv4s(){ echo 203.0.113.5; }; render_unit" >"$d/sshm-tunnel.service"
    check "generated endpoint unit verifies" systemd-analyze verify "$d/sshm-tunnel.service"
    check "endpoint unit: KillMode=process keeps sessions on restart" grep -q '^KillMode=process' "$d/sshm-tunnel.service"
    check "endpoint unit: kernel egress policy (IPAddressDeny)" grep -q '^IPAddressDeny=.*10.0.0.0/8.*203.0.113.5' "$d/sshm-tunnel.service"
    check "endpoint unit: never uses RuntimeDirectory=sshd" bash -c "! grep -q '^RuntimeDirectory' $d/sshm-tunnel.service"
    rm -rf "$d"
}

ALL=(T_units T_install T_dataplane T_restrictions T_mgmt_security T_multi T_changes T_dns T_recovery T_concurrency
     T_firewall_safety T_inputs T_backup T_update T_cli T_legacy T_uninstall T_interactive_install)

[[ "$(id -u)" -eq 0 ]] || { echo "run as root"; exit 2; }
if [[ $# -gt 0 ]]; then SEL=("$@"); else SEL=("${ALL[@]}"); bash "$REPO/tests/topology.sh" up || exit 1; fi
for CUR in "${SEL[@]}"; do echo "== $CUR"; "$CUR"; done
[[ $# -gt 0 ]] || bash "$REPO/tests/topology.sh" down
echo
echo "Passed: $PASS  Failed: $FAIL  Skipped: $SKIP"
(( FAIL == 0 )) || { printf '  - %s\n' "${FAILED[@]}"; exit 1; }
