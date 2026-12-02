#!/usr/bin/env bash
#
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# ab-compare.sh - controlled A/B measurement for TWO TEST HOSTS
#
# !! THIS SCRIPT GENERATES I/O LOAD. Use it on test instances only, never on a
# !! production host, and only on a volume you can fill with a scratch file.
# It is the one part of this kit that is not read-only; it is in lab/ for that reason.
#
# Question it answers: "Host A shows 24% %iowait and host B 6% for the same
# job. Is the storage different, or only the accounting?" Run it on both hosts
# with the same options and compare the one-line results.
#
# For each round it runs a fixed fio job (synchronous reads, one request in
# flight per thread), waits for a warm-up, then measures over a steady window:
#   iowait_pct       machine-wide %iowait (from /proc/stat)
#   cpus_with_iowait CPUs whose own %iowait is above 1%
#   sum_pct          per-CPU values added up
#   device_iops      completed I/Os per second from /sys/block/<dev>/stat
#
# Optional --try-no-ttwu-queue: after the default rounds it turns off the
# scheduler feature TTWU_QUEUE (debugfs), repeats the rounds and RESTORES the
# feature on exit. This changes a kernel scheduler setting for the duration of
# the test. Use it on a test host only. Do not leave it off in production to
# make a number look smaller.
#
# Usage:
#   sudo ./ab-compare.sh --dir /mnt/scratch --dev nvme1n1 --yes [options]
#     --dir DIR            directory on the volume under test (scratch only)
#     --dev DEV            block device of that volume, e.g. nvme1n1
#     --yes                confirm that you understand this generates load
#     --size SIZE          scratch file size (default 8G)
#     --runtime SECONDS    measured window per round (default 90)
#     --rounds N           rounds (default 5)
#     --engine ENGINE      fio ioengine (default psync)
#     --numjobs N          fio threads (default 4)
#     --bs SIZE            block size (default 16k)
#     --tag NAME           label for the result lines (default: hostname)
#     --try-no-ttwu-queue  repeat the rounds with TTWU_QUEUE off (test hosts only)
#     --keep               keep the scratch file
set -euo pipefail

DIR=""; DEV=""; YES=0; SIZE=8G; RUNTIME=90; ROUNDS=5; ENGINE=psync; NUMJOBS=4; BS=16k
TAG="$(hostname -s 2>/dev/null || echo host)"; TRY_TTWU=0; KEEP=0
WARMUP=15

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir) DIR="$2"; shift 2 ;;
    --dev) DEV="$2"; shift 2 ;;
    --yes) YES=1; shift ;;
    --size) SIZE="$2"; shift 2 ;;
    --runtime) RUNTIME="$2"; shift 2 ;;
    --rounds) ROUNDS="$2"; shift 2 ;;
    --engine) ENGINE="$2"; shift 2 ;;
    --numjobs) NUMJOBS="$2"; shift 2 ;;
    --bs) BS="$2"; shift 2 ;;
    --tag) TAG="$2"; shift 2 ;;
    --try-no-ttwu-queue) TRY_TTWU=1; shift ;;
    --keep) KEEP=1; shift ;;
    -h|--help) grep '^#' "$0" | grep -v '^#!' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

[[ $EUID -eq 0 ]] || { echo "Root is required (reads /sys, optional debugfs write)." >&2; exit 1; }
[[ "$YES" -eq 1 ]] || { echo "This script generates I/O load. Re-run with --yes on a test host." >&2; exit 1; }
[[ -n "$DIR" && -n "$DEV" ]] || { echo "--dir and --dev are required." >&2; exit 2; }
# --tag ends up in a file name: keep it to safe characters
TAG="${TAG//[^A-Za-z0-9._-]/_}"
# numeric options are used in shell arithmetic: accept digits only
for v in RUNTIME ROUNDS NUMJOBS; do
  if ! [[ "${!v}" =~ ^[0-9]+$ ]] || [[ "${!v}" -lt 1 ]]; then
    echo "Option for $v must be a positive integer (got '${!v}')." >&2; exit 2
  fi
done
command -v fio >/dev/null 2>&1 || { echo "fio is required (package: fio)." >&2; exit 1; }
[[ -d "$DIR" ]] || { echo "$DIR is not a directory." >&2; exit 2; }
[[ -r "/sys/block/$DEV/stat" ]] || { echo "/sys/block/$DEV/stat not found." >&2; exit 2; }

MNT="$(findmnt -no TARGET -T "$DIR" 2>/dev/null || true)"
if [[ "$MNT" == "/" ]]; then
  echo "Refusing to write a scratch file on the root file system. Mount a dedicated test volume." >&2
  exit 1
fi

HZ="$(getconf CLK_TCK 2>/dev/null || echo 100)"
NCPU="$(grep -c '^cpu[0-9]' /proc/stat)"
FILE="$DIR/iowait-lab.test"
OUT="./ab-${TAG}-$(date +%Y%m%d-%H%M%S).tsv"

FEAT=""
for c in /sys/kernel/debug/sched/features /sys/kernel/debug/sched_features; do
  [[ -w "$c" ]] && { FEAT="$c"; break; }
done
TTWU_CHANGED=0
restore_features() {
  if [[ "$TTWU_CHANGED" -eq 1 && -n "$FEAT" ]]; then
    echo TTWU_QUEUE > "$FEAT" 2>/dev/null || true
    echo "restored TTWU_QUEUE"
    TTWU_CHANGED=0
  fi
}
cleanup() {
  restore_features
  jobs -p | xargs -r kill 2>/dev/null || true
  [[ "$KEEP" -eq 1 ]] || rm -f "$FILE"
}
trap cleanup EXIT INT TERM

snap() {  # snap <file>: "<uptime> / cpuN iowait_ticks" and the device I/O count
  { cut -d' ' -f1 /proc/uptime
    awk '/^cpu[0-9]/{print $1, $6}' /proc/stat
    echo "dev_ios $(awk '{print $1 + $5}' "/sys/block/$DEV/stat")"
  } > "$1"
}

measure() {  # measure <label> <round>
  local label="$1" round="$2" a b
  a="$(mktemp)"; b="$(mktemp)"
  fio --name=lab --filename="$FILE" --size="$SIZE" --ioengine="$ENGINE" --direct=1 \
      --rw=randread --bs="$BS" --numjobs="$NUMJOBS" --iodepth=1 --thread=1 \
      --time_based=1 --runtime=$(( RUNTIME + WARMUP + 5 )) --group_reporting=1 \
      --randrepeat=0 --norandommap=1 >/dev/null 2>&1 &
  local fio_pid=$!
  sleep "$WARMUP"
  snap "$a"; sleep "$RUNTIME"; snap "$b"
  wait "$fio_pid" 2>/dev/null || true
  awk -v tag="$TAG" -v label="$label" -v round="$round" -v kern="$(uname -r)" \
      -v hz="$HZ" -v n="$NCPU" -v idle="$(cat /sys/devices/system/cpu/cpuidle/current_driver 2>/dev/null || echo none)" '
    NR == FNR { if (FNR == 1) t0 = $1; else if ($1 == "dev_ios") d0 = $2; else p[$1] = $2; next }
    FNR == 1  { e = $1 - t0; next }
    $1 == "dev_ios" { iops = ($2 - d0) / e; next }
    { d = $2 - p[$1]; if (d < 0) d = 0; pct = d * 100 / (hz * e); sum += pct; if (pct > 1) c++ }
    END { printf "%s\t%s\t%s\t%s\t%d\t%.1f\t%d\t%.1f\t%.0f\t%s\n", tag, kern, label, round, c, sum, n, sum / n, iops, idle }
  ' "$a" "$b" | tee -a "$OUT"
  rm -f "$a" "$b"
}

printf 'tag\tkernel\tsetting\tround\tcpus_with_iowait\tsum_pct\tncpu\tiowait_pct\tdevice_iops\tcpuidle_driver\n' | tee "$OUT"

echo "# preparing $FILE ($SIZE) ..." >&2
fio --name=prep --filename="$FILE" --size="$SIZE" --create_only=1 >/dev/null 2>&1

echo "# default settings: $ROUNDS rounds x ${RUNTIME}s (after ${WARMUP}s warm-up)" >&2
for ((r = 1; r <= ROUNDS; r++)); do measure default "$r"; done

if [[ "$TRY_TTWU" -eq 1 ]]; then
  if [[ -z "$FEAT" ]] || ! grep -qw 'TTWU_QUEUE' "$FEAT"; then
    echo "# TTWU_QUEUE is not available on this kernel (debugfs features file missing or not writable): skipping" >&2
  else
    echo "# turning TTWU_QUEUE off for the next rounds; it is restored on exit" >&2
    echo NO_TTWU_QUEUE > "$FEAT"; TTWU_CHANGED=1
    for ((r = 1; r <= ROUNDS; r++)); do measure no_ttwu_queue "$r"; done
    restore_features
  fi
fi

echo >&2
echo "# mean per setting (from $OUT):" >&2
awk -F'\t' 'NR > 1 { n[$3]++; io[$3] += $8; ip[$3] += $9; cp[$3] += $5 }
  END { for (s in n) printf "# %-14s iowait_pct=%.1f  device_iops=%.0f  cpus_with_iowait=%.1f  (n=%d)\n", s, io[s]/n[s], ip[s]/n[s], cp[s]/n[s], n[s] }' "$OUT" >&2
echo "# Compare these lines between the two hosts. Same device_iops with a different iowait_pct" >&2
echo "# means the difference is accounting/placement. Different device_iops: check idle states." >&2
