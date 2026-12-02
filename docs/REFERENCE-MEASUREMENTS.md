# Reference measurements

These are the numbers from the investigation that this kit grew out of. They are
**one pair of test instances**, not a benchmark and not a promise about your
environment. Use them to see what the output of the tools looks like and which
magnitudes to expect, then measure your own hosts with `lab/ab-compare.sh`.

## Setup

- Two instances of the same type, `m7i.4xlarge` (16 vCPU), one gp3 volume each:
  500 GB, 20,000 IOPS, 500 MB/s, same file system (XFS) and mount options.
- Host A: CentOS 7 running the ELRepo mainline kernel 5.14.21 (a pure upstream kernel).
- Host B: Rocky Linux 9.5, kernel 5.14.0-503.14.1.el9_5 (RHEL's 5.14).
- The same statically linked fio build on both, to rule out a fio version difference.
- Job: `psync`, `direct=1`, random read, 16 KiB, 4 threads, `iodepth=1`.
- Measured over 90 second steady windows. Earlier 25 second runs gave an opposite
  conclusion, so do not use short runs.

## Results

| Measurement | Host A (CentOS 7, 5.14.21) | Host B (Rocky 9.5) | Runs |
|---|---|---|---|
| Machine-wide `%iowait`, default settings | 7.5% (range 4.2-10.8) | 24.3% (range 24.2-24.3) | 5 rounds |
| Device IOPS, default settings | ~5,250 | ~3,760 | 5 rounds |
| Machine-wide `%iowait`, `TTWU_QUEUE` off on both | 8.6% | 7.2% (range 5.9-9.9) | 5 rounds |
| Device IOPS, `TTWU_QUEUE` off on Host B | - | ~3,760 -> ~3,800 | 5 rounds |
| CPUs with iowait above 1% | 2 | 6 | 1 window of 30 s |
| Sum of per-CPU iowait | ~93% | ~386% | 1 window of 30 s |
| `nr_iowait_cpu()` returned 0 when booking idle time | 99.6% | ~28% (72% returned 1 or more) | 1 window of 12 s |
| Volume saturated (all CPUs busy issuing I/O): device IOPS | 20,000 | 20,000 | 1 run |
| Volume saturated: `await` / device service time | ~4.6 ms / ~5.6 ms | ~4.6 ms / ~5.6 ms | 1 run |
| Host B IOPS with deep idle states disabled | - | 3,807 -> 4,594 | 1 run |

## What the numbers show

- At saturation the two hosts deliver the **same IOPS at the same latency**, so the
  storage path is the same. The 4x `%iowait` gap between the hosts is therefore not a
  storage difference.
- The gap closes when the wake-up feature `TTWU_QUEUE` is switched off on both:
  `%iowait` follows task placement.
- The lower default IOPS on Host B is a different effect (idle-state wake-up latency),
  which `%iowait` does not show.

Rows marked "1 run" or "1 window" are single observations and are shown for the
shape of the data only.
