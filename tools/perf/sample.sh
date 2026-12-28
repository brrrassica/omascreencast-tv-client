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
# Env overrides: DUR, TV_SERIAL, TV_IP, HOST_IP, PKG, OUT
set -u
DUR=${DUR:-60}
SER=${TV_SERIAL:-192.168.100.54:5555}
TVIP=${TV_IP:-192.168.100.54}
HOSTIP=${HOST_IP:-192.168.100.48}
PKG=${PKG:-tech.alatcerdas.omascreencast_tv}
OUT=${OUT:-/tmp/opencode/perf}
mkdir -p "$OUT" || exit 1
cd "$OUT" || exit 1
A="adb -s $SER"

: > sf-latency.log; : > tv-misc.log; : > host-misc.log
rm -f sample.done
date +%s.%N > run-start.epoch

LAYER=$($A shell dumpsys SurfaceFlinger --list 2>/dev/null | tr -d '\r' | grep -F "SurfaceView[$PKG" | grep -F '(BLAST)' | head -1)
APP_PID=$($A shell pidof $PKG 2>/dev/null | tr -d '\r' | awk '{print $1}')
DPID=$(pgrep -f "bin/omascreencastd serve" | head -1)
if [ -z "$LAYER" ]; then echo "ERROR: no video SurfaceView layer found - is the stream running?" >&2; exit 1; fi
# run-info format: layer name (contains spaces) gets its own "layer=" line;
# the other key=value fields go on a second line. aggregate.py parses both.
{
  echo "layer=$LAYER"
  echo "app_pid=${APP_PID:-?} daemon_pid=${DPID:-?} dur=$DUR tv=$TVIP host=$HOSTIP out=$OUT"
} > run-info.txt

timeout $(( DUR + 25 )) $A logcat -v time > logcat-perf.log 2>&1 &
LOG=$!
sleep 1

$A shell dumpsys SurfaceFlinger --timestats -clear -enable >/dev/null 2>&1

ping -n -D -i 0.2 -c $(( 5 * DUR + 40 )) -w $(( DUR + 7 )) "$TVIP" > ping-host-tv.txt 2>&1 &
P1=$!
$A shell ping -i 0.2 -c $(( 5 * DUR + 40 )) "$HOSTIP" > ping-tv-host.txt 2>&1 &
P2=$!

END=$(( $(date +%s) + DUR ))
N=0
while [ "$(date +%s)" -lt "$END" ]; do
  T=$(date +%s.%N)
  { echo "@${T} SFLAT"
    $A shell "dumpsys SurfaceFlinger --latency '$LAYER'" 2>&1 | tr -d '\r'
  } >> sf-latency.log
  { echo "@${T} TVNET"
    $A shell cat /proc/net/dev 2>&1 | tr -d '\r'
    echo "@${T} TVCPU"
    $A shell "cat /proc/stat; echo APPSTAT; cat /proc/${APP_PID}/stat 2>/dev/null" 2>&1 | tr -d '\r'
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

$A shell dumpsys SurfaceFlinger --timestats -dump > sf-timestats.txt 2>&1
$A shell dumpsys SurfaceFlinger --timestats -disable >/dev/null 2>&1
kill $P1 $P2 $LOG 2>/dev/null
wait 2>/dev/null
date +%s.%N > run-end.epoch
echo "samples=$N" >> run-info.txt
touch sample.done
echo "sampling complete: $N cycles"
