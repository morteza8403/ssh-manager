# SSH Manager v2.1.0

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
git clone https://github.com/morteza8403/ssh-manager.git
```

```bash
cd ssh-manager && sudo bash install.sh
```

The clone always gets the latest release (the repository's default branch). The
installer asks only for:

1. **Iran incoming tunnel port**: where SSH clients connect, for example `5566`.
2. **Foreign server domain or IPv4.**
3. **Foreign dedicated tunnel port**: a *new* sshd instance, for example `8443`.
4. **Foreign administrative SSH port**: your *existing* sshd (default `22`). It is
   used only for management and is never modified.
5. **Remote administrator username** (default `root`, or a sudo-capable user).
6. **Authentication for the one-time enrolment**: a password typed at the normal
   OpenSSH prompt (never stored), or an existing private key.

Everything else uses safe defaults, which you can change later under
**Advanced Settings**:

| Setting | Default |
|---|---|
| Protocol | TCP |
| Firewall backend | automatic (nftables, else iptables) |
| DNS check / health check | every 300 s / every 60 s |
| Automatic recovery, remote repair, rollback, start at boot, configuration backups | enabled |
| Tunnel logins | password **and** public key, PAM account checks; no user/group restriction |
| Password protections | `MaxAuthTries 3`, `MaxStartups 10:30:60`, `LoginGraceTime 30`, no empty passwords, root refused |
| Shells, remote commands, PTY, SFTP/SCP, root on the endpoint | refused (always) |
| Remote destination ports | configured on the foreign server automatically |
| Foreign admin SSH | independent, never changed or restarted |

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

* **Authentication:** public keys and passwords (2.1.0 default for new foreign servers;
  turn passwords off with `ssh-manager endpoint set NAME PASSWORD_AUTH no` or
  Advanced Settings → Authentication). Foreign servers set up with an older release keep
  the setting they had (passwords off) until you change it.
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
================================================================
  SSH MANAGER v2.1.0   Main menu
  Service       : running   (start at boot: yes)
  Tunnels       : 2 active of 2   Foreign servers: 1
    main         0.0.0.0:5566/tcp -> f1.example.com:8443
    web          0.0.0.0:6080/tcp -> example.org:443
  Connectivity  : OK: all 2 reachable (checked 40s ago)
  Auto-recovery : enabled (local + remote, every 60s)
================================================================
   1) Manage Tunnels            5) Update SSH Manager
   2) Manage Foreign Servers    6) Advanced Settings
   3) Start / Stop / Restart    7) Uninstall
   4) Test & Diagnostics        8) Exit
```

The header comes from local state and from what the 60-second health check last
recorded: opening the menu never connects to a foreign server.

* **Manage Tunnels:** list, add, edit, enable/disable, delete, test. Tunnels here are
  always managed by an enrolled foreign server. *Edit* asks for three things only:
  incoming port, foreign server (name, domain or IP: the address of an enrolled server is
  recognised as that server) and destination port. Every save synchronises the foreign
  server from its actual state, like `endpoint set-port`: the dedicated sshd
  (`sshm-tunnel.service`) is configured, validated, reloaded and checked to be listening
  on the port, and only then is the NAT rule changed. On failure both servers are rolled
  back and the real error is shown; "updated" is printed only after the remote side is
  verified.
* **Manage Foreign Servers:** list, add, edit, test connection, remove. Adding enrols the
  server (host key confirmation, dedicated management key, helper) and deploys the
  dedicated tunnel sshd automatically. *Edit* changes the address, admin port, admin user
  and tunnel port in one form; each change is verified before it is saved.
* **Start / Stop / Restart**, **Test & Diagnostics** (full check, quick local check, tunnel
  and server tests, dashboard, resources), **Update SSH Manager** (see below).
* **Advanced Settings:** DNS, firewall backend, security (host-key pins, update source and
  signature policy), tunnel-service authentication (passwords, PAM, allowed sources and
  targets, MaxAuthTries, egress), automatic recovery, resource monitoring, detailed logs,
  backup and restore, remote helper maintenance (helper upgrade, re-enrolment, service
  start/stop/drain/restart, closing sessions), application settings and **Unmanaged
  forwarding (NAT only)**: list, add, edit and delete routes to arbitrary hosts where only
  this server's NAT rule is used and no remote server is configured. SSH Manager never
  picks this mode on its own.

### Non-interactive commands (automation)

```bash
ssh-manager status | start | stop | restart | logs [-f] | doctor | config | version
ssh-manager tunnel add web --port 6080 --dest example.org --dest-port 443   # unmanaged NAT-only route
ssh-manager tunnel add t2  --port 5567 --endpoint foreign2
ssh-manager tunnel add t3  --port 5568 --endpoint foreign1 --dest-port 9600   # foreign sshd is configured too
ssh-manager tunnel edit t3 --port 5569 --dest-port 9601 --dns-interval 120     # several settings, one operation
ssh-manager tunnel edit t3 --dest-port 9602 --only-this   # leave a shared port, move only this tunnel
ssh-manager tunnel set web port 6081            # one field: port, dest, dest-port, listen, proto, dns-interval
ssh-manager tunnel enable|disable|delete|test web
ssh-manager endpoint add foreign2 --host f2.example.com --tunnel-port 9022 --admin-port 22 --user admin   # enrol + deploy
ssh-manager endpoint edit foreign1 --host f1.example.com --admin-port 2222 --tunnel-port 9443   # verified step by step
ssh-manager endpoint configure foreign2         # re-deploy / re-sync the dedicated tunnel sshd (coordinated)
ssh-manager endpoint set foreign1 PERMIT_OPEN "*:443,*:80"   # applied to the foreign server at once
ssh-manager endpoint stop foreign1 [--drain|--terminate]     # intentional stop (see below)
ssh-manager endpoint start|restart|reload|drop-sessions foreign1
ssh-manager endpoint status|logs|backup|backups foreign1
ssh-manager endpoint restore foreign1 ID         # remote restore, controller and NAT follow
ssh-manager backup create|list|restore ID|rollback   # controller + every endpoint
ssh-manager update check | update | update rollback | update helpers [--enroll]
ssh-manager update from /path/to/release-dir | update from release.tgz --sha256 HEX   # offline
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
`tunnel add`, `tunnel edit`, `tunnel set … dest-port|endpoint|dest`, `tunnel delete`,
`endpoint set-port`, `endpoint edit --tunnel-port`, `endpoint add` (deploys after enrolment), `endpoint configure`,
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

* **Unmanaged destinations** (`--dest HOST`) change only the NAT rule on Iran. A managed
  tunnel is never turned into one silently: `--dest` with the address of an enrolled
  foreign server keeps the tunnel managed by it, any other host is refused unless
  `--unmanaged` is given. `tunnel add --dest` with an enrolled server's address is refused
  too (use `--endpoint`).
* **Repairing 2.1.0 tunnels.** In 2.1.0, typing the foreign server's IP into the menu's
  destination field silently detached the tunnel to NAT-only, so later destination port
  changes never reached the foreign server. `doctor` lists such tunnels; open them in
  Manage Tunnels → Edit (or run `ssh-manager tunnel edit NAME --endpoint SERVER
  --dest-port PORT`) to make them managed again and configure the port.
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

## Updating

```bash
sudo ssh-manager update check     # what is new (contacts GitHub now, nothing is installed)
```

```bash
sudo ssh-manager update           # check, show the changes, ask, install
```

The update manager runs only when you start it; nothing checks in the background.

1. **Source.** Only `https://github.com/OWNER/REPO` URLs are accepted (default: this
   repository, setting `UPDATE_REPO`). The repository's default branch is read from the
   repository itself, never assumed. git runs with TLS verification and without any
   user or system git configuration.
2. **Integrity.** git downloads exactly the commit the branch points to and verifies every
   object against its hash; the branch is read again and must still point to that commit.
3. **Authenticity.** If a trusted signing key is configured (`trust/allowed_signers` in the
   installed copy, or `/etc/ssh-manager/update-signers`, OpenSSH format), the commit must
   carry a valid signature by one of those keys, otherwise the update is refused. Without a
   key the update is shown as *not independently signed* (authenticated by TLS to
   github.com only) and needs your confirmation; `UPDATE_SIGNED=required` refuses it.
4. **Content.** Only regular tracked files are accepted (no symlinks or submodules),
   `SHA256SUMS` must match if present, every script must pass `bash -n`, and an older
   version is never installed.
5. **Install.** Configuration backup and code snapshot, atomic directory swap, then
   checks with the new code (version, configuration, forwarding rules). If any check fails
   the previous version and configuration are restored automatically (exit code `10`).
   Tunnels, foreign servers, settings, keys and host-key pins are kept.
6. **Foreign helpers.** After an update the helper version of every foreign server is
   checked. An upgrade is done by an authorized re-enrolment (`update helpers --enroll`,
   or the menu): the administrator's password or key is used once, never stored. The
   helper's own key cannot replace the helper.

`ssh-manager update rollback` steps back to the previous stored version (three are kept).
If GitHub is not reachable from the server, copy a release directory or tarball to it and
use `ssh-manager update from …` (a directory needs a valid `SHA256SUMS`, a tarball its
published SHA-256).

**From 2.0.x:** 2.0.x has no GitHub updater. Upgrade once with `git pull` (or a fresh
clone) and `sudo bash install.sh --upgrade` in the new copy, or run 2.0.x's
`sudo ssh-manager update /path/to/clone` (it asks for confirmation when the copy has no
`SHA256SUMS`). The
migration is automatic: settings you chose are kept, new settings get their defaults,
established tunnels keep running.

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
* نصب: `git clone https://github.com/morteza8403/ssh-manager.git` و سپس `cd ssh-manager && sudo bash install.sh`. نصب‌کننده فقط پورت ورودی ایران، دامنه/IP سرور خارج، پورت تونل خارج، پورت SSH مدیریتی (پیش‌فرض 22)، نام کاربری مدیر (پیش‌فرض root) و روش احراز هویت اولیه را می‌پرسد. بقیه با پیش‌فرض‌های امن تنظیم می‌شوند.
* منوی اصلی: ۱) مدیریت تونل‌ها ۲) مدیریت سرورهای خارج ۳) شروع/توقف/راه‌اندازی مجدد ۴) تست و عیب‌یابی ۵) به‌روزرسانی ۶) تنظیمات پیشرفته ۷) حذف ۸) خروج. باز کردن منو هیچ اتصالی به سرور خارج برقرار نمی‌کند.
* به‌روزرسانی: `sudo ssh-manager update check` و `sudo ssh-manager update`. نسخهٔ جدید از مخزن رسمی GitHub دریافت، بررسی (یکپارچگی، امضا در صورت تنظیم کلید، نحو اسکریپت‌ها) و پس از تأیید شما نصب می‌شود؛ در صورت خطا خودکار به نسخهٔ قبلی برمی‌گردد. اگر GitHub در دسترس نیست: `ssh-manager update from مسیر`.
* ورود با رمز عبور و کلید عمومی برای سرورهای جدید فعال است (با محدودیت تعداد تلاش). سرورهای قدیمی تنظیم قبلی خود را نگه می‌دارند.
* **پورت مدیریتی SSH خارج** (مثلاً 22) فقط برای مدیریت است. **پورت تونل** (مثلاً 8443) ترافیک کاربران را حمل می‌کند. این دو هرگز یکی نیستند.
* رمز عبور مدیر فقط یک بار در اعلان خود OpenSSH وارد می‌شود و هرگز ذخیره نمی‌شود. پس از آن یک کلید مدیریتی محدود (فقط اجرای اسکریپت کمکی) استفاده می‌شود.
* حساب‌های کاربری سرور خارج توسط سیستم دیگری مدیریت می‌شوند. SSH Manager هیچ گروه یا محدودیت کاربری اضافه نمی‌کند: هر حساب معتبر لینوکسی (موجود یا جدید) با رمز یا کلید خودش فقط برای تونل وارد می‌شود. ورود root، شِل، اجرای دستور، PTY، SFTP و SCP همیشه مسدود است.
* ارتقا از 2.0.0: برای حذف محدودیت قدیمی گروه `sshtunnel`، یک بار از سرور ایران `ssh-manager endpoint enroll NAME` را اجرا کنید.
* تغییر پورت تونل خارج: `ssh-manager endpoint set-port foreign1 9443`. این تغییر روی هر دو سرور هماهنگ انجام می‌شود و در صورت خطا به‌طور خودکار برمی‌گردد.
* نسخهٔ 2.1.1: فرم Edit Tunnel فقط پورت ورودی، سرور خارج (نام، دامنه یا IP) و پورت مقصد را می‌پرسد. هر ذخیره پورت را روی sshd اختصاصی سرور خارج تنظیم و بررسی می‌کند و فقط پس از موفقیت، NAT را تغییر می‌دهد. مسیرهای فقط-NAT (بدون پیکربندی سرور خارج) فقط از «تنظیمات پیشرفته ← Unmanaged forwarding» ساخته می‌شوند. تونل‌هایی که در 2.1.0 به اشتباه فقط-NAT شده‌اند را `doctor` نشان می‌دهد؛ با یک بار Edit دوباره مدیریت‌شده می‌شوند.
* تغییر پورت مقصد یک تونل مدیریت‌شده (`ssh-manager tunnel edit NAME --dest-port PORT` یا منوی Manage Tunnels) فقط قانون NAT را عوض نمی‌کند: sshd اختصاصی و فایروال سرور خارج هم به‌طور خودکار تنظیم، بررسی و در صورت خطا روی هر دو سرور برگردانده می‌شوند. اگر چند تونل از یک پورت استفاده کنند، فهرست آن‌ها نمایش داده می‌شود و تأیید گرفته می‌شود.
* توقف عمدی سرویس تونل خارج (`ssh-manager endpoint stop NAME`) پس از ریبوت و توسط بازیابی خودکار لغو نمی‌شود. با `--terminate` اتصال‌های فعلی هم قطع می‌شوند.
* عیب‌یابی: `sudo ssh-manager doctor` · لاگ‌ها: `sudo ssh-manager logs -f`
