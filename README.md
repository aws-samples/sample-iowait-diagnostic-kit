# I/O Latency Diagnostic Kit for Linux on AWS

A read-only sample toolkit for one question: **when a Linux instance reports high
`%iowait`, is the storage actually slow?** The observers are designed to be bounded and
low overhead, but this is sample code: see the notice at the end before using it.

`%iowait` is one of the most misread metrics in Linux. It is a per-CPU accounting
number averaged over all CPUs, so it follows where the scheduler places I/O-blocked
tasks. It is **not comparable across kernel versions**, and a migration to a newer
distribution can show a much higher `%iowait` while the storage is identical. This kit
observes the whole I/O path at the same time and gives you the evidence to tell a real
storage problem from an accounting artifact.

## What is inside

| Part | What it does | Writes anything? |
|---|---|---|
| `observe-io.sh` | Runs all observers below **concurrently** for a fixed window against the workload that is already running, and writes a one-page `SUMMARY.txt` | No |
| `bin/percpu-iowait.sh` | Per-CPU `%iowait` from `/proc/stat`: how many CPUs carry the iowait | No |
| `bin/psi-sample.sh` | Pressure Stall Information over exact windows (time really stalled) | No |
| `bin/idle-state-check.sh` | CPU idle-state (C-state) driver and states | No |
| `bin/sched-check.sh` | Scheduler features, block queue settings, `rq_affinity`, `irqbalance` | No |
| `bin/blktrace-q2d-d2c.sh` | Queue-versus-device split without eBPF, for old kernels | No |
| `bin/summarize.sh` | Turns an output directory into the one-page read | No |
| `bpf/iowait-accounting.bt` | Histogram of how the kernel books idle time (`nr_iowait_cpu`) | No |
| `bpf/block-queue-vs-device.bt` | Block-layer time split into queueing and device service | No |
| `bpf/io-syscall-latency.bt` | `read` / `write` / `fsync` time as the application sees it | No |
| `bpf/fs-layer.bt` | File system read-path time (template) | No |
| `lab/ab-compare.sh` | Controlled A/B measurement on **two test hosts** | **Yes: generates load** |
| `docs/` | Method, the mechanism behind the effect, how to read results, reference numbers | - |

It also drives the standard tools `iostat`, `mpstat`, `vmstat`, `pidstat` (sysstat) and
the bcc tools `biolatency`, `biotop`, `bitesize`, `runqlat`, `biosnoop`,
`xfsslower` / `ext4slower`. Missing tools are skipped and listed in the summary.

## Safety

- **Read-only.** `observe-io.sh` attaches eBPF observation probes and reads `/proc`,
  `/sys`, debugfs, `iostat` and friends. It writes no business data, generates no I/O,
  and changes no kernel or scheduler setting.
- **Bounded.** Every observer has a hard time limit and the script always exits.
- **Needs root** for the eBPF probes, but performs no write operations.
- **Graduated overhead.** The default set uses in-kernel aggregation and tracepoints.
  `--deep` adds kprobes on the VFS path and `--drill` adds per-event tracing for 30
  seconds. Try a 60 second run on a non-critical host first, and turn on `--deep` /
  `--drill` only when the default run points you there.
- `lab/` is the **only** part that is not read-only. Keep it to test instances.

## Requirements

- Amazon Linux 2023, RHEL 9, CentOS 9 and similar (kernel 4.18+, 5.x / 6.x preferred):
  `sudo dnf install -y bcc-tools bpftrace sysstat`
  On the RHEL family also install the headers of the **running** kernel, because some bcc
  tools (`runqlat`, `biotop`) compile eBPF programs against them:
  `sudo dnf install -y kernel-devel-$(uname -r)`. Plain `bcc-tools` pulls in the newest
  `kernel-devel`, which is a different version when the host has not been rebooted into the
  newest kernel. Without matching headers those tools can fail: on Rocky Linux 9.9 `runqlat`
  and `biotop` failed on one run and worked on a later one, so the failure is intermittent.
  The script lists every tool that did not produce data in `SUMMARY.txt`.
- CentOS 7 (kernel 3.10): eBPF is limited. The script still collects the host-wide
  observers, and with `-d <device>` falls back to `blktrace` (package `blktrace`) for the
  queue-versus-device split.
- PSI needs Linux 4.20+ with `CONFIG_PSI`. It is skipped where unavailable. RHEL 9 kernels
  (checked on Rocky Linux 9.9) have it built in but **off by default**: boot with `psi=1`
  (for example `sudo grubby --update-kernel=ALL --args=psi=1` and a reboot, on a test host first).

## Usage

```bash
sudo ./observe-io.sh -t 60                          # whole system, quick health check
sudo ./observe-io.sh -t 120 -p mysqld               # focus per-process tools on one process
sudo ./observe-io.sh -t 60 -d nvme1n1 --deep        # one volume, plus the layer-by-layer view
sudo ./observe-io.sh -t 60 --drill=10               # also capture individual I/O slower than 10 ms
sudo ./observe-io.sh -t 60 --no-ebpf                # /proc and sysstat observers only
```

| Flag | Meaning |
|---|---|
| `-t SECONDS` | total observation time (default 60) |
| `-i INTERVAL` | sampling window (default 10 s) |
| `-d DEV` | focus the iostat summary on one block device, e.g. `nvme1n1`; also enables the blktrace fallback. eBPF histograms stay system-wide |
| `-p PROC` | focus the per-process tools on a PID or process name, e.g. `mysqld` |
| `-o OUTDIR` | output directory (default `./io-observe-<host>-<timestamp>`) |
| `--deep` | also run the VFS and file-system latency programs (kprobes) |
| `--drill[=MS]` | also capture individual I/O slower than MS (default 10 ms), 30 s, per-event |
| `--no-ebpf` | do not use bcc or bpftrace |
| `--no-bpftrace` | skip the bpftrace programs but keep the bcc tools |

Start with `SUMMARY.txt` in the output directory. `docs/INTERPRETING.md` lists every
output file and what it means.

## How to read the result

The point of the exercise is to decide whether I/O is actually slow, not what
`%iowait` says:

- **Device layer first.** Look at average and tail latency (`await`, and the per-I/O
  latency histogram the kit produces), IOPS and throughput. Measure the same workload on
  the host you are investigating and on a baseline: either the host's own earlier
  numbers, or an equal-spec control instance with the same volume configuration. If the
  device-layer latency curve and the delivered IOPS agree, the storage path is not what
  changed, whatever `%iowait` reports.
- **Do not conclude from IOPS alone under synchronous I/O.** With `psync`-style I/O, two
  identical hosts can deliver noticeably different IOPS while their device latency is
  identical. That gap is CPU idle-state (C-state) wake-up latency, not storage. Run
  `bin/idle-state-check.sh` on both hosts, then re-measure with the same idle-state
  configuration on both sides. A CPU staying in a deep C-state adds tens to hundreds of
  microseconds to every wake-up, which shows up as lower throughput at the same device
  latency.
- **Pressure**: use PSI (`/proc/pressure/io`) to see whether tasks are actually stalling
  on I/O, and `runqlat` (the kit collects it) to rule out CPU run-queue delay posing as
  I/O wait.
- **Do not** compare `%iowait` across kernel versions, and do not compare it across
  hosts. It is a per-CPU counter averaged over all CPUs, so it follows where the
  scheduler places I/O-blocked tasks. On newer kernels a wake-up placement change spreads
  those tasks across more CPUs, which raises the machine-wide average with no change in
  storage behaviour. Compare `%iowait` of a host only with itself, on the same kernel.

`docs/WHY-IOWAIT-DIFFERS.md` explains the mechanism, and `docs/REFERENCE-MEASUREMENTS.md`
shows the magnitudes we measured on one pair of test instances.

## Output files

| File | Content |
|---|---|
| `SUMMARY.txt` | one-page read, plus the list of observers that could not run |
| `00-env-snapshot.txt` | kernel, mounts, idle states, scheduler features, block queue settings |
| `10-iostat.log` `11-mpstat.log` `12-vmstat.log` | device and CPU counters |
| `13-psi.log` `14-percpu-iowait.log` | pressure stall time; per-CPU iowait spread |
| `20-pidstat.log` | per-process I/O |
| `30-biolatency.log` `31-runqlat.log` `32-biotop.log` `33-bitesize.log` | bcc aggregations |
| `38-blktrace.log` `blktrace/` | blktrace fallback |
| `40-iowait-accounting.log` `41-block-queue-vs-device.log` | bpftrace |
| `42-io-syscall-latency.log` `43-fs-layer.log` | bpftrace, with `--deep` |
| `50-biosnoop-slow.log` `51-*slower.log` | individual slow I/O, with `--drill` |

## Sample code, not production software

This is sample code, for non-production usage and for learning. Review it, adapt it to
your environment, and work with your security and legal teams to meet your
organizational requirements before deploying it.

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.
Please do not open a public issue for a security concern.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file.
