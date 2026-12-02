# Method: take "iowait is high" apart, layer by layer

`%iowait` is one number for a long chain. The kit measures each link of the
chain at the same time, so you can see where the time actually goes.

```mermaid
flowchart TB
    A[Application: read / write / fsync] --> B[VFS]
    B --> C[File system: xfs / ext4]
    C --> D[Block layer: software queue]
    D --> E[Driver and device: NVMe / EBS]
    E --> F[EBS back end and network]
    G[CPU scheduler: where the blocked task sleeps and wakes] -.-> A
    H[CPU idle states: wake-up latency] -.-> E
```

| Layer | What to measure | Kit component |
|---|---|---|
| Application sees | `read` / `write` / `fsync` time | `bpf/io-syscall-latency.bt` (`--deep`) |
| File system | time inside `*_file_read_iter` | `bpf/fs-layer.bt` (`--deep`), `xfsslower` / `ext4slower` (`--drill`) |
| Block layer, queueing | time between insert and issue | `bpf/block-queue-vs-device.bt`, `iostat aqu-sz`, `bin/blktrace-q2d-d2c.sh` (Q2D) |
| Device service | time between issue and complete | `biolatency -D`, `bpf/block-queue-vs-device.bt`, `bin/blktrace-q2d-d2c.sh` (D2C) |
| EBS back end | not visible from the host | CloudWatch volume metrics (queue length, throughput, burst balance) |
| Scheduler placement | how many CPUs carry the iowait | `bin/percpu-iowait.sh`, `mpstat -P ALL`, `bpf/iowait-accounting.bt` |
| CPU run queue | scheduling delay posing as I/O wait | `runqlat` |
| CPU idle states | wake-up latency per sync I/O | `bin/idle-state-check.sh` |
| Pressure | share of time tasks are really stalled | `bin/psi-sample.sh` |
| Who | one process or the whole system | `pidstat -d`, `biotop`, `-p` option |

## The two cuts that decide most cases

1. **Queue versus device.** If time is spent in the device (issue to complete), the
   volume or its back end is the limit. If time is spent queued in the OS, the host
   side (queue depth, scheduler, concurrency) is the limit. If neither is large, the
   block layer is not slow.
2. **Latency versus accounting.** If device latency and IOPS are the same between two
   hosts but `%iowait` differs, the difference is in how the kernel books idle time,
   not in the storage. `docs/WHY-IOWAIT-DIFFERS.md` explains the mechanism.

## Why aggregation and why bounded

- **In-kernel aggregation** (histograms in eBPF maps) keeps the cost of a measurement to
  one counter update per event, so the full distribution, including the tail, is
  captured without sampling. Tail latency is where I/O problems usually are, and
  sampling can miss it.
- **Per-event tracing** (`biosnoop`) is useful to name a single slow I/O, but it pushes one
  record per matching I/O to user space. That is why it sits behind `--drill`, with a
  threshold, a 30 second limit, and is off by default.
- **Every observer has a hard time limit**, so a forgotten run cannot stay resident.

## Cross-check with a second source

No single tool is the truth. The kit deliberately overlaps: `iostat` (counters in
`/sys/block/<dev>/stat`), `biolatency` (eBPF), and `blktrace` (tracepoints) should
agree on device latency. If they do not, trust none of them until you know why.
