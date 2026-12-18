#!/bin/bash
# shellcheck shell=bash
# =============================================================================
# update.sh - on-demand updates from the official GitHub repository.
#
# Nothing runs in the background: `ssh-manager update check` and
# `ssh-manager update` contact GitHub only when the administrator asks.
#
# Trust model (in this order):
#   1. Source: only https://github.com/OWNER/REPO (UPDATE_REPO), over TLS with the
#      system CA store; the default branch is read from the repository itself
#      (`git ls-remote --symref`), never assumed.
#   2. Integrity: git fetches the exact commit the branch points to; every object
#      is verified against its SHA-1/SHA-256 object id. The branch head is read a
#      second time and must still be that commit.
#   3. Authenticity: if a trusted signing key is configured (shipped
#      trust/allowed_signers or /etc/ssh-manager/update-signers, OpenSSH format),
#      the commit MUST carry a valid signature by one of those keys. Without a key
#      the update is marked "not independently signed" and needs confirmation;
#      UPDATE_SIGNED=required refuses it.
#   4. Content: only tracked files are exported (git archive), symlinks and
#      unexpected file types are refused, SHA256SUMS (if present) must match, every
#      script must pass `bash -n`, and the version must not be older than the
#      installed one (no silent downgrade).
#   5. Install: backup of configuration + snapshot of the current code, atomic
#      directory swap (install.sh --upgrade), post-install checks, automatic
#      rollback if any check fails.
# =============================================================================

UPD_TMP="" UPD_BRANCH="" UPD_COMMIT="" UPD_VERSION="" UPD_SIGNED="" UPD_SRC="" UPD_DATE=""

upd_cleanup() { [[ -n "$UPD_TMP" && -d "$UPD_TMP" ]] && rm -rf -- "$UPD_TMP"; UPD_TMP=""; }

# KEY=VALUE pairs describing where the installed code came from.
upd_installed() {   # upd_installed KEY
    [[ -f "$SSHM_LIB/SOURCE" ]] || return 0
    sed -n "s/^$1=\\([A-Za-z0-9._:/@+-]*\\)\$/\\1/p" "$SSHM_LIB/SOURCE" | head -n1
}

ver_lt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$1" ]]; }

upd_need_git() {
    have git && return 0
    warnp "Updates are downloaded with git, which is not installed."
    have apt-get || { log_error "Install git and retry."; return "$E_GENERIC"; }
    confirm "Install git now (apt-get install git)?" y || return "$E_GENERIC"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends git >/dev/null || { log_error "git installation failed."; return "$E_GENERIC"; }
}

# Concatenated trusted signers (empty output = no independent key configured).
upd_signers() {
    local f; for f in "$SSHM_LIB/trust/allowed_signers" "$SSHM_ETC/update-signers"; do
        [[ -f "$f" ]] && grep -Ev '^[[:space:]]*(#|$)' "$f"
    done
    return 0
}

# Validate an exported source tree: structure, file types, checksums, syntax.
upd_validate_tree() {
    local d="$1" f
    for f in VERSION install.sh uninstall.sh bin/ssh-manager lib/common.sh lib/config.sh remote/sshm-remote remote/bootstrap.sh systemd/ssh-manager.service; do
        [[ -f "$d/$f" ]] || { log_error "Downloaded tree is incomplete (missing $f)."; return "$E_VALIDATION"; }
    done
    grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+' "$d/VERSION" || { log_error "Downloaded VERSION is malformed."; return "$E_VALIDATION"; }
    if [[ -n "$(find "$d" -type l -o ! -type f ! -type d | head -n1)" ]]; then
        log_error "Downloaded tree contains symlinks or special files; refusing."; return "$E_VALIDATION"
    fi
    if [[ -f "$d/SHA256SUMS" ]]; then
        (cd "$d" && sha256sum -c --quiet --strict SHA256SUMS >/dev/null 2>&1) || { log_error "SHA256SUMS in the downloaded tree does not match its files."; return "$E_VALIDATION"; }
    fi
    while IFS= read -r f; do
        bash -n "$f" 2>/dev/null || { log_error "Syntax check failed: ${f#"$d"/}"; return "$E_VALIDATION"; }
    done < <(find "$d/bin" "$d/lib" "$d/remote" "$d/install.sh" "$d/uninstall.sh" -type f \( -name '*.sh' -o -path '*/bin/*' -o -name sshm-remote \))
    return 0
}

# Fetch and verify the current default-branch head. Sets UPD_* on success.
upd_fetch() {
    upd_need_git || return
    local url; url="$(cfg_get UPDATE_REPO)"
    v_update_repo "$url" || { log_error "Update source '$url' is not an official GitHub repository URL; refusing."; return "$E_VALIDATION"; }
    UPD_TMP="$(mktemp -d)" || return "$E_GENERIC"
    # No user/system git configuration (url.insteadOf, hooks, signing programs) is used;
    # proxies still apply through the standard environment variables.
    local -a g=(env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -c protocol.version=2 -c gpg.ssh.program=ssh-keygen -c core.askPass=/bin/false -c credential.helper= -c http.sslVerify=true -c fetch.fsckObjects=true)
    export GIT_TERMINAL_PROMPT=0
    local head
    head="$(timeout 60 "${g[@]}" ls-remote --symref "$url" HEAD 2>"$UPD_TMP/err")" \
        || { log_error "Cannot reach the update source ($url): $(head -c 300 "$UPD_TMP/err")"; return "$E_REMOTE"; }
    UPD_BRANCH="$(awk '$1=="ref:" && $3=="HEAD" {sub("^refs/heads/","",$2); print $2; exit}' <<<"$head")"
    [[ "$UPD_BRANCH" =~ ^[A-Za-z0-9._/-]{1,200}$ && "$UPD_BRANCH" != *..* ]] \
        || { log_error "Could not determine the repository's default branch; refusing to update."; return "$E_REMOTE"; }
    "${g[@]}" init -q "$UPD_TMP/git" || return "$E_GENERIC"
    timeout 300 "${g[@]}" -C "$UPD_TMP/git" fetch -q --depth=1 --no-tags "$url" "refs/heads/$UPD_BRANCH" 2>"$UPD_TMP/err" \
        || { log_error "Download of branch '$UPD_BRANCH' failed: $(head -c 300 "$UPD_TMP/err")"; return "$E_REMOTE"; }
    UPD_COMMIT="$("${g[@]}" -C "$UPD_TMP/git" rev-parse --verify -q 'FETCH_HEAD^{commit}')" \
        || { log_error "Downloaded data is not a commit."; return "$E_VALIDATION"; }
    "${g[@]}" -C "$UPD_TMP/git" fsck --no-progress --no-dangling "$UPD_COMMIT" >/dev/null 2>&1 || { log_error "Downloaded objects failed integrity verification."; return "$E_VALIDATION"; }
    local again
    again="$(timeout 60 "${g[@]}" ls-remote "$url" "refs/heads/$UPD_BRANCH" 2>/dev/null | awk '{print $1; exit}')"
    [[ "$again" == "$UPD_COMMIT" ]] || { log_error "The branch changed during the download (or the source is inconsistent); try again."; return "$E_REMOTE"; }
    # Authenticity.
    local signers; signers="$(upd_signers)"
    if [[ -n "$signers" ]]; then
        printf '%s\n' "$signers" >"$UPD_TMP/allowed_signers"
        if "${g[@]}" -C "$UPD_TMP/git" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$UPD_TMP/allowed_signers" \
                verify-commit "$UPD_COMMIT" >"$UPD_TMP/sig" 2>&1; then
            UPD_SIGNED=verified
        else
            log_error "Commit ${UPD_COMMIT:0:12} is not signed by a trusted key; refusing to update."
            sed 's/^/        /' "$UPD_TMP/sig" | head -n 5 >&2
            return "$E_VALIDATION"
        fi
    elif [[ "$(cfg_get UPDATE_SIGNED)" == required ]]; then
        log_error "UPDATE_SIGNED=required, but no trusted signing key is configured ($SSHM_ETC/update-signers)."
        return "$E_VALIDATION"
    else
        UPD_SIGNED=none
    fi
    # Content: only regular files (no symlinks, no submodules) are accepted.
    if "${g[@]}" -C "$UPD_TMP/git" ls-tree -r "$UPD_COMMIT" | awk '$1 != "100644" && $1 != "100755" {f=1} END {exit !f}'; then
        log_error "Downloaded tree contains symlinks or submodules; refusing."; return "$E_VALIDATION"
    fi
    mkdir -p "$UPD_TMP/src"
    "${g[@]}" -C "$UPD_TMP/git" archive --format=tar "$UPD_COMMIT" | tar -x -C "$UPD_TMP/src" --no-same-owner --no-same-permissions \
        || { log_error "Could not unpack the downloaded tree."; return "$E_GENERIC"; }
    upd_validate_tree "$UPD_TMP/src" || return
    UPD_VERSION="$(cat "$UPD_TMP/src/VERSION")"
    UPD_DATE="$("${g[@]}" -C "$UPD_TMP/git" log -1 --format=%cs "$UPD_COMMIT" 2>/dev/null)"
    UPD_SRC="$url"
}

# Concise changelog: headings and the first line of each entry, for the versions
# newer than the installed one (at most 25 lines).
upd_changelog() {
    local f="$UPD_TMP/src/CHANGELOG.md" line v n=0 on=0
    [[ -f "$f" ]] || { echo "  (no changelog in this version)"; return 0; }
    while IFS= read -r line; do
        if [[ "$line" =~ ^##\ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
            v="${BASH_REMATCH[1]}"
            ver_lt "$SSHM_VERSION" "$v" || break
            on=1
        elif [[ "$line" == "## "* ]]; then
            (( on )) || continue
        fi
        (( on )) || continue
        [[ "$line" == "## "* || "$line" == "### "* || "$line" == "* "* ]] || continue
        (( n++ >= 25 )) && { echo "  ... (full list: CHANGELOG.md)"; break; }
        echo "  $line"
    done <"$f"
    (( n )) || echo "  (no changelog entries for this version)"
    return 0
}

# Print status; returns 0 = update available, 1 = up to date, other = error.
upd_report() {
    local icommit; icommit="$(upd_installed commit)"
    echo "Installed : $SSHM_VERSION${icommit:+ (commit ${icommit:0:12})}"
    echo "Upstream  : $UPD_VERSION (commit ${UPD_COMMIT:0:12}, ${UPD_DATE:-?}) on default branch '$UPD_BRANCH' of $UPD_SRC"
    case "$UPD_SIGNED" in
        verified) echo "Signature : verified (trusted signing key)" ;;
        *)        echo "Signature : not independently signed (no trusted signing key configured; source authenticated by TLS)" ;;
    esac
    if [[ -n "$icommit" && "$icommit" == "$UPD_COMMIT" ]]; then ok "SSH Manager is up to date."; return 1; fi
    if ver_lt "$UPD_VERSION" "$SSHM_VERSION"; then
        warnp "Upstream version $UPD_VERSION is OLDER than the installed $SSHM_VERSION; it will not be installed."
        return 1
    fi
    if [[ "$UPD_VERSION" == "$SSHM_VERSION" && -z "$icommit" ]]; then
        note "Same version; the installed commit is unknown (installed from a local copy)."
    fi
    ok "Update available: $SSHM_VERSION -> $UPD_VERSION"
    echo "Changes:"; upd_changelog
    return 0
}

update_check() {
    trap upd_cleanup EXIT
    upd_fetch || { local rc=$?; upd_cleanup; return "$rc"; }
    upd_report; local rc=$?
    upd_cleanup
    (( rc <= 1 )) && return 0
    return "$rc"
}

# Post-install verification, run with the NEW code.
upd_post_verify() {
    local want="$1"
    [[ "$("$SSHM_BIN" version 2>/dev/null)" == "ssh-manager $want" ]] || { log_error "Post-install check: 'ssh-manager version' does not report $want."; return 1; }
    "$SSHM_BIN" config validate >/dev/null 2>&1 || { log_error "Post-install check: configuration does not validate with the new version."; return 1; }
    if [[ "$(state_get global desired)" != stopped ]] && tunnels_load >/dev/null 2>&1 && (( ${#T_NAME[@]} )); then
        SSHM_RECONCILE_REASON=change "$SSHM_BIN" reconcile --no-probe >/dev/null 2>&1 || true
        "$SSHM_BIN" doctor --local >/dev/null 2>&1 || { log_error "Post-install check: forwarding rules are not in sync with the new version."; return 1; }
    fi
    return 0
}

# Roll back to the newest stored snapshot (+ configuration backup BID).
upd_rollback_to_snapshot() {
    local bid="${1:-}" prev
    prev="$(versions_newest_first | head -n1)"
    [[ -n "$prev" && -f "$SSHM_VERSIONS_DIR/$prev/install.sh" ]] || { log_error "No stored version to roll back to."; return "$E_ROLLBACK_FAILED"; }
    SSHM_ASSUME_YES=1 bash "$SSHM_VERSIONS_DIR/$prev/install.sh" --upgrade --no-snapshot --no-deps >/dev/null 2>&1 \
        || { log_error "Rollback to $prev failed; manual check required."; return "$E_ROLLBACK_FAILED"; }
    rm -rf -- "${SSHM_VERSIONS_DIR:?}/$prev"    # it is the live version again
    if [[ -n "$bid" ]]; then backup_restore_files "$bid" >/dev/null 2>&1 || log_warn "Configuration backup $bid could not be restored."; fi
    SSHM_RECONCILE_REASON=change "$SSHM_BIN" reconcile --no-probe >/dev/null 2>&1 || true
    note "Rolled back to ${prev%-*}."
}

update_github() {
    trap upd_cleanup EXIT
    note "Checking the official repository..."
    upd_fetch || { local rc=$?; upd_cleanup; die "Update aborted; nothing was changed." "$rc"; }
    upd_report || { upd_cleanup; return 0; }
    [[ "$UPD_SIGNED" == verified ]] || warnp "This update is not independently signed. It comes from $UPD_SRC over TLS; add a trusted key to $SSHM_ETC/update-signers to require signatures."
    confirm "Install SSH Manager $UPD_VERSION now?" n || { upd_cleanup; note "Not installed."; return 0; }
    acquire_lock 60 || { upd_cleanup; return "$E_LOCK"; }
    upd_install_tree "$UPD_TMP/src" "github" "$UPD_SRC" "$UPD_BRANCH" "$UPD_COMMIT" "$UPD_SIGNED"
    local rc=$?; upd_cleanup; return "$rc"
}

# upd_install_tree DIR ORIGIN URL BRANCH COMMIT SIGNED
upd_install_tree() {
    local dir="$1" new; new="$(cat "$dir/VERSION")"
    local bid; bid="$(backup_create pre-update)" || die "Configuration backup failed; nothing was changed." "$E_GENERIC"
    note "Configuration backed up ($bid)."
    # The installer and the post-install checks run ssh-manager commands that take the
    # lock themselves; the backup above was taken while it was held.
    release_lock
    printf 'origin=%s\nurl=%s\nbranch=%s\ncommit=%s\nsigned=%s\ninstalled=%s\n' "$2" "$3" "$4" "$5" "$6" "$(date +%Y-%m-%dT%H:%M:%S)" >"$dir/SOURCE"
    note "Installing $new..."
    if ! SSHM_ASSUME_YES=1 bash "$dir/install.sh" --upgrade --no-deps >"$SSHM_RUN/update.log" 2>&1; then
        bad "Installation of $new failed (log: $SSHM_RUN/update.log); rolling back."
        upd_rollback_to_snapshot "$bid" || return
        return "$E_ROLLBACK"
    fi
    if ! upd_post_verify "$new"; then
        bad "Version $new failed its post-install checks; rolling back automatically."
        upd_rollback_to_snapshot "$bid" || return
        return "$E_ROLLBACK"
    fi
    ok "SSH Manager $new installed and verified (tunnels, endpoints, settings and keys preserved)."
    "$SSHM_BIN" update helpers || true
}

# Report endpoints whose helper is older than this version; optionally re-enrol them.
update_helpers() {
    local enroll=0 bk=""
    while [[ $# -gt 0 ]]; do
        case "$1" in --enroll) enroll=1 ;; --boot-key) bk="${2:-}"; shift ;; *) die "Unknown option: $1" "$E_USAGE" ;; esac; shift
    done
    load_all
    (( ${#E_NAME[@]} )) || return 0
    local want e v need=() rc=0
    want="$(sed -n 's/^VERSION="\([0-9.]*\)"/\1/p' "$SSHM_LIB/remote/sshm-remote" | head -n1)"
    echo "Foreign server helpers (this version ships helper $want, minimum $SSHM_HELPER_MIN):"
    for ((e=0;e<${#E_NAME[@]};e++)); do
        if ! v="$(rssh "$e" version 2>/dev/null)"; then
            printf '  %-14s unreachable (%s) - check later with: ssh-manager update helpers\n' "${E_NAME[e]}" "${SSHM_RSSH_ERR:-no answer}"; rc="$E_REMOTE"; continue
        fi
        rssh_close "$e"; v="${v#sshm-remote }"
        if ! helper_version_ok "sshm-remote $v"; then printf '  %-14s helper %s - UPGRADE REQUIRED (coordinated changes are refused until then)\n' "${E_NAME[e]}" "$v"; need+=("$e")
        elif ver_lt "$v" "$want"; then printf '  %-14s helper %s - upgrade recommended\n' "${E_NAME[e]}" "$v"; need+=("$e")
        else printf '  %-14s helper %s - up to date\n' "${E_NAME[e]}" "$v"; fi
    done
    (( ${#need[@]} )) || return "$rc"
    acquire_lock 60 || return "$E_LOCK"
    echo "The helper is upgraded by an authorized re-enrolment: the administrator's credentials"
    echo "for that server are used once (password at the SSH prompt, or --boot-key), never stored."
    for e in "${need[@]}"; do
        if (( enroll )) || { [[ "$SSHM_ASSUME_YES" != 1 && -t 0 ]] && confirm "Upgrade the helper on ${E_NAME[e]} now?" y; }; then
            remote_bootstrap "$e" "$bk" "" || { rc="$E_REMOTE"; continue; }
            ok "${E_NAME[e]}: helper upgraded."
        else
            note "Later: ssh-manager endpoint enroll ${E_NAME[e]}"
        fi
    done
    return "$rc"
}
