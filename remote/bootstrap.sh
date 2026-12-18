#!/bin/bash
# =============================================================================
# bootstrap.sh - one-time endpoint enrolment, run as root on the foreign
# server over the administrator's own (already authorised) SSH connection.
#
#   bootstrap.sh MGMT_USER PUBKEY_FILE HELPER_FILE [FROM_LIST]
#
# Installs the sshm-remote helper and authorises the controller's dedicated
# management key ONLY for that helper (forced command + "restrict").
# Idempotent: re-running replaces the previous entry (used to upgrade the helper).
# =============================================================================
set -euo pipefail
umask 077
export LC_ALL=C

die() { echo "bootstrap error: $*" >&2; exit 1; }
[[ "$(id -u)" -eq 0 ]] || die "must run as root"
[[ $# -ge 3 && $# -le 4 ]] || die "usage: bootstrap.sh MGMT_USER PUBKEY_FILE HELPER_FILE [FROM_LIST]"

user="$1" pubf="$2" helper="$3" from="${4:-}"
[[ "$user" =~ ^[a-z_][a-z0-9_.-]{0,31}$ ]] || die "invalid user name"
getent passwd "$user" >/dev/null || die "user $user does not exist"
[[ -f "$pubf" && -f "$helper" ]] || die "missing input files"
pub="$(head -n1 "$pubf")"
[[ "$pub" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]{60,100}(\ [A-Za-z0-9@._-]{0,64})?$ ]] || die "invalid management public key"
if [[ -n "$from" ]]; then
    [[ "$from" =~ ^[0-9./,]{7,600}$ ]] || die "invalid source list"
fi
bash -n "$helper" || die "helper failed syntax check"
grep -q '^VERSION="' "$helper" || die "helper file is not sshm-remote"

install -d -m 0755 /usr/local/sbin
install -m 0755 -o root -g root "$helper" /usr/local/sbin/sshm-remote
install -d -m 0755 -o root -g root /etc/sshm-endpoint
printf 'MGMT_USER=%s\n' "$user" >/etc/sshm-endpoint/mgmt.conf
chmod 0600 /etc/sshm-endpoint/mgmt.conf

if [[ "$user" == root ]]; then
    cmd='/usr/local/sbin/sshm-remote \"$SSH_ORIGINAL_COMMAND\"'
    rm -f /etc/sudoers.d/ssh-manager
else
    command -v sudo >/dev/null || die "sudo is required for non-root management users"
    cmd='sudo -n /usr/local/sbin/sshm-remote \"$SSH_ORIGINAL_COMMAND\"'
    tmp="$(mktemp)"
    cat >"$tmp" <<EOF
# SSH Manager: the management key of user $user may run ONLY the endpoint helper.
Defaults!/usr/local/sbin/sshm-remote !requiretty
$user ALL=(root) NOPASSWD: /usr/local/sbin/sshm-remote
EOF
    visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; die "generated sudoers entry failed validation"; }
    install -m 0440 -o root -g root "$tmp" /etc/sudoers.d/ssh-manager
    rm -f "$tmp"
fi

opts="restrict,command=\"$cmd\""
[[ -n "$from" ]] && opts="from=\"$from\",$opts"

home="$(getent passwd "$user" | cut -d: -f6)"
[[ -d "$home" ]] || die "home directory of $user not found"
group="$(id -gn "$user")"
install -d -m 0700 -o "$user" -g "$group" "$home/.ssh"
ak="$home/.ssh/authorized_keys"
touch "$ak"
tmp="$(mktemp "$ak.XXXXXX")"
grep -v 'ssh-manager-mgmt' "$ak" >"$tmp" || true
key_b64="$(awk '{print $2}' <<<"$pub")"
printf '%s ssh-ed25519 %s ssh-manager-mgmt\n' "$opts" "$key_b64" >>"$tmp"
chown "$user:$group" "$tmp"; chmod 0600 "$tmp"
mv -f "$tmp" "$ak"
logger -t sshm-remote -p daemon.notice "SSH Manager management key enrolled for $user" 2>/dev/null || true
# Upgrade path: drop account restrictions written by releases before 2.0.1.
if [[ -f /etc/sshm-endpoint/endpoint.conf ]]; then
    /usr/local/sbin/sshm-remote migrate >/dev/null || echo "bootstrap warning: migration of the tunnel service configuration failed" >&2
fi
echo "bootstrap-ok"
