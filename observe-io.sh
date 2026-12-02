#!/usr/bin/env bash
#
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# observe-io.sh - layered, read-only I/O observation of a live Linux host
#
# Runs a set of observers AT THE SAME TIME for a fixed window, against the
# workload that is already running, then writes a one-page summary. It does not
# generate load and does not change any setting.
#
#   what it records                  tool                                  needs
#   -------------------------------  ------------------------------------  ---------------
#   per-CPU and machine %iowait      bin/percpu-iowait.sh, mpstat -P ALL   -
#   device IOPS/latency/queue/util   iostat -x                             sysstat
#   memory, run queue, wa            vmstat                                -
#   pressure stall info (PSI)        bin/psi-sample.sh                     kernel 4.20+
#   per-process I/O                  pidstat -d, biotop                    sysstat, bcc
#   device latency histogram         biolatency -D                         bcc, eBPF
#   CPU run-queue delay              runqlat                               bcc, eBPF
#   I/O size distribution            bitesize                              bcc, eBPF
#   how idle time is booked          bpf/iowait-accounting.bt              bpftrace
#   OS queue vs device time          bpf/block-queue-vs-device.bt          bpftrace
#   VFS / fsync / FS layer (--deep)  bpf/io-syscall-latency.bt, fs-layer   bpftrace
#   slow I/O detail (--drill)        biosnoop, xfsslower / ext4slower      bcc
#   old kernels (no eBPF)            bin/blktrace-q2d-d2c.sh (with -d)     blktrace
#   environment facts                bin/idle-state-check.sh, sched-check  -
#
# SAFETY
#   - Read-only: eBPF observation probes plus reads of /proc, /sys, debugfs.
#   - Writes no business data, generates no I/O, changes no kernel setting.
#   - Bounded: every observer has a hard time limit and the script always exits.
#   - Default overhead is low (in-kernel aggregation, tracepoints). --deep adds
#     kprobes on the VFS path and --drill adds per-event tracing: try those on a
#     non-critical host first.
#
# Requires root (eBPF). Install on AL2023 / RHEL 9 / CentOS 9:
#   sudo dnf install -y bcc-tools bpftrace sysstat
# Missing tools are skipped, and the summary says which ones were.
#
# Usage:
#   sudo ./observe-io.sh [-t SECONDS] [-i INTERVAL] [-d DEV] [-p PROC] [-o OUTDIR]
#                        [--deep] [--drill[=MS]] [--no-ebpf] [--no-bpftrace]
#     -t SECONDS    total observation time (default 60)
#     -i INTERVAL   sampling window in seconds (default 10)
#     -d DEV        focus the iostat summary (and the blktrace fallback) on one
#                   block device, e.g. nvme1n1; eBPF histograms stay system-wide
#     -p PROC       focus per-process tools on a PID or process name (e.g. mysqld)
#     -o OUTDIR     output directory (default ./io-observe-<host>-<timestamp>)
#     --deep        also run the VFS / file-system latency programs (kprobes)
#     --drill[=MS]  also capture individual I/O slower than MS (default 10), 30 s
#     --no-ebpf     only /proc and sysstat observers (no bcc, no bpftrace)
#     --no-bpftrace skip the bpftrace programs but keep the bcc tools
#
# Examples:
#   sudo ./observe-io.sh -t 60                     # whole system, quick health check
#   sudo ./observe-io.sh -t 120 -p mysqld          # is mysqld the cause?
#   sudo ./observe-io.sh -t 60 -d nvme1n1 --deep   # one volume, plus the layer-by-layer view
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNTIME=60; INTERVAL=10; DEV=""; PROC=""; OUTDIR=""
DRILL=0; DRILL_MS=10; DEEP=0; USE_EBPF=1; USE_BPFTRACE=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    -t) RUNTIME="$2"; shift 2 ;;
    -i) INTERVAL="$2"; shift 2 ;;
    -d) DEV="$2"; shift 2 ;;
    -p) PROC="$2"; shift 2 ;;
    -o) OUTDIR="$2"; shift 2 ;;
    --deep) DEEP=1; shift ;;
    --drill) DRILL=1; shift ;;
    --drill=*) DRILL=1; DRILL_MS="${1#*=}"; shift ;;
    --no-ebpf) USE_EBPF=0; USE_BPFTRACE=0; shift ;;
    --no-bpftrace) USE_BPFTRACE=0; shift ;;
    -h|--help) grep '^#' "$0" | grep -v '^#!' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1 (use -h for help)" >&2; exit 2 ;;
  esac
done

if [[ $EUID -ne 0 ]]; then echo "Root is required for the eBPF probes. Run with sudo." >&2; exit 1; fi

# numeric options are used in shell arithmetic: accept digits only
for v in RUNTIME INTERVAL DRILL_MS; do
  if ! [[ "${!v}" =~ ^[0-9]+$ ]] || [[ "${!v}" -lt 1 ]]; then
    echo "Option for $v must be a positive integer (got '${!v}')." >&2; exit 2
  fi
done

TS="$(date +%Y%m%d-%H%M%S)"
OUTDIR="${OUTDIR:-./io-observe-$(hostname -s 2>/dev/null || echo host)-$TS}"
mkdir -p "$OUTDIR"
chmod 700 "$OUTDIR"   # it holds process names and, with --drill, file names

COUNT=$(( RUNTIME / INTERVAL )); [[ "$COUNT" -lt 1 ]] && COUNT=1
HARD_TO=$(( RUNTIME + 15 ))
TIMEOUT_BIN="$(command -v timeout || true)"
SKIPPED=()

find_tool() {  # tolerate the different install paths of bcc tools
  local n="$1" c
  for c in "$n" "/usr/share/bcc/tools/$n" "${n}-bpfcc"; do
    command -v "$c" >/dev/null 2>&1 && { echo "$c"; return 0; }
  done
  return 1
}

have_probe() {  # have_probe <bpftrace probe>: true if this kernel exposes it
  # command substitution, not a pipe: "grep -q" closing early would make bpftrace
  # die of SIGPIPE and, under pipefail, turn a match into a failure
  [[ -n "$(bpftrace -l "$1" 2>/dev/null)" ]]
}

# resolve -p to a PID (a process name takes the first match)
PIDARG=""; PROC_DESC="whole system"
if [[ -n "$PROC" ]]; then
  if [[ "$PROC" =~ ^[0-9]+$ ]]; then PIDARG="$PROC"; else PIDARG="$(pgrep -x "$PROC" 2>/dev/null | head -1 || true)"; fi
  if [[ -z "$PIDARG" ]]; then echo "Process '$PROC' not found (PID or process name)." >&2; exit 2; fi
  PROC_DESC="process $PROC (PID $PIDARG)"
fi

KREL="$(uname -r)"
HAVE_EBPF=0
if [[ "$USE_EBPF" -eq 1 ]] && find_tool biolatency >/dev/null 2>&1; then HAVE_EBPF=1; fi
HAVE_BPFTRACE=0
if [[ "$USE_BPFTRACE" -eq 1 ]] && command -v bpftrace >/dev/null 2>&1; then HAVE_BPFTRACE=1; fi

echo "=================================================================="
echo " Layered I/O observation (read-only)"
echo "   host/kernel: $(hostname -s 2>/dev/null)  /  $KREL"
echo "   scope:       ${PROC_DESC}   device: ${DEV:-<all>}"
echo "   duration:    ${RUNTIME}s (${INTERVAL}s window x ${COUNT})"
echo "   output:      $OUTDIR"
echo "   bcc tools:   $([[ $HAVE_EBPF -eq 1 ]] && echo available || echo 'not used / not installed')"
echo "   bpftrace:    $([[ $HAVE_BPFTRACE -eq 1 ]] && echo available || echo 'not used / not installed')"
echo "=================================================================="

# ---- Environment snapshot (read-only facts that explain differences between hosts)
{
  echo "# io-observe env snapshot @ $(date -Is)"
  echo "## uname";            uname -a
  echo "## mounts";           findmnt -lo TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null | grep -E "nvme|xvd|/$| /var| /data" || true
  echo "## cpu count";        nproc
  echo "## idle states";      bash "$SCRIPT_DIR/bin/idle-state-check.sh" 2>&1 || true
  echo "## scheduler / queue"; bash "$SCRIPT_DIR/bin/sched-check.sh" 2>&1 || true
  echo "## vmstat (the wa column is iowait%)"; command -v vmstat >/dev/null && vmstat 1 3 || true
} > "$OUTDIR/00-env-snapshot.txt" 2>&1

pids=()
cleanup() { for p in "${pids[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done; }
trap cleanup INT TERM

run_bg() {  # run_bg <log name> <command...>  - hard timeout so it always exits on time
  local log="$OUTDIR/$1"; shift
  local to="${BG_TO:-$HARD_TO}"
  echo "  -> $*"
  if [[ -n "$TIMEOUT_BIN" ]]; then
    ( echo "# cmd: $*"; echo "# start: $(date -Is)"; "$TIMEOUT_BIN" -s INT "$to" "$@" ) >>"$log" 2>&1 &
  else
    ( echo "# cmd: $*"; echo "# start: $(date -Is)"; "$@" ) >>"$log" 2>&1 &
  fi
  pids+=("$!")
}

# A bpftrace program prints its maps when it receives SIGINT, so it is stopped
# with timeout -s INT exactly at the end of the observation window.
# bpftrace 0.26 prints "signed operands for '/'" and "uint64 cast to int64" for every `nsecs - $t`
# and every log gets pages of them; real errors are not affected by --no-warnings (bpftrace 0.18+).
BPFTRACE_OPTS=()
if [[ "$USE_BPFTRACE" -eq 1 ]] && command -v bpftrace >/dev/null 2>&1 && [[ "$(bpftrace --help 2>&1)" == *--no-warnings* ]]; then
  BPFTRACE_OPTS=(--no-warnings)
fi
run_bpftrace() {  # run_bpftrace <log> <program> [args...]
  local log="$1" prog="$2"; shift 2
  BG_TO="$RUNTIME" run_bg "$log" bpftrace ${BPFTRACE_OPTS[@]+"${BPFTRACE_OPTS[@]}"} "$SCRIPT_DIR/bpf/$prog" "$@"
}

# ================= 1. Host-wide observers (no eBPF needed) =================
echo "[host] %iowait per CPU, devices, run queue, pressure..."
run_bg 14-percpu-iowait.log bash "$SCRIPT_DIR/bin/percpu-iowait.sh" "$INTERVAL" "$COUNT"
run_bg 13-psi.log           bash "$SCRIPT_DIR/bin/psi-sample.sh"    "$INTERVAL" "$COUNT"
if command -v iostat >/dev/null 2>&1; then
  if [[ -n "$DEV" ]]; then run_bg 10-iostat.log iostat -x "$DEV" "$INTERVAL" "$COUNT"
  else run_bg 10-iostat.log iostat -x "$INTERVAL" "$COUNT"; fi
else SKIPPED+=("iostat (package sysstat)"); fi
if command -v mpstat >/dev/null 2>&1; then run_bg 11-mpstat.log mpstat -P ALL "$INTERVAL" "$COUNT"
else SKIPPED+=("mpstat (package sysstat)"); fi
if command -v vmstat >/dev/null 2>&1; then run_bg 12-vmstat.log vmstat -w "$INTERVAL" "$COUNT"; fi
if command -v pidstat >/dev/null 2>&1; then run_bg 20-pidstat.log pidstat -d "$INTERVAL" "$COUNT"
else SKIPPED+=("pidstat (package sysstat)"); fi

# ================= 2. eBPF aggregations (bcc) =================
if [[ $HAVE_EBPF -eq 1 ]]; then
  echo "[ebpf] device latency, run-queue delay, per-process I/O, I/O size..."
  if T=$(find_tool biolatency); then run_bg 30-biolatency.log "$T" -D "$INTERVAL" "$COUNT"; fi
  if T=$(find_tool runqlat);    then run_bg 31-runqlat.log    "$T" "$INTERVAL" "$COUNT"; fi
  if T=$(find_tool bitesize);   then run_bg 33-bitesize.log   "$T" "$INTERVAL" "$COUNT"; else SKIPPED+=("bitesize"); fi
  if T=$(find_tool biotop); then
    if [[ -n "$PIDARG" ]]; then run_bg 32-biotop.log "$T" -p "$PIDARG" "$INTERVAL" "$COUNT"
    else run_bg 32-biotop.log "$T" "$INTERVAL" "$COUNT"; fi
  fi
elif [[ "$USE_EBPF" -eq 1 ]]; then
  SKIPPED+=("bcc tools (package bcc-tools): no eBPF histograms")
  # Old kernel / no bcc: give the same queue-vs-device split with blktrace if we know the device
  if [[ -n "$DEV" ]] && command -v blktrace >/dev/null 2>&1 && command -v btt >/dev/null 2>&1; then
    echo "[fallback] no bcc: using blktrace on /dev/$DEV"
    run_bg 38-blktrace.log bash "$SCRIPT_DIR/bin/blktrace-q2d-d2c.sh" "$DEV" "$RUNTIME" "$OUTDIR/blktrace"
  fi
fi

# ================= 3. bpftrace programs =================
if [[ $HAVE_BPFTRACE -eq 1 ]]; then
  echo "[bpftrace] how idle time is booked, OS queue vs device time..."
  if have_probe 'kprobe:nr_iowait_cpu'; then
    run_bpftrace 40-iowait-accounting.log iowait-accounting.bt
  else
    SKIPPED+=("iowait-accounting.bt (this kernel has no nr_iowait_cpu symbol)")
  fi
  if have_probe 'tracepoint:block:block_rq_issue'; then
    run_bpftrace 41-block-queue-vs-device.log block-queue-vs-device.bt
  else
    SKIPPED+=("block-queue-vs-device.bt (no block tracepoints)")
  fi
  if [[ "$DEEP" -eq 1 ]]; then
    echo "[deep] VFS / file-system latency (kprobes)..."
    run_bpftrace 42-io-syscall-latency.log io-syscall-latency.bt "${PIDARG:-0}"
    FSTYPE="$(findmnt -no FSTYPE / 2>/dev/null || echo unknown)"
    case "$FSTYPE" in
      xfs)  FSFN=xfs_file_read_iter ;;
      ext4) FSFN=ext4_file_read_iter ;;
      *)    FSFN="" ;;
    esac
    if [[ -n "$FSFN" ]] && have_probe "kprobe:$FSFN"; then
      FSBT="$OUTDIR/fs-layer.generated.bt"
      sed "s/FS_READ_ITER/$FSFN/g" "$SCRIPT_DIR/bpf/fs-layer.bt" > "$FSBT"
      BG_TO="$RUNTIME" run_bg 43-fs-layer.log bpftrace ${BPFTRACE_OPTS[@]+"${BPFTRACE_OPTS[@]}"} "$FSBT" "${PIDARG:-0}"
    else
      SKIPPED+=("fs-layer.bt (root file system is ${FSTYPE}; set the function by hand, see bpf/fs-layer.bt)")
    fi
  fi
elif [[ "$USE_BPFTRACE" -eq 1 ]]; then
  SKIPPED+=("bpftrace programs (package bpftrace)")
fi

if [[ ${#pids[@]} -eq 0 ]]; then
  echo "No usable observation tool found. Install sysstat and bcc-tools (see -h)." >&2
  exit 1
fi

# ================= 4. Optional: slow I/O drill-down (per-event, short) =================
if [[ "$DRILL" -eq 1 && $HAVE_EBPF -eq 1 ]]; then
  echo "[drill] capturing individual I/O slower than ${DRILL_MS}ms (30s window)..."
  DTO="$([[ -n "$TIMEOUT_BIN" ]] && echo "$TIMEOUT_BIN -s INT 30" || echo "")"
  if T=$(find_tool biosnoop); then
    # The last column of biosnoop output is LAT(ms): filter on $NF, so the
    # column layout of the installed bcc version does not matter.
    ( echo "# cmd: biosnoop | awk LAT>$DRILL_MS"; echo "# start: $(date -Is)";
      $DTO stdbuf -oL "$T" 2>/dev/null | awk -v m="$DRILL_MS" 'NR==1 || ($NF+0)>m'
    ) >>"$OUTDIR/50-biosnoop-slow.log" 2>&1 &
    pids+=("$!")
  fi
  FSTYPE="$(findmnt -no FSTYPE / 2>/dev/null || echo unknown)"
  case "$FSTYPE" in
    xfs)  T=$(find_tool xfsslower)  && ( echo "# xfsslower $DRILL_MS";  $DTO "$T" "$DRILL_MS" ) >>"$OUTDIR/51-xfsslower.log"  2>&1 & pids+=("$!") ;;
    ext4) T=$(find_tool ext4slower) && ( echo "# ext4slower $DRILL_MS"; $DTO "$T" "$DRILL_MS" ) >>"$OUTDIR/51-ext4slower.log" 2>&1 & pids+=("$!") ;;
  esac
fi

echo
echo "Observing... it stops by itself when the time is up (Ctrl-C to stop early)"
wait || true

# ================= 4b. Did every observer really produce data? =================
# An observer can start, print an error and exit; the exit code of this script says nothing about that.
for f in "$OUTDIR"/*.log; do
  [[ -f "$f" ]] || continue
  msg="$(grep -m1 -E 'Unable to find kernel headers|Failed to compile BPF|Traceback \(most recent call last\)|ERROR: (Unable|Could not|Failed)|Segmentation fault' "$f" || true)"
  if [[ -n "$msg" ]]; then SKIPPED+=("$(basename "$f"): no data (${msg:0:90})"); fi
done
if grep -q -s 'Unable to find kernel headers' "$OUTDIR"/*.log; then
  SKIPPED+=("hint: some bcc tools compile eBPF programs and need the headers of the RUNNING kernel: sudo dnf install -y kernel-devel-$(uname -r)  (Debian/Ubuntu: linux-headers-$(uname -r))")
fi

# ================= 5. Summary =================
{
  bash "$SCRIPT_DIR/bin/summarize.sh" "$OUTDIR" "$DEV"
  echo
  if [[ ${#SKIPPED[@]} -gt 0 ]]; then
    echo "---- Not collected (tool or kernel support missing) ----"
    printf '  * %s\n' "${SKIPPED[@]}"
  else
    echo "---- All selected observers ran ----"
  fi
} > "$OUTDIR/SUMMARY.txt" 2>&1

echo
echo "=================================================================="
echo " Done. Output directory: $OUTDIR"
echo "   start here:  $OUTDIR/SUMMARY.txt"
echo "   files:       00 environment, 10-14 host-wide, 20 per process, 30-33 bcc,"
echo "                38 blktrace, 40-43 bpftrace, 50-51 drill"
echo
echo " To attach the result to a support case:  tar czf ${OUTDIR}.tgz -C \"$(dirname "$OUTDIR")\" \"$(basename "$OUTDIR")\""
echo "=================================================================="

if [[ $HAVE_EBPF -eq 0 && "$USE_EBPF" -eq 1 ]]; then
  cat >&2 <<'EOF'

[note] bcc tools are not available on this host (typically the stock CentOS 7 kernel 3.10).
       Host-wide observers were still collected. For device-side latency histograms:
         a) move to a 4.18+/5.x kernel (e.g. ELRepo kernel-ml) and install bcc-tools; or
         b) pass -d <device> so the script falls back to blktrace (needs the blktrace package).
EOF
fi
