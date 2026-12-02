#!/usr/bin/env bash
#
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# sched-check.sh - kernel scheduler and block-queue facts that influence where
#                  I/O-blocked tasks wake up and where completions run
#
# Read-only. It prints settings; it never writes them.
set -u

echo "== kernel =="
uname -r

echo
echo "== scheduler features (debugfs) =="
F=""
for c in /sys/kernel/debug/sched/features /sys/kernel/debug/sched_features; do
  [[ -r "$c" ]] && { F="$c"; break; }
done
if [[ -n "$F" ]]; then
  echo "file: $F"
  cat "$F"
  if grep -qw 'TTWU_QUEUE' "$F"; then
    echo "TTWU_QUEUE: on"
  elif grep -qw 'NO_TTWU_QUEUE' "$F"; then
    echo "TTWU_QUEUE: off"
  fi
else
  echo "(not readable: debugfs not mounted, kernel older than 4.x, or not running as root)"
  echo "mount it read-only with:  mount -t debugfs none /sys/kernel/debug"
fi

echo
echo "== block queue settings that matter for completion placement =="
printf '%-12s %-18s %-12s %-12s %-12s %-10s\n' device scheduler nr_requests rq_affinity io_poll nomerges
for b in /sys/block/nvme*n* /sys/block/xvd* /sys/block/sd* /sys/block/vd*; do
  [[ -e "$b" ]] || continue
  q="$b/queue"
  sch="$(tr -d '\n' < "$q/scheduler" 2>/dev/null)"
  printf '%-12s %-18s %-12s %-12s %-12s %-10s\n' "$(basename "$b")" "${sch:-n/a}" \
    "$(cat "$q/nr_requests" 2>/dev/null)" "$(cat "$q/rq_affinity" 2>/dev/null)" \
    "$(cat "$q/io_poll" 2>/dev/null)" "$(cat "$q/nomerges" 2>/dev/null)"
done

echo
echo "== interrupt balancing =="
if command -v systemctl >/dev/null 2>&1; then
  echo "irqbalance: $(systemctl is-active irqbalance 2>/dev/null || echo 'not installed')"
else
  echo "irqbalance: (systemctl not available)"
fi

echo
echo "== how to read this =="
echo "  * Two kernels (or two builds of the same version) can differ in the wake-up"
echo "    path. TTWU_QUEUE decides whether a wake-up is handed to the target CPU's"
echo "    wake list. Compare this block between the hosts you are comparing."
echo "  * rq_affinity controls which CPU completes the request. 1 = same CPU group as"
echo "    the submitter, 2 = the exact submitting CPU."
echo "  * This script only shows state. See docs/WHY-IOWAIT-DIFFERS.md before changing anything."
