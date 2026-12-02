# Why `%iowait` can differ between two hosts that have identical storage

This note explains the mechanism and what we measured. It is written for people
who moved a workload between kernels or distributions (for example from CentOS 7
to Rocky Linux 9) and found `%iowait` several times higher on the new host while
the volume, the job and the delivered IOPS looked the same.

## 1. What `%iowait` is, and what it is not

`%iowait` is **not** "the CPU waiting for the disk". A CPU never waits for I/O: when a
task blocks on I/O, the CPU runs something else or goes idle. The kernel then
books that CPU's idle time one of two ways, **per CPU**:

- if the CPU's run queue has at least one task that went to sleep **on that CPU**
  waiting for I/O, the idle time is booked as **iowait**;
- otherwise it is booked as plain **idle**.

The machine-wide `%iowait` that `top`, `vmstat` and `mpstat` show is the **average of
those per-CPU values**. The Linux kernel documentation for `/proc/stat` itself warns
that iowait is not reliable: the waiting task is not running on any CPU, so a per-CPU
value is hard to define, and the field can even decrease.

Consequence: `%iowait` depends on **where blocked tasks sleep and wake**, not only on
how long the I/O takes.

## 2. A worked example

Four threads each issue one synchronous read at a time. The device latency is the same
on two hosts.

| | Host A | Host B |
|---|---|---|
| Where the four blocked tasks sleep | mostly on 2 CPUs | spread across ~6 CPUs |
| CPUs whose idle time is booked as iowait | 2 | ~6 |
| Sum of per-CPU iowait | ~93% | ~386% |
| Machine-wide average (16 CPUs) | ~6% | ~24% |

The storage did the same work. Only the number of CPUs that "had a sleeper waiting
for I/O" changed. See `docs/REFERENCE-MEASUREMENTS.md` for the measured values this
example is taken from.

## 3. What changes where tasks wake up

Two kernels can place a woken task differently. The relevant piece in the scheduler's
wake-up path is `ttwu_queue_cond()`: when it decides a wake-up should be queued on the
target CPU's wake list, the task is activated on that CPU instead of the waker's. In
the investigation behind this kit, the RHEL 5.14 kernel's version of that condition
differed from the same upstream version's, and **disabling the scheduler feature
`TTWU_QUEUE` at run time brought the iowait of the affected host back to the other
host's level while device IOPS stayed the same**. That is the strongest single piece of
evidence that the difference is placement, not storage.

What we did **not** establish:

- Whether the other scheduler change we suspected (the idle-CPU selection in
  `select_idle_cpu()`, compiled in and not switchable at run time) contributes. We
  left it as a plausible secondary factor.
- Whether the same happens on every kernel build. We tested one pair of kernels on
  one instance type. Use `lab/ab-compare.sh` to test yours.

## 4. A second, separate effect: idle-state wake-up latency

With synchronous I/O each request ends with the CPU idle and woken by the completion
interrupt. If it sat in a deep C-state, the wake-up adds latency to **every** request,
so IOPS drop while the device latency stays the same. In our test the host that had a
cpuidle driver loaded delivered fewer IOPS than the one that did not, and limiting the
idle states raised its IOPS without changing its `%iowait`. These are **two
independent effects**: one changes the number, the other changes the throughput. Do
not let one explain the other. `bin/idle-state-check.sh` shows the facts.

## 5. What to do instead of chasing the number

1. Compare **device latency and IOPS** (`iostat -x`, `biolatency`) under the same job,
   with a baseline: the host's own earlier numbers or an equal-spec control instance.
2. Use **PSI** (`/proc/pressure/io`): it measures stalled time directly and does not
   depend on which CPU a task wakes on.
3. Compare `%iowait` only between runs on the **same kernel** of the same host.
4. Do not change scheduler features to make `%iowait` smaller. It moves where tasks
   wake, which has performance consequences that are workload dependent. If a test
   shows the placement effect, use that to **explain** the number, not to tune it.
