# Changelog

## 2.1.0: automatic remote destination port configuration

### Changed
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
  re-synchronised later with `endpoint configure`.
* The `ALLOWED_SOURCES` setting can no longer lock out the controller: verification fails
  and the change is rolled back.

### Added
* Endpoint helper 2.1.0 (re-enrol endpoints once to upgrade):
  * multiple ports (`EXTRA_PORTS`);
  * application-owned firewall openings (`FIREWALL=auto|no`): chain `SSHM-EP-IN` placed
    before catch-all drops, or firewalld runtime ports, re-created at service start;
  * `deconfigure`, `fw-up` and `fw-status` verbs; `status` reports `config_ports` and
    `firewall`.
* Regression tests: remote port changes, shared ports, port conflicts, management
  connection failures, endpoint firewall success and failure, and coordinated rollback
  after verification failure and after a local NAT failure.

### Fixed
* Helper error messages from a failed remote apply are now shown on the controller.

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
