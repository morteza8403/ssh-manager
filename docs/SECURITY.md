# Security model

Priorities, in order: stable tunnelling, secure remote management, no lock-outs.

## Trust boundaries

| Party | Trusted for |
|---|---|
| Controller (Iran) root | Everything SSH Manager does on both servers. The controller can reconfigure the dedicated tunnel service on enrolled endpoints. |
| Management key (`/etc/ssh-manager/keys/mgmt_ed25519`, 0600) | Running `sshm-remote` verbs on enrolled endpoints. **Nothing else.** |
| `sshm-remote` (foreign) | The trust boundary on the endpoint. It re-validates every argument and setting. |
| Tunnel users | Opening TCP forwards permitted by the endpoint policy. **Nothing else.** |

## Control plane (management)

* **Enrolment.** The administrator's existing access is used exactly once. A password
  is typed into OpenSSH's own prompt and is **never stored or logged**. Alternatively,
  the administrator's existing key is used with `--boot-key`. Sudo prompts appear on a
  TTY when needed.
* **Host keys are pinned before any credential is sent.** With `--fingerprint SHA256:…`
  only the scanned key(s) with exactly that fingerprint are pinned; other keys the
  server offers are discarded, and if none matches nothing is pinned. Without a
  fingerprint, every offered key is shown and must be accepted by typing `yes` on a
  terminal. `--yes` (`SSHM_ASSUME_YES`) **never** accepts an unverified host key: without
  a fingerprint the operation is refused. Keys go to a dedicated `known_hosts` file.
  After that every connection uses `StrictHostKeyChecking=yes` with `UpdateHostKeys=no`.
  A changed host key stops the operation with a `SECURITY:` message. Only an explicit
  `endpoint repin` accepts a new key, under the same rules.
* **Changing the management address is transactional.** `endpoint set-host`,
  `set-admin-port` and `set-user` pin the new host key (rules above), connect with the
  management key over the new settings and check the helper version before anything is
  saved. On failure the old settings and pinned keys are restored. The pinned key of the
  old address is removed only after the change is committed.
* **Dedicated key, restricted on the endpoint:**
  ```
  restrict,command="sudo -n /usr/local/sbin/sshm-remote \"$SSH_ORIGINAL_COMMAND\"" ssh-ed25519 AAAA… ssh-manager-mgmt
  ```
  * `restrict` removes PTY, agent, X11 and port forwarding.
  * The forced command means the key can **only** run the helper.
  * For non-root users, sudoers grants only `NOPASSWD: /usr/local/sbin/sshm-remote`.
    The entry is validated with `visudo -cf` before it is installed.
  * Optionally, `--mgmt-from CIDRS` adds a `from=` restriction.
* **No arbitrary commands.** The controller sends a verb and at most three arguments,
  each matching `^[A-Za-z0-9._-]{1,64}$`. Settings travel on stdin as `KEY=VALUE`. The
  helper accepts only known keys, each with its own validator. Globbing is disabled and
  nothing is `eval`ed. The test suite confirms that `status; touch …`, `$(id)` and
  spaces inside setting values are all refused.
* **Short-lived connections.** Connections are opened only when needed. A batch shares
  one connection through a ControlMaster socket in `/run/ssh-manager/cm` (0700), which
  persists 30 s at most. Connect timeout and keepalives are bounded.
* **The administrative sshd is never modified, restarted or reloaded.** The tunnel unit
  never uses `RuntimeDirectory=sshd`, because stopping it would then delete `/run/sshd`,
  which the admin sshd needs. Auto-repair only touches `sshm-tunnel.service`.
* **Upgrading the helper requires re-enrolment** through the administrator's
  credentials. The management key itself cannot replace the helper's code. (This is why
  the 2.0.1 migration that removes the old account restrictions runs during
  `endpoint enroll`: it keeps the management key from gaining code-replacement power.)

## Data plane (tunnel endpoint)

Restrictions are enforced by native OpenSSH directives, not by a restricted shell:

| Threat | Control |
|---|---|
| Interactive shell, remote commands | `MaxSessions 0` (deny mode) and `ForceCommand /bin/false` |
| PTY | `PermitTTY no` |
| SFTP / SCP | no `Subsystem` line; legacy scp needs exec, which is refused |
| Reverse forwarding | `AllowTcpForwarding local`, `PermitListen none`, `GatewayPorts no` |
| Agent / X11 / tun / unix sockets | `AllowAgentForwarding no`, `X11Forwarding no`, `PermitTunnel no`, `AllowStreamLocalForwarding no` |
| Root login | `PermitRootLogin no`, `DenyUsers root` |
| Which accounts may log in | Decided by the operating system and the external account system, not by SSH Manager (no `AllowGroups`/`AllowUsers`). With `UsePAM yes` (default) the system PAM account stack applies (expiry, `pam_nologin`, `pam_access`, LDAP/SSSD); with `USE_PAM=no` sshd applies its own shadow checks (locked `!`, expiry). |
| Password guessing | passwords allowed by default for new foreign servers since 2.1.0 (`PASSWORD_AUTH=no` for keys only), with `MaxAuthTries 3`, `MaxStartups 10:30:60` (random early drop of unauthenticated connections), `LoginGraceTime 30`, `PermitEmptyPasswords no` and root refused. Servers set up with an older release keep their previous setting (keys only). Use `ALLOWED_SOURCES` to accept logins only from the Iran server's address. |
| Access to local or private services | `IPAddressDeny=` on the unit (cgroup BPF, enforced by the kernel): loopback, link-local, multicast, RFC 1918, CGNAT, `fc00::/7` and the host's own public addresses. Local DNS stubs (`127.0.0.53`) stay allowed so `-D` can resolve names. Optionally `PERMIT_OPEN` (destination allow-list, for example `*:443`) |
| Unauthorized source addresses | optional `ALLOWED_SOURCES`: sshd `Match Address` denies everyone else, plus a kernel drop in the `inet sshm_endpoint` table |

**Ingress allow-lists never widen egress.** systemd's `IPAddressAllow=` applies to both
directions and overrides `IPAddressDeny=`. So `ALLOWED_SOURCES` entries are added to it only
when they fall inside a denied range, and only as single addresses (`/32`). Public sources
need no exception and are never added. With `BLOCK_PRIVATE_EGRESS=yes`, a private
*range* in `ALLOWED_SOURCES` is refused, because it would open egress to the whole range.
The side effect of a private `/32` source is that a tunnel can reach that one address;
`doctor` checks that the policy is actually enforced. It runs a transient unit with
`IPAddressDeny=localhost` (`sshm-remote egress-check`) and reports `NOT ENFORCED` when the
kernel or systemd lacks cgroup BPF.
| `~/.ssh/rc`, environment injection | `PermitUserRC no`, `PermitUserEnvironment no` |

`SESSION_MODE=hold` is for clients that insist on opening a session channel. It allows
one inert session per connection (`ForceCommand exec /bin/cat >/dev/null`). User input
is never executed, and the session ends at channel EOF. Note that this mode runs the
ForceCommand through the account's login shell; accounts whose shell is `nologin`
should stay in `deny` mode.

`UsePAM yes` (default since 2.0.1) applies the same account policy as the system sshd. Like
the system sshd, it opens a PAM session per login (on systemd hosts `pam_systemd` registers
a logind session). `USE_PAM=no` avoids that overhead, but then sshd refuses every account
whose shadow password field starts with `!`, which includes key-only accounts created by
`useradd`.

## Controller-side safety

* **No lock-outs.**
  * The incoming port can never be one of this server's admin sshd ports, which are
    detected with `sshd -T` and by listening sockets.
  * A port with a local listener is refused, because DNAT would hijack its traffic.
  * The foreign tunnel port(s) must differ from the foreign admin port(s); this is
    checked on both sides. A managed destination port is applied to the foreign server
    only after its own checks pass, and the change is committed only after both servers
    are verified end to end.
  * A change that would make the foreign tunnel port unreachable from the controller,
    for example `ALLOWED_SOURCES` excluding the controller, fails verification and is
    rolled back on both servers.
* **Foreign firewall openings** are added only when the host firewall would block the
  dedicated port. They live in SSH Manager's own chain, which keeps earlier admin rules
  ahead of it. With firewalld, only ports SSH Manager opened are ever removed. The admin
  sshd, its port and every unrelated rule stay untouched.
* **Firewall ownership** is described in [ARCHITECTURE.md](ARCHITECTURE.md). SSH Manager
  never flushes or resets anything it does not own, and never changes policies. Rules
  from other software on the same port are reported before you continue.
* **Configuration is data.** Files are parsed line by line with strict per-key
  validators and are never `source`d or `eval`ed. The test suite confirms that
  `$(touch …)` in the config file is not executed. Invalid configuration leaves the
  live rules unchanged.
* **Least privilege on disk.**
  * Configuration files are 0640 root.
  * `keys/` is 0700 and the private key is 0600.
  * Backups are 0700 and exclude the private key.
  * Logs (journald) never contain passwords or keys. Passwords are never handled by
    SSH Manager at all.
* **Concurrency.** One global `flock`. Mutating commands take it *before* reading
  configuration, which prevents lost updates; this is tested with 12 parallel
  operations. The lock descriptor is closed for long-lived children such as the ssh
  ControlMaster. `ssh-manager stop` records the desired state, then calls
  `systemctl stop` **without** holding the lock (the unit's `ExecStop` needs it), and
  removes the rules under the lock afterwards. `ExecStop` waits at most 10 s for the lock
  and removes the rules anyway, so stop and shutdown can never deadlock.
* **Firewall integrity** is checked on the rule expressions, not on comments. For each
  tunnel the live table must contain exactly the expected DNAT target in both NAT chains,
  plus the masquerade and accept expressions. Our table must hold no `drop`, `reject`,
  `redirect`, `queue`, `jump` or `goto`. A digest of the canonical rule text (counters
  and handles removed) must match the one recorded at the last verified apply. Any other
  difference is logged as "modified outside SSH Manager" and repaired.
* **Exit codes are truthful.** A required step that fails gives a non-zero exit. If an
  automatic rollback itself fails, the exit code is `12` and the output names the server
  that needs a manual check. A failed endpoint purge aborts the removal (`11`) unless
  `--force` is given.
* **Updates run only on request and are never installed without confirmation.**
  * `update check` / `update` contact only `UPDATE_REPO`, which must be an
    `https://github.com/OWNER/REPO` URL. The default branch is read from the repository
    (`git ls-remote --symref`); if it cannot be determined, or the source is unreachable,
    the update aborts and nothing changes.
  * git runs with `http.sslVerify=true`, `fetch.fsckObjects=true`, no credential helper,
    and without the user's or system's git configuration, so `url.*.insteadOf`, hooks or a
    custom signing program cannot redirect or weaken it. The downloaded commit is checked
    with `git fsck`, and the branch must still point to it afterwards.
  * **Signatures.** Code downloaded from GitHub is trusted only as far as the TLS
    connection to github.com and the repository's account security, unless a signing key
    is trusted independently. Keys in the *installed* `trust/allowed_signers` or in
    `/etc/ssh-manager/update-signers` (OpenSSH `allowed_signers` format) make a valid
    commit signature (`git verify-commit`, SSH signatures) mandatory. A downloaded tree
    cannot add its own key for the current update. `UPDATE_SIGNED=required` refuses
    updates when no key is configured. The repository currently ships no key: until the
    maintainer publishes one and administrators add it, updates are marked "not
    independently signed" and need an explicit confirmation.
  * Only regular files tracked in the commit are exported (no symlinks, no submodules);
    `SHA256SUMS` is checked if present; every script is syntax-checked (`bash -n`); a
    version older than the installed one is refused. Downloaded code is never run before
    these checks; the first code run is the new `install.sh --upgrade`, after a
    configuration backup and a code snapshot.
  * After installation the new code must report the expected version, validate the
    configuration and keep the forwarding rules in sync; otherwise the snapshot and the
    configuration backup are restored automatically (exit `10`, or `12` if that fails).
  * Offline: `update from DIR` (valid `SHA256SUMS` or confirmation) or
    `update from TARBALL --sha256 HEX`.
  * Foreign helpers are upgraded only by an authorized re-enrolment with the
    administrator's own credentials; the restricted management key cannot replace the
    helper.
* **systemd hardening** on the controller units: `NoNewPrivileges`, `PrivateTmp`,
  `ProtectSystem=full` with explicit `ReadWritePaths`, and `ProtectHome=read-only`.

## Residual risks and limitations

* The controller is the root of trust. A compromised Iran server can reconfigure the
  tunnel service on its endpoints (but not run arbitrary commands with the management
  key). Protect it like any bastion host.
* `IPAddressDeny=` needs systemd with cgroup/BPF support. This is the default on
  Ubuntu 20.04+ and Debian 11+. On hosts without systemd (only used by the test lab) the
  egress policy is not enforced; use `PERMIT_OPEN` there.
* Any account the operating system accepts can reach any public destination unless
  `PERMIT_OPEN` is set. This is the intended function of a tunnel service; which accounts
  exist is the external account system's responsibility.
* Hold mode runs the account's login shell with a fixed command, as described above.
