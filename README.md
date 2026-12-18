# SSH Manager v2.0.1

Centralized, ultra-lightweight SSH tunnel and kernel port-forwarding manager for
Ubuntu / Debian.

* **One controller.** Everything is installed and managed on the **Iran server**
  with one command: `ssh-manager`.
* **Thin foreign endpoints.** A foreign server only runs a dedicated, tunnelling-only
  OpenSSH instance (`sshm-tunnel.service`) plus a small helper script that runs
  **only when the controller calls it**. There is no agent, daemon or panel on it.
* **Kernel forwarding.** Client traffic is forwarded with nftables (or iptables) NAT.
  There is no userspace proxy, and it measured as fast as plain routing (see
  [benchmarks](docs/BENCHMARKS.md)).
* **No resident processes.** A systemd timer runs a short reconcile (~0.1 s, ~7 MiB)
  every 60 s. Nothing else runs between those checks.

```
 SSH clients ──► Iran :5566 ──(kernel DNAT)──► foreign :8443  dedicated tunnel sshd   (data plane)
 ssh-manager ──► foreign :22  admin sshd ──► sshm-remote helper (forced command)       (control plane, on demand)
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the design and
[docs/SECURITY.md](docs/SECURITY.md) for the security model.

This is **not** an account manager, VPN subscription service or control panel.
Linux accounts on the foreign server are created and managed outside SSH Manager
(by hand or by another system). SSH Manager never creates, changes or deletes
accounts or groups, and it adds no group or user requirement of its own: any account
the operating system accepts can use the tunnel port, for tunnelling only.

---

## Requirements

| | Controller (Iran) | Foreign endpoint |
|---|---|---|
| OS | Ubuntu 20.04+ / Debian 11+ | Ubuntu 20.04+ / Debian 11+ (systemd) |
| Packages | bash ≥ 4.4, openssh-client, nftables **or** iptables, iproute2 | openssh-server (already present), sudo if not root |
| Access | root | an admin account you can already SSH into |

The installer only installs packages that are missing, and asks before it does.

## Installation (Iran server only)

```bash
git clone -b ssh-manager-v2 https://github.com/morteza8403/ssh-manager.git
```

```bash
cd ssh-manager && sudo bash install.sh
```

The installer asks for:

1. **Iran incoming tunnel port**: where SSH clients connect, for example `5566`.
2. **Foreign server domain or IPv4.**
3. **Foreign dedicated tunnel port**: a *new* sshd instance, for example `8443`.
4. **Foreign administrative SSH port**: your *existing* sshd, for example `22`. It is
   used only for management.
5. **Remote administrator username**: `root`, or a sudo-capable user.
6. **Authentication for the one-time enrolment**: a password typed at the normal
   OpenSSH prompt (never stored), or an existing private key.
7. **DNS monitoring interval** (default 300 s).

Then it:

1. Shows the foreign server's host-key fingerprints and asks you to confirm them. It
   pins them in `/etc/ssh-manager/known_hosts`.
2. Generates a dedicated management key and authorizes it on the foreign server
   **only** for the helper (forced command + `restrict`).
3. Deploys and starts the dedicated tunnel sshd.
4. Verifies that its port is reachable.
5. Installs the NAT rules, tests the full path and enables the systemd units.

Non-interactive install:

```bash
sudo bash install.sh --yes --port 5566 --endpoint-host example.com --tunnel-port 8443 --admin-port 22 --user root --boot-key /root/.ssh/id_ed25519 --fingerprint SHA256:xxxxxxxx
```

Plain forwarding, with no managed remote server:

```bash
sudo bash install.sh --yes --port 5566 --dest example.com --dest-port 8443
```

The installer is idempotent. Running it again keeps your configuration.
`--reconfigure` starts over (after a backup), and `--upgrade` replaces only the code.

### Who can tunnel

Every Linux account on the foreign server that can log in under the operating system's
normal rules can tunnel: existing accounts and accounts created later, with no group
membership and no change in SSH Manager. Clients connect to the **Iran** server, for
example `ssh -N -D 1080 -p 5566 alice@IRAN_IP`, with their own credentials on the
foreign server.

* **Authentication:** public keys always; passwords only after
  `ssh-manager endpoint set NAME PASSWORD_AUTH yes` (off by default).
* **Account policy:** `USE_PAM=yes` (default) applies the system's own PAM account
  rules, exactly as for the system sshd: expiry dates, `pam_nologin`, `pam_access`,
  LDAP/SSSD accounts. With `USE_PAM=no` sshd reads `/etc/shadow` itself and refuses
  accounts whose password field starts with `!` (which includes key-only accounts created
  by `useradd`). Locking behaves as with the system sshd: an expired account
  (`chage -E 0 USER`) is refused in both modes. With `USE_PAM=yes`, `usermod -L` blocks
  password logins but not keys; with `USE_PAM=no` it blocks both.
* **Always enforced:** root is refused; interactive shells, remote commands, PTYs,
  SFTP, SCP and reverse/agent/X11/tun forwarding are refused. Only local `-L`/`-D`
  forwarding works.
* **Upgrading from 2.0.0:** older releases restricted the tunnel port to the group
  `sshtunnel` (`AllowGroups`). Run `ssh-manager endpoint enroll NAME` once per endpoint,
  from the Iran server. It upgrades the helper and removes the old restriction from the
  dedicated sshd (validated, reloaded, existing sessions kept). `doctor` lists endpoints
  that still need it. The group itself and its members are left alone.

## Usage

Run `sudo ssh-manager` for the interactive menu:

```
 1) System Dashboard        6) Security Settings      11) Application Settings
 2) Tunnel Management       7) Network Diagnostics    12) Update Manager
 3) Foreign Server Mgmt     8) Resource Monitoring    13) Uninstall
 4) Service Management      9) Automatic Recovery      0) Exit
 5) DNS Management         10) Backup and Restore
```

Each item has a submenu for the full set of operations. For example, Tunnel Management
has add, edit, delete, change incoming port, destination port and destination host,
enable/disable, test and list. Foreign Server Management has add, edit, remove, test
connection, configure service, change tunnel port, start/stop/restart, status, logs,
backup and restore. Every remote action runs over SSH from the Iran server.

### Non-interactive commands (automation)

```bash
ssh-manager status | start | stop | restart | logs [-f] | doctor | config | version
ssh-manager tunnel add web --port 6080 --dest example.org --dest-port 443
ssh-manager tunnel add t2  --port 5567 --endpoint foreign2
ssh-manager tunnel set web port 6081            # also: dest, dest-port, listen, proto, dns-interval
ssh-manager tunnel add t3  --port 5568 --endpoint foreign1 --dest-port 9600   # foreign sshd is configured too
ssh-manager tunnel set t3 dest-port 9601        # managed tunnel: coordinated change on BOTH servers
ssh-manager tunnel set t3 dest-port 9602 --only-this   # leave a shared port, move only this tunnel
ssh-manager tunnel enable|disable|delete|test web
ssh-manager endpoint add foreign2 --host f2.example.com --tunnel-port 9022 --admin-port 22 --user admin   # enrol + deploy
ssh-manager endpoint configure foreign2         # re-deploy / re-sync the dedicated tunnel sshd (coordinated)
ssh-manager endpoint set-port foreign1 9443     # coordinated change on BOTH servers
ssh-manager endpoint set foreign1 PERMIT_OPEN "*:443,*:80"   # applied to the foreign server at once
ssh-manager endpoint stop foreign1 [--drain|--terminate]     # intentional stop (see below)
ssh-manager endpoint start|restart|reload|drop-sessions foreign1
ssh-manager endpoint set-host foreign1 f1.example.com --fingerprint SHA256:...   # verified before saving
ssh-manager endpoint status|logs|backup|backups foreign1
ssh-manager endpoint restore foreign1 ID         # remote restore, controller and NAT follow
ssh-manager backup create|list|restore ID|rollback   # controller + every endpoint
ssh-manager update /path/to/release-dir | ssh-manager update release.tgz --sha256 HEX | ssh-manager update rollback
```

Exit codes: `0` ok, `2` usage, `3` permission, `4` config, `5` firewall, `7` service,
`8` lock busy, `9` validation, `10` rolled back, `11` remote failure, `12` rollback
incomplete (check manually; `doctor` shows what differs). A command never exits `0` when
a required step failed.

### Foreign tunnel service states

| Command | Effect |
|---|---|
| `endpoint stop NAME` / `--drain` | Stops accepting new tunnels; established tunnels continue until clients disconnect. |
| `endpoint stop NAME --terminate` | Stops the service and closes every established tunnel now. |
| `endpoint drop-sessions NAME` | Closes established tunnels; the service keeps running. |
| `endpoint restart` / `reload NAME` | New configuration; established tunnels are kept. |
| `endpoint start NAME` | Starts the service and records "running" again. |

A stop is **intentional**: it is recorded on both servers. It survives reboots, and the
automatic recovery (`reconcile` timer, remote repair) never restarts a stopped service.
While it is stopped, changes that need a new foreign port are refused. Other settings are
saved and take effect at the next start.

### Diagnostics

`tunnel test`, `doctor` and the coordinated transaction separate four levels:
`tcp` (port open), `banner` (an SSH server answers), `auth` (a login succeeds) and
`tunnel` (data really flows through a forward). An SSH banner alone is reported as
**not verified**, never as success. For full checks, give the controller a test account
on the foreign servers:

```bash
ssh-manager config set PROBE_USER probe
ssh-manager config set PROBE_KEY /root/.ssh/probe_ed25519
ssh-manager config set PROBE_TARGET example.com:443
```

Tunnel host keys used by these probes are pinned in `/etc/ssh-manager/tunnel_known_hosts`.

### Backups and restore

`backup create` backs up this server **and** every enrolled endpoint (remote backup IDs
are recorded in the local backup). `backup restore ID` restores the controller and
re-applies each endpoint's settings and port set through the coordinated transaction.
`endpoint restore NAME ID` restores one foreign server's backup and then updates the
controller (endpoint port, settings, NAT) to match. It refuses a backup whose ports no
longer cover the tunnels that use that endpoint. `--local-only` skips the endpoints.

### Managed destination ports (coordinated operation)

For a tunnel that targets a managed foreign server, the destination port is a port of
that server's dedicated tunnel sshd. Defining or changing it is **never** a NAT-only
change on the Iran server: SSH Manager configures the foreign server in the same
operation. The dedicated sshd listens on the server's tunnel port plus every explicit
destination port of its tunnels (up to 15).

Every command and menu entry that changes this port set uses the same transaction:
`tunnel add`, `tunnel set … dest-port|endpoint|dest`, `tunnel delete`,
`endpoint set-port`, `endpoint add` (deploys after enrolment), `endpoint configure`,
`backup restore`, and the installer's first tunnel. The steps are:

1. Connect over the management channel: the existing admin SSH port and the dedicated key.
2. Check that each new port is free on the foreign server and is not an admin SSH port.
3. Back up the configuration on both servers.
4. Configure the dedicated sshd on the old **and** new ports. The foreign server
   validates with `sshd -t`, opens its own firewall rules, reloads (existing sessions stay
   up) and waits until it is listening.
5. Verify from Iran that each port is reachable.
6. Update the kernel NAT rules on Iran.
7. Test the complete path(s) through the NAT rule.
8. Close the ports that are no longer used.
9. Commit.

If any step fails, both servers are rolled back automatically. A failure in steps 1–2
changes nothing at all.

When the current foreign port is **shared** by several tunnels, the affected tunnels
are listed and you choose: change the shared port for all of them, or move only this
tunnel to its own port (`--only-this`). Without a confirmation nothing changes; `--yes`
confirms the shared change.

* **Unmanaged destinations** (`--dest HOST`) still change only the NAT rule on Iran.
* **Removing a port** (deleting a tunnel, for example) still works while the foreign
  server is unreachable. The change is recorded and `doctor` reports the port that is
  still open. The reconcile timer closes it automatically once the server is reachable
  (with backoff); `ssh-manager endpoint configure NAME` does it at once.
* **Foreign firewall:** the helper opens the dedicated port(s) only when the host
  firewall would block them. It uses its own iptables chain `SSHM-EP-IN` with one tagged
  jump placed before the first catch-all DROP/REJECT, so earlier admin rules such as bans
  keep priority. With firewalld it opens runtime ports and removes only the ones it
  opened itself. An nftables-only drop policy in another table is reported, not changed.
  Set `endpoint set NAME FIREWALL no` to disable this.
* The foreign server's administrative sshd is never changed or restarted, and no
  persistent connection or agent is used.

## Files

| Path | Purpose |
|---|---|
| `/usr/local/bin/ssh-manager` | CLI (symlink) |
| `/usr/local/lib/ssh-manager/` | code: `bin/`, `lib/*.sh`, `remote/` (helper and bootstrap), units |
| `/etc/ssh-manager/` | `ssh-manager.conf`, `tunnels.conf`, `endpoints.conf`, `endpoints.d/`, `known_hosts`, `keys/` (0700) |
| `/var/lib/ssh-manager/` | `state/` (last resolved IPs, timestamps), `backups/`, `versions/` |
| `/run/ssh-manager/` | lock, volatile health state (tmpfs: routine checks never write to disk) |
| `/etc/systemd/system/ssh-manager{,-reconcile}.service`, `ssh-manager-reconcile.timer` | units |
| **Foreign:** `/usr/local/sbin/sshm-remote`, `/etc/sshm-endpoint/`, `/var/lib/sshm-endpoint/backups/`, `sshm-tunnel.service` | endpoint |

## Migration from port-forward-5566 (v1)

`install.sh` detects the old setup: `/root/port-forward-5566.sh`, its units, and rules
tagged `auto-forward-5566`. It reads the old domain and port without executing the
script, and creates an equivalent tunnel `legacy-PORT`. It removes the old rules,
units and files **only after** the new rules are verified. Backups go to
`/var/lib/ssh-manager/backups/legacy-*`.

## Uninstall

```bash
sudo ssh-manager uninstall
```

To also remove the tunnel service and helper from every foreign server:

```bash
sudo ssh-manager uninstall --purge-endpoints
```

Uninstall removes only objects SSH Manager owns. Unrelated firewall rules, the admin
sshd and user accounts are never touched. A configuration archive (without keys) is
left in `/root`.

## Testing

```bash
sudo bash tests/run-all.sh
```

This runs syntax checks, ShellCheck, the end-to-end suite and the systemd
unit checks in isolated network namespaces. `sudo bash tests/bench.sh` runs the
benchmarks. `tests/vm-integration.sh` covers reboots, timers, cgroup/BPF enforcement,
password enrolment and UFW/firewalld on two disposable VMs. See [docs/TESTING.md](docs/TESTING.md) for coverage and limitations.

---

## راهنمای سریع (فارسی)

* همه‌چیز **فقط روی سرور ایران** نصب می‌شود: `sudo bash install.sh`. سپس با دستور `ssh-manager` مدیریت کنید.
* سرور خارج فقط یک sshd اختصاصی تونل (پورت جدا، مثلاً 8443) و یک اسکریپت کمکی دارد که فقط هنگام فراخوانی از سرور ایران اجرا می‌شود. ورود دستی به سرور خارج لازم نیست.
* **پورت مدیریتی SSH خارج** (مثلاً 22) فقط برای مدیریت است. **پورت تونل** (مثلاً 8443) ترافیک کاربران را حمل می‌کند. این دو هرگز یکی نیستند.
* رمز عبور مدیر فقط یک بار در اعلان خود OpenSSH وارد می‌شود و هرگز ذخیره نمی‌شود. پس از آن یک کلید مدیریتی محدود (فقط اجرای اسکریپت کمکی) استفاده می‌شود.
* حساب‌های کاربری سرور خارج توسط سیستم دیگری مدیریت می‌شوند. SSH Manager هیچ گروه یا محدودیت کاربری اضافه نمی‌کند: هر حساب معتبر لینوکسی (موجود یا جدید) با رمز یا کلید خودش فقط برای تونل وارد می‌شود. ورود root، شِل، اجرای دستور، PTY، SFTP و SCP همیشه مسدود است.
* ارتقا از 2.0.0: برای حذف محدودیت قدیمی گروه `sshtunnel`، یک بار از سرور ایران `ssh-manager endpoint enroll NAME` را اجرا کنید.
* تغییر پورت تونل خارج: `ssh-manager endpoint set-port foreign1 9443`. این تغییر روی هر دو سرور هماهنگ انجام می‌شود و در صورت خطا به‌طور خودکار برمی‌گردد.
* تغییر پورت مقصد یک تونل مدیریت‌شده (`ssh-manager tunnel set NAME dest-port PORT` یا منوی Tunnel Management) فقط قانون NAT را عوض نمی‌کند: sshd اختصاصی و فایروال سرور خارج هم به‌طور خودکار تنظیم، بررسی و در صورت خطا روی هر دو سرور برگردانده می‌شوند. اگر چند تونل از یک پورت استفاده کنند، فهرست آن‌ها نمایش داده می‌شود و تأیید گرفته می‌شود.
* توقف عمدی سرویس تونل خارج (`ssh-manager endpoint stop NAME`) پس از ریبوت و توسط بازیابی خودکار لغو نمی‌شود. با `--terminate` اتصال‌های فعلی هم قطع می‌شوند.
* عیب‌یابی: `sudo ssh-manager doctor` · لاگ‌ها: `sudo ssh-manager logs -f`
