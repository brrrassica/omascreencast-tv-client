# Streaming performance logger

Detailed performance instrumentation for an active Omascreencast/Moonlight
stream session. Runs for a chosen window (default 60 s) while a stream is
playing, then aggregates everything into a report with
**min / avg / p50 / p95 / max** per metric.

Most probes are read-only (`dumpsys --latency`, `/proc`, `ping`, `logcat`),
but `sample.sh` also toggles SurfaceFlinger instrumentation for the window:
`--timestats -clear -enable` at start and `-disable` at the end. That is a
small observer effect on SF frame accounting only; it does not modify the
stream itself, so it is safe to run while someone is playing.

## Usage

```bash
adb connect 192.168.100.54:5555      # if not already connected

# 1. start a stream to the TV and keep it playing
# 2. sample for 60 seconds (also captures logcat itself);
#    a positional arg sets the duration: sample.sh 120
tools/perf/sample.sh 60

# 3. build the report (stdout + report.md)
python3 tools/perf/aggregate.py
```

Raw samples and `report.md` land in `/tmp/opencode/perf/`. `sample.sh` keeps
the previous report as `report-previous.md` when it re-runs. At startup it
removes all stale run outputs from earlier runs, so `aggregate.py` never
mixes samples from different windows.

## What is measured, and how

| Metric | Source |
|---|---|
| Frame present interval + instantaneous FPS | TV SurfaceFlinger `--latency` on the video `SurfaceView` layer, sampled every 2 s, deduplicated by presentation timestamp |
| Surface ready->present latency | same source (`desiredPresentTime -> actualPresentTime` deltas) |
| Missed vsync / stall counts | intervals > 1.5x / 2.5x display refresh |
| Dropped/janky frames (whole window) | `dumpsys SurfaceFlinger --timestats` (enabled at start, dumped at end) |
| ICMP RTT both directions + loss | `ping` at 5 pps host->TV and TV->host |
| Throughput | `/proc/net/dev` deltas on TV (rx) and host (tx), Mbps + pkt/s; the selected interface (auto-detected, loopback/virtual bridges excluded) is named in the row |
| CPU | `/proc/stat` deltas: TV total, TV app, host total, host `omascreencastd` daemon |
| Audio HAL delay + consumption rate | `AudioHw presentation-position` lines in logcat |
| Session events | logcat counts: `Too much pending audio data`, `Slow connection`, `Network drop`, underruns, `Skipped` frames |

Per-frame **decode time** is app-internal (`VideoStats`) and only shown in
the in-stream stats overlay; grab a `screencap` right after a run to record
that overlay for reference.

## Env overrides

`sample.sh` (duration can also be given as a positional arg):
`DUR` (seconds), `TV_SERIAL` (adb target), `TV_IP`, `HOST_IP`, `PKG`
(application id), `OUT` (output directory, default `/tmp/opencode/perf`).

`aggregate.py`: `PERF_OUT` (the same output directory that `sample.sh`
wrote to — both must point at the same directory for the report to find
the raw samples).
