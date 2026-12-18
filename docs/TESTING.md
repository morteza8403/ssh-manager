# Testing

```bash
sudo bash tests/run-all.sh
```

`run-all.sh` runs, in order: `bash -n` syntax checks, ShellCheck at warning level and
above, and `tests/e2e.sh`. The end-to-end suite builds a disposable lab of five network
namespaces. It never touches the host's own network namespace, firewall or sshd.
It **does** create test accounts (`sshmadmin`, `tuser`, `outsider`, a temporary
`sshm-newacct`; none is in a special group), a sudoers file
and files under `/usr/local/sbin` and `/etc/sshm-endpoint` on the host filesystem.
Run it only in a disposable container or VM, never on a production server.

```
sm-client ── sm-iran (controller) ── sm-foreign  (admin sshd :22, sudo user)
                    │      └──────── sm-foreign2 (admin sshd :2200, root, private mount ns)
                    └─────────────── sm-web (HTTP, two IPs for DNS-change tests)
```

The real `install.sh` and `ssh-manager` run inside `sm-iran`, with paths redirected to
`/tmp/sshm-lab/ctl` (`SSHM_*` environment variables). Enrolment, the helper and the
dedicated sshd all run for real inside the foreign namespaces. DNS is simulated with
`/etc/netns/sm-iran/hosts`.

## Coverage

The last run (2.1.1, `tests/run-all.sh`) passed 554 of 554 checks, with ShellCheck clean.

| Area | Checks |
|---|---|
| Fresh install | Non-interactive and interactive installer (key auth, domain endpoint, fingerprint confirmation; only the essential questions; defaults DNS 300 s, health 60 s, recovery on, password + PAM on); idempotent re-run; file permissions; pinned host key; forced-command key; sudoers scope |
| Upgrade / migration | Simulated v1 `port-forward-5566` install migrated (legacy rules removed only after validation, files backed up); offline update (`update from`) from verified source; checksum tampering refused; tarball without or with wrong SHA-256 refused; version rollback. **Migration from the real 2.0.1 release** (checked out from git history, installed, then upgraded with 2.0.1's own `update` command): tunnels, endpoints, keys and pins unchanged; administrator-selected settings kept (DNS 600 s, health 120 s, MaxAuthTries 4); an endpoint with the old implicit password default keeps it (`PASSWORD_AUTH=no` pinned); new settings get defaults; an established tunnel connection survives; doctor healthy |
| GitHub update manager | Local bare repository standing in for github.com, default branch `stable-2x` (not `main`): branch detected dynamically; `update check` reports version, commit, signature status and concise changelog and installs nothing; no install without confirmation; confirmed update installs and records commit/branch, takes a configuration backup, checks helpers, preserves tunnels/endpoints/settings/keys/pins and forwarding; "up to date"; older upstream version refused; syntax error, `SHA256SUMS` mismatch and symlink refused with nothing changed; `UPDATE_SIGNED=required` without key refused; with a trusted key: unsigned and wrongly signed commits refused, correctly signed commit installed (`signed=verified`); version failing its post-install checks rolled back automatically (exit 10, configuration and forwarding intact); manual `update rollback` steps back; unreachable source and undeterminable default branch abort with an explanation; non-GitHub and plain-http sources refused |
| Helper compatibility | Outdated helper (2.0.0) on one endpoint reported "UPGRADE REQUIRED" while the other is "up to date"; coordinated change refused meanwhile; `update helpers --enroll` upgrades it with the administrator's key; forwarding intact |
| Menu | 8 main items and header (version, service, tunnels with incoming → destination, connectivity, auto-recovery); navigating menus, lists, Advanced Settings and the local check makes **no SSH connection** (logging `ssh` wrapper in `PATH`); Manage Tunnels → Add never creates a NAT-only route; unmanaged routes added, edited (only typed values change) and deleted under Advanced Settings → Unmanaged forwarding; Edit Tunnel sends unmanaged routes there; disable/enable and delete through piped menu input; connection test uses SSH only when chosen |
| Edit Tunnel destination port (menu, 2.1.1 regression) | Through the real interactive menu: four successive destination port changes each configured on the foreign sshd (`sshm-tunnel` listening), NAT updated, path works, obsolete ports closed; the foreign server's IP typed as server stays managed; non-enrolled host refused with nothing changed; drift (port removed directly on the foreign server) re-synchronised by saving the same port; port occupied on the foreign server: real error shown, no success, rollback; tunnel detached by the 2.1.0 bug flagged by `doctor` and re-attached by one Edit; port changes after a simulated controller reboot, a foreign reboot (dedicated sshd killed, helper repair) and `install.sh --upgrade`; shared-port prompt (move only this one / move all). CLI: managed → NAT-only refused without `--unmanaged`, `tunnel set dest` to a non-enrolled host refused, `tunnel add --dest` with an enrolled server's address refused |
| One-operation edits | `tunnel edit`: incoming port + destination port + DNS interval in one coordinated change (foreign sshd, NAT, old ports closed); invalid edit changes nothing; managed ↔ plain destination; `endpoint edit`: no-op, tunnel port change and back (main tunnel works), unreachable admin port refused and not saved |
| Multiple tunnels and endpoints | Second endpoint (root user, admin port 2200); tcp/udp/both; duplicate name/port refused; admin port 22 refused; local-listener conflict refused; enable/disable/delete without affecting other tunnels |
| Port and destination changes | Incoming port change; destination port; IP → domain; coordinated foreign port change 8443 → 9443 (old port removed, NAT switched); an established tunnel survives both changes |
| Coordinated rollback | A blocked new port causes automatic rollback on both servers; admin-port conflict refused |
| Managed destination ports | New managed tunnel with its own foreign port (remote sshd configured automatically); unshared change (old port closed, NAT switched); shared port: affected tunnels listed, no change without confirmation, `--only-this` split, confirmed shared change; primary port via `tunnel set`; port used by another foreign service refused (nothing changed); admin port refused; management connection failure aborts with exit 11 and nothing changed; removal-only change while unreachable, later re-sync; path-verification failure and local NAT failure roll back both servers; restore of a backup reconfigures the foreign server; unmanaged destination remains NAT-only; installer uses the 9-step workflow |
| Endpoint firewall | Restrictive INPUT (policy DROP + admin ban rule): opening added in `SSHM-EP-IN` after the ban; port change updates it; exactly one jump; simulated `iptables-restore` failure rolls back both servers; opening re-created on service restart; removed when the firewall becomes permissive; admin sshd untouched |
| DNS | Resolution; IP change detected; no rule rewrite when unchanged; failure keeps last IP; exponential backoff (30 s → 60 s); multiple A records without flapping; record removal; domain resolving to loopback refused |
| Recovery | Deleted table and partially deleted rules repaired; simulated reboot (rules + tmpfs state lost, DNS down) restored from last-known IPs; crashed endpoint tunnel sshd restarted via remote auto-repair; management outage leaves forwarding intact |
| Concurrency | 12 parallel add/reconcile operations: no lost updates, live rules in sync |
| Firewall safety | Unrelated nft table and iptables rule unchanged throughout; FORWARD DROP (UFW/Docker style) handled with a scoped accept (other forwarding still dropped); compat removed when no longer needed; iptables backend apply/repair/stop; stop removes only our objects |
| Restricted SSH | Shell, remote command, PTY, SFTP, SCP (both protocols), `-R`, unix-socket forwarding, root login refused; password login works by default on a fresh install with `MaxAuthTries 3`, `PermitEmptyPasswords no`, root refused; `sshd -T` directive checks; no `AllowGroups`/`AllowUsers` and no `sshtunnel` group; PERMIT_OPEN allow-list (loopback admin sshd unreachable); hold mode (no exec); ALLOWED_SOURCES (lock-out refused and rolled back); `endpoint set` applied immediately; `-L` and `-D` work |
| Accounts (external) | Existing account in no group tunnels; newly created `useradd` account (password field `!`) tunnels with its key without any SSH Manager change; commands/shell/PTY still refused for it; expired account refused and usable again after the expiry is lifted; `PASSWORD_AUTH=no` refuses passwords, `PASSWORD_AUTH=yes`: existing password works, wrong password and locked (`usermod -L`) account refused, root refused; `USE_PAM=no` behaviour; migration of a simulated 2.0.0 deployment (`AllowGroups`) via `endpoint enroll` (outsider refused before, accepted after; `migrate` idempotent; controller upgrade drops the obsolete keys; `doctor` points to the migration) |
| Audit regressions | Intentional stop (drain) persists on both servers and is not undone by two reconcile runs with remote repair enabled (`health=endpoint-stopped`); drain keeps an established tunnel, `drop-sessions` and `stop --terminate` close it; new port on a stopped endpoint refused (exit 7); restart/reload keep sessions; repin: `--yes` without fingerprint, wrong and malformed fingerprints refused with known_hosts unchanged, correct fingerprint pins only that key; coordinated `backup create`/`restore` across controller and both endpoints (remote setting restored); `endpoint restore` syncs endpoint port and NAT; probe levels (banner only = not verified; authenticated + forwarding = ok; wrong key = failure, non-zero exit); firewall tampering behind an intact comment (accept→drop, DNAT target) detected and repaired; dead admin port and unverified `set-host` refused with nothing saved, verified `set-host` and back; failed purge exits 11 and keeps the endpoint; obsolete port recorded while unreachable, reported by `doctor`, closed by the timer once reachable |
| Management security | Management key cannot run commands or open forwards; injection via `;` and `$( )` refused; malformed settings refused; host-key change detected and reported |
| Invalid / malicious input | Names, ports, IPs (octal, out of range, reserved), domains, config-file command substitution, malformed lines, endpoint parameters, non-root modification |
| Backup / rollback | Local backup/restore (key excluded); remote backup/list/restore; simulated nft failure rolled back automatically |
| Uninstall | Only owned objects removed (local and remote); admin sshd and accounts untouched; management key de-authorized; sudoers removed |
| systemd | `systemd-analyze verify` of the controller units and of the generated endpoint unit (`KillMode=process`, `IPAddressDeny` incl. public local IP, no `RuntimeDirectory=sshd`); `IPAddressAllow` never contains public sources or private ranges, a private range is refused with egress blocking |

## Real-VM integration (`tests/vm-integration.sh`)

The namespace lab cannot provide systemd as PID 1, reboots or cgroup BPF. The script
`tests/vm-integration.sh` covers these on two disposable VMs, in phases: `install`
(password or key enrolment, units and timer active, authenticated tunnel, egress
enforcement, crash recovery, controller-driven repair, stop/start/restart timing),
`pre-reboot` (intentional stop), `post-reboot` (desired state kept, timer did not restart
it, forwarding restored), `firewall ufw|firewalld` and `cleanup`. It is **not** part of
`run-all.sh` and has **not** been run in the development container; see the header of the
script for the required environment.

## Not covered by the automated suite

* **Real systemd behaviour.** The container has no systemd as PID 1, so the following
  were not exercised: unit start/stop, timer firing, `Restart=on-failure`, boot
  ordering, and enforcement of the endpoint `IPAddressDeny=` egress policy. Units are
  statically verified, and the non-systemd code paths are exercised. Verify on a test
  VM with `systemctl start ssh-manager`, `systemctl list-timers`, `ssh-manager doctor`,
  and a `-L` forward to `127.0.0.1:22` through the tunnel, which must fail.
* **A real reboot** (simulated as described above).
* **Real UFW, Docker and firewalld.** Their effect on FORWARD (policy DROP) is simulated
  with iptables. On the endpoint, a restrictive INPUT chain is tested with plain
  iptables; the firewalld path (`firewall-cmd --add-port`) and the `ExecStartPre` re-creation
  after a reboot need a real host.
* **Password-based enrolment.** It uses OpenSSH's own prompt and needs a TTY. The
  key-based path is tested; the password path is the same code with
  `PreferredAuthentications` including `password` (covered by the VM script). Password
  *authentication of tunnel users* is tested.
* **Lock contention under real systemd** (`systemctl stop` running `ExecStop`). The
  non-systemd stop path is tested; the VM script measures stop/restart timing.
* **Rollback-incomplete (exit 12).** Needs a second, independent failure during a
  rollback; the code path is reviewed but not provoked by the suite.
* **Third-party SSH tunnelling apps** (Android/iOS clients). Standard OpenSSH `-L`, `-D`
  and `-N` are tested. Clients that require a session channel should use
  `SESSION_MODE=hold`, which is tested with OpenSSH.
