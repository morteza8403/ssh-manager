# Changelog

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
