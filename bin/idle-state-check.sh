#!/usr/bin/env bash
#
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# idle-state-check.sh - which CPU idle (C-state) driver and states are active
#
# Why: with synchronous I/O (one request in flight per thread) every I/O ends
# with the CPU going idle and being woken by the completion interrupt. If the
# CPU sleeps in a deep C-state, the wake-up adds latency to EVERY I/O. Two
# hosts with identical storage can then deliver different IOPS. Compare this
# output between the hosts before blaming the volume.
#
# Read-only. Prints the facts; it changes nothing.
set -u

echo "== cpu model =="
grep -m1 'model name' /proc/cpuinfo 2>/dev/null || grep -m1 -i 'model' /proc/cpuinfo 2>/dev/null || echo "(unknown)"

echo
echo "== cpuidle driver / governor =="
echo "driver:   $(cat /sys/devices/system/cpu/cpuidle/current_driver 2>/dev/null || echo 'none (no cpuidle driver loaded)')"
echo "governor: $(cat /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null || cat /sys/devices/system/cpu/cpuidle/current_governor_ro 2>/dev/null || echo 'n/a')"

echo
echo "== idle states of cpu0 (name, exit latency us, target residency us, disabled) =="
found=0
for s in /sys/devices/system/cpu/cpu0/cpuidle/state*; do
  [[ -d "$s" ]] || continue
  found=1
  printf '%-8s name=%-10s latency=%-6s residency=%-6s disabled=%s\n' \
    "$(basename "$s")" "$(cat "$s/name" 2>/dev/null)" "$(cat "$s/latency" 2>/dev/null)" \
    "$(cat "$s/residency" 2>/dev/null)" "$(cat "$s/disable" 2>/dev/null)"
done
[[ "$found" -eq 0 ]] && echo "(none exposed: the guest sees no cpuidle states)"

echo
echo "== kernel command line items that limit idle states =="
grep -oE '(intel_idle\.max_cstate|processor\.max_cstate|idle|cpuidle\.[a-z_]+|nohz|isolcpus)=[^ ]+' /proc/cmdline 2>/dev/null || echo "(none set)"

echo
echo "== how to read this =="
echo "  * If the two hosts you compare show a different driver or different states,"
echo "    expect different sync-I/O IOPS at identical device latency."
echo "  * A state with latency in the tens-hundreds of microseconds is slow compared"
echo "    to a sub-millisecond I/O: it is a visible share of every request."
echo "  * Re-measure with the same idle configuration on both hosts before concluding anything."
