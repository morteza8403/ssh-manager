#!/bin/bash
# =============================================================================
# install.sh - install / upgrade SSH Manager v2 on the controller (Iran) server.
#
# Interactive:      sudo bash install.sh
# Non-interactive:  sudo bash install.sh --yes --port 5566 --endpoint-host example.com \
#                       --tunnel-port 8443 --admin-port 22 --user root [--boot-key ~/.ssh/id_ed25519] \
#                       [--fingerprint SHA256:...] [--dns-interval 300] [--allow-private-dest]
# Plain forwarding without managing the remote server:
#                   sudo bash install.sh --yes --port 5566 --dest example.com --dest-port 8443
# Upgrade code only (keeps configuration):  sudo bash install.sh --upgrade
#
# Idempotent: re-running never duplicates rules, units or configuration.
# Nothing is installed on the foreign server except through the enrolment
# step, which uses the administrator's own SSH access once.
# =============================================================================
set -uo pipefail
umask 022
export LC_ALL=C

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${SSHM_LIB:=/usr/local/lib/ssh-manager}"
: "${SSHM_BIN:=/usr/local/bin/ssh-manager}"
: "${SSHM_UNIT_DIR:=/etc/systemd/system}"
export SSHM_LIB SSHM_BIN SSHM_UNIT_DIR

# shellcheck source=lib/common.sh
source "$SRC/lib/common.sh"
# shellcheck source=lib/config.sh
source "$SRC/lib/config.sh"

UPGRADE=0 SNAPSHOT=1 RECONF=0
OPT_PORT="" OPT_HOST="" OPT_TPORT="" OPT_APORT="" OPT_USER="" OPT_BOOTKEY="" OPT_FP="" OPT_DNS=""
OPT_DEST="" OPT_DPORT="" OPT_PRIVATE=no OPT_EPNAME="foreign1" OPT_TNAME="main" OPT_NO_DEPS=0 OPT_MIGRATE=""
: "${SSHM_ASSUME_YES:=0}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --upgrade) UPGRADE=1 ;;
        --no-snapshot) SNAPSHOT=0 ;;
        --reconfigure) RECONF=1 ;;
        -y|--yes) SSHM_ASSUME_YES=1 ;;
        --port) OPT_PORT="$2"; shift ;;
        --endpoint-host) OPT_HOST="$2"; shift ;;
        --endpoint-name) OPT_EPNAME="$2"; shift ;;
        --tunnel-name) OPT_TNAME="$2"; shift ;;
        --tunnel-port) OPT_TPORT="$2"; shift ;;
        --admin-port) OPT_APORT="$2"; shift ;;
        --user) OPT_USER="$2"; shift ;;
        --boot-key) OPT_BOOTKEY="$2"; shift ;;
        --fingerprint) OPT_FP="$2"; shift ;;
        --dns-interval) OPT_DNS="$2"; shift ;;
        --dest) OPT_DEST="$2"; shift ;;
        --dest-port) OPT_DPORT="$2"; shift ;;
        --no-deps) OPT_NO_DEPS=1 ;;
        --allow-private-dest) OPT_PRIVATE=yes ;;
        --migrate) OPT_MIGRATE=yes ;;
        --no-migrate) OPT_MIGRATE=no ;;
        -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
        *) die "Unknown option: $1" "$E_USAGE" ;;
    esac
    shift
done
export SSHM_ASSUME_YES

require_root
(( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) || die "bash >= 4.4 required."

# --- 1. dependencies (only what is missing, only once) ----------------------------------
install_deps() {
    (( OPT_NO_DEPS )) && return 0
    local -a pkgs=()
    have ssh && have ssh-keygen && have ssh-keyscan || pkgs+=(openssh-client)
    have nft || have iptables-restore || pkgs+=(nftables)
    have ss || pkgs+=(iproute2)
    have flock && have timeout && have getent || pkgs+=(util-linux coreutils libc-bin)
    (( ${#pkgs[@]} )) || return 0
    have apt-get || die "Missing tools (${pkgs[*]}) and apt-get is unavailable."
    note "Missing packages: ${pkgs[*]}"
    confirm "Install them with apt-get?" y || die "Required packages missing."
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "${pkgs[@]}" >/dev/null \
        || die "Package installation failed."
}

# --- 2. files ---------------------------------------------------------------------------------
snapshot_current() {
    [[ -f "$SSHM_LIB/VERSION" ]] || return 0
    local v d; v="$(cat "$SSHM_LIB/VERSION")"
    d="$SSHM_VERSIONS_DIR/$v-$(date +%Y%m%d%H%M%S%N)"
    mkdir -p -m 0700 "$SSHM_VERSIONS_DIR"
    cp -a "$SSHM_LIB" "$d" && note "Previous version $v saved to $d (rollback: ssh-manager update rollback)."
    versions_newest_first | tail -n +4 | while read -r old; do rm -rf -- "${SSHM_VERSIONS_DIR:?}/$old"; done
}

# Where this code came from (shown by `ssh-manager update check`). A SOURCE file
# written by the updater is kept; a git clone is described by its HEAD commit.
write_source_info() {
    local out="$1" url="" br="" c=""
    if [[ -f "$SRC/SOURCE" ]]; then cp -p "$SRC/SOURCE" "$out"; return 0; fi
    if [[ -e "$SRC/.git" ]] && have git; then
        local -a g=(git -c safe.directory="$SRC" -C "$SRC")
        c="$("${g[@]}" rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null)"
        br="$("${g[@]}" symbolic-ref -q --short HEAD 2>/dev/null)"
        url="$("${g[@]}" config --get remote.origin.url 2>/dev/null)"
        [[ "$c" =~ ^[0-9a-f]{40,64}$ ]] || return 0
        # A modified working copy is not that commit.
        [[ -z "$("${g[@]}" status --porcelain 2>/dev/null | head -n1)" ]] || return 0
        [[ "$url" =~ ^[A-Za-z0-9._:/@+-]+$ ]] || url=-
        [[ "$br" =~ ^[A-Za-z0-9._/-]+$ ]] || br=-
        printf 'origin=git-clone\nurl=%s\nbranch=%s\ncommit=%s\nsigned=none\ninstalled=%s\n' "$url" "$br" "$c" "$(date +%Y-%m-%dT%H:%M:%S)" >"$out"
    fi
    return 0
}

install_files() {
    local stage="$SSHM_LIB.new.$$"
    rm -rf -- "$stage"; mkdir -p "$stage"
    cp -a "$SRC/bin" "$SRC/lib" "$SRC/remote" "$SRC/systemd" "$SRC/VERSION" "$SRC/install.sh" "$SRC/uninstall.sh" "$stage/"
    [[ -d "$SRC/docs" ]] && cp -a "$SRC/docs" "$stage/"
    [[ -d "$SRC/trust" ]] && cp -a "$SRC/trust" "$stage/"
    [[ -f "$SRC/CHANGELOG.md" ]] && cp -a "$SRC/CHANGELOG.md" "$stage/"
    write_source_info "$stage/SOURCE"
    chown -R root:root "$stage"; chmod -R go-w "$stage"
    chmod 0755 "$stage/bin/ssh-manager" "$stage/remote/sshm-remote" "$stage/remote/bootstrap.sh"
    # Swap directories (near-atomic; old tree removed only after success).
    if [[ -d "$SSHM_LIB" ]]; then mv "$SSHM_LIB" "$SSHM_LIB.old.$$"; fi
    mv "$stage" "$SSHM_LIB" || { [[ -d "$SSHM_LIB.old.$$" ]] && mv "$SSHM_LIB.old.$$" "$SSHM_LIB"; die "Install failed."; }
    rm -rf -- "$SSHM_LIB.old.$$"
    mkdir -p "$(dirname "$SSHM_BIN")"
    ln -sfn "$SSHM_LIB/bin/ssh-manager" "$SSHM_BIN"
    install -d -m 0750 "$SSHM_ETC" "$SSHM_EPD"; install -d -m 0700 "$SSHM_KEYDIR"
    install -d -m 0750 "$SSHM_VAR" "$SSHM_STATE_DIR"; install -d -m 0700 "$SSHM_BACKUP_DIR"
    if [[ "$SSHM_NO_SYSTEMD" != 1 ]]; then
        local u changed=0
        for u in ssh-manager.service ssh-manager-reconcile.service ssh-manager-reconcile.timer; do
            cmp -s "$SRC/systemd/$u" "$SSHM_UNIT_DIR/$u" || { install -m 0644 "$SRC/systemd/$u" "$SSHM_UNIT_DIR/$u"; changed=1; }
        done
        (( changed )) && systemctl daemon-reload
    fi
    ok "Installed SSH Manager $(cat "$SRC/VERSION") to $SSHM_LIB (command: ssh-manager)."
}

# --- 3. legacy port-forward-5566 detection / migration ---------------------------------------
LEGACY_SCRIPT=/root/port-forward-5566.sh
legacy_present() {
    [[ -f "$LEGACY_SCRIPT" || -f /etc/systemd/system/port-forward-5566.service ]] && return 0
    have iptables-save && iptables-save -t nat 2>/dev/null | grep -q 'auto-forward-5566'
}

# Values are extracted with strict patterns; the legacy script is never executed or sourced.
legacy_value() {
    [[ -f "$LEGACY_SCRIPT" ]] || return 1
    sed -n "s/^readonly $1=\"\\([A-Za-z0-9.-]*\\)\".*/\\1/p" "$LEGACY_SCRIPT" | head -n1
}

legacy_remove_rules() {
    have iptables || return 0
    local chain line
    for chain in PREROUTING POSTROUTING; do
        while line="$(iptables -w 5 -t nat -L "$chain" --line-numbers -n 2>/dev/null | grep -F 'auto-forward-5566' | head -n1 | awk '{print $1}')"; [[ "$line" =~ ^[0-9]+$ ]]; do
            iptables -w 5 -t nat -D "$chain" "$line" || break
        done
    done
    local port ip ips=()
    port="$(legacy_value PORT)"; is_port "${port:-x}" || port=5566
    [[ -f /root/.port-forward-5566.ip ]] && ips+=("$(tr -d '[:space:]' </root/.port-forward-5566.ip)")
    [[ -f "$LEGACY_SCRIPT" ]] && mapfile -t -O "${#ips[@]}" ips < <(sed -n 's/^readonly -a LEGACY_IPS=(\(.*\)).*/\1/p' "$LEGACY_SCRIPT" | tr -d '"' | tr ' ' '\n')
    for ip in "${ips[@]}"; do
        is_ipv4 "$ip" || continue
        while iptables -w 5 -t nat -D PREROUTING -p tcp --dport "$port" -j DNAT --to-destination "$ip:$port" 2>/dev/null; do :; done
        while iptables -w 5 -t nat -D POSTROUTING -p tcp -d "$ip" --dport "$port" -j MASQUERADE 2>/dev/null; do :; done
    done
    # Persisted copy: remove only the legacy lines (backup kept).
    if [[ -f /etc/iptables/rules.v4 ]] && grep -q 'auto-forward-5566' /etc/iptables/rules.v4; then
        cp -p /etc/iptables/rules.v4 "$SSHM_BACKUP_DIR/legacy-rules.v4.$(date +%s)"
        grep -v 'auto-forward-5566' /etc/iptables/rules.v4 | atomic_write /etc/iptables/rules.v4 0640 root:root
    fi
}

legacy_migrate() {
    legacy_present || return 0
    warnp "Legacy port-forward-5566 installation detected."
    local dom port
    dom="$(legacy_value DEST_DOMAIN)"; port="$(legacy_value PORT)"
    if [[ "$OPT_MIGRATE" == no ]]; then note "Migration skipped (--no-migrate). Legacy setup left untouched."; return 0; fi
    if [[ "$OPT_MIGRATE" != yes ]] && ! confirm "Migrate it to SSH Manager v2 (tunnel 'legacy-${port:-5566}')?" y; then
        note "Legacy setup left untouched; avoid configuring the same port twice."; return 0
    fi
    "$SSHM_BIN" tunnel list >/dev/null 2>&1 || true
    if [[ -n "$dom" && -n "$port" ]] && { is_domain "$dom" || is_ipv4 "$dom"; } && is_port "$port"; then
        if ! grep -q "^legacy-$port " "$SSHM_TUNNELS" 2>/dev/null; then
            # The legacy rules currently own this port; our own rule set is
            # added alongside (same destination) and validated before removal.
            printf 'legacy-%s tcp * %s %s %s yes -\n' "$port" "$port" "$dom" "$port" >>"$SSHM_TUNNELS"
            chmod 0640 "$SSHM_TUNNELS"
        fi
        if ! SSHM_RECONCILE_REASON=change "$SSHM_BIN" reconcile --force-dns --no-probe; then
            bad "New forwarding for legacy route could not be validated; legacy rules were NOT removed."
            return 1
        fi
        ok "Legacy route $port -> $dom:$port is now managed by SSH Manager (verified)."
    else
        warnp "Could not read the legacy configuration; only legacy rules/units will be removed after confirmation."
        confirm "Remove the legacy setup anyway?" n || return 0
    fi
    local bk; bk="$SSHM_BACKUP_DIR/legacy-$(date +%Y%m%d-%H%M%S)"; mkdir -p -m 0700 "$bk"
    local f
    for f in "$LEGACY_SCRIPT" /etc/systemd/system/port-forward-5566.service /etc/systemd/system/port-forward-5566.timer \
             /root/.port-forward-5566.ip /etc/sysctl.d/99-port-forward-5566.conf; do
        [[ -f "$f" ]] && cp -p "$f" "$bk/"
    done
    if [[ "$SSHM_NO_SYSTEMD" != 1 ]]; then
        systemctl disable --now port-forward-5566.timer port-forward-5566.service >/dev/null 2>&1 || true
    fi
    legacy_remove_rules
    rm -f "$LEGACY_SCRIPT" /etc/systemd/system/port-forward-5566.service /etc/systemd/system/port-forward-5566.timer \
          /root/.port-forward-5566.ip /etc/sysctl.d/99-port-forward-5566.conf
    [[ "$SSHM_NO_SYSTEMD" != 1 ]] && systemctl daemon-reload
    ok "Legacy port-forward-5566 removed (backup: $bk; its log file /root/port-forward-5566.log was kept)."
}

# --- 4. initial configuration ----------------------------------------------------------------
v_host() { is_ipv4 "$1" || is_domain "$1"; }

initial_config() {
    local port host tport aport user dns auth bootkey="$OPT_BOOTKEY"
    echo
    echo "${C_BLD}Initial configuration${C_RST} (everything not asked uses safe defaults; change it later"
    echo "under Advanced Settings: TCP, automatic firewall backend, DNS check 300 s, health check 60 s,"
    echo "automatic local + remote recovery with rollback, start at boot, configuration backups)"
    echo "Data plane   : SSH clients -> THIS server (incoming port) -> kernel NAT -> foreign dedicated tunnel port"
    echo "Control plane: THIS server -> foreign ADMINISTRATIVE SSH port (management only, on demand)"
    echo
    if [[ -n "$OPT_DEST" ]]; then
        host="$OPT_DEST"; tport="$OPT_DPORT"; port="$OPT_PORT"; dns="${OPT_DNS:-300}"
        v_host "$host" && is_port "$tport" && is_port "$port" && v_dns_interval "$dns" || die "Invalid --dest/--dest-port/--port/--dns-interval." "$E_VALIDATION"
    else
        if [[ "$SSHM_ASSUME_YES" == 1 ]]; then
            port="$OPT_PORT"; host="$OPT_HOST"; tport="$OPT_TPORT"; aport="${OPT_APORT:-22}"; user="${OPT_USER:-root}"; dns="${OPT_DNS:-300}"
            is_port "$port" && v_host "$host" && is_port "$tport" && is_port "$aport" && is_remote_user "$user" && v_dns_interval "$dns" \
                || die "Non-interactive install needs valid --port --endpoint-host --tunnel-port [--admin-port --user --dns-interval]." "$E_VALIDATION"
        else
            ask port  "Iran server incoming tunnel port" "${OPT_PORT:-5566}" is_port
            ask host  "Foreign server domain or IPv4" "$OPT_HOST" v_host
            ask tport "Foreign server DEDICATED TUNNEL port (new sshd instance)" "${OPT_TPORT:-8443}" is_port
            ask aport "Foreign server ADMINISTRATIVE SSH port (your existing sshd)" "${OPT_APORT:-22}" is_port
            ask user  "Remote administrator username" "${OPT_USER:-root}" is_remote_user
            echo "Remote SSH authentication for the one-time enrolment:"
            echo "  1) password  (typed at the OpenSSH prompt; never stored)"
            echo "  2) existing private key"
            ask auth "Choice" "$([[ -n "$bootkey" ]] && echo 2 || echo 1)" v_any_12
            [[ "$auth" == 2 ]] && ask bootkey "Path to your private key" "${bootkey:-/root/.ssh/id_ed25519}" is_key_path
            dns="${OPT_DNS:-300}"
        fi
        [[ "$tport" != "$aport" ]] || die "The dedicated tunnel port must differ from the administrative SSH port." "$E_VALIDATION"
    fi
    CFG=(); CFG[DNS_INTERVAL]="$dns"; CFG[ALLOW_PRIVATE_DEST]="$OPT_PRIVATE"
    cfg_save || die "Cannot write $SSHM_CONF"
    : >"$SSHM_TUNNELS"; chmod 0640 "$SSHM_TUNNELS"
    : >"$SSHM_ENDPOINTS"; chmod 0640 "$SSHM_ENDPOINTS"
    state_set global desired running

    if [[ -n "$OPT_DEST" ]]; then
        "$SSHM_BIN" tunnel add "$OPT_TNAME" --port "$port" --dest "$host" --dest-port "$tport" || die "Tunnel creation failed." "$E_GENERIC"
        return 0
    fi
    local -a eargs=(--host "$host" --tunnel-port "$tport" --admin-port "$aport" --user "$user")
    [[ -n "$bootkey" ]] && eargs+=(--boot-key "$bootkey")
    [[ -n "$OPT_FP" ]] && eargs+=(--fingerprint "$OPT_FP")
    if ! "$SSHM_BIN" endpoint add "$OPT_EPNAME" "${eargs[@]}" --no-deploy; then
        bad "Remote enrolment failed. Fix access and run: ssh-manager endpoint enroll $OPT_EPNAME"
        return 1
    fi
    # One coordinated transaction: remote port check, backups, dedicated sshd + firewall on the
    # foreign server, reachability check, NAT here, end-to-end test; rollback on both on failure.
    if ! "$SSHM_BIN" tunnel add "$OPT_TNAME" --port "$port" --endpoint "$OPT_EPNAME"; then
        bad "Tunnel deployment failed and was rolled back (see above). Retry: ssh-manager tunnel add $OPT_TNAME --port $port --endpoint $OPT_EPNAME"
        return 1
    fi
}
v_any_12() { [[ "$1" == 1 || "$1" == 2 ]]; }

enable_units() {
    [[ "$SSHM_NO_SYSTEMD" == 1 ]] && return 0
    systemctl enable --quiet ssh-manager.service ssh-manager-reconcile.timer
    systemctl start ssh-manager.service ssh-manager-reconcile.timer || warnp "Service start reported an error: systemctl status ssh-manager"
}

# --- main ---------------------------------------------------------------------------------------
echo "${C_BLD}SSH Manager $(cat "$SRC/VERSION") installer (controller / Iran server)${C_RST}"
install_deps
(( SNAPSHOT )) && snapshot_current
install_files

# 2.0.1: account restrictions are no longer managed; drop the obsolete keys
# from the controller's per-endpoint settings (remote copies are migrated by
# the endpoint helper on re-enrolment, or on the next coordinated change).
drop_legacy_epc() {
    local f; for f in "${SSHM_EPD:-$SSHM_ETC/endpoints.d}"/*.conf; do
        [[ -f "$f" ]] && grep -Eq '^ALLOW_(GROUPS|USERS)=' "$f" && sed -i -E '/^ALLOW_(GROUPS|USERS)=/d' "$f"
    done
    return 0
}
drop_legacy_epc

# 2.1.0: new endpoints default to PASSWORD_AUTH=yes. Endpoints that already exist
# keep the behaviour they were deployed with: a setting not written explicitly is
# pinned to the old default, so an upgrade never changes authentication silently.
pin_pre21_defaults() {
    local name f
    [[ -f "$SSHM_ENDPOINTS" ]] || return 0
    while read -r name _; do
        is_route_name "$name" || continue
        f="${SSHM_EPD:-$SSHM_ETC/endpoints.d}/$name.conf"
        if [[ ! -f "$f" ]]; then
            install -d -m 0750 "$(dirname "$f")"; printf 'PASSWORD_AUTH=no\n' >"$f"; chmod 0640 "$f"
        elif ! grep -q '^PASSWORD_AUTH=' "$f"; then
            printf 'PASSWORD_AUTH=no\n' >>"$f"
        fi
    done <"$SSHM_ENDPOINTS"
    return 0
}
pin_pre21_defaults

if (( UPGRADE )); then
    [[ -f "$SSHM_CONF" ]] && { "$SSHM_BIN" config validate >/dev/null && SSHM_RECONCILE_REASON=change "$SSHM_BIN" reconcile --no-probe; } \
        || warnp "Configuration validation/apply after upgrade reported problems: run 'ssh-manager doctor'."
    ok "Upgrade complete."
    exit 0
fi

if [[ -f "$SSHM_CONF" && "$RECONF" == 0 ]]; then
    note "Existing configuration kept ($SSHM_CONF). Use --reconfigure to start over."
    SSHM_RECONCILE_REASON=change "$SSHM_BIN" reconcile --no-probe || warnp "Re-apply reported problems: ssh-manager doctor"
    enable_units
    legacy_migrate
    exit 0
fi

if [[ "$RECONF" == 1 && -f "$SSHM_CONF" ]]; then
    "$SSHM_BIN" backup create >/dev/null 2>&1 && note "Previous configuration backed up."
fi

# Legacy setup must be considered before choosing ports.
if legacy_present && [[ -z "$OPT_PORT$OPT_HOST$OPT_DEST" ]]; then
    CFG=(); cfg_save; : >"$SSHM_TUNNELS"; : >"$SSHM_ENDPOINTS"; chmod 0640 "$SSHM_TUNNELS" "$SSHM_ENDPOINTS"
    state_set global desired running
    legacy_migrate
    enable_units
    note "Add a managed foreign server later with: ssh-manager  (Foreign Server Management)"
    exit 0
fi

initial_config; rc=$?
enable_units
legacy_migrate
if (( rc == 0 )); then
    echo
    ok "Installation complete. Run 'ssh-manager' for the menu or 'ssh-manager doctor' for a full check."
else
    warnp "Installed, but initial configuration is incomplete; run 'ssh-manager' to finish it."
fi
exit "$rc"
