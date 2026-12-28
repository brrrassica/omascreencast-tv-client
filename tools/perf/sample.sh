#!/bin/bash
# Omascreencast TV streaming performance sampler.
# Run WHILE a stream is active. Samples for DUR seconds:
#   - SurfaceFlinger --latency on the video SurfaceView (per-frame present timestamps)
#   - ICMP RTT both directions (host->TV at 5 pps, TV->host at 5 pps)
#   - Network throughput (TV /proc/net/dev via adb; host /proc/net/dev)
#   - CPU: TV total + app process; host total + omascreencastd daemon
#   - SF --timestats over the whole window (dropped/janky frames)
#   - logcat capture for audio HAL delay + session events
# Aggregate with aggregate.py.
#
# Usage: sample.sh [seconds]
# Env overrides: DUR, TV_SERIAL, TV_IP, HOST_IP, PKG, OUT
set -u
DUR=${1:-${DUR:-60}}
case "$DUR" in
  ''|*[!0-9]*) echo "ERROR: duration must be a whole number of seconds (got '$DUR')" >&2; exit 1 ;;
esac
if [ "$DUR" -lt 5 ]; then
  echo "ERROR: duration must be at least 5 seconds (got $DUR) - shorter windows yield no usable samples" >&2
  echo "Usage: sample.sh [seconds]  (default 60)" >&2
  exit 1
fi
SER=${TV_SERIAL:-192.168.100.54:5555}
TVIP=${TV_IP:-192.168.100.54}
HOSTIP=${HOST_IP:-192.168.100.48}
PKG=${PKG:-tech.alatcerdas.omascreencast_tv}
OUT=${OUT:-/tmp/opencode/perf}
mkdir -p "$OUT" || exit 1

# ---- single-run lock: refuse to overlap with another sampler ---------------
if [ -d "$OUT/.lock" ]; then
  LPID=""
  [ -f "$OUT/.lock/pid" ] && LPID=$(cat "$OUT/.lock/pid" 2>/dev/null)
  if [ -n "$LPID" ] && kill -0 "$LPID" 2>/dev/null; then
    echo "ERROR: another sample run appears active: $OUT/.lock (pid $LPID)" >&2
    exit 1
  fi
  # the holder is gone (or its pid is unreadable): the lock is stale -
  # recover instead of failing every subsequent run
  echo "removing stale lock from pid ${LPID:-?}" >&2
  rm -rf "$OUT/.lock" || { echo "ERROR: could not remove stale lock $OUT/.lock" >&2; exit 1; }
fi
mkdir "$OUT/.lock" || { echo "ERROR: could not create $OUT/.lock" >&2; exit 1; }
echo $$ > "$OUT/.lock/pid"

P1=""; P2=""; LOG=""
cleanup() {
  kill $P1 $P2 $LOG 2>/dev/null
  wait 2>/dev/null
  rm -rf "$OUT/.lock"
}
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT TERM

cd "$OUT" || exit 1
A="adb -s $SER"

# ---- start from a clean slate: stale run outputs would let aggregate.py ----
# ---- mix samples from different runs ---------------------------------------
rm -f ping-host-tv.txt ping-tv-host.txt logcat-perf.log sf-latency.log \
      sf-timestats.txt run-start.epoch run-end.epoch run-info.txt sample.done

: > sf-latency.log; : > tv-misc.log; : > host-misc.log
date +%s.%N > run-start.epoch

# ---- adb / layer / pid discovery -------------------------------------------
STATE=$($A get-state 2>&1 | tr -d '\r')
if [ "$STATE" != "device" ]; then
  echo "ERROR: adb device offline/unreachable - run adb connect $SER (state: ${STATE:-none})" >&2
  exit 1
fi

LAYERS=$($A shell dumpsys SurfaceFlinger --list 2>/dev/null | tr -d '\r')
LAYER=$(printf '%s\n' "$LAYERS" | grep -F "SurfaceView[$PKG" | grep -F '(BLAST)' | head -1)
if [ -z "$LAYER" ]; then
  # Android <10 has no (BLAST) suffix - fall back to any SurfaceView layer
  LAYER=$(printf '%s\n' "$LAYERS" | grep -F "SurfaceView[$PKG" | head -1)
fi
if [ -z "$LAYER" ]; then
  echo "ERROR: no video SurfaceView layer found - is the stream running?" >&2
  exit 1
fi

APP_PID=$($A shell pidof $PKG 2>/dev/null | tr -d '\r' | awk '{print $1}')
# daemon: pgrep -f matches loosely; verify via /proc cmdline that it is really
# the daemon running in serve mode (not e.g. an editor with the file open)
DPID=""
for pid in $(pgrep -f omascreencastd 2>/dev/null); do
  if tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "serve"; then
    DPID=$pid
    break
  fi
done
if [ -z "$DPID" ]; then
  echo "WARNING: omascreencastd daemon not found - host daemon CPU rows will be empty" >&2
fi

# run-info format: layer name (contains spaces) gets its own "layer=" line;
# the other key=value fields go on a second line. aggregate.py parses both.
{
  echo "layer=$LAYER"
  echo "app_pid=${APP_PID:-?} daemon_pid=${DPID:-?} dur=$DUR tv=$TVIP host=$HOSTIP out=$OUT"
} > run-info.txt

timeout $(( DUR + 25 )) $A logcat -v time > logcat-perf.log 2>&1 &
LOG=$!
sleep 1

adbsh "dumpsys SurfaceFlinger --timestats -clear -enable" >/dev/null

ping -n -D -i 0.2 -c $(( 5 * DUR + 40 )) -w $(( DUR + 7 )) "$TVIP" > ping-host-tv.txt 2>&1 &
P1=$!
$A shell ping -i 0.2 -c $(( 5 * DUR + 40 )) "$HOSTIP" > ping-tv-host.txt 2>&1 &
P2=$!

# ---- adb shell wrapper: bounded runtime + failure accounting ---------------
ADB_FAILS=0
adbsh() {
  local raw out rc
  raw=$(timeout 10 $A shell "$1" 2>&1)
  rc=$?
  out=$(printf '%s\n' "$raw" | tr -d '\r')
  if [ -n "$out" ]; then
    # adb-visible failures count once per call (never also via the rc check);
    # a remote command that exits nonzero WITH output (e.g. dumpsys on an
    # unsupported build) is not an adb failure
    case "$out" in
      *"error:"*|*"device offline"*) ADB_FAILS=$((ADB_FAILS + 1)) ;;
    esac
    printf '%s\n' "$out"
  elif [ "$rc" -ne 1 ]; then
    # empty output with rc!=0 means adb itself failed (device dropped,
    # timed out); rc==1 with no output is a benign remote exit (e.g. pidof
    # finding no process)
    ADB_FAILS=$((ADB_FAILS + 1))
  fi
}

END=$(( $(date +%s) + DUR ))
N=0
while [ "$(date +%s)" -lt "$END" ]; do
  # the app may restart mid-run; pidof only returns PKG pids, so re-resolving
  # each cycle is safe. If the pid is gone, skip the app-stat line. The call
  # goes through adbsh so it stays bounded (timeout) and failure-counted;
  # a pidof miss (rc 1, no output) is not counted as an adb failure.
  APP_PID=$(adbsh "pidof $PKG" | awk '{print $1}')
  T=$(date +%s.%N)
  { echo "@${T} SFLAT"
    adbsh "dumpsys SurfaceFlinger --latency '$LAYER'"
  } >> sf-latency.log
  { echo "@${T} TVNET"
    adbsh "cat /proc/net/dev"
    echo "@${T} TVCPU"
    if [ -n "$APP_PID" ]; then
      adbsh "cat /proc/stat; echo APPSTAT; cat /proc/$APP_PID/stat 2>/dev/null"
    else
      adbsh "cat /proc/stat; echo APPSTAT"
    fi
  } >> tv-misc.log
  { echo "@${T} HOSTNET"
    cat /proc/net/dev
    echo "@${T} HOSTCPU"
    cat /proc/stat
    if [ -n "${DPID:-}" ]; then echo "APPSTAT"; cat "/proc/${DPID}/stat" 2>/dev/null; fi
  } >> host-misc.log
  N=$((N+1))
  sleep 2
done

adbsh "dumpsys SurfaceFlinger --timestats -dump" > sf-timestats.txt
adbsh "dumpsys SurfaceFlinger --timestats -disable" >/dev/null

date +%s.%N > run-end.epoch
if [ "$ADB_FAILS" -gt 0 ]; then
  echo "adb-failures=$ADB_FAILS" >> run-info.txt
  echo "WARNING: $ADB_FAILS adb calls failed during the run (device dropped offline?)" >&2
fi
echo "samples=$N" >> run-info.txt
touch sample.done
echo "sampling complete: $N cycles"
