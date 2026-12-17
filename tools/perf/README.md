# Streaming performance logger

Detailed performance instrumentation for an active Omascreencast/Moonlight
stream session. Runs for a chosen window (default 60 s) while a stream is
playing, then aggregates everything into a report with
**min / avg / p50 / p95 / max** per metric.

Nothing here modifies the stream: all probes are read-only
(`dumpsys`, `/proc`, `ping`, `logcat`), so it is safe to run while someone
is playing.

## Usage

```bash
adb connect 192.168.100.54:5555      # if not already connected

# 1. start a stream to the TV and keep it playing
# 2. sample for 60 seconds (also captures logcat itself)
tools/perf/sample.sh 60

# 3. build the report (stdout + report.md)
python3 tools/perf/aggregate.py
```

Raw samples and `report.md` land in `/tmp/omascreencast-perf/`
(override with `OUT=...`).

## What is measured, and how

| Metric | Source |
|---|---|
| Frame present interval + instantaneous FPS | TV SurfaceFlinger `--latency` on the video `SurfaceView` layer, sampled every 2 s, deduplicated by presentation timestamp |
| Surface ready->present latency | same source (`desiredPresentTime -> actualPresentTime` deltas) |
| Missed vsync / stall counts | intervals > 1.5x / 2.5x display refresh |
| Dropped/janky frames (whole window) | `dumpsys SurfaceFlinger --timestats` (enabled at start, dumped at end) |
| ICMP RTT both directions + loss | `ping` at 5 pps host->TV and TV->host |
| Throughput | `/proc/net/dev` deltas on TV (rx) and host (tx), Mbps + pkt/s |
| CPU | `/proc/stat` deltas: TV total, TV app, host total, host `omascreencastd` daemon |
| Audio HAL delay + consumption rate | `AudioHw presentation-position` lines in logcat |
| Session events | logcat counts: `Too much pending audio data`, `Slow connection`, `Network drop`, underruns, `Skipped` frames |

Per-frame **decode time** is app-internal (`VideoStats`) and only shown in
the in-stream stats overlay; grab a `screencap` right after a run to record
that overlay for reference.

## Env overrides

`DUR` (seconds), `TV_SERIAL` (adb target), `TV_IP`, `HOST_IP`, `PKG`
(application id), `OUT` (output directory).
