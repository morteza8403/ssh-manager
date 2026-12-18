# Architecture

## Overview

```
                         DATA PLANE (tunnel traffic, kernel only)
 ┌────────────┐   TCP 5566    ┌──────────────────────────────┐   TCP 8443   ┌────────────────────────────┐
 │ SSH client ├──────────────►│ IRAN SERVER (controller)     ├─────────────►│ FOREIGN SERVER (endpoint)  │
 │ ssh -D/-L  │               │  nft table ip ssh_manager    │  DNAT +      │  sshm-tunnel.service       │
 └────────────┘               │   prerouting: dnat           │  MASQUERADE  │  (dedicated sshd, :8443,   │
                              │   postrouting: masquerade    │              │   tunnelling-only config)  │
                              │   forward: scoped accept     │              │         │ forwarded TCP     │
                              │                              │              │         ▼ (PermitOpen,      │
                              │  ssh-manager (CLI, on demand)│              │   IPAddressDeny egress)    │
                              │  ssh-manager-reconcile.timer │   TCP 22     │                            │
                              │   (DNS, integrity, health) ──┼─────────────►│  admin sshd :22 (untouched)│
                              └──────────────────────────────┘ CONTROL PLANE│   └ forced command:        │
                                                               (on demand,  │     /usr/local/sbin/       │
                                                                pinned host │     sshm-remote VERB       │
                                                                key, 30 s   └────────────────────────────┘
                                                                multiplex)
```

* **Data plane:** client → Iran incoming port → kernel DNAT → foreign dedicated tunnel
  port. No userspace process on the Iran server touches tunnel packets.
* **Control plane:** `ssh-manager` → foreign *administrative* sshd → `sshm-remote`
  helper. The connection opens only when an operation needs it. One batch of
  operations shares it through an OpenSSH ControlMaster that lives at most 30 s.
  Tunnel traffic never uses this connection.

## Components

### Controller (Iran)

| Module | Responsibility |
|---|---|
| `bin/ssh-manager` | CLI dispatcher, non-interactive commands |
| `lib/common.sh` | paths, logging (journald), strict validators, atomic writes, global `flock` |
| `lib/config.sh` | parses all files as data (never `source`d), with a validator per key and per field |
| `lib/firewall.sh` | nftables / iptables backends, FORWARD compatibility, integrity signatures |
| `lib/reconcile.sh` | DNS monitoring, desired-vs-live reconciliation, health probes, remote auto-repair |
| `lib/remote.sh` | OpenSSH control plane: pinning, enrolment, `rssh`, status cache |
| `lib/ops.sh` | backups, transactional commit with rollback, coordinated two-server changes, path tests |
| `lib/diag.sh` | doctor, dashboard, on-demand resource monitoring |
| `lib/update.sh` | on-demand GitHub update manager: source pinning, default-branch detection, integrity/signature/content checks, atomic install, post-checks, automatic rollback, helper compatibility |
| `lib/menu.sh` | interactive menu (plain bash, 8 main items); the header uses only local and cached state, never a remote connection |
| `remote/sshm-remote` | endpoint helper (copied to the foreign server at enrolment) |
| `remote/bootstrap.sh` | one-time enrolment script (runs on the foreign server via the admin's own SSH) |

### Endpoint (foreign)

* `sshm-tunnel.service` runs `sshd -D -f /etc/sshm-endpoint/sshd_config` with its own
  host keys, PID file and port. It has `KillMode=process`, so restarts and reloads keep
  established tunnel sessions; `Restart=on-failure` with a start limit; and
  `IPAddressDeny=` for the egress policy.
* `sshm-remote`: a fixed set of verbs, each with validated arguments. It is the trust
  boundary on the foreign server, so it re-validates every setting.
* No daemon, no timer and no cron job is added on the foreign server.

## Desired-state reconciliation

The configuration on the controller is the source of truth. Each reconcile run:

1. Takes the global lock. A timer run skips if an administrator operation holds it.
2. Resolves destinations that are due, with these rules:
   * Lookups use `getent ahostsv4` with a timeout, so `/etc/hosts` overrides work.
   * Answers are sorted numerically. The current IP is kept while DNS still publishes
     it, so round-robin records do not cause flapping. Otherwise the lowest address
     is chosen.
   * Loopback, multicast, reserved and local addresses are always rejected. Private
     ranges are rejected unless `ALLOW_PRIVATE_DEST=yes`.
   * On failure the last known IP is kept. Retries back off 30 s → 60 s → … up to
     `DNS_BACKOFF_MAX`.
   * Direct-IP destinations never trigger a lookup.
3. Builds the desired rule set. Each rule carries a comment
   `sshm|name|proto|laddr|lport|ip|dport`; the sorted set of comments is the
   **signature**.
4. Compares that signature with the live one, in a single `nft list table` call. It
   also checks the rule *expressions* (DNAT targets, masquerade and accept verdicts, no
   foreign verdicts in our table) and a digest of the canonical rule text recorded at the
   last verified apply, so a rule edited behind a correct comment is still detected.
   Rules are rewritten **only if they differ**. In that case the whole table is
   replaced in **one atomic nft transaction**, checked first with `nft -c`, and the
   result is verified afterwards.
5. Probes health on a schedule:
   * Endpoints get an SSH-banner probe (health `ssh-banner`; the timer never logs in);
     unmanaged destinations get a TCP connect. `tunnel test`, `doctor` and the
     coordinated transaction can go further with `PROBE_USER`/`PROBE_KEY`/`PROBE_TARGET`:
     authenticated login (`auth`) and data through a real forward (`tunnel`).
   * Healthy tunnels are probed once per DNS interval; unhealthy tunnels every run.
   * After `REMOTE_REPAIR_AFTER` consecutive failures the helper's `repair` verb is
     called. It only (re)starts `sshm-tunnel.service`, and it answers `stopped-by-admin`
     without doing anything when the service was stopped intentionally. That desired
     state is stored on the endpoint (`/var/lib/sshm-endpoint/desired`) and on the
     controller (`e_<name>.state desired=`), so it survives reboots. Repair attempts back
     off exponentially (2 min → 64 min).
   * Endpoints with `pending_sync` (a port removed while the endpoint was unreachable)
     get a coordinated re-sync on timer runs, with backoff (2 min → 64 min).

Routine checks write only to `/run/ssh-manager/state` (tmpfs). Disk state changes only
when something changes: a new IP, a rule update, a backup.

### Why connections survive changes

NAT bindings live in conntrack. Rewriting the rule set does not affect flows that are
already established, which keep their original translation until they close. On the
endpoint, configuration is applied with `SIGHUP`: sshd re-executes its listener while
existing session processes continue. The test suite checks that a long-lived tunnel
keeps working across an incoming-port change and a coordinated foreign-port change.

## Managed destination ports

The dedicated sshd of an endpoint listens on the set
`{endpoint tunnel port} ∪ {explicit dest_port of each managed tunnel targeting it}`.
`coordinated_commit` (lib/ops.sh) compares that set with the saved configuration.
Unchanged sets are committed locally (`commit_local`). Changed or forced endpoints go
through `_coord_txn`:

```
connect (mgmt) ─ port checks ─ backups (both) ─ remote apply old∪new ─ verify from Iran
   └─ abort, nothing changed        │  (sshd -t, firewall, reload)       │
                                    └──────── rollback BOTH ◄─────────────┤
NAT apply here ─ path tests ─ remote apply new (close old) ─ commit ──────┘ (on failure)
```

The current remote port set comes from the helper's `status` (`config_ports`), not from
the controller's files, so staging is correct even after drift or a restore. The last
applied set is recorded as `e_<name>.state ports=…`. A first deployment is rolled back
with the helper verb `deconfigure`; later ones with `restore <backup>`. If a rollback
step itself fails, the transaction returns exit code 12 and names the server.

The same transaction is used after a restore: `backup restore` brings back the local
files and re-applies every endpoint (`_coord_presaved`), and `endpoint restore` reads the
remote backup's settings (`backup-info`), writes them into the controller's files and
then runs the transaction, so the NAT rules always match the restored foreign ports.

## Endpoint service lifecycle

| Verb (helper) | Listener | Established sessions | Desired state |
|---|---|---|---|
| `stop drain` | stopped, unit disabled | continue until clients disconnect | `stopped` |
| `stop terminate` | stopped, unit disabled | terminated (unit cgroup, or recorded session PIDs) | `stopped` |
| `drop-sessions` | unchanged | terminated | unchanged |
| `reload` / `restart` | re-executed (`KillMode=process`) | kept | `running` (restart) |
| `start` | started, unit enabled | - | `running` |
| `repair` | started only if desired is `running` | kept | unchanged |

## Accounts

SSH Manager does not manage accounts. The dedicated sshd has no `AllowGroups` or
`AllowUsers`: whether an account may log in is decided by the operating system (PAM by
default, `USE_PAM`) and the external account system. The helper accepts the obsolete
`ALLOW_GROUPS`/`ALLOW_USERS` keys of older configurations and drops them. Its `migrate`
verb, run by `bootstrap.sh` on re-enrolment, re-applies a deployed configuration
without them.

## Firewall ownership

| Backend | Owned objects | Never touched |
|---|---|---|
| nftables (preferred) | table `ip ssh_manager` (chains prerouting, output, postrouting, forward; named counters `r_*`) | every other table (UFW, Docker, firewalld, VPNs …) |
| iptables (fallback) | chains `SSHM-PRE`, `SSHM-OUT`, `SSHM-POST` (nat), `SSHM-FWD` (filter) + one jump rule each, tagged `ssh-manager` | built-in chain policies, all other rules |
| Endpoint (foreign) | filter chain `SSHM-EP-IN` + one jump tagged `sshm-endpoint`, only when INPUT would drop; or firewalld runtime ports it opened (recorded); nft table `inet sshm_endpoint` (ALLOWED_SOURCES) | every other rule, table, chain policy and zone |

* `postrouting` MASQUERADEs only connections that one of our rules DNAT-ed:
  `ct status dnat` and `ct original proto-dst <incoming port>` and the destination.
  Other traffic to the same host or port is left alone.
* `forward` accepts only those same connections.
* If an iptables `FORWARD` chain drops traffic (UFW and Docker set `DROP`), a scoped
  jump to `SSHM-FWD` is inserted. It accepts only `ctstate DNAT` flows of our tunnels.
  This is controlled by `FORWARD_COMPAT=auto|always|never`, and the jump is removed
  again when it is no longer needed.
* The `output` chain applies the same DNAT to connections that this host opens to its
  own address. That lets `tunnel test` and `doctor` exercise the real NAT rule.
* The backend is chosen by `FW_BACKEND=auto|nftables|iptables`. Auto uses nft when
  `nft list tables` works.
* Backups are taken before every change. If an apply fails, the previous configuration
  is restored and re-applied automatically (`commit_local`).

## Statistics and accounting

* **Per-tunnel traffic:** named nft counters attached to the *forward* rule. They count
  every forwarded packet in both directions, and they survive rule rewrites because
  named counters are not recreated. They reset on reboot.
* With the iptables backend, counters only see each connection's first packet. Use
  nftables if you need byte totals.
* **Per-user accounting is intentionally not provided.** The project does not manage
  accounts, and NAT on the Iran side cannot tell SSH users apart because the traffic is
  encrypted.

## Resource profile

| Item | Value |
|---|---|
| Resident processes on the controller | **0** (oneshot units only) |
| Reconcile run | ~0.1 s wall, ~0.12 s CPU, ~7 MiB peak RSS, every `HEALTH_INTERVAL` (default 60 s) |
| Dedicated sshd on the endpoint | ~4 MiB idle; ~11 MiB with one active tunnel session |
| Installed size | ~250 KiB of code |

Measured numbers and how to reproduce them are in [BENCHMARKS.md](BENCHMARKS.md).
