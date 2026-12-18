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
* **Host keys are pinned before any credential is sent.** `ssh-keyscan` fingerprints
  are shown for confirmation, or compared with `--fingerprint SHA256:…`. They are then
  stored in a dedicated `known_hosts` file. After that, every connection uses
  `StrictHostKeyChecking=yes` with `UpdateHostKeys=no`. If a host key changes, the
  operation stops with a `SECURITY:` message. Only an explicit `endpoint repin` (with a
  warning) accepts a new key.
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
  credentials. The management key itself cannot replace the helper's code.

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
| Unauthorized accounts | `AllowGroups` / `AllowUsers` (default group `sshtunnel`) |
| Password guessing | public key only by default, `MaxAuthTries 3`, `MaxStartups 10:30:60`, `LoginGraceTime 30` |
| Access to local or private services | `IPAddressDeny=` on the unit (cgroup BPF, enforced by the kernel): loopback, link-local, multicast, RFC 1918, CGNAT, `fc00::/7` and the host's own addresses. Local DNS stubs (`127.0.0.53`) stay allowed so `-D` can resolve names. Optionally `PERMIT_OPEN` (destination allow-list, for example `*:443`) |
| Unauthorized source addresses | optional `ALLOWED_SOURCES`: sshd `Match Address` denies everyone else, plus a kernel drop in the `inet sshm_endpoint` table |
| `~/.ssh/rc`, environment injection | `PermitUserRC no`, `PermitUserEnvironment no` |

`SESSION_MODE=hold` is for clients that insist on opening a session channel. It allows
one inert session per connection (`ForceCommand exec /bin/cat >/dev/null`). User input
is never executed, and the session ends at channel EOF. Note that this mode runs the
ForceCommand through the account's login shell; accounts whose shell is `nologin`
should stay in `deny` mode.

`UsePAM no` keeps the endpoint light: no PAM session stack and no systemd user instance
per login. With `UsePAM no`, sshd checks account locking and expiry from `/etc/shadow`.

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
  ControlMaster.
* **Updates are never downloaded automatically.**
  * `update` accepts a local directory that has a valid `SHA256SUMS`, or a tarball
    together with the expected `--sha256`.
  * Every script is syntax-checked before the swap.
  * The previous version is kept for `update rollback`.
* **systemd hardening** on the controller units: `NoNewPrivileges`, `PrivateTmp`,
  `ProtectSystem=full` with explicit `ReadWritePaths`, and `ProtectHome=read-only`.

## Residual risks and limitations

* The controller is the root of trust. A compromised Iran server can reconfigure the
  tunnel service on its endpoints (but not run arbitrary commands with the management
  key). Protect it like any bastion host.
* `IPAddressDeny=` needs systemd with cgroup/BPF support. This is the default on
  Ubuntu 20.04+ and Debian 11+. On hosts without systemd (only used by the test lab) the
  egress policy is not enforced; use `PERMIT_OPEN` there.
* Users in the allowed group can reach any public destination unless `PERMIT_OPEN` is
  set. This is the intended function of a tunnel service.
* Hold mode runs the account's login shell with a fixed command, as described above.
