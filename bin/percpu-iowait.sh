#!/usr/bin/env bash
#
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# percpu-iowait.sh - per-CPU %iowait sampler (passive, reads /proc/stat only)
#
# Why: the machine-wide %iowait is the AVERAGE of a per-CPU counter. Two hosts
# can report very different averages for the same I/O if the scheduler wakes
# the I/O-blocked tasks on a different number of CPUs. Looking at the spread
# across CPUs tells you whether you are looking at that effect.
#
# It generates no load. Run it next to the workload you are investigating.
#
# Usage:  ./percpu-iowait.sh [INTERVAL_SECONDS] [COUNT]      (defaults: 10 6)
#
# Output (one block per window):
#   # window N <timestamp>
#   cpuK  <iowait %>          only CPUs above 1%
#   # summary window=N cpus_with_iowait=K sum_pct=S machine_avg_pct=A
#
#   cpus_with_iowait  number of CPUs whose own %iowait is above 1%
#   sum_pct           the per-CPU values added up (400% = four CPUs fully "waiting")
#   machine_avg_pct   what top/vmstat/mpstat "all" report (sum_pct / number of CPUs)
set -u

INTERVAL="${1:-10}"
COUNT="${2:-6}"
HZ="$(getconf CLK_TCK 2>/dev/null || echo 100)"
NCPU="$(grep -c '^cpu[0-9]' /proc/stat)"

snap() {  # snap <file>: "<uptime seconds> / cpuN iowait_ticks" lines
  { cut -d' ' -f1 /proc/uptime; awk '/^cpu[0-9]/{print $1, $6}' /proc/stat; } > "$1"
}

PREV="$(mktemp)"; CUR="$(mktemp)"
trap 'rm -f "$PREV" "$CUR"' EXIT
snap "$PREV"

for ((w = 1; w <= COUNT; w++)); do
  sleep "$INTERVAL"
  snap "$CUR"
  echo "# window $w $(date -Is)"
  awk -v hz="$HZ" -v n="$NCPU" -v w="$w" '
    NR == FNR { if (FNR == 1) { t0 = $1 } else { p[$1] = $2 }; next }
    FNR == 1  { elapsed = $1 - t0; if (elapsed <= 0) elapsed = 1; next }
    {
      d = $2 - p[$1]; if (d < 0) d = 0          # the counter can go backwards on some kernels
      pct = d * 100 / (hz * elapsed)
      sum += pct
      if (pct > 1) { printf "%s %.1f\n", $1, pct; c++ }
    }
    END { printf "# summary window=%d cpus_with_iowait=%d sum_pct=%.1f machine_avg_pct=%.1f\n", w, c, sum, sum / n }
  ' "$PREV" "$CUR"
  cp "$CUR" "$PREV"
done
