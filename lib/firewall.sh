#!/bin/bash
# shellcheck shell=bash
# =============================================================================
# firewall.sh - kernel NAT forwarding on the controller (Iran) server.
#
# Ownership model (never flushes or resets anything that is not ours):
#   nftables : one table "ip ssh_manager" (prerouting/output/postrouting/forward)
#   iptables : chains SSHM-PRE, SSHM-OUT, SSHM-POST (nat) and SSHM-FWD (filter),
#              each reached through one tagged jump rule.
#   Optional FORWARD compatibility: when another firewall (UFW, Docker, ...)
#   drops forwarded traffic, a tagged jump to SSHM-FWD is inserted in the
#   iptables FORWARD chain; it ACCEPTs only connections DNAT-ed by our rules.
#
# Desired state is passed in the FW_* arrays (only enabled, resolved tunnels).
# Every rule carries a comment "sshm|name|proto|laddr|lport|ip|dport"; the set
# of comments is the rule-set signature used for integrity checks.
# =============================================================================

declare -ga FW_NAME=() FW_PROTO=() FW_LADDR=() FW_LPORT=() FW_IP=() FW_DPORT=() FW_ALL_NAMES=()

fw_reset_desired() { FW_NAME=(); FW_PROTO=(); FW_LADDR=(); FW_LPORT=(); FW_IP=(); FW_DPORT=(); FW_ALL_NAMES=(); }

fw_add_desired() {
    FW_NAME+=("$1"); FW_PROTO+=("$2"); FW_LADDR+=("$3"); FW_LPORT+=("$4"); FW_IP+=("$5"); FW_DPORT+=("$6")
}

_fw_sig() { printf 'sshm|%s|%s|%s|%s|%s|%s' "$1" "$2" "$3" "$4" "$5" "$6"; }

fw_desired_signature() {
    local i
    for ((i=0;i<${#FW_NAME[@]};i++)); do
        _fw_sig "${FW_NAME[i]}" "${FW_PROTO[i]}" "${FW_LADDR[i]}" "${FW_LPORT[i]}" "${FW_IP[i]}" "${FW_DPORT[i]}"; echo
    done | sort -u
}

# --- Backend selection ----------------------------------------------------------
SSHM_FW_BACKEND_CACHED=""
fw_backend() {
    [[ -n "$SSHM_FW_BACKEND_CACHED" ]] && { echo "$SSHM_FW_BACKEND_CACHED"; return 0; }
    local want; want="$(cfg_get FW_BACKEND)"
    local b=""
    case "$want" in
        nftables) have nft && b=nftables ;;
        iptables) have iptables && have iptables-restore && b=iptables ;;
        *)
            if have nft && nft list tables >/dev/null 2>&1; then b=nftables
            elif have iptables && have iptables-restore; then b=iptables; fi ;;
    esac
    [[ -n "$b" ]] || { log_error "No usable firewall backend (need nft or iptables)."; return "$E_FIREWALL"; }
    SSHM_FW_BACKEND_CACHED="$b"; echo "$b"
}

# Does another firewall drop forwarded packets in the iptables FORWARD chain?
fw_forward_needs_compat() {
    case "$(cfg_get FORWARD_COMPAT)" in
        always) return 0 ;; never) return 1 ;;
    esac
    have iptables || return 1
    local s; s="$(iptables -w 5 -S FORWARD 2>/dev/null)" || return 1
    grep -qE '^-P FORWARD (DROP|REJECT)' <<<"$s" && return 0
    grep -qE -- '-j (DROP|REJECT)$' <<<"$s" && return 0
    return 1
}

_nft_proto() {
    case "$1" in tcp) echo "meta l4proto tcp" ;; udp) echo "meta l4proto udp" ;; *) echo "meta l4proto { tcp, udp }" ;; esac
}
_nft_counter_name() { printf 'r_%s' "$1"; }

# --- nftables backend ------------------------------------------------------------------
fw_nft_render() {
    local t="$SSHM_NFT_TABLE" i n c sig proto laddr
    echo "add table ip $t"
    echo "flush table ip $t"
    echo "add chain ip $t prerouting { type nat hook prerouting priority dstnat; policy accept; }"
    echo "add chain ip $t output { type nat hook output priority -100; policy accept; }"
    echo "add chain ip $t postrouting { type nat hook postrouting priority srcnat; policy accept; }"
    echo "add chain ip $t forward { type filter hook forward priority filter; policy accept; }"
    # Named counters (on the forward rule: every packet, both directions) survive
    # rule changes, so traffic statistics are preserved across updates.
    for n in "${FW_ALL_NAMES[@]}"; do echo "add counter ip $t $(_nft_counter_name "$n")"; done
    local -A keep=()
    for n in "${FW_ALL_NAMES[@]}"; do keep[$(_nft_counter_name "$n")]=1; done
    while read -r c; do
        [[ -n "$c" && -z "${keep[$c]:-}" ]] && echo "delete counter ip $t $c"
    done < <(fw_nft_list_counters)
    for ((i=0;i<${#FW_NAME[@]};i++)); do
        sig="$(_fw_sig "${FW_NAME[i]}" "${FW_PROTO[i]}" "${FW_LADDR[i]}" "${FW_LPORT[i]}" "${FW_IP[i]}" "${FW_DPORT[i]}")"
        proto="$(_nft_proto "${FW_PROTO[i]}")"
        laddr=""; [[ "${FW_LADDR[i]}" != "*" ]] && laddr="ip daddr ${FW_LADDR[i]} "
        c="$(_nft_counter_name "${FW_NAME[i]}")"
        echo "add rule ip $t prerouting ${laddr}${proto} th dport ${FW_LPORT[i]} dnat to ${FW_IP[i]}:${FW_DPORT[i]} comment \"$sig\""
        # Locally generated connections to this host's own address (used by
        # 'tunnel test' so the test traverses the real NAT rule).
        echo "add rule ip $t output ${laddr}fib daddr type local ip daddr != 127.0.0.0/8 ${proto} th dport ${FW_LPORT[i]} dnat to ${FW_IP[i]}:${FW_DPORT[i]} comment \"$sig\""
        echo "add rule ip $t postrouting ct status dnat ct original proto-dst ${FW_LPORT[i]} ip daddr ${FW_IP[i]} ${proto} th dport ${FW_DPORT[i]} masquerade comment \"$sig\""
        echo "add rule ip $t forward ct status dnat ct original proto-dst ${FW_LPORT[i]} ct reply ip saddr ${FW_IP[i]} ct reply proto-src ${FW_DPORT[i]} counter name $c accept comment \"$sig\""
    done
}

fw_nft_list_counters() {
    nft list table ip "$SSHM_NFT_TABLE" 2>/dev/null | awk '$1=="counter" && $3=="{" {print $2}'
}

fw_nft_live_signature() {
    nft list table ip "$SSHM_NFT_TABLE" 2>/dev/null \
        | grep -o 'comment "sshm|[^"]*"' | sed 's/^comment "//; s/"$//' | sort | uniq -c \
        | awk '$1==4 {print $2}' | sort -u
}

fw_nft_table_ok() {
    local out; out="$(nft list table ip "$SSHM_NFT_TABLE" 2>/dev/null)" || return 1
    local ch
    for ch in prerouting output postrouting forward; do grep -q "chain $ch {" <<<"$out" || return 1; done
}

fw_nft_apply() {
    local script rc
    script="$(fw_nft_render)"
    if ! rc="$(nft -c -f - <<<"$script" 2>&1)"; then
        log_error "nftables validation failed: $rc"; return "$E_FIREWALL"
    fi
    # One atomic transaction: either the whole new rule set is live or nothing changes.
    if ! rc="$(nft -f - <<<"$script" 2>&1)"; then
        log_error "nftables apply failed: $rc"; return "$E_FIREWALL"
    fi
}

fw_nft_down() { nft list table ip "$SSHM_NFT_TABLE" >/dev/null 2>&1 && nft delete table ip "$SSHM_NFT_TABLE"; return 0; }

fw_nft_counters() {   # prints "name packets bytes"
    nft list table ip "$SSHM_NFT_TABLE" 2>/dev/null | awk '
        $1=="counter" && $3=="{" {n=$2; sub(/^r_/,"",n); getline; print n, $2, $4}'
}

# --- iptables backend --------------------------------------------------------------------
IPT_W=(-w 5)
_ipt_jump_present() { iptables "${IPT_W[@]}" -t "$1" -C "$2" -m comment --comment "$SSHM_TAG" -j "$3" 2>/dev/null; }
_ipt_ensure_jump() {
    local table="$1" chain="$2" target="$3"
    _ipt_jump_present "$table" "$chain" "$target" && return 0
    iptables "${IPT_W[@]}" -t "$table" -I "$chain" 1 -m comment --comment "$SSHM_TAG" -j "$target"
}
_ipt_remove_jump() {
    local table="$1" chain="$2" target="$3"
    while _ipt_jump_present "$table" "$chain" "$target"; do
        iptables "${IPT_W[@]}" -t "$table" -D "$chain" -m comment --comment "$SSHM_TAG" -j "$target" || break
    done
}

_ipt_protos() { case "$1" in both) echo "tcp udp" ;; *) echo "$1" ;; esac; }

fw_ipt_render_nat() {
    local p="$SSHM_IPT_PREFIX" i proto sig d
    echo "*nat"
    echo ":$p-PRE - [0:0]"
    echo ":$p-OUT - [0:0]"
    echo ":$p-POST - [0:0]"
    for ((i=0;i<${#FW_NAME[@]};i++)); do
        sig="$(_fw_sig "${FW_NAME[i]}" "${FW_PROTO[i]}" "${FW_LADDR[i]}" "${FW_LPORT[i]}" "${FW_IP[i]}" "${FW_DPORT[i]}")"
        d=""; [[ "${FW_LADDR[i]}" != "*" ]] && d="-d ${FW_LADDR[i]} "
        for proto in $(_ipt_protos "${FW_PROTO[i]}"); do
            echo "-A $p-PRE ${d}-p $proto -m $proto --dport ${FW_LPORT[i]} -m comment --comment \"$sig\" -j DNAT --to-destination ${FW_IP[i]}:${FW_DPORT[i]}"
            echo "-A $p-OUT ${d}! -d 127.0.0.0/8 -m addrtype --dst-type LOCAL -p $proto -m $proto --dport ${FW_LPORT[i]} -m comment --comment \"$sig\" -j DNAT --to-destination ${FW_IP[i]}:${FW_DPORT[i]}"
            echo "-A $p-POST -d ${FW_IP[i]} -p $proto -m $proto --dport ${FW_DPORT[i]} -m conntrack --ctstate DNAT --ctorigdstport ${FW_LPORT[i]} -m comment --comment \"$sig\" -j MASQUERADE"
        done
    done
    echo "COMMIT"
}

fw_ipt_render_filter() {
    local p="$SSHM_IPT_PREFIX" i proto sig
    echo "*filter"
    echo ":$p-FWD - [0:0]"
    for ((i=0;i<${#FW_NAME[@]};i++)); do
        sig="$(_fw_sig "${FW_NAME[i]}" "${FW_PROTO[i]}" "${FW_LADDR[i]}" "${FW_LPORT[i]}" "${FW_IP[i]}" "${FW_DPORT[i]}")"
        for proto in $(_ipt_protos "${FW_PROTO[i]}"); do
            echo "-A $p-FWD -p $proto -m conntrack --ctstate DNAT --ctorigdstport ${FW_LPORT[i]} --ctreplsrc ${FW_IP[i]} --ctreplsrcport ${FW_DPORT[i]} -m comment --comment \"$sig\" -j ACCEPT"
        done
    done
    echo "COMMIT"
}

fw_ipt_apply() {
    local rc p="$SSHM_IPT_PREFIX"
    # --noflush: only the chains declared in the payload are (re)written.
    if ! rc="$(fw_ipt_render_nat | iptables-restore -w 5 --noflush 2>&1)"; then
        log_error "iptables (nat) apply failed: $rc"; return "$E_FIREWALL"
    fi
    _ipt_ensure_jump nat PREROUTING "$p-PRE" && _ipt_ensure_jump nat OUTPUT "$p-OUT" \
        && _ipt_ensure_jump nat POSTROUTING "$p-POST" || { log_error "Could not install iptables jump rules."; return "$E_FIREWALL"; }
    return 0
}

fw_ipt_live_signature() {
    iptables-save -t nat 2>/dev/null | grep -E "^-A $SSHM_IPT_PREFIX-(PRE|OUT|POST) " \
        | grep -o -- '--comment "\?sshm|[^" ]*' | sed 's/^--comment "\?//' | sort -u \
        | while read -r s; do
            # A signature is complete when PRE, OUT and POST rules exist for it.
            local c; c="$(iptables-save -t nat 2>/dev/null | grep -F -- "$s" | grep -cE "^-A $SSHM_IPT_PREFIX-(PRE|OUT|POST) ")"
            (( c >= 3 )) && echo "$s"
        done
}

fw_ipt_table_ok() {
    local p="$SSHM_IPT_PREFIX"
    _ipt_jump_present nat PREROUTING "$p-PRE" && _ipt_jump_present nat OUTPUT "$p-OUT" \
        && _ipt_jump_present nat POSTROUTING "$p-POST"
}

fw_ipt_down() {
    local p="$SSHM_IPT_PREFIX" c
    _ipt_remove_jump nat PREROUTING "$p-PRE"; _ipt_remove_jump nat OUTPUT "$p-OUT"; _ipt_remove_jump nat POSTROUTING "$p-POST"
    for c in "$p-PRE" "$p-OUT" "$p-POST"; do
        iptables "${IPT_W[@]}" -t nat -F "$c" 2>/dev/null && iptables "${IPT_W[@]}" -t nat -X "$c" 2>/dev/null
    done
    return 0
}

fw_ipt_counters() {
    iptables "${IPT_W[@]}" -t nat -L "$SSHM_IPT_PREFIX-PRE" -n -v -x 2>/dev/null | awk '
        { for (i=1;i<=NF;i++) if ($i ~ /^\/\*$/ || $i ~ /sshm\|/) { s=$0; sub(/.*sshm\|/,"",s); split(s,a,"|"); print a[1], $1, $2; break } }' \
        | awk '{p[$1]+=$2; b[$1]+=$3} END {for (n in p) print n, p[n], b[n]}'
}

# --- FORWARD compatibility (iptables filter, either backend) -----------------------------
fw_compat_apply() {
    local p="$SSHM_IPT_PREFIX" rc
    have iptables-restore || { log_warn "FORWARD compatibility requested but iptables is not installed."; return 0; }
    if ! rc="$(fw_ipt_render_filter | iptables-restore -w 5 --noflush 2>&1)"; then
        log_error "iptables (filter) apply failed: $rc"; return "$E_FIREWALL"
    fi
    _ipt_ensure_jump filter FORWARD "$p-FWD" || return "$E_FIREWALL"
}
fw_compat_present() { have iptables && _ipt_jump_present filter FORWARD "$SSHM_IPT_PREFIX-FWD"; }
fw_compat_down() {
    have iptables || return 0
    _ipt_remove_jump filter FORWARD "$SSHM_IPT_PREFIX-FWD"
    iptables "${IPT_W[@]}" -t filter -F "$SSHM_IPT_PREFIX-FWD" 2>/dev/null && iptables "${IPT_W[@]}" -t filter -X "$SSHM_IPT_PREFIX-FWD" 2>/dev/null
    return 0
}
fw_compat_signature() {
    iptables-save -t filter 2>/dev/null | grep -E "^-A $SSHM_IPT_PREFIX-FWD " \
        | grep -o -- '--comment "\?sshm|[^" ]*' | sed 's/^--comment "\?//' | sort -u
}

# --- Public API -------------------------------------------------------------------------------
fw_live_signature() {
    case "$(fw_backend)" in nftables) fw_nft_live_signature ;; iptables) fw_ipt_live_signature ;; esac
}

# --- Content integrity ----------------------------------------------------------------------
# Comments only name rules; they do not prove what a rule does. After every
# verified apply, the canonical text of everything we own (all expressions,
# targets, actions, hooks, priorities and jump rules; volatile counters and
# handles removed) is hashed and kept in tmpfs. Any later change of a rule's
# match, DNAT target or verdict - even with its comment intact - no longer
# matches and triggers a re-apply.
fw_live_canon() {
    local p="$SSHM_IPT_PREFIX"
    case "$(fw_backend)" in
        nftables) nft list table ip "$SSHM_NFT_TABLE" 2>/dev/null | sed -E 's/(packets|bytes) [0-9]+//g; s/ *# handle [0-9]+//' ;;
        iptables) iptables-save -t nat 2>/dev/null | grep -E -- "(^|-j )$p-(PRE|OUT|POST)( |$)" | sed -E 's/\[[0-9]+:[0-9]+\]//' ;;
    esac
    if have iptables-save; then
        iptables-save -t filter 2>/dev/null | grep -E -- "(^|-j )$p-FWD( |$)" | sed -E 's/\[[0-9]+:[0-9]+\]//'
    fi
}
fw_canon_digest() { fw_live_canon | sha256sum | cut -c1-64; }
fw_desired_digest() { { fw_backend; fw_desired_signature; } | sha256sum | cut -c1-64; }
fw_record_canon() { vstate_set fw canon "$(fw_canon_digest)"; vstate_set fw desired "$(fw_desired_digest)"; }

# Structural check of the rendered nft rules: each tunnel has exactly the
# expected DNAT target, masquerade and accept verdicts (independent of comments).
fw_nft_expr_ok() {
    local out i; out="$(nft list table ip "$SSHM_NFT_TABLE" 2>/dev/null)" || return 1
    # Comments are only labels: drop them before looking at expressions/verdicts.
    out="$(sed -E 's/ comment "[^"]*"$//' <<<"$out")"
    local dp='(th|tcp|udp) dport'
    for ((i=0;i<${#FW_NAME[@]};i++)); do
        local d="${FW_IP[i]//./\\.}:${FW_DPORT[i]}" lp="${FW_LPORT[i]}" ip="${FW_IP[i]//./\\.}"
        [[ "$(grep -cE "(^|[[:space:]])$dp $lp dnat to $d$" <<<"$out")" == 2 ]] || return 1
        grep -qE "ct original proto-dst $lp ip daddr $ip .*$dp ${FW_DPORT[i]} masquerade$" <<<"$out" || return 1
        grep -qE "ct original proto-dst $lp ct reply ip saddr $ip ct reply proto-src ${FW_DPORT[i]} counter name \"?r_[^ ]+\"? accept$" <<<"$out" || return 1
    done
    # Nothing but our own verdicts: no drop/reject/redirect/jump injected into our chains.
    ! grep -qE '(^|[[:space:]])(drop|reject|redirect|queue|jump|goto)([[:space:]]|$)' <<<"$out"
}

# 0 = live rules exactly match the desired set (and helpers are in place).
fw_in_sync() {
    local b; b="$(fw_backend)" || return 1
    case "$b" in
        nftables) fw_nft_table_ok || return 1 ;;
        iptables) fw_ipt_table_ok || return 1 ;;
    esac
    [[ "$(fw_live_signature)" == "$(fw_desired_signature)" ]] || return 1
    if fw_forward_needs_compat; then
        fw_compat_present || return 1
        [[ "$(fw_compat_signature)" == "$(fw_desired_signature)" ]] || return 1
    elif fw_compat_present; then
        return 1
    fi
    [[ "$b" == nftables ]] && { fw_nft_expr_ok || return 1; }
    # Content check against the canonical text recorded at the last verified apply.
    local rc rd; rc="$(vstate_get fw canon)"; rd="$(vstate_get fw desired)"
    [[ -n "$rc" && "$rd" == "$(fw_desired_digest)" && "$rc" == "$(fw_canon_digest)" ]] || return 1
    return 0
}

# Apply the desired rule set atomically, then verify it is really live.
fw_apply() {
    local b; b="$(fw_backend)" || return "$E_FIREWALL"
    case "$b" in
        nftables) fw_nft_apply || return "$E_FIREWALL" ;;
        iptables) fw_ipt_apply || return "$E_FIREWALL" ;;
    esac
    if fw_forward_needs_compat; then
        fw_compat_apply || return "$E_FIREWALL"
    elif fw_compat_present; then
        fw_compat_down
    fi
    if [[ "$(fw_live_signature)" != "$(fw_desired_signature)" ]]; then
        log_error "Firewall verification failed: live rules differ from the desired configuration."
        return "$E_FIREWALL"
    fi
    if [[ "$b" == nftables ]] && ! fw_nft_expr_ok; then
        log_error "Firewall verification failed: live rule expressions differ from the rendered rules."
        return "$E_FIREWALL"
    fi
    fw_record_canon
    return 0
}

fw_down() {
    local b; b="$(fw_backend 2>/dev/null)" || true
    have nft && fw_nft_down
    have iptables && fw_ipt_down
    fw_compat_down
    vstate_set fw canon ""
    return 0
}

fw_counters() {
    case "$(fw_backend)" in nftables) fw_nft_counters ;; iptables) fw_ipt_counters ;; esac
}

# Report DNAT rules from other software on the same port (conflict detection).
fw_foreign_rules_on_port() {
    local port="$1"
    if have nft; then
        nft list ruleset 2>/dev/null | awk -v t="$SSHM_NFT_TABLE" '
            /^table / {cur=$3} cur!=t && /dport/ && /dnat|redirect/ {print "nft table " cur ": " $0}' \
            | grep -E "dport (\{[^}]*\b$port\b|$port\b)" || true
    fi
    if have iptables-save; then
        iptables-save -t nat 2>/dev/null | grep -E -- "--dport $port( |$)" | grep -vE "^-A $SSHM_IPT_PREFIX-" \
            | grep -E 'DNAT|REDIRECT' | sed 's/^/iptables: /' || true
    fi
}

# ip_forward management (persistent drop-in owned by us).
SSHM_SYSCTL_FILE="/etc/sysctl.d/90-ssh-manager.conf"
fw_ensure_ip_forward() {
    [[ "$(cfg_get MANAGE_IP_FORWARD)" == yes ]] || return 0
    if [[ ! -f "$SSHM_SYSCTL_FILE" && "${SSHM_TEST:-0}" != 1 ]]; then
        printf '# Managed by ssh-manager: required for kernel NAT forwarding.\nnet.ipv4.ip_forward = 1\n' \
            | atomic_write "$SSHM_SYSCTL_FILE" 0644 root:root
    fi
    if [[ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" != 1 ]]; then
        [[ -z "$(state_get global ip_forward_before)" ]] && state_set global ip_forward_before 0
        if sysctl -qw net.ipv4.ip_forward=1 2>/dev/null || echo 1 >/proc/sys/net/ipv4/ip_forward; then
            log_info "IPv4 forwarding enabled."
        else
            log_error "Could not enable net.ipv4.ip_forward."; return "$E_FIREWALL"
        fi
    fi
}
