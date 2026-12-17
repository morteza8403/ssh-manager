# Benchmarks

Reproduce with:

```bash
sudo bash tests/bench.sh
```

The benchmark runs in the same isolated network-namespace lab as the tests: veth
links on one host. Absolute throughput is therefore bounded by one machine's CPU
and memory bandwidth, not by a real network. Compare the **relative** numbers: the
cost of SSH Manager's NAT path against plain kernel routing over the same links.

Environment: Intel Xeon @ 2.30 GHz, 4 vCPU (cloud container), kernel 6.18,
nftables 1.0.9, OpenSSH 9.6p1, Ubuntu 24.04. Two runs per throughput test.

## Kernel NAT forwarding (client -> Iran -> web), iperf3 TCP 5s, single stream
| path | run 1 Gbit/s | run 2 Gbit/s |
|---|---|---|
| plain routing (no NAT) | 17.39 | 15.38 |
| SSH Manager DNAT+MASQUERADE | 16.22 | 15.41 |

## TCP connection establishment (500 connects)
| path | avg ms | p99 ms |
|---|---|---|
| plain routing | 0.034 | 0.051 |
| DNAT path | 0.031 | 0.045 |

## SSH tunnel through dedicated endpoint sshd (client -L -> Iran NAT -> sshd -> web)
| measure | value |
|---|---|
| throughput over SSH (encryption-bound) | 5.09 Gbit/s |
| dedicated sshd RSS with 1 active tunnel session (listener + session procs) | 12 MiB |
| dedicated sshd RSS idle (listener only) | 4 MiB |

## Controller cost
| measure | value |
|---|---|
| reconcile run, no change (wall) | 0.12s |
| reconcile run CPU (user+sys) | 0.14s |
| reconcile peak RSS | 7 MiB |
| reconcile with forced DNS + rule check | 0.13s |
| remote status (new management SSH connection) | 0.27s |
| resident processes when idle | 0 |
| installed size (controller code) | 244K |
| configuration + state on disk | 188K |
| NAT rules per tunnel (nftables) | 4 (prerouting, output, postrouting, forward) |


## Interpretation

* **NAT forwarding overhead.** No measurable difference from plain routing: both
  throughput and connection setup are within run-to-run noise (about ±10 %). The
  conntrack lookup after the first packet is the only extra per-packet work.
* **The SSH tunnel itself is the bottleneck.** Encryption on the endpoint (and on the
  client) limits a single tunnel to about 5 Gbit/s on this CPU. On a 1-vCPU VPS expect
  much lower, cipher-dependent numbers. This cost does not come from SSH Manager.
* **Endpoint memory.** The dedicated sshd uses about 4 MiB idle. Each authenticated
  tunnel connection adds a privileged monitor process and an unprivileged session
  process, about 7–8 MiB per connection, as with any OpenSSH server. Plan capacity per
  concurrent user.
* **Controller.** There are no resident processes. The timer runs every
  `HEALTH_INTERVAL` (default 60 s); each run takes about 0.12 s of CPU and 7 MiB peak
  RSS, which averages to roughly 0.2 % of one core. Raising `HEALTH_INTERVAL` lowers
  this further.
* **Not measured here:** real WAN latency/jitter, very high connection rates
  (conntrack table sizing; see `doctor`), and long-duration soak tests. These need real
  servers.
