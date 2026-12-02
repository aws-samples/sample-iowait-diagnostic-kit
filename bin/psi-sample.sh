#!/usr/bin/env bash
#
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# psi-sample.sh - Pressure Stall Information (PSI) over exact windows
#
# PSI answers a different question than %iowait: "for what share of the wall
# clock time was at least one task (some) / every non-idle task (full) stalled
# waiting for this resource?" It does not depend on which CPU a task wakes on,
# so it is comparable across kernel versions that support PSI (Linux 4.20+).
#
# The kernel exposes cumulative stall time ("total", microseconds); this script
# differences it over each window, which is more precise than the avg10 figure.
#
# Usage:  ./psi-sample.sh [INTERVAL_SECONDS] [COUNT]      (defaults: 10 6)
#
# Output, one line per window and resource:
#   <timestamp> resource=io kind=some stall_pct=1.20 avg10=1.05
set -u

INTERVAL="${1:-10}"
COUNT="${2:-6}"

if [[ ! -r /proc/pressure/io ]]; then
  echo "# PSI is not available (needs Linux 4.20+ with CONFIG_PSI, and not booted with psi=0)"
  cfg="/boot/config-$(uname -r)"
  if [[ -r "$cfg" ]] && grep -q '^CONFIG_PSI_DEFAULT_DISABLED=y' "$cfg"; then
    echo "# This kernel has PSI built in but switched off by default (RHEL family): boot with psi=1"
    echo "#   e.g. sudo grubby --update-kernel=ALL --args=psi=1 and reboot (do this on a test host first)."
  fi
  exit 0
fi

read_total() {  # read_total <resource> <kind> -> "<total_us> <avg10>"
  awk -v k="$2" '$1 == k { for (i = 2; i <= NF; i++) { split($i, a, "="); v[a[1]] = a[2] } print v["total"], v["avg10"] }' \
    "/proc/pressure/$1" 2>/dev/null
}

declare -A prev
RES="io cpu memory"
for r in $RES; do
  for k in some full; do prev["$r.$k"]="$(read_total "$r" "$k")"; done
done
t_prev="$(date +%s%N)"

for ((w = 1; w <= COUNT; w++)); do
  sleep "$INTERVAL"
  t_now="$(date +%s%N)"
  elapsed_us=$(( (t_now - t_prev) / 1000 ))
  for r in $RES; do
    for k in some full; do
      cur="$(read_total "$r" "$k")"
      [[ -z "$cur" ]] && continue
      p="${prev["$r.$k"]}"
      [[ -z "$p" ]] && { prev["$r.$k"]="$cur"; continue; }
      awk -v ts="$(date -Is)" -v r="$r" -v k="$k" -v c="$cur" -v p="$p" -v e="$elapsed_us" 'BEGIN {
        split(c, cc, " "); split(p, pp, " ")
        d = cc[1] - pp[1]; if (d < 0) d = 0
        printf "%s resource=%s kind=%s stall_pct=%.2f avg10=%s\n", ts, r, k, d * 100 / e, cc[2]
      }'
      prev["$r.$k"]="$cur"
    done
  done
  t_prev="$t_now"
done
