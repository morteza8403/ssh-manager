# Changelog

## 2.1.1: Edit Tunnel always configures the foreign server

### Fixed
* **Manage Tunnels → Edit Tunnel did not apply a changed destination port on the foreign
  server.** Root cause: entering the foreign server's domain or IP in the edit form's
  "destination" field silently turned the managed tunnel into an unmanaged NAT-only route;
  only the local NAT rule changed and the edit still reported success. Every later edit of
  that tunnel was NAT-only too. In addition a destination port edit skipped the foreign
  server whenever the saved configuration already listed the port.
* A managed tunnel is never converted to NAT-only silently. The address (domain, IP or
  resolved IP) of an enrolled foreign server is recognised as that server; any other host
  is refused for a managed tunnel unless `--unmanaged` is given.
* Every destination port change of a managed tunnel (menu or `tunnel edit/set`) runs the
  coordinated transaction against the foreign server's actual state, like `endpoint
  set-port`: dedicated sshd configured, `sshd -t`, reload, then the controller checks that
  the port is served by `sshm-tunnel.service` (not just "something listening") and that it
  is reachable; NAT is updated only after that. Failure rolls back both servers and shows
  the real error. Success is reported only after the remote side is verified.
* The foreign helper (2.1.1) waits until the requested ports belong to the dedicated
  sshd's process and fails the apply (restoring the previous configuration) otherwise.

### Changed
* Edit Tunnel asks only for incoming port, foreign server and destination port. Add
  Tunnel creates managed tunnels only.
* Unmanaged NAT-only forwarding moved to Advanced Settings → Unmanaged forwarding (list,
  add, edit, delete). `tunnel add --dest` with an enrolled server's address is refused;
  new `--unmanaged` flag for `tunnel add`, `tunnel edit` and `tunnel set … dest`.
* `doctor` lists tunnels that 2.1.0 turned into NAT-only routes to an enrolled server and
  shows the command to re-attach them; Edit Tunnel re-attaches them in one save.

### Tests
* New menu-driven regression test (`T_menu_dport`): repeated destination port changes,
  IP recognition, refused non-enrolled host, drift re-sync, occupied port rollback,
  re-attaching a 2.1.0-damaged tunnel, after simulated controller and foreign reboots,
  after `install.sh --upgrade`, shared-port prompts.

## 2.1.0: simpler, automatic, self-updating

Upgrade from 2.0.x once with `git pull` + `sudo bash install.sh --upgrade` (or 2.0.x's
`ssh-manager update DIR`); from then on `sudo ssh-manager update` does it. Configuration,
tunnels, foreign servers, keys and established tunnels are kept.

### Automatic GitHub update manager
* `ssh-manager update check`, `update`, `update rollback`, `update helpers [--enroll]`;
  `update from DIR|TARBALL` for servers that cannot reach GitHub. Runs only on request.
* Default branch detected from the repository (`git ls-remote --symref`); only
  `https://github.com/OWNER/REPO` sources (`UPDATE_REPO`); TLS, `fsck`, consistency re-check.
* Commit signatures verified when a trusted SSH signing key is configured
  (`trust/allowed_signers`, `/etc/ssh-manager/update-signers`); `UPDATE_SIGNED=required`.
* Regular files only, `SHA256SUMS`, `bash -n` on every script, no downgrade; backup,
  snapshot, atomic install, post-install checks and automatic rollback (exit 10).
* Shows the installed and upstream version and commit and a concise changelog, and asks
  before installing. Checks foreign helper versions afterwards and guides the authorized
  helper upgrade.

### Simpler menu
* Main menu: Manage Tunnels, Manage Foreign Servers, Start / Stop / Restart, Test &
  Diagnostics, Update SSH Manager, Advanced Settings, Uninstall, Exit.
* Header with version, service, tunnels (incoming → destination), connectivity and
  automatic recovery, from local and cached state only: opening the menu makes no SSH
  connection.
* Tunnel *Edit* is one form for every setting, applied in one coordinated operation;
  foreign server *Edit* changes address, admin port, user and tunnel port in one form.
* Specialised operations (DNS, firewall, security, tunnel-service authentication,
  recovery, resources, logs, backups, remote helper maintenance) are under Advanced Settings.
* New CLI: `tunnel edit NAME [--port] [--listen] [--proto] [--endpoint|--dest] [--dest-port]
  [--dns-interval] [--only-this]` and `endpoint edit NAME [--host] [--admin-port] [--user]
  [--tunnel-port]`.

### Installer and defaults
* The installer asks only for the incoming port, foreign address, foreign tunnel port,
  admin SSH port (default 22), admin user (default root) and the enrolment authentication.
  The DNS interval question is gone (`--dns-interval` still works; default 300 s).
* New foreign servers allow password **and** public-key logins by default
  (`PASSWORD_AUTH=yes`) with the existing protections. Existing foreign servers keep the
  setting they had: an implicit old default is written as `PASSWORD_AUTH=no` on upgrade.
* `config show` prints the effective settings, defaults included.

### Fixed
* Stored versions are ordered by installation time, not by version string; a rollback
  consumes the snapshot it restored, so repeated rollbacks step further back.
* `update` commands load the configuration before reading `UPDATE_REPO`.

## 2.0.1: production-readiness release

This release contains the production-readiness audit, compatibility with externally
managed accounts and automatic remote destination port configuration. Endpoints
enrolled with 2.0.0 must be re-enrolled once from the controller
(`ssh-manager endpoint enroll NAME`): this upgrades the helper and migrates its
configuration. `doctor` lists the endpoints that still need it.

### Accounts are managed outside SSH Manager
* **Removed** `AllowGroups`/`AllowUsers` from the dedicated sshd, the automatic creation of
  the `sshtunnel` group, the `ALLOW_GROUPS`/`ALLOW_USERS` settings, the helper verb
  `ensure-group` and the related menu text. Any account the operating system accepts
  (existing or newly created, in no special group) can tunnel with its own key or
  password. SSH Manager never creates, changes or deletes accounts or groups.
* New `USE_PAM` setting, default `yes`: the system PAM account policy applies (expiry,
  `pam_nologin`, `pam_access`, LDAP/SSSD), the same as for the system sshd. With the old
  `UsePAM no`, sshd refused key-only accounts created by `useradd` (password field `!`).
  `USE_PAM=no` remains available.
* Root login, tunnelling-only access and the refusal of shells, commands, PTY, SFTP and
  SCP are unchanged.
* **Migration:** the helper accepts and drops the obsolete keys; its `migrate` verb is run
  by re-enrolment and re-applies the configuration without the restrictions (validated,
  reloaded, sessions kept). Restoring a pre-2.0.1 remote backup re-renders it without
  them. The controller drops the keys from its per-endpoint files on upgrade.

### Fixed (audit)
* **Intentional stops are persistent.** `endpoint stop` records the desired state on both
  servers and disables the unit. Automatic recovery (`reconcile`, helper `repair`) never
  restarts an intentionally stopped service, also after a reboot. New service
  semantics: `stop --drain` (default; established tunnels continue), `stop --terminate`
  (closes them), `drop-sessions`, and `reload`/`restart` that keep sessions.
* **Host-key pinning.** With `--fingerprint`, only the matching key is pinned; other
  scanned keys are discarded. `--yes` no longer accepts an unverified host key: without
  a fingerprint the operation is refused (installer, `endpoint add`, `repin`,
  `set-host`, `set-admin-port`).
* **Egress policy.** `ALLOWED_SOURCES` no longer adds public addresses or private ranges
  to `IPAddressAllow=` (which also allows egress). Only single private sources are
  added, and private ranges are refused while `BLOCK_PRIVATE_EGRESS=yes`. `doctor`
  verifies actual cgroup/BPF enforcement on the endpoint (`sshm-remote egress-check`).
* **Coordinated backup and restore.** `backup create` also backs up every endpoint and
  records the remote IDs. `backup restore` re-applies every endpoint through the
  coordinated transaction. `endpoint restore` updates the controller (endpoint port,
  settings, NAT) to match the restored foreign configuration, and refuses backups that
  no longer cover the endpoint's tunnels.
* **Lock contention on stop.** `ssh-manager stop` no longer holds the lock while systemd
  runs `ExecStop` (which needs it). `ExecStop` waits at most 10 s, then cleans up anyway.
  `restart` no longer stops and starts through nested locks.
* **Diagnostics** distinguish `tcp`, `banner`, `auth` and `tunnel`. A banner alone is
  "not verified", never success. Optional probe credentials (`PROBE_USER`, `PROBE_KEY`,
  `PROBE_TARGET`) enable authenticated end-to-end tests; tunnel host keys are pinned.
* **Firewall integrity** checks rule expressions and verdicts (DNAT targets, masquerade,
  accept, no foreign verdicts) and a canonical digest, not just comments. Tampering
  behind an intact comment is detected and repaired.
* **Transactional management changes.** `endpoint set-host`, `set-admin-port` and
  `set-user` verify the new management connection (pinned key, helper version) before
  saving, and restore the old settings and keys on failure.
* **Exit codes.** New code `12` when an automatic rollback is incomplete. A failed
  endpoint purge aborts the removal (`11`) instead of reporting success; uninstall
  returns `11` if a purge failed (use `--force` to continue anyway). `start` without
  systemd checks the result.
* **No obsolete exposed ports.** A port removed while the endpoint was unreachable is
  recorded (`pending_sync`), reported by `doctor` and closed automatically by the timer
  once the endpoint is reachable. A setting changed with `endpoint set` is applied
  immediately when the endpoint is deployed.
* The management ControlMaster is closed after enrolment.
* **Unknown endpoint names fell through to the first endpoint.** `ep_idx` failed inside a
  command substitution, so the error only ended a subshell, and for example
  `endpoint remove NOSUCH --purge` uninstalled the first enrolled endpoint. Every endpoint
  subcommand now stops with exit 2. `rssh` also refuses invalid endpoint references.
* Removing an endpoint no longer deletes the pinned host key while another endpoint uses
  the same host and admin port.

### Automatic remote destination port configuration

#### Changed
* **A managed destination port is never a local NAT-only change.** Adding a managed
  tunnel with its own foreign port, editing a tunnel's destination port, endpoint or
  destination, deleting a tunnel, changing an endpoint's tunnel port, deploying a new
  endpoint, `endpoint configure`, restoring a backup and the installer's first tunnel all
  go through one coordinated two-server transaction. The steps: management connection,
  remote port checks, backups on both servers, remote `sshd -t`, firewall and reload,
  verification from Iran, NAT update, end-to-end test, closing obsolete ports, commit.
  Any failure rolls back both servers.
* A managed endpoint's dedicated sshd listens on its tunnel port plus every explicit
  destination port of its tunnels (up to 15).
* Shared foreign ports: the affected tunnels are listed and confirmation is required,
  with a choice of changing the shared port or moving one tunnel (`--only-this`).
* `endpoint add` deploys the tunnel service after enrolment (`--no-deploy` to skip).
* A port-removal-only change still works while the foreign server is unreachable; it is
  re-synchronised automatically (see above).
* The `ALLOWED_SOURCES` setting can no longer lock out the controller: verification fails
  and the change is rolled back.

#### Added
* Endpoint helper 2.0.1:
  * multiple ports (`EXTRA_PORTS`);
  * application-owned firewall openings (`FIREWALL=auto|no`): chain `SSHM-EP-IN` placed
    before catch-all drops, or firewalld runtime ports, re-created at service start;
  * `deconfigure`, `fw-up` and `fw-status` verbs; `status` reports `config_ports` and
    `firewall`.
* Regression tests: remote port changes, shared ports, port conflicts, management
  connection failures, endpoint firewall success and failure, and coordinated rollback
  after verification failure and after a local NAT failure.

#### Fixed
* Helper error messages from a failed remote apply are now shown on the controller.

### Tests
* New regression tests for every item above (accounts, desired state, drain/terminate,
  host-key pinning, egress rendering, coordinated backup/restore, probe levels, firewall
  tampering, transactional management changes, exit codes, pending re-sync).
* `tests/vm-integration.sh`: integration phases for real VMs with systemd as PID 1
  (reboots, timers, recovery, cgroup/BPF enforcement, password enrolment, UFW and
  firewalld, stop timing). Not run by `run-all.sh`.

## 2.0.0: centralized SSH Manager

A full rewrite of `port-forward-5566` as a centralized tunnel manager. The Iran
server is the only management node; foreign servers are thin endpoints.

### Added
* `ssh-manager` CLI with a hierarchical interactive menu and non-interactive commands
  (status/start/stop/restart/logs/doctor/config/version, tunnel, endpoint, backup,
  update, uninstall) and documented exit codes.
* **Multiple tunnels.** Each tunnel has a name, protocol (tcp/udp/both), optional
  listen address, incoming port, destination (managed endpoint or any host:port),
  enabled flag and per-tunnel DNS interval. Conflicts are detected.
* **Multiple foreign endpoints**, each managed over native OpenSSH from the controller:
  * enrolment that uses the admin's existing access once (password at OpenSSH's own
    prompt, or a key) and verifies and pins the host key first;
  * a dedicated management key restricted by forced command to the `sshm-remote`
    helper, with sudoers limited to that helper for non-root users.
* **Dedicated tunnelling-only sshd** on each endpoint (`sshm-tunnel.service`): own
  port, config, host keys and lifecycle. No shell, exec, PTY, SFTP/SCP, reverse/agent/
  X11/tun forwarding, or root. Optional `PERMIT_OPEN`, `ALLOWED_SOURCES` and hold mode.
  Kernel egress policy via `IPAddressDeny=`.
* **Coordinated two-server change of the foreign tunnel port**: dual-port staging,
  verification, NAT switch, end-to-end test, cleanup, and automatic rollback on both
  servers.
* **nftables backend.** One atomic transaction per update, rewritten only on change,
  named per-tunnel traffic counters. The iptables backend remains as a fallback with
  owned `SSHM-*` chains. Scoped FORWARD compatibility for UFW/Docker.
* **DNS monitoring.** Bounded timeout, deterministic choice without flapping,
  exponential backoff, last known IP kept, no lookups for direct-IP destinations,
  private and loopback results refused.
* **Self-healing reconcile timer.** Repairs missing or partial rules, re-applies from
  last-known IPs at boot (works without DNS), restarts the main unit, and auto-repairs
  remote tunnel services with backoff.
* `doctor` diagnostics (config, system, firewall integrity, conflicts, DNS, TCP vs SSH
  banner vs full NAT path, management connection, remote service). Also an on-demand
  dashboard and resource monitoring.
* Local and remote configuration backups, transactional commits with automatic
  rollback, manual restore and rollback.
* Verified updates (SHA256SUMS or `--sha256`) with version rollback.
* Legacy v1 detection and migration. Old rules are removed only after the new ones are
  verified.
* Namespace-based end-to-end suite (209 checks), ShellCheck-clean code, benchmarks,
  and architecture and security documentation.

### Changed
* Nothing is hardcoded: all ports and addresses are configurable and validated.
* Rules are no longer persisted with `netfilter-persistent` (which saved *all* system
  rules). SSH Manager re-applies its own rules at boot.
* Logging goes to journald only. Routine checks are silent and write nothing to disk.

### Removed
* `port-forward-5566.sh/.service/.timer` (superseded; migrated automatically).
* User and account management, quotas and billing are out of scope by design.

### Fixed (compared with v1)
* MASQUERADE was applied to *all* traffic to the destination ip:port. It is now
  limited to connections DNAT-ed by SSH Manager.
* Missing FORWARD handling meant forwarding silently broke under UFW or Docker.
* Managed rules were deleted before replacements were validated, leaving a window
  with no forwarding.
* There was no locking against concurrent runs, and DNS failures had no backoff.
* The log file under `/root` grew without bound.
