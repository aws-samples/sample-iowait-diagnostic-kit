#!/usr/bin/env bash
#
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# blktrace-q2d-d2c.sh - queue time vs device time WITHOUT eBPF (old kernels)
#
# For hosts where eBPF is limited (for example the stock CentOS 7 3.10 kernel)
# this gives the same split as bpf/block-queue-vs-device.bt, using blktrace+btt:
#
#   Q2D  queued -> dispatched to the driver    (waiting in the OS)
#   D2C  dispatched -> completed               (device / back end service time)
#
# Read-only: blktrace only observes the block layer of one device for a fixed
# time. It needs debugfs (mounted automatically by blktrace if it is not).
# Capturing every request on a very busy device produces a lot of trace data;
# keep the window short.
#
# Usage:  sudo ./blktrace-q2d-d2c.sh <device, e.g. nvme0n1> [SECONDS] [OUTDIR]
set -u

DEV="${1:-}"
SECS="${2:-30}"
OUT="${3:-./blktrace-$(date +%Y%m%d-%H%M%S)}"

if [[ -z "$DEV" ]]; then echo "usage: $0 <device> [seconds] [outdir]" >&2; exit 2; fi
if [[ $EUID -ne 0 ]]; then echo "Root is required." >&2; exit 1; fi
for t in blktrace blkparse btt; do
  command -v "$t" >/dev/null 2>&1 || { echo "Missing $t (package: blktrace)." >&2; exit 1; }
done
[[ -b "/dev/$DEV" ]] || { echo "/dev/$DEV is not a block device." >&2; exit 2; }

mkdir -p "$OUT"
echo "blktrace on /dev/$DEV for ${SECS}s -> $OUT"

# queue (Q), issue (D) and complete (C) are enough for Q2D and D2C
blktrace -d "/dev/$DEV" -a queue -a issue -a complete -w "$SECS" -D "$OUT" -o trace >/dev/null 2>&1
blkparse -i "$OUT/trace" -d "$OUT/trace.bin" >/dev/null 2>&1
btt -i "$OUT/trace.bin" > "$OUT/btt.txt" 2>&1

echo
echo "== btt summary (seconds) =="
grep -E '^(Q2Q|Q2D|D2C|Q2C) ' "$OUT/btt.txt" | head -8 || echo "(btt produced no summary; see $OUT/btt.txt)"
echo
echo "Reading it: D2C large = device/back-end service time; Q2D large = waiting in the OS."
