# lab/ - controlled comparison on two TEST hosts

Everything else in this kit is read-only. **This directory is not**: `ab-compare.sh`
runs `fio` and writes a scratch file, so it generates I/O load. Use it on test
instances only, on a dedicated volume, never on a production host.

## When to use it

You observed a production host with `observe-io.sh` and want to know whether a
difference you see between two hosts (for example a new OS image versus the old
one) is the storage or only the accounting. Reproduce the same job on two test
instances with the same instance type, volume type, IOPS and throughput, and
compare one line each.

## How

```bash
# on both instances, same options
sudo ./lab/ab-compare.sh --dir /mnt/scratch --dev nvme1n1 --yes --tag hostA
sudo ./lab/ab-compare.sh --dir /mnt/scratch --dev nvme1n1 --yes --tag hostB
```

Each run writes a TSV (`ab-<tag>-<time>.tsv`) and prints the per-setting means. Use
at least five rounds with a 90 second window; short runs gave opposite conclusions
in our own testing.

How to read the means:

| You see | It suggests |
|---|---|
| Same `device_iops`, different `iowait_pct` | The storage path is the same; the difference is accounting / task placement. |
| Different `device_iops`, same device latency | CPU idle-state wake-up latency; run `bin/idle-state-check.sh` on both. |
| Different `device_iops` and different device latency | A real storage-path difference: compare volume configuration and the block-layer histograms. |
| `cpus_with_iowait` clearly higher on one host | That host spreads I/O-blocked tasks across more CPUs. |

## `--try-no-ttwu-queue`

An optional second pass that turns the scheduler feature `TTWU_QUEUE` off through
debugfs, repeats the rounds, and restores it on exit. If `iowait_pct` falls while
`device_iops` stays the same, that confirms the number follows task placement. It
modifies a kernel scheduler setting while it runs, so it is for test hosts only.
We do not recommend leaving it off in production to make a metric look smaller:
see `docs/WHY-IOWAIT-DIFFERS.md`.

## fio by hand

`fio/psync-randread.fio` is the same job: `DIR=/mnt/scratch fio lab/fio/psync-randread.fio`.
