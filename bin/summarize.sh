#!/usr/bin/env bash
#
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# summarize.sh - turn an observe-io.sh output directory into a one-page read
#
# It only reads the files that observe-io.sh wrote; it never touches the host.
# It prints measurements and "what this suggests" hints. The hints are rules of
# thumb to point you at the next question, not verdicts: compare with a baseline.
#
# Usage:  ./summarize.sh <output dir> [device name to focus on]
set -u

DIR="${1:-}"
DEVF="${2:-}"
[[ -d "$DIR" ]] || { echo "usage: $0 <output dir> [device]" >&2; exit 2; }

num() { awk -v v="$1" 'BEGIN { printf "%.1f", v + 0 }'; }

echo "================ I/O observation: quick read ================"
echo "kernel: $(uname -r)    host: $(hostname -s 2>/dev/null)    generated: $(date -Is)"
echo

# ---- 1. %iowait: how much, and how it is spread across CPUs -----------------
echo "---- 1. %iowait and how it is spread across CPUs ----"
IOW=0; CPUS=0; SUM=0
if [[ -s "$DIR/14-percpu-iowait.log" ]]; then
  read -r CPUS SUM IOW < <(awk '/^# summary/ {
      for (i = 2; i <= NF; i++) { split($i, a, "="); v[a[1]] = a[2] }
      n++; c += v["cpus_with_iowait"]; s += v["sum_pct"]; m += v["machine_avg_pct"] }
    END { if (n) printf "%.1f %.1f %.1f\n", c / n, s / n, m / n; else print "0 0 0" }' "$DIR/14-percpu-iowait.log")
  echo "machine-wide %iowait (average of windows): $(num "$IOW")%"
  echo "CPUs with iowait above 1% (average):       $(num "$CPUS")"
  echo "per-CPU values added up (average):         $(num "$SUM")%"
else
  echo "(no per-CPU data; see 11-mpstat.log)"
fi
echo "  A high machine average that is spread thinly over many CPUs says the I/O-blocked tasks"
echo "  are being placed on many CPUs. See docs/WHY-IOWAIT-DIFFERS.md."
echo

# ---- 2. Devices: IOPS, latency, queue depth, utilisation --------------------
echo "---- 2. Devices (iostat -x, average over the windows after the first) ----"
UTIL_MAX=0; AQU_MAX=0
if [[ -s "$DIR/10-iostat.log" ]]; then
  DEVTABLE="$(awk -v only="$DEVF" '
    /^Device/ { hdr++; delete col; for (i = 1; i <= NF; i++) col[$i] = i; next }
    hdr >= 2 && NF > 5 && $1 ~ /^(nvme[0-9]+n[0-9]+|xvd[a-z]+|sd[a-z]+|vd[a-z]+)$/ {
      if (only != "" && $1 != only) next
      d = $1; n[d]++
      iops[d] += $(col["r/s"]) + $(col["w/s"])
      ra = ("r_await" in col) ? col["r_await"] : col["await"]
      wa = ("w_await" in col) ? col["w_await"] : col["await"]
      rl[d] += $(ra); wl[d] += $(wa)
      aq = ("aqu-sz" in col) ? col["aqu-sz"] : col["avgqu-sz"]
      q[d] += $(aq); u[d] += $(col["%util"])
    }
    END { for (d in n)
      printf "%s %.0f %.2f %.2f %.2f %.1f\n", d, iops[d]/n[d], rl[d]/n[d], wl[d]/n[d], q[d]/n[d], u[d]/n[d] }' \
    "$DIR/10-iostat.log" | sort)"
  if [[ -n "$DEVTABLE" ]]; then
    printf '%-12s %10s %12s %12s %8s %7s\n' device IOPS r_await_ms w_await_ms aqu-sz '%util'
    echo "$DEVTABLE" | awk '{ printf "%-12s %10s %12s %12s %8s %7s\n", $1, $2, $3, $4, $5, $6 }'
    UTIL_MAX="$(echo "$DEVTABLE" | awk 'BEGIN { m = 0 } { if ($6 > m) m = $6 } END { print m }')"
    AQU_MAX="$(echo "$DEVTABLE" | awk 'BEGIN { m = 0 } { if ($5 > m) m = $5 } END { print m }')"
  else
    echo "(no device rows parsed from 10-iostat.log)"
  fi
else
  echo "(iostat was not available)"
fi
echo

# ---- 3. Pressure stall information ------------------------------------------
echo "---- 3. Pressure stall information (share of wall-clock time stalled) ----"
if [[ -s "$DIR/13-psi.log" ]] && grep -q 'stall_pct' "$DIR/13-psi.log"; then
  awk '/stall_pct/ { split($2, r, "="); split($3, k, "="); split($4, s, "=")
        key = r[2] " " k[2]; sum[key] += s[2]; n[key]++ }
       END { for (x in sum) printf "  %-14s average stall %.2f%%\n", x, sum[x] / n[x] }' "$DIR/13-psi.log" | sort
else
  echo "  (PSI not available on this kernel; the reason is in 13-psi.log)"
fi
echo

# ---- 4. Suggestions ----------------------------------------------------------
echo "---- 4. What this suggests (rules of thumb, compare with a baseline) ----"
awk -v iow="$IOW" -v util="$UTIL_MAX" -v aqu="$AQU_MAX" -v cpus="$CPUS" 'BEGIN {
  if (iow > 10 && util < 50 && aqu < 2)
    print "  * %iowait is high while the device is not busy (low %util, shallow queue): the number\n    probably reflects accounting / task placement more than storage. Check the device latency\n    and IOPS against a baseline instead of the %iowait value."
  if (util >= 90 || aqu >= 8)
    print "  * The device looks busy (high %util or a deep queue): check the volume limits (type,\n    IOPS, throughput) and the CloudWatch volume metrics (queue length, throughput, burst balance)."
  if (iow > 10 && cpus >= 4)
    print "  * Many CPUs carry iowait at the same time: compare cpus_with_iowait with the other host."
  if (iow <= 10 && util < 50)
    print "  * Neither the %iowait nor the device load is high in this window: make sure you observed\n    while the slow workload was actually running."
}'
echo "  * %iowait is not comparable across kernel versions. Judge I/O by latency, IOPS and PSI."
echo
echo "Raw data: the numbered files in this directory (see README.md > Output files)."
