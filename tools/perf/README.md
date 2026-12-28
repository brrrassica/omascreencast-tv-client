# Streaming performance logger

Detailed performance instrumentation for an active Omascreencast/Moonlight
stream session. Runs for a chosen window (default 60 s) while a stream is
playing, then aggregates everything into a report with
**min / avg / p50 / p95 / max** per metric.

Most probes are read-only (`dumpsys --latency`, `/proc`, `ping`, `logcat`),
but `sample.sh` also toggles SurfaceFlinger instrumentation for the window:
`--timestats -clear -enable` at start and `-disable` at the end. Both toggles
run through the same bounded, failure-counted `adb shell` wrapper as every
other TV probe, so the whole-window dump really reflects the instrumented
window (and is covered by the failure accounting below). That is a small
observer effect on SF frame accounting only; it does not modify the stream
itself, so it is safe to run while someone is playing.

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

Raw samples and `report.md` land in `/tmp/opencode/perf/`. **`aggregate.py`**
(not `sample.sh`) keeps the previous report as `report-previous.md` when it
writes a new one. At startup `sample.sh` removes all stale run outputs from
earlier runs, so `aggregate.py` never mixes samples from different windows.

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
the raw samples). A `PERF_OUT` that does not exist is created by
`aggregate.py`; one that cannot be created or written aborts with a clear
error instead of a traceback.

## Run lifecycle, locking and failure accounting

- **Single-run lock**: `sample.sh` refuses to overlap with another sampler.
  The lock is `$OUT/.lock`, holding the holder's pid. If the lock exists but
  its pid is dead (or the pid file is unreadable), the lock is stale:
  `sample.sh` prints `removing stale lock from pid X`, removes it and
  proceeds.
- **Report history**: `aggregate.py` moves the previous `report.md` to
  `report-previous.md` before writing the new one.
- **INCOMPLETE/STALE banner**: if `run-start.epoch` / `run-end.epoch` are
  missing, unreadable or out of order (sampler killed mid-run, stale
  leftovers), `aggregate.py` prefixes the report with an
  `INCOMPLETE/STALE` banner and reports no sampling window; treat all
  metrics in such a report with caution.
- **`adb-failures=N`**: written to `run-info.txt` when adb calls visibly
  failed during the run — `error:` / `device offline` output, host adb
  wording like `adb: device '...' not found` or
  `no devices/emulators found`, or a call that returned nothing with an
  adb-level exit code other than 0/1 (device dropped, timed out). A remote
  command that exits 1 with **no output** (e.g. `pidof` finding no
  process) is **not** an adb failure. `aggregate.py` surfaces this counter
  in the report's Events section when N > 0.
- **`samples=N`**: `run-info.txt` also records how many 2 s sampling cycles
  completed; `aggregate.py` flags `samples=0` in the Events section.
