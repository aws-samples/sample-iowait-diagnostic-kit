# Interpreting the output

Start with `SUMMARY.txt` in the output directory, then use this table to decide
what to look at next. The rules are guides to the next question, not verdicts: they
only mean something when compared with a baseline (the same host earlier, or an
equal-spec control host).

```mermaid
flowchart TD
    S[High %iowait reported] --> Q1{Device busy?<br/>%util high or deep aqu-sz}
    Q1 -- yes --> Q2{device_us or queue_us<br/>dominates?}
    Q2 -- device_us --> R1[Volume or back end: check type, IOPS, throughput,<br/>CloudWatch volume metrics]
    Q2 -- queue_us --> R2[Host side: queue depth, scheduler, concurrency]
    Q1 -- no --> Q3{Same device latency and IOPS<br/>as the baseline?}
    Q3 -- yes --> R3[Accounting / task placement:<br/>compare cpus_with_iowait, see WHY-IOWAIT-DIFFERS]
    Q3 -- no, IOPS lower at same latency --> R4[CPU idle-state wake-up latency:<br/>run idle-state-check.sh on both]
    Q3 -- no, latency higher --> R5[Real storage-path difference:<br/>compare volume config and block histograms]
    Q1 -- no --> Q4{runqlat high?}
    Q4 -- yes --> R6[CPU scheduling delay, not I/O]
```

## What each file tells you

| File | Look at | Means |
|---|---|---|
| `SUMMARY.txt` | machine `%iowait`, CPUs with iowait, device table, PSI | the first read |
| `00-env-snapshot.txt` | idle states, scheduler features, `rq_affinity`, mounts | facts that differ between hosts |
| `10-iostat.log` | `r_await`, `w_await`, `aqu-sz`, `%util`, IOPS | device latency, queueing, saturation |
| `11-mpstat.log` | `%iowait` column per CPU | how many CPUs carry iowait |
| `12-vmstat.log` | `wa`, `b` (blocked tasks) | machine summary, number of tasks blocked on I/O |
| `13-psi.log` | `io some/full stall_pct` | time actually stalled, independent of CPU placement |
| `14-percpu-iowait.log` | `cpus_with_iowait`, `sum_pct` | the spread behind the average |
| `20-pidstat.log` | `iodelay` per process | which process waits on I/O |
| `30-biolatency.log` | per-disk latency histogram | tail latency of the device |
| `31-runqlat.log` | run-queue delay histogram | CPU scheduling delay posing as I/O wait |
| `32-biotop.log` | per-process block I/O ranking | who does the I/O |
| `33-bitesize.log` | I/O size distribution | small I/O inflating IOPS |
| `38-blktrace.log`, `blktrace/` | Q2D and D2C | queue vs device without eBPF |
| `40-iowait-accounting.log` | `nr_iowait_cpu` histogram | how idle time is booked |
| `41-block-queue-vs-device.log` | `queue_us`, `device_us`, `total_us` | where block-layer time goes |
| `42-io-syscall-latency.log` (`--deep`) | `vfs_read_us`, `vfs_write_us`, `fsync_us` | what the application sees |
| `43-fs-layer.log` (`--deep`) | `fs_read_us` | file system overhead |
| `50-biosnoop-slow.log`, `51-*slower.log` (`--drill`) | individual slow I/O | process, sector, file behind the tail |

## Comparing two hosts

Run `observe-io.sh` on both with the same duration while the same workload runs, then
compare, in this order:

1. device IOPS and `r_await` in `10-iostat.log`;
2. the `device_us` histogram in `41-block-queue-vs-device.log`;
3. PSI in `13-psi.log`;
4. only then `%iowait`, together with `cpus_with_iowait`.

If steps 1 to 3 agree and step 4 does not, you are looking at the accounting effect
described in `WHY-IOWAIT-DIFFERS.md`.
