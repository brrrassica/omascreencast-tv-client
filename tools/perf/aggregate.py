#!/usr/bin/env python3
"""Aggregate raw samples from sample.sh into a detailed streaming perf report.

Produces /tmp/opencode/perf/report.md (and prints it). For every metric:
min / avg / p50 / p95 / max / sample count.
"""
import math
import os
import re
import sys
from datetime import datetime

OUT = os.environ.get("PERF_OUT", "/tmp/opencode/perf")
p = lambda *a: os.path.join(OUT, *a)

# The output directory must exist and be writable up front; otherwise the
# run would only traceback when the report is written at the very end.
# A missing directory is created; one that cannot be created/written aborts
# with a clear message instead.
if not os.path.isdir(OUT):
    try:
        os.makedirs(OUT, exist_ok=True)
        print(f"note: PERF_OUT {OUT} did not exist; created it", file=sys.stderr)
    except OSError as e:
        print(f"ERROR: cannot create PERF_OUT ({OUT}): {e}\n"
              "PERF_OUT does not match sample.sh's OUT - both must point at "
              "the same output directory", file=sys.stderr)
        sys.exit(1)
if not os.access(OUT, os.W_OK):
    print(f"ERROR: PERF_OUT ({OUT}) is not writable - "
          "PERF_OUT does not match sample.sh's OUT?", file=sys.stderr)
    sys.exit(1)


def pct(sorted_a, q):
    if not sorted_a:
        return None
    k = (len(sorted_a) - 1) * q / 100.0
    lo = int(math.floor(k))
    hi = min(lo + 1, len(sorted_a) - 1)
    return sorted_a[lo] + (sorted_a[hi] - sorted_a[lo]) * (k - lo)


def stats(vals):
    v = sorted(x for x in vals if x is not None)
    if not v:
        return None
    return dict(min=v[0], avg=sum(v) / len(v), p50=pct(v, 50), p95=pct(v, 95),
                max=v[-1], n=len(v))


ROWS = []
EVENTS = []


def row(name, unit, s, digits=2):
    ROWS.append((name, unit, s, digits))


def ev(name, val):
    EVENTS.append((name, val))


def fmt_row(name, unit, s, digits):
    if s is None:
        return f"| {name} | {unit} | - | - | - | - | - | 0 |"
    # avoid "-0.00"-style rounding artifacts: clamp below half of the last
    # displayed digit (0.005 for 2 digits, 0.05 for 1, 0.0005 for 3)
    eps = 0.5 * 10.0 ** (-digits)
    f = lambda x: f"{max(0.0, x) if abs(x) < eps else x:.{digits}f}"
    return (f"| {name} | {unit} | {f(s['min'])} | {f(s['avg'])} | {f(s['p50'])} "
            f"| {f(s['p95'])} | {f(s['max'])} | {s['n']} |")


# ---------------------------------------------------------------- run info
def read_epoch(name):
    fn = p(name)
    if not os.path.exists(fn):
        print(f"WARNING: {name} missing - sample.sh did not complete cleanly",
              file=sys.stderr)
        return None
    try:
        return float(open(fn).read().strip())
    except (ValueError, OSError) as e:
        print(f"WARNING: could not read {name}: {e}", file=sys.stderr)
        return None


def note_missing(name, label):
    if not os.path.exists(p(name)):
        print(f"note: {name} missing; skipping {label}", file=sys.stderr)
        return False
    return True


info = {}
if os.path.exists(p("run-info.txt")):
    for line in open(p("run-info.txt"), errors="replace").read().splitlines():
        line = line.strip()
        if not line:
            continue
        # layer names contain spaces - parse them as the whole line
        m = re.match(r"layer=(.*)", line)
        if m:
            info["layer"] = m.group(1).strip()
            continue
        for part in line.split():
            if "=" in part:
                k, v = part.split("=", 1)
                if k != "layer":
                    info[k] = v
# cross-check: run-info records where sample.sh actually wrote its samples
info_out = info.get("out")
if info_out and os.path.realpath(info_out) != os.path.realpath(OUT):
    print(f"WARNING: run-info.txt says out={info_out} but PERF_OUT={OUT} - "
          "PERF_OUT does not match sample.sh's OUT; these samples may belong "
          "to a different run/directory", file=sys.stderr)

# surface run-info counters that indicate a bad run (B9, report side)
try:
    n_samples = int(info["samples"])
    if n_samples == 0:
        ev("Sampler cycles", "0 - sample.sh collected no samples (run aborted?)")
except (KeyError, ValueError):
    pass
try:
    n_fail = int(info["adb-failures"])
    if n_fail > 0:
        ev("adb failures during run", f"{n_fail} adb calls failed "
           "(device dropped offline mid-run?)")
except (KeyError, ValueError):
    pass
start_ep = read_epoch("run-start.epoch")
end_ep = read_epoch("run-end.epoch")
# a missing/unreadable start epoch means there is no trustworthy window at
# all - defaulting it to 0 would produce absurd multi-decade windows
incomplete = (start_ep is None or end_ep is None or end_ep < start_ep)
if incomplete:
    print("WARNING: run window incomplete/stale (missing or out-of-order "
          "run epochs) - report marked INCOMPLETE/STALE", file=sys.stderr)
t0 = (datetime.fromtimestamp(start_ep).strftime("%Y-%m-%d %H:%M:%S")
      if start_ep is not None else "?")

# --------------------------------------------- SurfaceFlinger frame timing
blocks = []           # per sample window: list of actualPresent ns (in order)
ready = {}            # actualPresent ns -> ready->present ms
refresh_ns = None
cur = []
sf_lines = []
if note_missing("sf-latency.log", "SurfaceFlinger frame timing"):
    sf_lines = open(p("sf-latency.log"), errors="replace").readlines()
for line in sf_lines:
    line = line.strip()
    if not line:
        continue
    if line.startswith("@"):
        if cur:
            blocks.append(cur)
        cur = []
        continue
    toks = line.split()
    if len(toks) == 1 and toks[0].isdigit():
        val = int(toks[0])
        # keep the first valid refresh period; a later dump may supply a
        # valid one when the first window reported 0/garbage
        if val > 0 and refresh_ns is None:
            refresh_ns = val
        continue
    if len(toks) >= 3:
        try:
            a, b = int(toks[0]), int(toks[1])
        except ValueError:
            continue
        if 0 < b < 2**62:
            cur.append(b)
            if b not in ready:
                ready[b] = (b - a) / 1e6 if 0 < a < 2**62 else None
if cur:
    blocks.append(cur)
raw_frames = sum(len(b) for b in blocks)
# Frames sharing a vsync: counted per block (rows with the same present
# timestamp within one block), and only in the first block that contains a
# timestamp, since sample windows overlap and repeat rows.
shared_vsync = 0
seen_ts = set()
for blk in blocks:
    cnt = {}
    for ts in blk:
        cnt[ts] = cnt.get(ts, 0) + 1
    for ts, c in cnt.items():
        if ts in seen_ts:
            continue
        seen_ts.add(ts)
        if c > 1:
            shared_vsync += c - 1

# Intervals strictly within one sample window; dedupe pairs by starting frame
# (windows overlap), so every consecutive frame pair is counted exactly once.
seen_pairs = set()
intervals = []
for blk in blocks:
    vals = sorted(set(v for v in blk if 0 < v < 2**62))
    for i in range(1, len(vals)):
        if vals[i - 1] in seen_pairs:
            continue
        seen_pairs.add(vals[i - 1])
        d = (vals[i] - vals[i - 1]) / 1e6
        # 60 s cap only drops garbage (clock skew/reset); genuine long stalls
        # must still be counted as intervals.
        if 0 < d < 60000:
            intervals.append(d)
ready = list(ready.values())

row("Video frame present interval", "ms", stats(intervals))
if intervals:
    fps_per = [1000.0 / d for d in intervals if d > 0]
    row("Instantaneous frame rate", "fps", stats(fps_per))
if refresh_ns and refresh_ns > 0:
    ref = refresh_ns / 1e6
    missed = sum(1 for d in intervals if d > ref * 1.5)
    stall = sum(1 for d in intervals if d > ref * 2.5)
    ev("Frames missing >=1.5 vsync (jank)", f"{missed} ({100.0*missed/max(1,len(intervals)):.2f}% of {len(intervals)})")
    ev("Frames missing >=2.5 vsync (stall)", f"{stall} ({100.0*stall/max(1,len(intervals)):.2f}%)")
    ev("Display refresh period", f"{ref:.2f} ms ({1000.0/ref:.1f} Hz)")
else:
    # missing/negative or 0 refresh: the --latency header is unreliable
    # (SurfaceView died mid-sample / SF reported garbage)
    ev("Display refresh period",
       "unavailable (SurfaceFlinger reported 0 or no valid value - SurfaceView gone?)")
row("Surface ready->present latency", "ms", stats(ready))
ev("Frames sharing a vsync (SF view)", f"{shared_vsync} of {raw_frames} raw rows")

# ------------------------------------------------------------------- pings
def parse_ping(fn):
    rtt, tx, rx = [], 0, 0
    if not os.path.exists(p(fn)):
        return rtt, tx, rx
    for line in open(p(fn), errors="replace"):
        # Only per-reply lines carry icmp_seq; summary lines (e.g. "...
        # time 60000ms" after timeouts) must not pollute RTT stats.
        if "icmp_seq" in line:
            m = re.search(r"time[= ]([0-9.]+)\s*ms", line)
            if m:
                rtt.append(float(m.group(1)))
        m2 = re.match(r"\s*(\d+) packets transmitted, (\d+) (?:received|packets received)", line)
        if m2:
            tx, rx = int(m2.group(1)), int(m2.group(2))
    return rtt, tx, rx


rtt_htv, tx1, rx1 = parse_ping("ping-host-tv.txt")
rtt_vth, tx2, rx2 = parse_ping("ping-tv-host.txt")
row("ICMP RTT host->TV", "ms", stats(rtt_htv), 3)
row("ICMP RTT TV->host", "ms", stats(rtt_vth), 3)
if tx1:
    ev("Packet loss host->TV", f"{rx1}/{tx1} ({100.0*(tx1-rx1)/tx1:.2f}%)")
if tx2:
    ev("Packet loss TV->host", f"{rx2}/{tx2} ({100.0*(tx2-rx2)/tx2:.2f}%)")

# -------------------------------------------------------- /proc/net dev + CPU
def parse_all(fn):
    net, cpu = [], []
    ts = None
    kind = None
    got_cpu = None
    app_ticks = None

    def flush_cpu():
        nonlocal got_cpu, app_ticks
        if ts is not None and got_cpu is not None:
            cpu.append((ts, got_cpu, app_ticks))
        got_cpu = None
        app_ticks = None

    for raw in open(fn, errors="replace"):
        line = raw.strip()
        if line.startswith("@"):
            flush_cpu()
            ts, kind = line[1:].split(" ", 1)
            ts = float(ts)
            kind = kind.strip()
            continue
        if ts is None:
            continue
        if kind in ("TVNET", "HOSTNET"):
            if ":" in line and not line.startswith(("Inter-|", " face")):
                ifname, vals = line.split(":", 1)
                v = vals.split()
                if len(v) >= 10:
                    try:
                        net.append((ts, ifname.strip(), tuple(int(x) for x in v[:10])))
                    except ValueError:
                        pass
        elif kind in ("TVCPU", "HOSTCPU"):
            if line.startswith("cpu ") and got_cpu is None:
                got_cpu = tuple(int(x) for x in line.split()[1:11])
            elif line == "APPSTAT":
                pass
            elif got_cpu is not None and app_ticks is None and line and line[0].isdigit() and ")" in line:
                rest = line[line.rindex(")") + 2:].split()
                if len(rest) > 12:
                    try:
                        app_ticks = (int(rest[11]), int(rest[12]))
                    except ValueError:
                        pass
    flush_cpu()
    return net, cpu


def is_virtual_iface(ifname):
    """lo / docker bridges / veth / tunnels / wireguard carry no stream traffic."""
    n = ifname.strip().lower()
    return (n == "lo" or n.startswith(("veth", "br-", "tun", "tap", "wg", "virbr", "docker")))


def iface_rates(net_rows, direction):
    """direction: 'rx' (bytes idx 0) or 'tx' (bytes idx 8). Returns (iface, mbps[], pps[])."""
    if not net_rows:
        return None, [], []
    ifaces = {}
    for ts, ifname, v in net_rows:
        ifaces.setdefault(ifname, []).append((ts, v))
    # Auto-select only real interfaces; loopback/virtual bridges have
    # misleading (or zero) counters.
    candidates = {n: rows for n, rows in ifaces.items() if not is_virtual_iface(n)}
    if not candidates:
        candidates = ifaces
    best, best_delta = None, -1
    for ifname, rows in candidates.items():
        idx = 0 if direction == "rx" else 8
        d = rows[-1][1][idx] - rows[0][1][idx]
        if d > best_delta:
            best, best_delta = ifname, d
    if best is None:
        # every interface's byte counter regressed (TV reboot / counter reset)
        return None, [], []
    mbps, pps = [], []
    rows = ifaces[best]
    bidx, pidx = (0, 1) if direction == "rx" else (8, 9)
    for i in range(1, len(rows)):
        dt = rows[i][0] - rows[i - 1][0]
        if dt <= 0:
            continue
        db = rows[i][1][bidx] - rows[i - 1][1][bidx]
        dp = rows[i][1][pidx] - rows[i - 1][1][pidx]
        # negative byte/packet delta = counter reset / reboot - any rate
        # computed from it is garbage (same class as the CPU guard)
        if db < 0 or dp < 0:
            continue
        mbps.append(db * 8 / dt / 1e6)
        pps.append(dp / dt)
    return best, mbps, pps


def cpu_rates(cpu_rows, which):
    """which: 'busy' or 'app'. Returns list of percentages."""
    out = []
    for i in range(1, len(cpu_rows)):
        ts0, c0, a0 = cpu_rows[i - 1]
        ts1, c1, a1 = cpu_rows[i]
        dt = ts1 - ts0
        tot = sum(c1) - sum(c0)
        # total-tick delta <= 0 or app-tick delta < 0 means a counter reset or
        # reboot - any percentage computed from it is garbage
        if dt <= 0 or tot <= 0:
            continue
        if which == "busy":
            idle0, idle1 = c0[3] + c0[4], c1[3] + c1[4]
            out.append(100.0 * (1 - (idle1 - idle0) / tot))
        else:
            if a0 and a1:
                dapp = (a1[0] + a1[1]) - (a0[0] + a0[1])
                if dapp >= 0:
                    out.append(100.0 * dapp / 100.0 / dt)
    return out


tv_net, tv_cpu = ([], [])
if note_missing("tv-misc.log", "TV net/CPU metrics"):
    tv_net, tv_cpu = parse_all(p("tv-misc.log"))
ho_net, ho_cpu = ([], [])
if note_missing("host-misc.log", "host net/CPU metrics"):
    ho_net, ho_cpu = parse_all(p("host-misc.log"))

iface, mbps, pps_ = iface_rates(tv_net, "rx")
row(f"TV {iface or '?'} receive throughput", "Mbps", stats(mbps))
row(f"TV {iface or '?'} receive packets", "pkt/s", stats(pps_), 1)
iface, mbps, pps_ = iface_rates(ho_net, "tx")
row(f"Host {iface or '?'} send throughput", "Mbps", stats(mbps))
row(f"Host {iface or '?'} send packets", "pkt/s", stats(pps_), 1)

row("TV total CPU busy", "%", stats(cpu_rates(tv_cpu, "busy")))
row("TV app CPU (all cores)", "%", stats(cpu_rates(tv_cpu, "app")))
row("Host total CPU busy", "%", stats(cpu_rates(ho_cpu, "busy")))
row("Host daemon CPU (all cores)", "%", stats(cpu_rates(ho_cpu, "app")))

# ------------------------------------------------------------- logcat/audio
audio = []       # (t_sec, delays, frames)
counts = {
    "Too much pending audio data": 0,
    "Slow connection": 0,
    "Network drop": 0,
    "underrun": 0,
    "Skipped": 0,
    "Reconnecting": 0,
    "FATAL": 0,
}
lime = {}
if os.path.exists(p("logcat-perf.log")):
    for raw in open(p("logcat-perf.log"), errors="replace"):
        line = raw.rstrip("\r\n")
        for k in counts:
            if k in line:
                counts[k] += 1
        if "LimeLog" in line:
            msg = re.sub(r"^.*LimeLog\( *[0-9]+\)?: ", "", line)
            lime[msg] = lime.get(msg, 0) + 1
        m = re.match(r"(\d{2}-\d{2}) (\d{2}):(\d{2}):(\d{2}\.\d+).*AudioHw.*presentation-position: "
                     r"written=(\d+), delays=(\d+), offset=(\d+), frames=(\d+)", line)
        if m:
            t = int(m.group(2)) * 3600 + int(m.group(3)) * 60 + float(m.group(4))
            audio.append((t, int(m.group(6)), int(m.group(8))))

if len(audio) >= 2 and audio[-1][0] > audio[0][0]:
    dframes = audio[-1][2] - audio[0][2]
    rate = dframes / (audio[-1][0] - audio[0][0])
    if dframes > 0 and rate > 0:
        ev("Audio stream rate (HAL)", f"{rate:.0f} frames/s")
        # below ~100 frames/s the frames->ms conversion yields absurd
        # multi-second delays (paused/janky stream, counter artifacts):
        # skip the delay row instead
        if rate >= 100:
            delays_ms = [d / rate * 1000 for _, d, _ in audio]
            row("Audio HAL delay", "ms", stats(delays_ms))
    else:
        # negative/zero frame delta = counter reset or a flat paused stream
        ev("Audio stream rate (HAL)",
           "unavailable (frame counter reset or no progress)")
    rates = [(audio[i][2] - audio[i - 1][2]) / (audio[i][0] - audio[i - 1][0])
             for i in range(1, len(audio)) if audio[i][0] > audio[i - 1][0]]
    # drop counter-reset (negative) and zero-frame-delta pairs, like the
    # CPU guard
    rates = [r for r in rates if r > 0]
    if rates:
        row("Audio frames consumed", "frames/s", stats(rates))
for k, v in counts.items():
    if v:
        ev(k, f"{v} occurrences")

# ------------------------------------------------------------- SF timestats
ts_block = []
if os.path.exists(p("sf-timestats.txt")):
    lines = open(p("sf-timestats.txt"), errors="replace").read().splitlines()
    inside = False
    for line in lines:
        if "layerName" in line:
            inside = "SurfaceView[" in line and "Game" in line
        if inside and line.strip():
            ts_block.append(line.strip())
keys = ("totalFrames", "droppedFrames", "lateAcquireFrames",
        "badDesiredPresentFrames", "jankyFrames")
tsv = {}
for line in ts_block:
    for k in keys:
        if line.startswith(k + " ="):
            try:
                tsv[k] = int(line.split("=", 1)[1].strip())
            except ValueError:
                pass
if tsv:
    ev("SF timestats (whole window)", ", ".join(f"{k}={v}" for k, v in tsv.items()))

# ------------------------------------------------------------------ report
# an out-of-order window (end < start) is garbage, not a negative duration:
# clamp to 0 and let the INCOMPLETE/STALE banner explain it
dur = (max(0, end_ep - start_ep)
       if (start_ep is not None and end_ep is not None) else 0)
md = []
md.append("# Omascreencast TV streaming performance report")
if incomplete:
    md.append("")
    md.append("> **INCOMPLETE/STALE — sampling window unavailable** "
              "(missing or out-of-order run epoch files); treat all metrics "
              "with caution.")
md.append("")
window = f"**{dur:.0f} s**" + (" (incomplete)" if incomplete else "")
md.append(f"- Run started: **{t0}**, sampling window: {window}")
md.append(f"- Video layer: `{info.get('layer', '?')}`")
md.append(f"- App pid {info.get('app_pid', '?')} | daemon pid {info.get('daemon_pid', '?')} "
          f"| TV {info.get('tv', '?')} | host {info.get('host', '?')} "
          f"(the TV/host throughput rows name the selected interface)")
md.append("")
md.append("## Metrics (min / avg / p50 / p95 / max)")
md.append("")
md.append("| Metric | Unit | Min | Avg | p50 | p95 | Max | N |")
md.append("|---|---|---|---|---|---|---|---|")
for name, unit, s, digits in ROWS:
    md.append(fmt_row(name, unit, s, digits))
md.append("")
md.append("## Events")
md.append("")
for k, v in EVENTS:
    md.append(f"- **{k}**: {v}")
md.append("")
md.append("## Notes")
md.append("")
md.append("- Frame timing from SurfaceFlinger `--latency` (last ~127 frames per sample, "
          "intervals computed within each sample window and deduplicated by frame, so "
          "counts under-represent the window by ~10 frames/sample gap; the app overlay "
          "is authoritative for delivered FPS).")
md.append("- Per-frame decode time lives inside the app (VideoStats/overlay) and is not "
          "exported externally; reference from the in-stream overlay at release test: 4.95 ms avg.")
md.append("- Throughput rows include all traffic on the interface (stream dominates); "
          "ICMP adds ~5 pps negligible overhead.")
md.append("")
report = "\n".join(md)
# keep the previous report instead of silently overwriting it
if os.path.exists(p("report.md")):
    try:
        os.replace(p("report.md"), p("report-previous.md"))
    except OSError as e:
        print(f"note: could not preserve previous report: {e}", file=sys.stderr)
with open(p("report.md"), "w") as fh:
    fh.write(report)
print(report)
