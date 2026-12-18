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
# (account: $FU, default tuser; key: $FK; or password auth with $FPW via sshpass)
fwd_ok() {
    local tport="$1" dst="$2" dp="$3" lp=$((20000 + RANDOM % 20000)) u="${FU:-tuser}"
    local -a auth=("${SSHC[@]}" -i "${FK:-$LAB/tuser_key}")
    [[ -n "${FPW:-}" ]] && auth=(sshpass -p "$FPW" ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
                               -o PubkeyAuthentication=no -o ConnectTimeout=5 -o LogLevel=ERROR -o ExitOnForwardFailure=yes)
    CL bash -c '
        "$@" -N -L '"$lp:$dst:$dp"' '"$u"'@10.10.1.1 & p=$!
        for i in 1 2 3 4 5 6 7 8 9 10; do sleep 0.3; (exec 3<>/dev/tcp/127.0.0.1/'"$lp"') 2>/dev/null && break; done
        r="$(timeout 4 bash -c "exec 3<>/dev/tcp/127.0.0.1/'"$lp"'; printf \"GET / HTTP/1.0\r\n\r\n\" >&3; tail -n1 <&3")"
        kill $p 2>/dev/null; wait $p 2>/dev/null
        [[ "$r" == hello-from-web ]]' _ "${auth[@]}" -p "$tport"
}
fwd_as() { local FU="$1" FK="$2"; shift 2; fwd_ok "$@"; }            # fwd_as USER KEY TPORT DEST DPORT
fwd_pw() { local FU="$1" FPW="$2"; shift 2; fwd_ok "$@"; }           # fwd_pw USER PASSWORD TPORT DEST DPORT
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
    check "install used the coordinated workflow (all 9 steps)" bash -c "grep -q '\[2/9\] Checking port' $LAB/install.log && grep -q '\[9/9\] Committing' $LAB/install.log"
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
    check "existing account in no SSH Manager group can tunnel" fwd_as outsider "$LAB/out_key" 5566 10.10.4.2 80
    out="$(CL timeout 8 "${SSHC[@]}" -i "$LAB/out_key" -p 5566 outsider@10.10.1.1 id 2>&1)"
    [[ "$out" != *uid=* ]] && pass "same account still cannot run commands" || fail "outsider exec: $out"
    check "no AllowGroups/AllowUsers in the dedicated sshd configuration" bash -c "! grep -Eiq '^(AllowGroups|AllowUsers)' /etc/sshm-endpoint/sshd_config"
    check "no sshtunnel group created" bash -c "! getent group sshtunnel"
    out="$(CL timeout 8 "${SSHC[@]}" -i "$LAB/admin_key" -p 5566 -N root@10.10.1.1 2>&1)"
    [[ $? -ne 0 ]] && pass "root refused on tunnel port" || fail "root: $out"
    if command -v sshpass >/dev/null; then
        check "password authentication enabled by default on a fresh install" fwd_pw tuser Tunnel-Pass-123 5566 10.10.4.2 80
        check "password protections: MaxAuthTries 3, no empty passwords, root refused" bash -c "c=\$(sshd -T -f /etc/sshm-endpoint/sshd_config -C user=tuser,host=x,addr=1.2.3.4); grep -qx 'maxauthtries 3' <<<\"\$c\" && grep -qx 'permitemptypasswords no' <<<\"\$c\" && grep -qx 'permitrootlogin no' <<<\"\$c\""
        checknot "root password login refused on the tunnel port" fwd_pw root x 5566 10.10.4.2 80
    else skip "sshpass not installed"; fi
    check "sshd -T: agent/X11/tunnel/tty disabled" bash -c "sshd -T -f /etc/sshm-endpoint/sshd_config -C user=tuser,host=x,addr=1.2.3.4 | grep -Eqx 'allowagentforwarding no' && sshd -T -f /etc/sshm-endpoint/sshd_config | grep -Eqx 'x11forwarding no' && sshd -T -f /etc/sshm-endpoint/sshd_config | grep -Eqx 'permittty no' && sshd -T -f /etc/sshm-endpoint/sshd_config | grep -Eqx 'permittunnel no' && sshd -T -f /etc/sshm-endpoint/sshd_config | grep -Eqx 'allowtcpforwarding local'"
    # PermitOpen restriction (destination allow-list) pushed from the controller.
    check "endpoint set applies a tunnel-service setting immediately (PERMIT_OPEN)" SM endpoint set foreign1 PERMIT_OPEN "10.10.4.2:80"
    check "remote sshd_config updated by 'endpoint set'" grep -qx 'PermitOpen 10.10.4.2:80' /etc/sshm-endpoint/sshd_config
    check "allowed destination still works with PERMIT_OPEN" fwd_ok 5566 10.10.4.2 80
    checknot "forwarding to foreign loopback admin sshd refused by PERMIT_OPEN" CL bash -c '
        "$@" -N -L 41001:127.0.0.1:22 tuser@10.10.1.1 & p=$!; sleep 1.5
        r="$(timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/41001; IFS= read -r -t 2 l <&3; echo \$l")"; kill $p; [[ "$r" == SSH-* ]]' _ "${SSHC[@]}" -i "$LAB/tuser_key" -p 5566
    checknot "non-allowed port on allowed host refused" CL bash -c '
        "$@" -N -L 41002:10.10.4.2:22 tuser@10.10.1.1 & p=$!; sleep 1.5
        r="$(timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/41002 && echo open")"; sleep 0.5; kill $p; grep -q "administratively prohibited" /dev/null; [[ "$r" == open ]] && timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/41002; read -t 1 <&3"' _ "${SSHC[@]}" -i "$LAB/tuser_key" -p 5566
    SM endpoint set foreign1 PERMIT_OPEN any >/dev/null 2>&1
    # Hold mode: an inert session stays open, user command never executes.
    SM endpoint set foreign1 SESSION_MODE hold >/dev/null 2>&1
    out="$(TU 'touch /tmp/sshm-pwned; id' </dev/null 2>&1)"
    [[ ! -e /tmp/sshm-pwned && "$out" != *uid=* ]] && pass "hold mode: session allowed but command not executed" || fail "hold mode exec: $out"
    check "hold mode: forwarding works" fwd_ok 5566 10.10.4.2 80
    SM endpoint set foreign1 SESSION_MODE deny >/dev/null 2>&1
    # Source restriction to authorised Iran addresses.
    checknot "ALLOWED_SOURCES that would lock out this controller is refused (coordinated verify)" SM endpoint set foreign1 ALLOWED_SOURCES 10.10.3.1
    check "refused setting not kept on the controller" bash -c "! grep -q '^ALLOWED_SOURCES=10.10.3.1' $LAB/ctl/etc/endpoints.d/foreign1.conf"
    check "refused source restriction rolled back remotely (forwarding intact)" fwd_ok 5566 10.10.4.2 80
    # The filter itself (applied directly by the helper, bypassing the controller's verification).
    ip netns exec sm-foreign bash -c "printf 'PORT=8443\nALLOWED_SOURCES=10.10.3.1\n' | /usr/local/sbin/sshm-remote apply" >/dev/null 2>&1
    checknot "ALLOWED_SOURCES blocks other source addresses" fwd_ok 5566 10.10.4.2 80
    SM endpoint set foreign1 ALLOWED_SOURCES 10.10.2.1 >/dev/null 2>&1
    check "ALLOWED_SOURCES permits the Iran server" fwd_ok 5566 10.10.4.2 80
    SM endpoint set foreign1 ALLOWED_SOURCES "" >/dev/null 2>&1
}

# --- accounts are managed outside SSH Manager --------------------------------------------------
T_accounts() {
    local u=sshm-newacct h
    userdel -r "$u" >/dev/null 2>&1; useradd -m -s /bin/bash "$u"        # password field '!' (key-only)
    rm -f "$LAB/new_key" "$LAB/new_key.pub"; ssh-keygen -q -t ed25519 -N '' -f "$LAB/new_key"
    h="$(getent passwd "$u" | cut -d: -f6)"; install -d -m 700 -o "$u" -g "$u" "$h/.ssh"
    install -m 600 -o "$u" -g "$u" "$LAB/new_key.pub" "$h/.ssh/authorized_keys"
    local sig; sig="$(sha256sum </etc/sshm-endpoint/sshd_config)"
    check "newly created account (no special group) tunnels with its own key" fwd_as "$u" "$LAB/new_key" 5566 10.10.4.2 80
    check "no SSH Manager change was needed for the new account" test "$sig" == "$(sha256sum </etc/sshm-endpoint/sshd_config)"
    local out; out="$(CL timeout 8 "${SSHC[@]}" -i "$LAB/new_key" -p 5566 "$u@10.10.1.1" id 2>&1)"
    [[ "$out" != *uid=* ]] && pass "new account: remote command refused" || fail "new account exec: $out"
    out="$(CL timeout 8 "${SSHC[@]}" -tt -i "$LAB/new_key" -p 5566 "$u@10.10.1.1" 2>&1 </dev/null)"
    [[ "$out" != *"$u@"* && "$out" != *uid=* ]] && pass "new account: interactive shell/PTY refused" || fail "new account shell: $out"
    chage -E 0 "$u"
    checknot "expired account (set by the account system) refused" fwd_as "$u" "$LAB/new_key" 5566 10.10.4.2 80
    chage -E -1 "$u"
    check "account usable again after the expiry is lifted" fwd_as "$u" "$LAB/new_key" 5566 10.10.4.2 80
    if command -v sshpass >/dev/null; then
        echo "$u:New-Acct-Pass-77" | chpasswd
        check "PASSWORD_AUTH=no applied remotely from the controller" SM endpoint set foreign1 PASSWORD_AUTH no
        checknot "password login refused while PASSWORD_AUTH=no" fwd_pw "$u" New-Acct-Pass-77 5566 10.10.4.2 80
        check "PASSWORD_AUTH=yes applied remotely from the controller" SM endpoint set foreign1 PASSWORD_AUTH yes
        check "new account tunnels with its existing password" fwd_pw "$u" New-Acct-Pass-77 5566 10.10.4.2 80
        checknot "wrong password refused" fwd_pw "$u" wrong-password 5566 10.10.4.2 80
        usermod -L "$u"
        checknot "locked account (usermod -L): password login refused" fwd_pw "$u" New-Acct-Pass-77 5566 10.10.4.2 80
        usermod -U "$u"
        checknot "root password login still refused" fwd_pw root x 5566 10.10.4.2 80
        usermod -p '!' "$u"
        checknot "password removed by the account system: password login refused" fwd_pw "$u" New-Acct-Pass-77 5566 10.10.4.2 80
    else skip "sshpass not installed: password tests"; fi
    # USE_PAM=no: sshd's own shadow check (locked '!' accounts refused).
    check "USE_PAM=no applied" SM endpoint set foreign1 USE_PAM no
    checknot "USE_PAM=no: key-only account with '!' password field refused (documented)" fwd_as "$u" "$LAB/new_key" 5566 10.10.4.2 80
    check "USE_PAM=no: account with a usable password field still tunnels" fwd_ok 5566 10.10.4.2 80
    SM endpoint set foreign1 USE_PAM yes >/dev/null 2>&1
    check "USE_PAM=yes restored" fwd_as "$u" "$LAB/new_key" 5566 10.10.4.2 80
    # Migration of a pre-2.0.1 deployment that still restricts accounts.
    printf 'ALLOW_GROUPS=sshtunnel\n' >>/etc/sshm-endpoint/endpoint.conf
    echo 'AllowGroups sshtunnel' >>/etc/sshm-endpoint/sshd_config
    ip netns exec sm-foreign pkill -HUP -f 'sshd -f /etc/sshm-endpoint/sshd_config'; sleep 0.5
    checknot "simulated old deployment: account outside the group refused" fwd_as outsider "$LAB/out_key" 5566 10.10.4.2 80
    printf 'ALLOW_GROUPS=sshtunnel\nALLOW_USERS=\n' >>"$LAB/ctl/etc/endpoints.d/foreign1.conf"
    check "controller still loads old per-endpoint settings" SM config validate
    check "remote status reports the obsolete restriction" bash -c "ip netns exec sm-foreign /usr/local/sbin/sshm-remote status | grep -qx 'legacy_acl=yes'"
    SM doctor >"$LAB/acl-doctor.log" 2>&1
    check "doctor points to the migration" grep -q 'endpoint enroll foreign1' "$LAB/acl-doctor.log"
    check "re-enrolment from the controller migrates the endpoint" SMY endpoint enroll foreign1 --boot-key "$LAB/admin_key"
    check "obsolete AllowGroups removed from the remote sshd" bash -c "! grep -Eq '^(AllowGroups|AllowUsers)' /etc/sshm-endpoint/sshd_config && ! grep -q ALLOW_ /etc/sshm-endpoint/endpoint.conf"
    check "account outside any group tunnels after migration" fwd_as outsider "$LAB/out_key" 5566 10.10.4.2 80
    check "existing tunnel account unaffected by migration" fwd_ok 5566 10.10.4.2 80
    check "helper migrate is idempotent" bash -c "ip netns exec sm-foreign /usr/local/sbin/sshm-remote migrate | grep -qx 'migrate=none'"
    check "upgrade drops obsolete keys from controller settings" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS) SSHM_ASSUME_YES=1 bash $REPO/install.sh --upgrade --no-deps --no-snapshot >/dev/null 2>&1; ! grep -q ALLOW_ $LAB/ctl/etc/endpoints.d/foreign1.conf"
    check "forwarding intact after upgrade" fwd_ok 5566 10.10.4.2 80
    userdel -r "$u" >/dev/null 2>&1
}

T_mgmt_security() {
    local k="$LAB/ctl/etc/keys/mgmt_ed25519" out
    local base=(ssh -F /dev/null -o UserKnownHostsFile="$LAB/ctl/etc/known_hosts" -o StrictHostKeyChecking=yes -o BatchMode=yes -i "$k" -p 22 sshmadmin@10.10.2.2)
    out="$(ip netns exec sm-iran "${base[@]}" 'id' 2>&1)"; [[ "$out" != *uid=* ]] && pass "management key cannot run arbitrary commands" || fail "mgmt arbitrary: $out"
    out="$(ip netns exec sm-iran "${base[@]}" 'status; touch /tmp/sshm-inj' 2>&1)"
    [[ ! -e /tmp/sshm-inj ]] && pass "shell metacharacters in remote command not executed" || fail "injection"
    out="$(ip netns exec sm-iran "${base[@]}" 'port-check $(id)' 2>&1)"; [[ "$out" == *invalid* ]] && pass "helper rejects unsafe arguments" || fail "helper args: $out"
    out="$(printf 'PORT=8443\nALLOW_USERS=a b\n' | ip netns exec sm-iran "${base[@]}" apply 2>&1)"; [[ "$out" == *malformed* || "$out" == *invalid* ]] && pass "helper rejects malformed settings" || fail "helper settings: $out"
    out="$(printf 'PORT=22\n' | ip netns exec sm-iran "${base[@]}" apply 2>&1)"; [[ "$out" == *administrative* ]] && pass "helper refuses the admin SSH port" || fail "admin port: $out"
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

# --- managed destination ports: coordinated remote configuration ---------------------------------
fl()  { ip netns exec "${2:-sm-foreign}" bash -c "exec 3<>/dev/tcp/127.0.0.1/$1" 2>/dev/null; }      # foreign listens?
nat_to() { ip netns exec sm-iran nft list chain ip ssh_manager prerouting | grep -q "$1"; }
SMQ() { SM "$@" >>"$LAB/dport.log" 2>&1; }
SMYQ() { SMY "$@" >>"$LAB/dport.log" 2>&1; }

T_dest_ports() {
    : >"$LAB/dport.log"
    # New managed tunnel with its own foreign port: the foreign sshd is configured automatically.
    check "add managed tunnel with explicit foreign port 9600" SMQ tunnel add m2 --port 5590 --endpoint foreign1 --dest-port 9600
    check "foreign1 now listens on 9600 (and still on 9443)" bash -c "$(declare -f fl); fl 9600 && fl 9443"
    check "NAT targets 10.10.2.2:9600" nat_to '10.10.2.2:9600'
    check "SSH tunnel through the new foreign port" fwd_ok 5590 10.10.4.2 80
    check "endpoint list shows both ports" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") endpoint list | grep -q '9443,9600'"
    # Unshared destination port change: remote + NAT in one transaction, old port closed.
    check "change m2 destination port 9600 -> 9601 (coordinated)" SMQ tunnel set m2 dest-port 9601
    check "foreign listens on 9601, not 9600" bash -c "$(declare -f fl); fl 9601 && ! fl 9600"
    check "NAT switched to 9601" nat_to '10.10.2.2:9601'
    check "tunnel works on 9601" fwd_ok 5590 10.10.4.2 80
    # Shared port handling.
    check "second tunnel m3 shares foreign port 9601" SMQ tunnel add m3 --port 5591 --endpoint foreign1 --dest-port 9601
    check "shared-port notice shown" grep -q 'shared with: m2' "$LAB/dport.log"
    local before; before="$(cat "$LAB/ctl/etc/tunnels.conf")"
    SM tunnel set m2 dest-port 9605 </dev/null >"$LAB/shared.log" 2>&1
    check "affected tunnels listed before modifying a shared port" grep -q 'shared by 2 tunnels: m2, m3' "$LAB/shared.log"
    check "no confirmation -> nothing changed" bash -c "[[ \"\$(cat $LAB/ctl/etc/tunnels.conf)\" == '$before' ]] && $(declare -f fl); fl 9601 && ! fl 9605"
    check "--only-this moves just m2 to 9602" SMQ tunnel set m2 dest-port 9602 --only-this
    check "m2 on 9602, m3 still on 9601" bash -c "grep -q '^m2 .* @foreign1 9602 ' $LAB/ctl/etc/tunnels.conf && grep -q '^m3 .* @foreign1 9601 ' $LAB/ctl/etc/tunnels.conf"
    check "m2 works after split" fwd_ok 5590 10.10.4.2 80
    check "m3 works after split" fwd_ok 5591 10.10.4.2 80
    check "m3 joins 9602" SMQ tunnel set m3 dest-port 9602
    check "unused port 9601 closed on foreign1" bash -c "$(declare -f fl); ! fl 9601 && fl 9602"
    check "confirmed shared change moves both tunnels (9602 -> 9604)" SMYQ tunnel set m2 dest-port 9604
    check "both on 9604 in config, foreign listens 9604 not 9602" bash -c "[[ \$(grep -c '@foreign1 9604 ' $LAB/ctl/etc/tunnels.conf) == 2 ]] && $(declare -f fl); fl 9604 && ! fl 9602"
    check "m2 works after shared change" fwd_ok 5590 10.10.4.2 80
    check "m3 works after shared change" fwd_ok 5591 10.10.4.2 80
    # Primary port through the tunnel menu path (main is the only user of the endpoint's tunnel port).
    check "tunnel set main dest-port 9444 moves the endpoint tunnel port" SMQ tunnel set main dest-port 9444
    check "endpoint tunnel port is now 9444; 9443 closed" bash -c "grep -q '^foreign1 10.10.2.2 9444 ' $LAB/ctl/etc/endpoints.conf && $(declare -f fl); fl 9444 && ! fl 9443"
    check "main works on 9444" fwd_ok 5577 10.10.4.2 80

    # --- port conflicts ---
    ip netns exec sm-foreign python3 -c 'import socket,time;s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(("0.0.0.0",9700));s.listen();time.sleep(60)' & local busy=$!; sleep 0.5
    before="$(cat "$LAB/ctl/etc/tunnels.conf")"; local nb; nb="$(nft_sig sm-iran)"
    SM tunnel set m2 dest-port 9700 --only-this >"$LAB/conflict.log" 2>&1; local rc=$?
    check "port used by another foreign service is refused" bash -c "[[ $rc == 9 ]] && grep -q 'already used by another service' $LAB/conflict.log"
    check "conflict: local config and NAT unchanged" bash -c "[[ \"\$(cat $LAB/ctl/etc/tunnels.conf)\" == '$before' && \"\$($(declare -f nft_sig); nft_sig sm-iran)\" == '$nb' ]]"
    kill $busy 2>/dev/null
    checknot "foreign admin SSH port refused as destination port" SMQ tunnel set m2 dest-port 22 --only-this
    checknot "new managed tunnel on the foreign admin port refused" SMQ tunnel add bad2 --port 5592 --endpoint foreign1 --dest-port 22

    # --- management connection failure ---
    ip netns exec sm-foreign nft -f - <<'EOF'
table inet test_mgmt_block {
    chain in { type filter hook input priority 0; policy accept; tcp dport 22 drop; }
}
EOF
    before="$(cat "$LAB/ctl/etc/tunnels.conf")"; nb="$(nft_sig sm-iran)"
    SM tunnel set m2 dest-port 9710 --only-this >"$LAB/mgmtfail.log" 2>&1; rc=$?
    check "management connection failure aborts (exit 11)" bash -c "[[ $rc == 11 ]] && grep -q 'nothing was modified' $LAB/mgmtfail.log"
    check "mgmt failure: local config and NAT unchanged" bash -c "[[ \"\$(cat $LAB/ctl/etc/tunnels.conf)\" == '$before' && \"\$($(declare -f nft_sig); nft_sig sm-iran)\" == '$nb' ]]"
    checknot "mgmt failure: foreign not reconfigured" bash -c "$(declare -f fl); fl 9710"
    check "mgmt failure: forwarding unaffected" fwd_ok 5590 10.10.4.2 80
    checknot "new managed port cannot be added while unreachable" SMQ tunnel add m4 --port 5592 --endpoint foreign1 --dest-port 9720
    check "tunnel sharing a port can be deleted while unreachable" SMYQ tunnel delete m3
    SMY tunnel delete m2 >"$LAB/rmonly.log" 2>&1; rc=$?
    check "removal-only change applied locally while unreachable (with warning)" bash -c "[[ $rc == 0 ]] && grep -q 'only removes port' $LAB/rmonly.log && ! grep -q '^m2 ' $LAB/ctl/etc/tunnels.conf"
    check "obsolete port still open remotely is recorded (pending_sync)" grep -q '^pending_sync=1' "$LAB/ctl/var/state/e_foreign1.state"
    SM doctor >"$LAB/pending-doctor.log" 2>&1
    check "doctor reports the still-open obsolete port" grep -q 'removed while it was unreachable are still open' "$LAB/pending-doctor.log"
    SM reconcile >"$LAB/pending1.log" 2>&1
    check "timer reconcile while still unreachable: retry scheduled, port stays recorded" bash -c "grep -q 're-sync failed (attempt 1)' $LAB/pending1.log && grep -q '^pending_sync=1' $LAB/ctl/var/state/e_foreign1.state"
    ip netns exec sm-foreign nft delete table inet test_mgmt_block
    I bash -c "sed -i '/^next_sync=/d' $LAB/ctl/run/state/e_foreign1.state" 2>/dev/null
    SM reconcile >"$LAB/pending2.log" 2>&1
    check "timer reconcile closes the obsolete port automatically once reachable" bash -c "$(declare -f fl); ! fl 9604 && fl 9444 && grep -q 'obsolete port(s) closed' $LAB/pending2.log"
    check "pending_sync cleared after the re-sync" bash -c "! grep -q '^pending_sync=1' $LAB/ctl/var/state/e_foreign1.state"

    # --- coordinated rollback: path verification fails after the remote change ---
    ip netns exec sm-iran nft -f - <<'EOF'
table inet test_block2 {
    chain out { type filter hook output priority 0; policy accept; ip daddr 10.10.2.2 tcp dport 9810 drop; }
}
EOF
    check "add tunnel m5 on foreign port 9800" SMQ tunnel add m5 --port 5593 --endpoint foreign1 --dest-port 9800
    before="$(cat "$LAB/ctl/etc/tunnels.conf")"
    SM tunnel set m5 dest-port 9810 >"$LAB/rb2.log" 2>&1; rc=$?
    check "unverifiable destination port change rolled back (exit 10)" bash -c "[[ $rc == 10 ]] && grep -q 'rolling back both servers' $LAB/rb2.log"
    check "rollback: foreign back on 9800, 9810 closed" bash -c "$(declare -f fl); fl 9800 && ! fl 9810"
    check "rollback: local config unchanged" bash -c "[[ \"\$(cat $LAB/ctl/etc/tunnels.conf)\" == '$before' ]]"
    check "rollback: tunnel still works" fwd_ok 5593 10.10.4.2 80
    ip netns exec sm-iran nft delete table inet test_block2
    # --- coordinated rollback: local NAT apply fails after the remote change ---
    mkdir -p "$LAB/fakebin"; printf '#!/bin/sh\ncase "$*" in *-f*) echo "simulated failure" >&2; exit 1;; esac\nexec /usr/sbin/nft "$@"\n' >"$LAB/fakebin/nft"; chmod +x "$LAB/fakebin/nft"
    I bash -c "PATH=$LAB/fakebin:\$PATH $LAB/ctl/bin/ssh-manager tunnel set m5 dest-port 9820" >"$LAB/rb3.log" 2>&1; rc=$?
    rm -rf "$LAB/fakebin"
    check "NAT failure after remote change rolls back both servers" bash -c "[[ $rc == 10 ]] && grep -q 'restored to remote backup' $LAB/rb3.log"
    check "rollback: foreign not left on 9820" bash -c "$(declare -f fl); fl 9800 && ! fl 9820"
    check "rollback: config still 9800" grep -q '^m5 .* @foreign1 9800 ' "$LAB/ctl/etc/tunnels.conf"
    check "rollback: tunnel works" fwd_ok 5593 10.10.4.2 80

    # --- restore of a previous configuration reconfigures the foreign server ---
    local id; id="$(SM backup create | awk '{print $NF}')"
    check "change m5 to 9830" SMQ tunnel set m5 dest-port 9830
    check "restore backup with m5 on 9800" SMYQ backup restore "$id"
    check "restore: foreign listens on 9800 again, 9830 closed" bash -c "$(declare -f fl); fl 9800 && ! fl 9830"
    check "restore: NAT targets 9800" nat_to '10.10.2.2:9800'
    check "restore: tunnel works" fwd_ok 5593 10.10.4.2 80
    check "delete m5 (closes 9800 remotely)" SMYQ tunnel delete m5
    check "foreign1 back to its tunnel port only" bash -c "$(declare -f fl); ! fl 9800 && fl 9444"

    # --- direct (unmanaged) destination: NAT only, foreign servers untouched ---
    SM tunnel set web dest-port 81 >"$LAB/direct.log" 2>&1
    check "unmanaged destination change is NAT-only (no remote steps)" bash -c "grep -q 'only the NAT rule' $LAB/direct.log && ! grep -q '/9\\]' $LAB/direct.log"
    SM tunnel set web dest-port 80 >/dev/null 2>&1
}

# --- application-owned firewall openings on the foreign server -----------------------------------
F2() { ip netns exec sm-foreign2 "$@"; }
T_endpoint_firewall() {
    : >"$LAB/dport.log"
    # Restrictive host firewall on foreign2: default DROP; admin SSH allowed; a banned source first.
    F2 iptables -A INPUT -s 10.10.9.9 -j DROP
    F2 iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    F2 iptables -A INPUT -i lo -j ACCEPT
    F2 iptables -A INPUT -p tcp --dport 2200 -j ACCEPT
    F2 iptables -P INPUT DROP
    checknot "restrictive firewall blocks the tunnel port before configure" banner_via 5567
    check "endpoint configure opens the firewall (coordinated, verified)" SMQ endpoint configure foreign2
    check "own chain SSHM-EP-IN accepts 9022" bash -c "ip netns exec sm-foreign2 iptables -S SSHM-EP-IN | grep -q 'dports 9022'"
    check "jump placed after the admin's ban rule (ban keeps precedence)" bash -c "ip netns exec sm-foreign2 iptables -S INPUT | grep -n . | awk -F: '/10.10.9.9/{b=\$1} /SSHM-EP-IN/{j=\$1} END{exit !(b && j && b<j)}'"
    check "tunnel through firewalled foreign2 works" fwd_ok 5567 10.10.4.2 80
    check "status reports firewall=iptables" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") endpoint status foreign2 | grep -q 'firewall=iptables'"
    check "destination port change updates the firewall (9022 -> 9023)" SMQ tunnel set t2 dest-port 9023
    check "firewall now allows 9023, not 9022" bash -c "ip netns exec sm-foreign2 iptables -S SSHM-EP-IN | grep -q 'dports 9023' && ! ip netns exec sm-foreign2 iptables -S SSHM-EP-IN | grep -q 'dports 9022'"
    check "exactly one jump rule" bash -c "[[ \$(ip netns exec sm-foreign2 iptables -S INPUT | grep -c SSHM-EP-IN) == 1 ]]"
    check "tunnel works on 9023 through the firewall" fwd_ok 5567 10.10.4.2 80
    # Firewall failure on the endpoint -> nothing changes on either server.
    local fake="$LAB/f2/sbin/iptables-restore"
    printf '#!/bin/sh\necho "simulated iptables-restore failure" >&2\nexit 1\n' >"$fake"; chmod +x "$fake"
    local before; before="$(cat "$LAB/ctl/etc/tunnels.conf")"
    SM tunnel set t2 dest-port 9024 >"$LAB/fwfail.log" 2>&1; local rc=$?
    rm -f "$fake"
    check "endpoint firewall failure -> coordinated rollback (exit 10)" bash -c "[[ $rc == 10 ]] && grep -q 'firewall could not be opened' $LAB/fwfail.log"
    check "fw failure: foreign2 still on 9023, not 9024" bash -c "$(declare -f fl); fl 9023 sm-foreign2 && ! fl 9024 sm-foreign2"
    check "fw failure: firewall still opens 9023" bash -c "ip netns exec sm-foreign2 iptables -S SSHM-EP-IN | grep -q 'dports 9023'"
    check "fw failure: local config unchanged" bash -c "[[ \"\$(cat $LAB/ctl/etc/tunnels.conf)\" == '$before' ]]"
    check "fw failure: tunnel still works" fwd_ok 5567 10.10.4.2 80
    # Firewall openings survive a service restart (re-created by the helper).
    F2 iptables -F SSHM-EP-IN
    check "remote service restart re-creates the firewall opening" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS SSHM_ASSUME_YES=1 "$LAB/ctl/bin/ssh-manager") endpoint restart foreign2 >/dev/null 2>&1 && ip netns exec sm-foreign2 iptables -S SSHM-EP-IN | grep -q 'dports 9023'"
    check "admin SSH of foreign2 untouched (still reachable)" bash -c "ip netns exec sm-iran bash -c 'exec 3<>/dev/tcp/10.10.3.2/2200'"
    # Back to the original port; then an open (non-restrictive) firewall: our chain is removed.
    check "t2 back to the endpoint tunnel port" SMQ tunnel set t2 dest-port 9022
    F2 iptables -P INPUT ACCEPT; F2 iptables -D INPUT -s 10.10.9.9 -j DROP
    check "configure with a permissive firewall removes our openings" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") endpoint configure foreign2 >/dev/null 2>&1 && ! ip netns exec sm-foreign2 iptables -S INPUT | grep -q SSHM-EP-IN"
    F2 iptables -F INPUT
    check "tunnel through foreign2 still works" fwd_ok 5567 10.10.4.2 80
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
    checknot "endpoint setting injection rejected" SM endpoint set foreign1 PERMIT_OPEN 'a b'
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

# --- production-readiness audit (2.0.1) regression tests -----------------------------------------
SMS() { I SSHM_ASSUME_YES=1 "$LAB/ctl/bin/ssh-manager" "$@"; }       # with --yes, output kept
lsess() {   # lsess LPORT TPORT : open a long-lived -L session through the given tunnel port
    CL bash -c '"$@" -N -L '"$1"':10.10.4.2:80 tuser@10.10.1.1 & echo $! >'"$LAB/sess-$1.pid" _ "${SSHC[@]}" -i "$LAB/tuser_key" -p "$2"
    sleep 1.5
}
sess_ok() { CL bash -c "$(declare -f http_get); [[ \$(http_get 127.0.0.1 $1) == hello-from-web ]]"; }
sess_end() { kill "$(cat "$LAB/sess-$1.pid" 2>/dev/null)" 2>/dev/null; rm -f "$LAB/sess-$1.pid"; }
st() { grep -q "^$2=$3\$" "$LAB/ctl/var/state/$1.state"; }

T_audit() {
    local out rc
    # 1/6. Intentional stop is persistent and never undone by automatic recovery; drain vs terminate.
    lsess 42200 5567
    check "drain: session established before the stop" sess_ok 42200
    SMS endpoint stop foreign2 --drain >"$LAB/stop.log" 2>&1; rc=$?
    check "endpoint stop --drain succeeds" bash -c "[[ $rc == 0 ]] && grep -q 'mode=drain' $LAB/stop.log"
    checknot "drain: no new tunnels accepted" banner_via 5567
    check "drain: established tunnel keeps working" sess_ok 42200
    check "desired state 'stopped' persisted on the controller" st e_foreign2 desired stopped
    check "desired state 'stopped' persisted on the endpoint" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") endpoint status foreign2 | grep -q 'desired=stopped'"
    I bash -c "$LAB/ctl/bin/ssh-manager config set REMOTE_REPAIR_AFTER 1" >/dev/null 2>&1
    rm -f "$LAB/ctl/run/state/t_t2.state"
    SM reconcile >"$LAB/norepair.log" 2>&1; SM reconcile >>"$LAB/norepair.log" 2>&1
    checknot "auto-recovery does not restart an intentionally stopped service" banner_via 5567
    checknot "no remote repair attempted for the stopped endpoint" grep -q 'remote repair result: repaired' "$LAB/norepair.log"
    check "health reports endpoint-stopped (not a failure)" bash -c "grep -q '^health=endpoint-stopped' $LAB/ctl/run/state/t_t2.state"
    check "drop-sessions closes the drained tunnel" SMS endpoint drop-sessions foreign2
    sleep 0.5; checknot "drained session terminated" sess_ok 42200; sess_end 42200
    SM tunnel add t9 --port 5599 --endpoint foreign2 --dest-port 9030 >"$LAB/stopped-add.log" 2>&1; rc=$?
    check "new port on a stopped endpoint refused (service exit 7), nothing saved" bash -c "[[ $rc == 7 ]] && ! grep -q '^t9 ' $LAB/ctl/etc/tunnels.conf"
    check "endpoint start" SMS endpoint start foreign2
    check "tunnel works again after start" fwd_ok 5567 10.10.4.2 80
    check "desired state back to running" st e_foreign2 desired running
    lsess 42201 5567
    check "terminate: session established" sess_ok 42201
    SMS endpoint stop foreign2 --terminate >"$LAB/stop2.log" 2>&1
    sleep 0.5
    check "stop --terminate reported" grep -q 'mode=terminate' "$LAB/stop2.log"
    checknot "stop --terminate closed the established tunnel" sess_ok 42201
    sess_end 42201
    SMS endpoint start foreign2 >/dev/null 2>&1
    lsess 42202 5567
    check "endpoint restart keeps established tunnels" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS SSHM_ASSUME_YES=1 "$LAB/ctl/bin/ssh-manager") endpoint restart foreign2 >/dev/null 2>&1"
    check "session survived the restart" sess_ok 42202
    check "endpoint reload" SMS endpoint reload foreign2
    check "session survived the reload" sess_ok 42202
    sess_end 42202
    check "tunnel through foreign2 after restart/reload" fwd_ok 5567 10.10.4.2 80

    # 2. Host key pinning: --yes never trusts an unverified key; a fingerprint pins only that key.
    local fp kh="$LAB/ctl/etc/known_hosts" khs; fp="$(ssh-keygen -lf "$LAB/f1_hostkey.pub" | awk '{print $2}')"
    khs="$(sha256sum <"$kh")"
    SMS endpoint repin foreign1 >"$LAB/repin1.log" 2>&1; rc=$?
    check "repin with --yes and no fingerprint refused" bash -c "[[ $rc != 0 ]] && grep -q 'never trusts an unverified host key' $LAB/repin1.log"
    check "known_hosts unchanged after the refusal" test "$khs" == "$(sha256sum <"$kh")"
    checknot "repin with a wrong fingerprint refused" SMS endpoint repin foreign1 "SHA256:$(printf 'A%.0s' {1..43})"
    check "known_hosts unchanged after the mismatch" test "$khs" == "$(sha256sum <"$kh")"
    checknot "malformed fingerprint refused" SMS endpoint repin foreign1 "SHA256:short"
    check "repin with the correct fingerprint" SMS endpoint repin foreign1 "$fp"
    local nk; nk="$(ssh-keyscan -p 22 10.10.2.2 2>/dev/null | grep -c .)"
    check "only the verified key is pinned (server offers $nk keys)" bash -c "[[ \$(grep -c '^10.10.2.2 ' $kh) == 1 ]] && ssh-keygen -lf $kh | grep -q '$fp'"
    check "management works with the pinned key" SM endpoint test foreign1

    # 4. Coordinated backup and restore across controller and endpoints.
    local id; out="$(SM backup create 2>&1)"; id="$(awk 'END{print $NF}' <<<"$out")"
    check "backup create covers this server and both endpoints" bash -c "grep -q 'Backup of this server + 2 endpoint(s) created' <<<'$out' && grep -q '^foreign1=' $LAB/ctl/var/backups/$id/remote.ids && grep -q '^foreign2=' $LAB/ctl/var/backups/$id/remote.ids"
    check "endpoint setting changed (MAX_AUTH_TRIES 5)" SM endpoint set foreign1 MAX_AUTH_TRIES 5
    check "remote sshd has MaxAuthTries 5" grep -qx 'MaxAuthTries 5' /etc/sshm-endpoint/sshd_config
    check "coordinated restore" SMS backup restore "$id"
    check "restore re-applied the endpoint settings remotely (MaxAuthTries 3)" grep -qx 'MaxAuthTries 3' /etc/sshm-endpoint/sshd_config
    check "foreign1 tunnel works after coordinated restore" fwd_ok 5577 10.10.4.2 80
    check "foreign2 tunnel works after coordinated restore" fwd_ok 5567 10.10.4.2 80
    local rid; rid="$(SM endpoint backup foreign1)"
    check "foreign tunnel port moved to 9445" SM endpoint set-port foreign1 9445
    check "remote restore of a backup taken on 9444" SMS endpoint restore foreign1 "$rid"
    check "remote restore synced the controller (endpoint port 9444)" grep -q '^foreign1 10.10.2.2 9444 ' "$LAB/ctl/etc/endpoints.conf"
    check "remote restore synced local NAT (-> 10.10.2.2:9444)" nat_to '10.10.2.2:9444'
    check "remote restore closed 9445" bash -c "$(declare -f fl); fl 9444 && ! fl 9445"
    check "tunnel works after remote restore" fwd_ok 5577 10.10.4.2 80

    # 7. Diagnostics: banner-only vs authenticated SSH vs real tunnelling.
    SM tunnel test main >"$LAB/probe0.log" 2>&1
    check "without probe credentials: banner only, reported as not verified" grep -q 'tunnel=not-verified' "$LAB/probe0.log"
    I bash -c "$LAB/ctl/bin/ssh-manager config set PROBE_USER tuser && $LAB/ctl/bin/ssh-manager config set PROBE_KEY $LAB/tuser_key && $LAB/ctl/bin/ssh-manager config set PROBE_TARGET 10.10.4.2:80" >/dev/null 2>&1
    SM tunnel test main >"$LAB/probe1.log" 2>&1; rc=$?
    check "with probe credentials: authenticated + real forwarding verified" bash -c "[[ $rc == 0 ]] && grep -q 'auth=ok' $LAB/probe1.log && grep -q 'tunnel=ok' $LAB/probe1.log"
    check "tunnel host key pinned for probes" test -s "$LAB/ctl/etc/tunnel_known_hosts"
    I bash -c "$LAB/ctl/bin/ssh-manager config set PROBE_KEY $LAB/out_key" >/dev/null 2>&1
    SM tunnel test main >"$LAB/probe2.log" 2>&1; rc=$?
    check "wrong probe key: authentication failure reported, non-zero exit" bash -c "[[ $rc != 0 ]] && grep -qi 'auth=fail' $LAB/probe2.log"
    I bash -c "$LAB/ctl/bin/ssh-manager config set PROBE_KEY $LAB/tuser_key" >/dev/null 2>&1

    # 8. Firewall integrity: expressions/actions are checked, not just comments.
    local line h expr
    line="$(ip netns exec sm-iran nft -a list chain ip ssh_manager forward | grep 'sshm|main|')"
    h="${line##*# handle }"; expr="$(sed -E 's/^[[:space:]]+//; s/ # handle [0-9]+$//' <<<"$line")"
    ip netns exec sm-iran nft replace rule ip ssh_manager forward handle "$h" "${expr/ accept / drop }"
    check "tampered verdict (accept -> drop, comment kept) detected" bash -c "! $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") doctor --local"
    SM reconcile >"$LAB/tamper.log" 2>&1
    check "tampered rule repaired by reconcile (logged as outside modification)" bash -c "grep -q 'modified outside SSH Manager' $LAB/tamper.log && $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") doctor --local"
    line="$(ip netns exec sm-iran nft -a list chain ip ssh_manager prerouting | grep 'sshm|main|')"
    h="${line##*# handle }"; expr="$(sed -E 's/^[[:space:]]+//; s/ # handle [0-9]+$//' <<<"$line")"
    ip netns exec sm-iran nft replace rule ip ssh_manager prerouting handle "$h" "$(sed -E 's/dnat to [0-9.]+:[0-9]+/dnat to 10.10.4.2:22/' <<<"$expr")"
    check "tampered DNAT target (comment kept) detected" bash -c "! $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") doctor --local"
    SM reconcile >/dev/null 2>&1
    check "tampered DNAT target repaired" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") doctor --local && $(declare -f nat_to); nat_to 'dport 5577 dnat to 10.10.2.2:9444'"
    check "forwarding works after integrity repair" fwd_ok 5577 10.10.4.2 80

    # 9. Management connection changes are verified before they are committed.
    local eb; eb="$(cat "$LAB/ctl/etc/endpoints.conf")"
    SMS endpoint set-admin-port foreign1 2222 --fingerprint "$fp" >"$LAB/setap.log" 2>&1; rc=$?
    check "admin port change to a dead port refused, nothing saved" bash -c "[[ $rc != 0 ]] && [[ \"\$(cat $LAB/ctl/etc/endpoints.conf)\" == '$eb' ]]"
    checknot "set-host with --yes and no fingerprint refused" SMS endpoint set-host foreign1 f1.example.test
    check "known_hosts still holds the original entry" grep -q '^10.10.2.2 ' "$kh"
    check "set-host to a name of the same server (fingerprint verified)" SMS endpoint set-host foreign1 f1.example.test --fingerprint "$fp"
    check "management works via the new host name; old pin removed" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") endpoint test foreign1 >/dev/null && grep -q '^f1.example.test ' $kh && ! grep -q '^10.10.2.2 ' $kh"
    check "set-host back to the address" SMS endpoint set-host foreign1 10.10.2.2 --fingerprint "$fp"
    check "tunnel works after the host changes" fwd_ok 5577 10.10.4.2 80

    # 10. Exit codes: a failed purge never reports success and keeps the endpoint.
    out="$(sha256sum </etc/sshm-endpoint/sshd_config)"
    SMS endpoint remove nosuch --purge >"$LAB/purge0.log" 2>&1; rc=$?
    check "remove of an unknown endpoint refused (usage exit 2)" bash -c "[[ $rc == 2 ]] && grep -q 'No such endpoint' $LAB/purge0.log"
    check "...and no other endpoint was touched" bash -c "test -x /usr/local/sbin/sshm-remote && [[ \"\$(sha256sum </etc/sshm-endpoint/sshd_config)\" == '$out' ]]"
    check "endpoint f3 saved without enrolment (same server, account without the management key)" SMS endpoint add f3 --host 10.10.2.2 --tunnel-port 9100 --admin-port 22 --user outsider --fingerprint "$fp" --no-enroll
    SMS endpoint remove f3 --purge >"$LAB/purge.log" 2>&1; rc=$?
    check "purge failure -> remote-failure exit (11), endpoint kept" bash -c "[[ $rc == 11 ]] && grep -q '^f3 ' $LAB/ctl/etc/endpoints.conf"
    check "removal without purge works" SMS endpoint remove f3
    check "pinned key shared with foreign1 kept after removing f3" SM endpoint test foreign1
    checknot "f3 gone" grep -q '^f3 ' "$LAB/ctl/etc/endpoints.conf"
}

# --- one-operation edits (CLI used by the menu) -------------------------------------------------
tport_of() { awk -v n="$1" '$1==n {print $3}' "$LAB/ctl/etc/endpoints.conf"; }
lport_of() { awk -v n="$1" '$1==n {print $4}' "$LAB/ctl/etc/tunnels.conf"; }
T_edit() {
    : >"$LAB/edit.log"
    check "edit: add managed tunnel e1 (5620 -> foreign1:9620)" SMQ tunnel add e1 --port 5620 --endpoint foreign1 --dest-port 9620
    check "edit: incoming port + destination port + DNS interval in ONE operation" SMQ tunnel edit e1 --port 5621 --dest-port 9621 --dns-interval 120
    check "edit: stored as one consistent definition" grep -Eq '^e1 tcp \* 5621 @foreign1 9621 yes 120$' "$LAB/ctl/etc/tunnels.conf"
    check "edit: foreign server reconfigured automatically (9621 open, 9620 closed)" bash -c "$(declare -f fl); fl 9621 && ! fl 9620"
    check "edit: NAT follows (10.10.2.2:9621)" nat_to '10.10.2.2:9621'
    check "edit: tunnel works on the new ports" fwd_ok 5621 10.10.4.2 80
    checknot "old incoming port 5620 closed" banner_via 5620
    local before; before="$(cat "$LAB/ctl/etc/tunnels.conf")"
    checknot "edit: invalid value refused" SMQ tunnel edit e1 --port 5622 --dest-port 99999
    check "edit: refused edit changed nothing" test "$before" == "$(cat "$LAB/ctl/etc/tunnels.conf")"
    checknot "edit: --endpoint together with --dest refused" SMQ tunnel edit e1 --endpoint foreign1 --dest 10.10.4.2
    local b4; b4="$(cat "$LAB/ctl/etc/tunnels.conf")"
    checknot "edit: managed tunnel is never silently turned into a NAT-only route" SMQ tunnel edit e1 --dest 10.10.4.2 --dest-port 80
    check "edit: refused detach changed nothing" test "$b4" == "$(cat "$LAB/ctl/etc/tunnels.conf")"
    checknot "set: managed tunnel 'dest' to a non-enrolled host refused" SMQ tunnel set e1 dest 10.10.4.2
    check "edit: the foreign server's own IP keeps the tunnel managed" SMQ tunnel edit e1 --dest 10.10.2.2 --dest-port 9622
    check "edit: still managed, foreign1 serves 9622" bash -c "$(declare -f fl); grep -Eq '^e1 tcp \* 5621 @foreign1 9622 ' $LAB/ctl/etc/tunnels.conf && fl 9622"
    checknot "add: --dest with an enrolled server's address refused (use --endpoint)" SMQ tunnel add e9 --port 5629 --dest 10.10.2.2 --dest-port 9622
    check "edit: managed -> NAT-only only with explicit --unmanaged" SMQ tunnel edit e1 --dest 10.10.4.2 --dest-port 80 --unmanaged
    check "edit: plain destination reachable" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 5621) == hello-from-web ]]"
    check "edit: unused foreign port 9622 closed on the foreign server" bash -c "$(declare -f fl); ! fl 9622"
    check "edit: plain -> managed again" SMQ tunnel edit e1 --endpoint foreign1
    check "edit: tunnel works through foreign1's tunnel port" fwd_ok 5621 10.10.4.2 80
    check "edit: delete e1" SMYQ tunnel delete e1
    # Foreign server: one edit, steps applied and verified in order.
    local tp; tp="$(tport_of foreign1)"; local mp; mp="$(lport_of main)"
    check "endpoint edit: nothing to change is a no-op" SMQ endpoint edit foreign1 --admin-port 22 --user sshmadmin
    check "endpoint edit: dedicated tunnel port $tp -> 9450 (coordinated)" SMQ endpoint edit foreign1 --tunnel-port 9450
    check "endpoint edit: main tunnel works on 9450" fwd_ok "$mp" 10.10.4.2 80
    checknot "endpoint edit: unreachable admin port refused" SMQ endpoint edit foreign1 --admin-port 2299
    check "endpoint edit: refused admin port not saved" grep -q '^foreign1 10.10.2.2 9450 22 ' "$LAB/ctl/etc/endpoints.conf"
    check "endpoint edit: tunnel port back to $tp" SMQ endpoint edit foreign1 --tunnel-port "$tp"
    check "endpoint edit: main tunnel works again" fwd_ok "$mp" 10.10.4.2 80
}

# --- interactive menu ----------------------------------------------------------------------------
menu_in() { printf "$1" | I PATH="$LAB/fakessh:$PATH" "$LAB/ctl/bin/ssh-manager" menu; }
tnum() { awk -v n="$1" '!/^[[:space:]]*(#|$)/ {k++} $1==n {print k}' "$LAB/ctl/etc/tunnels.conf"; }
T_menu() {
    mkdir -p "$LAB/fakessh"; : >"$LAB/ssh-calls.log"
    printf '#!/bin/sh\necho "$*" >>%s\nexec /usr/bin/ssh "$@"\n' "$LAB/ssh-calls.log" >"$LAB/fakessh/ssh"; chmod +x "$LAB/fakessh/ssh"
    menu_in '8\n' >"$LAB/menu.out" 2>&1
    check "menu: 8 main items (Manage Tunnels ... Exit)" bash -c "grep -q ' 1) Manage Tunnels' $LAB/menu.out && grep -q ' 2) Manage Foreign Servers' $LAB/menu.out && grep -q ' 5) Update SSH Manager' $LAB/menu.out && grep -q ' 6) Advanced Settings' $LAB/menu.out && grep -q ' 8) Exit' $LAB/menu.out"
    check "menu header: version, service, tunnels, connectivity, auto-recovery" bash -c "grep -q 'SSH MANAGER v$(cat "$REPO/VERSION")' $LAB/menu.out && grep -q 'Service *:' $LAB/menu.out && grep -q 'Tunnels *: [0-9]* active' $LAB/menu.out && grep -q 'Connectivity *:' $LAB/menu.out && grep -q 'Auto-recovery : enabled' $LAB/menu.out"
    check "menu header: incoming port -> destination listed" grep -Eq "main +0\.0\.0\.0:$(lport_of main)/tcp -> 10\.10\.2\.2:[0-9]+" "$LAB/menu.out"
    menu_in '1\n1\n0\n6\n1\n0\n2\n0\n3\n0\n5\n0\n9\n0\n0\n2\n0\n8\n' >"$LAB/menu2.out" 2>&1
    check "menu: opening menus, headers and lists made NO SSH connection" test ! -s "$LAB/ssh-calls.log"
    check "menu: Advanced Settings submenus reachable" bash -c "grep -q 'Advanced Settings' $LAB/menu2.out && grep -q 'Remote helper maintenance' $LAB/menu2.out"
    menu_in '4\n2\n0\n8\n' >"$LAB/menu2b.out" 2>&1
    check "menu: quick check uses no management connection (only optional tunnel probes)" bash -c "grep -q 'Forwarding rules' $LAB/menu2b.out && ! grep -q mgmt_ed25519 $LAB/ssh-calls.log"
    # Manage Tunnels -> Add is managed-only: a non-enrolled host is refused there.
    menu_in '1\n2\nmt0\n5629\n10.10.4.2\n0\n8\n' >"$LAB/menu3a.out" 2>&1
    check "menu: Manage Tunnels add never creates a NAT-only route" bash -c "! grep -q '^mt0 ' $LAB/ctl/etc/tunnels.conf && grep -q 'Unmanaged forwarding' $LAB/menu3a.out"
    # Unmanaged NAT-only forwarding lives under Advanced Settings -> 11.
    menu_in '6\n11\n2\nmt1\n5630\n10.10.4.2\n80\n\n\n0\n0\n8\n' >"$LAB/menu3.out" 2>&1
    check "menu: Advanced -> Unmanaged forwarding: add route" grep -q '^mt1 tcp \* 5630 10.10.4.2 80 yes' "$LAB/ctl/etc/tunnels.conf"
    check "menu: added unmanaged route forwards" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 5630) == hello-from-web ]]"
    menu_in "1\n3\n$(tnum mt1)\n0\n8\n" >"$LAB/menu4a.out" 2>&1
    check "menu: Edit Tunnel points unmanaged routes to Advanced Settings (nothing changed)" bash -c "grep -q 'Advanced Settings -> Unmanaged forwarding' $LAB/menu4a.out && grep -q '^mt1 tcp \* 5630 ' $LAB/ctl/etc/tunnels.conf"
    local un; un="$(awk '!/^[[:space:]]*(#|$)/ && $5 !~ /^@/ {k++} $1=="mt1" {print k}' "$LAB/ctl/etc/tunnels.conf")"
    menu_in "6\n11\n3\n$un\n5631\n\n\n\n\n\n0\n0\n8\n" >"$LAB/menu4.out" 2>&1
    check "menu: unmanaged edit form changes only what was typed (port 5630 -> 5631)" grep -q '^mt1 tcp \* 5631 10.10.4.2 80 yes -' "$LAB/ctl/etc/tunnels.conf"
    check "menu: edited unmanaged route forwards" CL bash -c "$(declare -f http_get); [[ \$(http_get 10.10.1.1 5631) == hello-from-web ]]"
    menu_in "1\n4\n$(tnum mt1)\n0\n8\n" >/dev/null 2>&1
    check "menu: disable tunnel" grep -q '^mt1 .* no -$' "$LAB/ctl/etc/tunnels.conf"
    menu_in "1\n4\n$(tnum mt1)\n0\n8\n" >/dev/null 2>&1
    check "menu: enable tunnel" grep -q '^mt1 .* yes -$' "$LAB/ctl/etc/tunnels.conf"
    menu_in "6\n11\n4\n$un\ny\n0\n0\n8\n" >"$LAB/menu6.out" 2>&1
    check "menu: delete unmanaged route (after confirmation)" bash -c "! grep -q '^mt1 ' $LAB/ctl/etc/tunnels.conf"
    : >"$LAB/ssh-calls.log"
    menu_in '2\n4\n1\n0\n8\n' >"$LAB/menu5.out" 2>&1
    check "menu: foreign server connection test runs on request (SSH used only then)" bash -c "grep -qi 'foreign1' $LAB/menu5.out && test -s $LAB/ssh-calls.log"
}

# --- v2.1.1 regression: Edit Tunnel destination port through the REAL interactive menu --------
mexpect_port() {   # mexpect_port NAME PORT : config, foreign sshd and NAT agree on PORT
    local tp; tp="$(tport_of foreign1)"
    local d; d="$(awk -v n="$1" '$1==n {print $6}' "$LAB/ctl/etc/tunnels.conf")"
    [[ "$d" == "$2" || ( "$d" == "-" && "$tp" == "$2" ) ]] || return 1
    grep -q "^$1 tcp \* [0-9]* @foreign1 " "$LAB/ctl/etc/tunnels.conf" && fl "$2" && nat_to "10.10.2.2:$2"
}
mexpect_two() { mexpect_port "$1" "$2" && mexpect_port "$3" "$4"; }
medit() {   # medit NAME [PORT] [SERVER] [DPORT] [extra answers] : Manage Tunnels -> Edit Tunnel
    menu_in "1\n3\n$(tnum "$1")\n${2:-}\n${3:-}\n${4:-}\n${5:-}0\n8\n"
}
T_menu_dport() {
    check "dport: managed tunnel md1 (5640 -> foreign1:9640)" SMQ tunnel add md1 --port 5640 --endpoint foreign1 --dest-port 9640
    local p out
    # Repeated destination port changes through Edit Tunnel: every one reaches the foreign sshd.
    for p in 9641 9642 9643 9641; do
        medit md1 "" "" "$p" >"$LAB/md.out" 2>&1
        check "dport menu: change to $p applied on foreign1 (sshm-tunnel listening) and NAT" mexpect_port md1 "$p"
        check "dport menu: change to $p reported as configured and verified on the foreign server" grep -q "foreign server 'foreign1' configured and verified on port $p" "$LAB/md.out"
        check "dport menu: tunnel works via $p" fwd_ok 5640 10.10.4.2 80
    done
    check "dport menu: obsolete foreign ports closed" bash -c "$(declare -f fl); ! fl 9640 && ! fl 9642 && ! fl 9643"
    # The foreign server's IP typed in the server field: recognised, stays managed.
    medit md1 "" 10.10.2.2 9644 >"$LAB/md.out" 2>&1
    check "dport menu: IP 10.10.2.2 recognised as foreign server 'foreign1'" grep -q "10.10.2.2 is foreign server 'foreign1'" "$LAB/md.out"
    check "dport menu: still managed, 9644 applied remotely" mexpect_port md1 9644
    # A host that is not an enrolled foreign server: refused, nothing changed, no success.
    local b4; b4="$(cat "$LAB/ctl/etc/tunnels.conf")"
    medit md1 "" 10.10.4.2 >"$LAB/md.out" 2>&1
    check "dport menu: non-enrolled host refused in Edit Tunnel" bash -c "grep -q 'not an enrolled foreign server' $LAB/md.out && ! grep -q 'updated' $LAB/md.out"
    check "dport menu: refused edit changed nothing" test "$b4" == "$(cat "$LAB/ctl/etc/tunnels.conf")"
    # Drift: the foreign server lost the port behind our back; saving the SAME port re-syncs it.
    ip netns exec sm-foreign bash -c "grep -v '^EXTRA_PORTS=' /etc/sshm-endpoint/endpoint.conf | /usr/local/sbin/sshm-remote apply" >/dev/null 2>&1
    check "dport drift: 9644 removed directly on the foreign server (simulated)" bash -c "$(declare -f fl); ! fl 9644"
    medit md1 "" "" 9644 >"$LAB/md.out" 2>&1
    check "dport drift: saving the unchanged port re-applies it on the foreign server" mexpect_port md1 9644
    check "dport drift: tunnel works again" fwd_ok 5640 10.10.4.2 80
    # Port occupied by another service on the foreign server: error shown, rolled back, no success.
    ip netns exec sm-foreign python3 -c 'import socket,time;s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(("0.0.0.0",9645));s.listen();time.sleep(120)' &
    local busy=$!; sleep 0.5
    b4="$(cat "$LAB/ctl/etc/tunnels.conf")"
    medit md1 "" "" 9645 >"$LAB/md.out" 2>&1
    kill "$busy" 2>/dev/null; wait "$busy" 2>/dev/null
    check "dport busy: actual error shown" grep -q 'already used by another service' "$LAB/md.out"
    check "dport busy: no success message" bash -c "! grep -q 'configured and verified' $LAB/md.out"
    check "dport busy: configuration unchanged" test "$b4" == "$(cat "$LAB/ctl/etc/tunnels.conf")"
    check "dport busy: rolled back, 9644 still served by sshm-tunnel" mexpect_port md1 9644
    check "dport busy: tunnel still works" fwd_ok 5640 10.10.4.2 80
    # Damage left by 2.1.0 (managed tunnel silently detached to NAT-only): doctor warns,
    # Edit Tunnel re-attaches it and configures the foreign server.
    sed -i 's/^md1 tcp \* 5640 @foreign1 9644 /md1 tcp * 5640 10.10.2.2 9646 /' "$LAB/ctl/etc/tunnels.conf"
    SM reconcile >/dev/null 2>&1
    SM doctor --local >"$LAB/md.out" 2>&1
    check "dport legacy: doctor flags the NAT-only route to an enrolled foreign server" grep -q "Tunnel 'md1' is an unmanaged NAT-only route to foreign server 'foreign1'" "$LAB/md.out"
    medit md1 "" "" 9646 >"$LAB/md.out" 2>&1
    check "dport legacy: Edit Tunnel explains the re-attach" grep -q "managed by 'foreign1' again" "$LAB/md.out"
    check "dport legacy: re-attached and 9646 configured on foreign1" mexpect_port md1 9646
    check "dport legacy: tunnel works" fwd_ok 5640 10.10.4.2 80
    # Controller reboot (kernel rules and run state gone), then change the port again.
    ip netns exec sm-iran nft delete table ip ssh_manager; rm -rf "$LAB/ctl/run"
    SM boot >/dev/null 2>&1
    check "dport reboot(controller): forwarding restored" fwd_ok 5640 10.10.4.2 80
    medit md1 "" "" 9647 >"$LAB/md.out" 2>&1
    check "dport reboot(controller): next change applied remotely" mexpect_port md1 9647
    # Foreign reboot (dedicated sshd gone until restarted), then change the port again.
    local pid; for pid in $(ip netns pids sm-foreign); do    # only foreign1's dedicated sshd
        grep -qa 'sshm-endpoint/sshd_config' "/proc/$pid/cmdline" 2>/dev/null && kill "$pid"; done; sleep 0.5
    checknot "dport reboot(foreign): dedicated sshd down (simulated)" fl 9647
    ip netns exec sm-foreign /usr/local/sbin/sshm-remote repair >/dev/null 2>&1
    check "dport reboot(foreign): dedicated sshd back on 9647" bash -c "$(declare -f fl); fl 9647"
    medit md1 "" "" 9648 >"$LAB/md.out" 2>&1
    check "dport reboot(foreign): next change applied remotely" mexpect_port md1 9648
    check "dport reboot(foreign): tunnel works" fwd_ok 5640 10.10.4.2 80
    # Application upgrade (configuration preserved), then change the port again.
    out="$(cat "$LAB/ctl/etc/tunnels.conf")"
    I SSHM_ASSUME_YES=1 bash "$REPO/install.sh" --upgrade --no-deps --no-snapshot >/dev/null 2>&1
    check "dport upgrade: tunnels preserved" test "$out" == "$(cat "$LAB/ctl/etc/tunnels.conf")"
    medit md1 "" "" 9649 >"$LAB/md.out" 2>&1
    check "dport upgrade: next change applied remotely" mexpect_port md1 9649
    check "dport upgrade: tunnel works" fwd_ok 5640 10.10.4.2 80
    # Shared foreign port: the menu asks; "no" moves only this tunnel, "yes" moves all.
    check "dport shared: md2 shares 9649" SMQ tunnel add md2 --port 5641 --endpoint foreign1 --dest-port 9649
    medit md1 "" "" 9650 "n\n" >"$LAB/md.out" 2>&1
    check "dport shared: menu asked about the shared port" grep -q 'is shared by' "$LAB/md.out"
    check "dport shared: 'no' moved only md1 (9650), md2 kept 9649" mexpect_two md1 9650 md2 9649
    medit md1 "" "" 9649 >/dev/null 2>&1
    medit md1 "" "" 9651 "y\n" >"$LAB/md.out" 2>&1
    check "dport shared: 'yes' moved both to 9651" mexpect_two md1 9651 md2 9651
    checknot "dport shared: old shared port 9649 closed" fl 9649
    check "dport: delete md1" SMYQ tunnel delete md1
    check "dport: delete md2" SMYQ tunnel delete md2
}

# --- automatic GitHub updates (local repository standing in for github.com) --------------------
GH="$LAB/gh"
gc() { git -C "$GH/work" -c user.name=Test -c user.email=test@example.invalid -c commit.gpgsign=false -c gpg.ssh.program=ssh-keygen "$@"; }
publish() { gc add -A >/dev/null && gc commit -q -m "$1" "${@:2}" && gc push -q -f "$GH/ssh-manager.git" HEAD:stable-2x 2>/dev/null; }
setver() { echo "$1" >"$GH/work/VERSION"; }
cur_ver() { I "$LAB/ctl/bin/ssh-manager" version | awk '{print $2}'; }
T_ghupdate() {
    local cur; cur="$(cat "$REPO/VERSION")"
    local vbase="${cur%.*}" p="${cur##*.}"
    local v1="$vbase.$((p+1))" v2="$vbase.$((p+2))" v3="$vbase.$((p+3))" v4="$vbase.$((p+4))"
    rm -rf "$GH"; mkdir -p "$GH"
    git init -q --bare -b stable-2x "$GH/ssh-manager.git"
    cp -a "$REPO" "$GH/work"; rm -rf "$GH/work/.git" "$GH/work/tests"
    git -C "$GH/work" init -q -b stable-2x
    setver "$v1"
    { echo "# Changelog"; echo; echo "## $v1: test release"; echo "### Added"; echo "* Update manager regression marker"; echo
      sed 1,2d "$REPO/CHANGELOG.md"; } >"$GH/work/CHANGELOG.md"
    publish "release $v1"
    local url="file://$GH/ssh-manager.git" sig_before
    check "update source set to the test repository" SMQ config set UPDATE_REPO "$url"
    checknot "non-GitHub update source refused" SMQ config set UPDATE_REPO https://evil.example.com/ssh-manager
    checknot "plain-http GitHub URL refused" SMQ config set UPDATE_REPO http://github.com/morteza8403/ssh-manager
    SM update check >"$LAB/ghu1.out" 2>&1; local rc=$?
    check "update check: exit 0" test "$rc" == 0
    check "update check: default branch detected dynamically (stable-2x, not main)" grep -q "default branch 'stable-2x'" "$LAB/ghu1.out"
    check "update check: update available $cur -> $v1" grep -q "Update available: $cur -> $v1" "$LAB/ghu1.out"
    check "update check: concise changelog shown" grep -q 'Update manager regression marker' "$LAB/ghu1.out"
    check "update check: signature status reported" grep -q 'not independently signed' "$LAB/ghu1.out"
    check "update check installs nothing" test "$(cur_ver)" == "$cur"
    printf 'n\n' | SM update >/dev/null 2>&1
    check "update without confirmation installs nothing" test "$(cur_ver)" == "$cur"
    sig_before="$(cat "$LAB/ctl/etc/tunnels.conf" "$LAB/ctl/etc/endpoints.conf" "$LAB/ctl/etc/keys/mgmt_ed25519" "$LAB/ctl/etc/known_hosts" "$LAB/ctl/etc/endpoints.d/"*.conf | sha256sum)"
    local mp; mp="$(lport_of main)"
    if SMY update >"$LAB/ghu2.out" 2>&1; then pass "confirmed update from GitHub installs $v1"; else fail "GitHub update"; tail -n 20 "$LAB/ghu2.out"; fi
    check "version is now $v1" test "$(cur_ver)" == "$v1"
    check "tunnels, endpoints, settings, keys and pins preserved" test "$sig_before" == "$(cat "$LAB/ctl/etc/tunnels.conf" "$LAB/ctl/etc/endpoints.conf" "$LAB/ctl/etc/keys/mgmt_ed25519" "$LAB/ctl/etc/known_hosts" "$LAB/ctl/etc/endpoints.d/"*.conf | sha256sum)"
    check "installed commit and branch recorded" bash -c "grep -qx 'commit=$(gc rev-parse HEAD)' $LAB/ctl/lib/SOURCE && grep -qx 'branch=stable-2x' $LAB/ctl/lib/SOURCE && grep -qx 'origin=github' $LAB/ctl/lib/SOURCE"
    check "configuration backed up before the update" bash -c "ls $LAB/ctl/var/backups | grep -q pre-update"
    check "helper compatibility checked after the update" grep -q 'Foreign server helpers' "$LAB/ghu2.out"
    check "forwarding intact after the update" fwd_ok "$mp" 10.10.4.2 80
    SM update check >"$LAB/ghu3.out" 2>&1
    check "update check: up to date" grep -q 'up to date' "$LAB/ghu3.out"
    # Downgrade published upstream: never installed.
    setver "$cur"; publish "older"
    SMY update >"$LAB/ghu4.out" 2>&1
    check "older upstream version refused (no silent downgrade)" bash -c "grep -q OLDER $LAB/ghu4.out && [[ \$($(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") version) == 'ssh-manager $v1' ]]"
    # Broken code upstream: refused before anything is changed.
    setver "$v2"; echo 'if then (' >>"$GH/work/lib/ops.sh"; publish "broken syntax"
    SMY update >"$LAB/ghu5.out" 2>&1; rc=$?
    check "tree with a syntax error refused" bash -c "[[ $rc != 0 ]] && grep -q 'Syntax check failed' $LAB/ghu5.out"
    check "nothing changed after the refused update" test "$(cur_ver)" == "$v1"
    cp "$REPO/lib/ops.sh" "$GH/work/lib/ops.sh"
    # Wrong checksum list.
    (cd "$GH/work" && find bin lib -type f -print0 | xargs -0 sha256sum >SHA256SUMS); echo '# x' >>"$GH/work/lib/menu.sh"; publish "bad sums"
    SMY update >"$LAB/ghu6.out" 2>&1
    check "SHA256SUMS mismatch refused" bash -c "grep -q 'SHA256SUMS' $LAB/ghu6.out && [[ \$($(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") version) == 'ssh-manager $v1' ]]"
    rm -f "$GH/work/SHA256SUMS"; sed -i '$d' "$GH/work/lib/menu.sh"
    # Symlink in the tree.
    ln -s /etc/shadow "$GH/work/lib/evil"; publish "symlink"
    SMY update >"$LAB/ghu7.out" 2>&1
    check "tree with a symlink refused" bash -c "grep -q 'symlinks' $LAB/ghu7.out && [[ \$($(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") version) == 'ssh-manager $v1' ]]"
    rm -f "$GH/work/lib/evil"
    # Signatures.
    publish "unsigned $v2"
    check "UPDATE_SIGNED=required set" SMQ config set UPDATE_SIGNED required
    SMY update >"$LAB/ghu8.out" 2>&1
    check "required signature, no trusted key configured: refused" bash -c "grep -q 'no trusted signing key' $LAB/ghu8.out && [[ \$($(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") version) == 'ssh-manager $v1' ]]"
    rm -f "$LAB/sign_key" "$LAB/sign_key.pub"; ssh-keygen -q -t ed25519 -N '' -C release -f "$LAB/sign_key"
    printf 'release@test namespaces="git" %s\n' "$(cut -d' ' -f1,2 "$LAB/sign_key.pub")" >"$LAB/ctl/etc/update-signers"
    SMY update >"$LAB/ghu9.out" 2>&1
    check "trusted key configured: unsigned commit refused" bash -c "grep -q 'not signed by a trusted key' $LAB/ghu9.out && [[ \$($(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") version) == 'ssh-manager $v1' ]]"
    rm -f "$LAB/other_key" "$LAB/other_key.pub"; ssh-keygen -q -t ed25519 -N '' -f "$LAB/other_key"
    echo "# re-sign" >>"$GH/work/README.md"
    gc add -A; gc -c gpg.format=ssh -c user.signingkey="$LAB/other_key" commit -q -S -m "signed by other"; gc push -q -f "$GH/ssh-manager.git" HEAD:stable-2x
    SMY update >"$LAB/ghu10.out" 2>&1
    check "commit signed by an untrusted key refused" test "$(cur_ver)" == "$v1"
    echo "# re-sign 2" >>"$GH/work/README.md"; gc add -A
    gc -c gpg.format=ssh -c user.signingkey="$LAB/sign_key" commit -q -S -m "signed $v2"; gc push -q -f "$GH/ssh-manager.git" HEAD:stable-2x
    if SMY update >"$LAB/ghu11.out" 2>&1; then pass "commit signed by the trusted key installed ($v2)"; else fail "signed update"; tail -n 15 "$LAB/ghu11.out"; fi
    check "signature recorded as verified" bash -c "grep -q 'Signature : verified' $LAB/ghu11.out && grep -qx 'signed=verified' $LAB/ctl/lib/SOURCE"
    rm -f "$LAB/ctl/etc/update-signers"; SMQ config set UPDATE_SIGNED auto
    # A version that installs but fails its post-install checks: automatic rollback.
    setver "$v3"; sed -i 's/version|--version) echo "ssh-manager $SSHM_VERSION"/version|--version) echo "ssh-manager broken"/' "$GH/work/bin/ssh-manager"; publish "fails post-verify"
    sig_before="$(cat "$LAB/ctl/etc/tunnels.conf" "$LAB/ctl/etc/endpoints.conf" | sha256sum)"
    SMY update >"$LAB/ghu12.out" 2>&1; rc=$?
    check "failed post-install check: exit 10 (rolled back)" test "$rc" == 10
    check "automatic rollback restored $v2" test "$(cur_ver)" == "$v2"
    check "configuration unchanged after automatic rollback" test "$sig_before" == "$(cat "$LAB/ctl/etc/tunnels.conf" "$LAB/ctl/etc/endpoints.conf" | sha256sum)"
    check "forwarding intact after automatic rollback" fwd_ok "$mp" 10.10.4.2 80
    cp "$REPO/bin/ssh-manager" "$GH/work/bin/ssh-manager"
    # Manual rollback steps back through stored versions.
    check "update rollback (manual) -> $v1" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS SSHM_ASSUME_YES=1 "$LAB/ctl/bin/ssh-manager") update rollback >/dev/null 2>&1 && [[ \$($(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") version) == 'ssh-manager $v1' ]]"
    check "forwarding intact after manual rollback" fwd_ok "$mp" 10.10.4.2 80
    # Unreachable / unverifiable source.
    SMQ config set UPDATE_REPO "file://$GH/missing.git"
    SM update check >"$LAB/ghu13.out" 2>&1; rc=$?
    check "unreachable update source: aborted with an explanation (exit 11)" bash -c "[[ $rc == 11 ]] && grep -q 'Cannot reach the update source' $LAB/ghu13.out"
    git init -q --bare "$GH/nohead.git"; git -C "$GH/nohead.git" symbolic-ref HEAD refs/heads/none
    SMQ config set UPDATE_REPO "file://$GH/nohead.git"
    SM update check >"$LAB/ghu14.out" 2>&1; rc=$?
    check "default branch cannot be determined: aborted safely" bash -c "[[ $rc != 0 ]] && grep -qi 'default branch' $LAB/ghu14.out"
    check "nothing installed by the aborted checks" test "$(cur_ver)" == "$v1"
    SMQ config set UPDATE_REPO https://github.com/morteza8403/ssh-manager
    # Back to the version under test.
    check "reinstall the version under test" I SSHM_ASSUME_YES=1 bash "$REPO/install.sh" --upgrade --no-deps
    check "version under test active again ($cur)" test "$(cur_ver)" == "$cur"
    : "$v4"
}

# --- foreign server helper compatibility --------------------------------------------------------
T_helpers() {
    local h=/usr/local/sbin/sshm-remote; cp -p "$h" "$LAB/helper.bak"
    sed -i 's/^VERSION="[0-9.]*"/VERSION="2.0.0"/' "$h"
    SM update helpers </dev/null >"$LAB/helpers1.out" 2>&1
    check "outdated helper detected (UPGRADE REQUIRED)" grep -q 'foreign1 *helper 2.0.0 - UPGRADE REQUIRED' "$LAB/helpers1.out"
    check "current helper on foreign2 reported up to date" grep -q 'foreign2 *helper .* up to date' "$LAB/helpers1.out"
    check "the fix is explained (authorized re-enrolment)" grep -q 'endpoint enroll foreign1' "$LAB/helpers1.out"
    checknot "coordinated change refused while the helper is too old" SMQ endpoint set foreign1 MAX_AUTH_TRIES 4
    check "update helpers --enroll upgrades it with the administrator's key" SMYQ update helpers --enroll --boot-key "$LAB/admin_key"
    check "helper version current again" bash -c "ip netns exec sm-foreign $h version | grep -qx 'sshm-remote $(sed -n 's/^VERSION="\([0-9.]*\)"/\1/p' "$REPO/remote/sshm-remote")'"
    check "forwarding intact after the helper upgrade" fwd_ok "$(lport_of main)" 10.10.4.2 80
    SM update helpers </dev/null >"$LAB/helpers2.out" 2>&1
    check "all helpers up to date" bash -c "! grep -q 'UPGRADE' $LAB/helpers2.out"
}

# --- migration from 2.0.1 (the real previous release) -------------------------------------------
T_migration() {
    local old="$LAB/v201" new="$LAB/v-new" cur; cur="$(cat "$REPO/VERSION")"
    rm -rf "$old" "$new"; mkdir -p "$old"
    git -C "$REPO" archive e408882 2>/dev/null | tar -x -C "$old" || { skip "release 2.0.1 not in git history"; return; }
    check "downgrade the lab to the real 2.0.1 release" I SSHM_ASSUME_YES=1 bash "$old/install.sh" --upgrade --no-deps
    check "running 2.0.1" test "$(cur_ver)" == 2.0.1
    # Administrator-selected settings made with 2.0.1.
    SMQ config set DNS_INTERVAL 600; SMQ config set HEALTH_INTERVAL 120
    SMQ endpoint set foreign1 MAX_AUTH_TRIES 4
    check "2.0.1: settings stored" bash -c "grep -qx MAX_AUTH_TRIES=4 $LAB/ctl/etc/endpoints.d/foreign1.conf && grep -qx DNS_INTERVAL=600 $LAB/ctl/etc/ssh-manager.conf"
    # An endpoint file written before PASSWORD_AUTH existed / with the old default left implicit.
    sed -i '/^PASSWORD_AUTH=/d' "$LAB/ctl/etc/endpoints.d/foreign2.conf"
    local mp sig; mp="$(lport_of main)"
    sig="$(cat "$LAB/ctl/etc/tunnels.conf" "$LAB/ctl/etc/endpoints.conf" "$LAB/ctl/etc/keys/mgmt_ed25519" "$LAB/ctl/etc/known_hosts" | sha256sum)"
    # A long-lived tunnel connection that must survive the migration.
    CL bash -c '"$@" -N -L 42300:10.10.4.2:80 tuser@10.10.1.1 & echo $! >'"$LAB"'/mig.pid' _ "${SSHC[@]}" -i "$LAB/tuser_key" -p "$mp"
    sleep 1.5
    cp -a "$REPO" "$new"; rm -rf "$new/.git"
    (cd "$new" && find bin lib remote systemd install.sh uninstall.sh VERSION -type f -print0 | xargs -0 sha256sum >SHA256SUMS)
    if SMY update "$new" >"$LAB/mig.out" 2>&1; then pass "2.0.1's own update command installs $cur"; else fail "2.0.1 -> $cur"; tail -n 20 "$LAB/mig.out"; fi
    check "running $cur" test "$(cur_ver)" == "$cur"
    check "tunnels, endpoints, keys and host-key pins unchanged" test "$sig" == "$(cat "$LAB/ctl/etc/tunnels.conf" "$LAB/ctl/etc/endpoints.conf" "$LAB/ctl/etc/keys/mgmt_ed25519" "$LAB/ctl/etc/known_hosts" | sha256sum)"
    check "administrator-selected settings kept (DNS 600, health 120, MaxAuthTries 4)" bash -c "grep -qx DNS_INTERVAL=600 $LAB/ctl/etc/ssh-manager.conf && grep -qx HEALTH_INTERVAL=120 $LAB/ctl/etc/ssh-manager.conf && grep -qx MAX_AUTH_TRIES=4 $LAB/ctl/etc/endpoints.d/foreign1.conf"
    check "existing endpoint keeps its old implicit default (PASSWORD_AUTH=no pinned)" grep -qx PASSWORD_AUTH=no "$LAB/ctl/etc/endpoints.d/foreign2.conf"
    check "new settings get their defaults (update source, signature policy)" bash -c "c=\$($(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") config show); grep -qx 'UPDATE_REPO=https://github.com/morteza8403/ssh-manager' <<<\"\$c\" && grep -qx 'UPDATE_SIGNED=auto' <<<\"\$c\""
    check "established tunnel connection survived the migration" CL bash -c "$(declare -f http_get); [[ \$(http_get 127.0.0.1 42300) == hello-from-web ]]"
    kill "$(cat "$LAB/mig.pid")" 2>/dev/null
    check "new tunnels work after the migration" fwd_ok "$mp" 10.10.4.2 80
    check "configuration validates" SM config validate
    check "doctor healthy after the migration" SM doctor
    SMQ config set DNS_INTERVAL 300; SMQ config set HEALTH_INTERVAL 60; SMQ endpoint set foreign1 MAX_AUTH_TRIES 3
}

T_update() {
    local src="$LAB/upd-src"; rm -rf "$src"; cp -a "$REPO" "$src"; rm -rf "$src/.git"
    local cur nv; cur="$(cat "$REPO/VERSION")"; nv="${cur%.*}.$(( ${cur##*.} + 50 ))"
    echo "$nv" >"$src/VERSION"
    (cd "$src" && find bin lib remote systemd install.sh uninstall.sh VERSION -type f -print0 | xargs -0 sha256sum >SHA256SUMS)
    check "offline update from verified source directory" SMY update from "$src"
    check "version updated to $nv" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") version | grep -qx 'ssh-manager $nv'"
    check "forwarding intact after update" fwd_ok "$(lport_of main)" 10.10.4.2 80
    echo tampered >>"$src/lib/common.sh"
    checknot "tampered source refused (checksum; 2.0.x syntax)" SMY update "$src"
    tar -czf "$LAB/rel.tgz" -C "$LAB" upd-src
    checknot "tarball without --sha256 refused" SMY update "$LAB/rel.tgz"
    checknot "tarball with wrong sha256 refused" SMY update "$LAB/rel.tgz" --sha256 "$(printf '0%.0s' {1..64})"
    check "rollback to previous version" SMY update rollback
    check "version back to $cur" bash -c "$(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") version | grep -qx 'ssh-manager $cur'"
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
    check "interactive menu opens and exits (8 = Exit)" bash -c "printf '8\n' | $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") menu"
    check "menu: tunnel list via submenu" bash -c "printf '1\n1\n0\n8\n' | $(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") | grep -q 'main'"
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
    # remote user, auth method (2 = key), key path, trust host key. Nothing else is asked.
    printf '5566\nf1.example.test\n\n\nsshmadmin\n2\n%s\nyes\n' "$LAB/admin_key" \
        | I bash "$REPO/install.sh" --no-deps --allow-private-dest >"$LAB/interactive.log" 2>&1
    check "interactive installer completes" grep -q 'Installation complete' "$LAB/interactive.log"
    check "host key fingerprint shown for confirmation" grep -q 'Compare with the server' "$LAB/interactive.log"
    check "endpoint stored by domain name" grep -q '^foreign1 f1.example.test 8443 22 sshmadmin ' "$LAB/ctl/etc/endpoints.conf"
    checknot "installer does not ask for the DNS interval" grep -qi 'DNS monitoring interval' "$LAB/interactive.log"
    check "defaults: DNS 300 s, health 60 s, recovery + remote repair on" bash -c "c=\$($(printf '%q ' ip netns exec sm-iran env $ENVS "$LAB/ctl/bin/ssh-manager") config show); grep -qx 'DNS_INTERVAL=300' <<<\"\$c\" && grep -qx 'HEALTH_INTERVAL=60' <<<\"\$c\" && grep -qx 'AUTO_RECOVERY=yes' <<<\"\$c\" && grep -qx 'REMOTE_REPAIR=yes' <<<\"\$c\""
    check "defaults: new endpoint has password + PAM on, sessions denied" bash -c "grep -qx PASSWORD_AUTH=yes $LAB/ctl/etc/endpoints.d/foreign1.conf && grep -qx USE_PAM=yes $LAB/ctl/etc/endpoints.d/foreign1.conf && grep -qx SESSION_MODE=deny $LAB/ctl/etc/endpoints.d/foreign1.conf"
    check "tunnel through interactively configured setup" fwd_ok 5566 10.10.4.2 80
    check "uninstall again" SM uninstall --yes --purge-endpoints --no-archive
}

T_units() {
    local d; d="$(mktemp -d)"
    cp "$REPO"/systemd/* "$d/"
    sed -i "s#/usr/local/bin/ssh-manager#/bin/true#" "$d"/*.service
    check "systemd units verify" systemd-analyze verify "$d"/ssh-manager.service "$d"/ssh-manager-reconcile.service "$d"/ssh-manager-reconcile.timer
    # The endpoint unit generated by the helper.
    local src="source <(sed -n '/^EGRESS_DENY_V4=/,/^# egress-check/p;/^render_unit()/,/^}/p' $REPO/remote/sshm-remote); VERSION=2.0.1; SSHD=/usr/sbin/sshd; SSHD_CONF=/etc/ssh/sshd_config; HELPER=/usr/local/sbin/sshm-remote; is_ipv4(){ [[ \$1 =~ ^[0-9.]+\$ ]]; }; local_ipv4s(){ echo 203.0.113.5; echo 10.1.2.3; }; fail(){ echo \"FAIL: \$1\"; exit 9; }"
    bash -c "$src; declare -A C=([BLOCK_PRIVATE_EGRESS]=yes [ALLOWED_SOURCES]=198.51.100.7,10.10.2.1,203.0.113.0/24); render_unit" >"$d/sshm-tunnel.service"
    check "endpoint unit: public ingress source is NOT an egress exception" bash -c "grep '^IPAddressAllow=' $d/sshm-tunnel.service | grep -vq '198.51.100'; ! grep -q '^IPAddressAllow=.*203.0.113' $d/sshm-tunnel.service"
    check "endpoint unit: single private source (/32) is the only private exception" grep -qx 'IPAddressAllow=10.10.2.1' "$d/sshm-tunnel.service"
    check "endpoint unit: private range in ALLOWED_SOURCES refused with egress blocking" bash -c "$src; declare -A C=([BLOCK_PRIVATE_EGRESS]=yes [ALLOWED_SOURCES]=10.10.0.0/16); check_egress_sources | grep -q 'private/local network range'"
    check "endpoint unit: private range accepted when egress blocking is off" bash -c "$src; declare -A C=([BLOCK_PRIVATE_EGRESS]=no [ALLOWED_SOURCES]=10.10.0.0/16); check_egress_sources"
    check "generated endpoint unit verifies" systemd-analyze verify "$d/sshm-tunnel.service"
    check "endpoint unit: KillMode=process keeps sessions on restart" grep -q '^KillMode=process' "$d/sshm-tunnel.service"
    check "endpoint unit: kernel egress policy (IPAddressDeny incl. public local IP)" grep -q '^IPAddressDeny=.*10.0.0.0/8.*203.0.113.5' "$d/sshm-tunnel.service"
    check "endpoint unit: never uses RuntimeDirectory=sshd" bash -c "! grep -q '^RuntimeDirectory' $d/sshm-tunnel.service"
    rm -rf "$d"
}

ALL=(T_units T_install T_dataplane T_restrictions T_accounts T_mgmt_security T_multi T_changes T_dest_ports T_endpoint_firewall T_dns T_recovery T_concurrency
     T_firewall_safety T_inputs T_backup T_audit T_edit T_menu T_menu_dport T_helpers T_migration T_ghupdate T_update T_cli T_legacy T_uninstall T_interactive_install)

[[ "$(id -u)" -eq 0 ]] || { echo "run as root"; exit 2; }
if [[ $# -gt 0 ]]; then SEL=("$@"); else SEL=("${ALL[@]}"); bash "$REPO/tests/topology.sh" up || exit 1; fi
for CUR in "${SEL[@]}"; do echo "== $CUR"; "$CUR"; done
[[ $# -gt 0 ]] || bash "$REPO/tests/topology.sh" down
echo
echo "Passed: $PASS  Failed: $FAIL  Skipped: $SKIP"
(( FAIL == 0 )) || { printf '  - %s\n' "${FAILED[@]}"; exit 1; }
