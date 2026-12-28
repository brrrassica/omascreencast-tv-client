#!/usr/bin/env bash
# Capture a fixed-length TV-side soak for the 0.1.0 measurements.
#
# Usage:
#   scripts/tv-soak.sh <serial> <mode-label> [seconds] [output-dir]
#
#   serial      adb serial/address, e.g. 192.168.100.54:5555
#   mode-label  free-form, e.g. 1080p60-hevc or 1440p30-hevc
#   seconds     run length, default 1800 (30 minutes)
#   output-dir  default metrics/soak-<timestamp>-<mode-label>
#
# Start the stream before launching this script. It does not launch anything on
# the TV; it only records what the client and the device are doing. The daemon
# log (host fps, encoder drops) must be captured separately.
set -euo pipefail

SERIAL=${1:?usage: tv-soak.sh <serial> <mode-label> [seconds] [output-dir]}
MODE_LABEL=${2:?usage: tv-soak.sh <serial> <mode-label> [seconds] [output-dir]}
SECONDS_TO_RUN=${3:-1800}
OUT=${4:-"metrics/soak-$(date +%Y%m%d-%H%M%S)-$MODE_LABEL"}

if ! [[ "$SECONDS_TO_RUN" =~ ^[0-9]+$ ]]; then
  echo "usage: tv-soak.sh <serial> <mode-label> [seconds] [output-dir]" >&2
  echo "seconds must be a number, got: $SECONDS_TO_RUN" >&2
  exit 1
fi

mkdir -p "$OUT"
# Prefer the adb shipped with ANDROID_HOME, fall back to adb on PATH.
ADB_BIN=""
if [ -n "${ANDROID_HOME:-}" ] && [ -x "$ANDROID_HOME/platform-tools/adb" ]; then
  ADB_BIN="$ANDROID_HOME/platform-tools/adb"
else
  ADB_BIN=$(command -v adb 2>/dev/null || true)
fi
if [ -z "$ADB_BIN" ]; then
  echo "adb not found: set ANDROID_HOME or put adb on PATH" >&2
  exit 1
fi
ADB=("$ADB_BIN" -s "$SERIAL")

{
  echo "mode_label=$MODE_LABEL"
  echo "seconds=$SECONDS_TO_RUN"
  echo "started=$(date -Is)"
  echo "serial=$SERIAL"
} > "$OUT/run.txt"

{
  for prop in ro.product.model ro.product.manufacturer ro.board.platform \
              ro.build.version.sdk ro.build.version.release ro.product.cpu.abilist \
              ro.zygote; do
    printf '%s=' "$prop"
    "${ADB[@]}" shell getprop "$prop" | tr -d '\r'
  done
  echo
  "${ADB[@]}" shell wm size | tr -d '\r'
  "${ADB[@]}" shell wm density | tr -d '\r'
  "${ADB[@]}" shell dumpsys display | tr -d '\r'
} > "$OUT/device.txt" 2>&1

"${ADB[@]}" shell dumpsys media.player > "$OUT/media-player.txt" 2>&1 || true

# Resolve the client PID for the Omascreencast application id (both build
# types share it).
CLIENT_PID=$("${ADB[@]}" shell pidof tech.alatcerdas.omascreencast_tv 2>/dev/null | tr -d '\r' | awk '{print $1}')
if [ -z "$CLIENT_PID" ]; then
  echo "no Omascreencast process found; start the stream first" >&2
  exit 1
fi
echo "client_pid=$CLIENT_PID" >> "$OUT/run.txt"

"${ADB[@]}" logcat -c
# Run logcat in the background for the whole soak; --pid is not available on
# every Android 14 build, so filter on the app's actual log tags instead:
# LimeLog writes through java.util.logging (tag = logger name) and the
# moonlight-core native library logs under its own tag.
"${ADB[@]}" logcat -v threadtime \
  com.limelight.LimeLog:V moonlight-common-c:V AndroidRuntime:E '*:S' > "$OUT/logcat.txt" 2>&1 &
LOGCAT_PID=$!
trap 'kill "$LOGCAT_PID" 2>/dev/null || true' EXIT

{
  echo -e "elapsed_s\trss_kb\tpss_kb\tframes\tmem_available_kb\tswap_free_kb\tcpu_ticks"
  START=$(date +%s)
  while :; do
    NOW=$(date +%s)
    ELAPSED=$((NOW - START))
    [ "$ELAPSED" -ge "$SECONDS_TO_RUN" ] && break
    RSS=$("${ADB[@]}" shell cat "/proc/$CLIENT_PID/status" 2>/dev/null | tr -d '\r' \
          | awk '/VmRSS:/{print $2}')
    # utime+stime, fields 14 and 15 of /proc/<pid>/stat
    TICKS=$("${ADB[@]}" shell cat "/proc/$CLIENT_PID/stat" 2>/dev/null | tr -d '\r' \
            | awk '{print $14+$15}')
    MEM=$("${ADB[@]}" shell 'grep -E "MemAvailable|SwapFree" /proc/meminfo' 2>/dev/null \
          | tr -d '\r' | awk '{print $2}' | paste -sd '\t')
    PSS=$("${ADB[@]}" shell dumpsys meminfo "$CLIENT_PID" 2>/dev/null \
          | tr -d '\r' | awk '/TOTAL PSS:/{print $3}')
    FRAMES=$("${ADB[@]}" shell dumpsys gfxinfo tech.alatcerdas.omascreencast_tv framestats 2>/dev/null \
             | tr -d '\r' | awk '/Total frames rendered:/{print $4}')
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$ELAPSED" "${RSS:-0}" "${PSS:-0}" "${FRAMES:-0}" "${MEM:-0}" "${TICKS:-0}"
    sleep 10
  done
} > "$OUT/samples.tsv"

"${ADB[@]}" shell dumpsys media.player > "$OUT/media-player-end.txt" 2>&1 || true
"${ADB[@]}" shell dumpsys meminfo > "$OUT/meminfo-end.txt" 2>&1 || true
# Plain form first (portable); fall back to the explicit sort-field form,
# and if both fail leave a marker so the file is never silently junk.
"${ADB[@]}" shell top -b -n 1 > "$OUT/top-end.txt" 2>&1 \
  || "${ADB[@]}" shell top -b -n 1 -o RSS,ARGS -s 1 > "$OUT/top-end.txt" 2>&1 \
  || echo "(top unavailable)" > "$OUT/top-end.txt"
"${ADB[@]}" shell dumpsys display > "$OUT/display-end.txt" 2>&1 || true
echo "finished=$(date -Is)" >> "$OUT/run.txt"

echo "wrote $OUT"
