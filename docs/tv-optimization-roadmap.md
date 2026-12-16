# TV optimization roadmap: 0.1.0 (4K30 / 1440p60) and 0.2.0 (parity)

Status: analysis of the fork at `c1836b55` (upstream Moonlight Android 12.2) plus the
paired host `omascreencast` 0.2.2. Nothing here has been benchmarked on the target TV yet;
claims marked **(hypothesis)** need a device run to confirm.

## 0. Decisions and reference hardware (answered)

| Decision | Choice |
|---|---|
| Reference TVs | Sony BRAVIA KD50X75J and Panasonic 4K TV (SCBC), SoC RTD2851M: 4x Cortex-A55 @1.3 GHz, 2 GB RAM, Mali-G31, **Android 14 / API 34** |
| Host caps | 1440p60 and 4K30, **40 Mbps** target (CBR) |
| Codec policy | HEVC above 1080p (the host already defaults to HEVC); fall back to 1080p60 H.264 if the TV has no usable HEVC |
| Pruning | Hard TV-only fork; delete mobile features now and re-add in 0.2.0 |
| Decode submit | Separate decode thread with a 2-frame queue |
| moonlight-common-c | Vendor a fork in-tree |
| Minimum Android | **API 30 / Android 11** |

Device implications:

- Both TVs are **API 34**, so `DiscoveryService.java:64-71` uses `NsdManagerDiscoveryAgent`,
  not jMDNS. For this fork jMDNS (and its desugaring dependency and the API <= 33
  multicast permission) can be dropped.
- API 34 also means Codec2 (`c2.*`) decoders and the modern MediaCodec surface, so most
  of the API 21-33 compatibility branches can be retired if we raise minSdk. That is
  the cheapest way to make the "hard prune" real.
- The RTD2851M is a weak SoC with only 2 GB RAM, but it has **hardware 4K decode for
  HEVC, AV1 and VP9** (Mali-G31 MP2, 4x A55 at ~1.1-1.3 GHz). So 4K30 HEVC decode is
  realistic; the CPU-side receive/depacketize/copy path and memory pressure are what
  need care. AV1 is a possible 0.2.0 win if the host ever encodes it.
- **Measured on the Panasonic (ADB, 2026-12-17):**
  - `ro.product.cpu.abilist = armeabi-v7a,armeabi`, `ro.zygote = zygote32` - the TV is
    **32-bit only**. Ship `armeabi-v7a` (plus `arm64-v8a` for 64-bit TVs like the Sony),
    never arm64-only.
  - Panel: one mode, 3840x2160@60, HDR10 + HLG (`dumpsys display`). `wm size` is
    currently overridden to 1920x1080, so reset it for real 4K tests.
  - Decoder: `OMX.realtek.video.decoder` (AVC/HEVC/AV1), an **OMX** decoder. It is not
    in `directSubmitPrefixes`, so this TV already uses the separate decode thread.
    `omx.realtek` is in the HEVC whitelist.
- The vendor decoder names and capabilities on both TVs must be captured before
  tuning: `adb shell dumpsys media.codec` and `adb shell dumpsys display` are the
  first artifacts to collect. The existing vendor lists in `MediaCodecHelper` are
  mostly `omx.*`; on API 34 they will be `c2.*` and the list needs updating.

## 1. Where the time actually goes

End-to-end pipeline for one frame:

```
Hyprland HEADLESS output
  -> host capture (wlr-screencopy, shm)          [host]
  -> host: 2x full-frame copy + BGRA->NV12 (CPU)  [host]
  -> host: ffmpeg/VAAPI encode (CBR, GOP=fps)     [host]
  -> host: Annex-B split/filler strip, RTP packetize, pacer
  -> UDP  -> client VideoReceive thread: recv, AES-GCM, RTP/FEC queue, depacketize
  -> client: allocate NAL chain, reassemble frame
  -> client: JNI copy into jbyteArray
  -> client: copy into MediaCodec input buffer
  -> hardware decoder -> SurfaceView -> SurfaceFlinger
```

Two things dominate the budget on a cheap TV: the **hardware decoder + display
composition**, and **anything that stalls the single UDP receive thread**. Raw
memcpy throughput at 25 Mbps is ~3 MB/s and is not the problem; burst behaviour,
allocation churn and blocking calls are.

## 2. Blocking findings (fix before tuning)

### 2.1 The host silently clamps the mode, the client never learns it

- `omascreencastd/crates/gs-proto/src/constants.rs:96-110,159-173`: any mode with more
  than 1920x1080 pixels is capped at 30 fps, and bitrate is a fixed 25 Mbps. So
  **1440p60 is requested as 1440p60 and delivered as 1440p30** (the threshold is
  `> 1080p`, not `> 1440p`).
- `omascreencastd/crates/osc-daemon/src/session.rs:296`: the clamp is applied when the
  headless output is created.
- The host does tell the client the real mode in SDP (`a=x-omascreencast-mode:...`,
  `gs-rtsp/src/sdp.rs:108`) but **the client has no parser for it** (grep: zero hits in
  the fork). The client configures `MediaFormat.KEY_FRAME_RATE` and its frame pacing
  from the *requested* fps (`Game.java:466-483`, `MediaCodecDecoderRenderer.java:451`).

Consequence: at 1440p30 the client believes it is 60 fps. That alone can produce the
"1440p30 does not render properly" symptom (pacing/drop logic keyed to the wrong rate).
**This is the first thing to fix**, before any micro-optimization.

### 2.2 Above 1080p, H.264 is the risky codec, not HEVC

- `MediaCodecHelper.java:168-190`: the in-tree comments document BRAVIA TVs whose
  H.264 decoder crashes at >60 fps *and at 1440p*, while HEVC works, and MediaTek
  adaptive playback breaking HEVC 1080p/4K (`decoder-errata.txt:36-37`).
- `VideoFormats.c:30-53`: HEVC is preferred when both sides advertise it, but the
  client only advertises it if `findHevcDecoder()` returned non-null. For non-whitelisted
  decoders `MediaCodecDecoderRenderer.java:200-239` may still return null and fall back
  to AVC, including at 4K.
- Host SDP always says `a=rtpmap:96 H264/90000` and hints HEVC only with
  `sprop-parameter-sets=AAAAAU` (`gs-rtsp/src/sdp.rs:20-44,102-106`). It works with
  Moonlight's string match (`VideoFormats.c:31`) but is brittle.

Policy to adopt: **HEVC is required above 1080p**; if no usable HEVC decoder exists,
fall back to 1080p60 H.264 rather than attempting 1440p/4K H.264.

### 2.3 Host HEVC reference frames vs cheap decoders

`decoder-errata.txt:39-43`: Amlogic S905Z HEVC hangs with 16 reference frames; Tegra X1
lags. The host encoder currently sets no reference-frame limit (VAAPI defaults).
Add `-refs 1` (or 2) for HEVC on the host, and consider 2-4 slices/frame so a weak
decoder can decode in parallel. The client cannot patch HEVC SPS (only H.264 is
patched, via jcodec).

### 2.4 The direct-submit path runs MediaCodec on the receive thread

`MediaCodecDecoderRenderer.java:639,1735-1759` advertises `CAPABILITY_DIRECT_SUBMIT`
for all Codec2 decoders (`MediaCodecHelper.java:56-71`), i.e. on every modern TV.
`VideoDepacketizer.c:579-589` then calls `submitDecodeUnit` on the UDP receive
thread, which calls `dequeueInputBuffer(10000)` (`MediaCodecDecoderRenderer.java:1128`)
up to a **10 s** wait, and on IDR does jcodec SPS parsing.

When the decoder stalls, UDP intake stops; the socket buffer overflows and the
stream collapses into IDR requests. For 4K30 on a weak SoC this is a real risk.
Options are in the decisions section.

### 2.5 Socket receive buffer is silently clamped

`VideoStream.c:31,310-312` requests ~2.9 MB (2048 packets). On Linux,
`setsockopt(SO_RCVBUF)` succeeds with a value clamped to `net.core.rmem_max`
(typically ~230 KB on Android), and `PlatformSockets.c:364-402` only logs the real
value in `LC_DEBUG`. The intended multi-frame jitter buffer may be ~10% of its size.
Fix: read it back and log/warn in release, and document/raise `rmem_max` on the TV.

### 2.6 No thread priorities in native code

`Platform.c:252-344` creates the receive/decode/ping threads with default
attributes. The Java renderer thread is bumped (`MediaCodecDecoderRenderer.java:1002,1110`)
but the UDP receive thread competes with GC, Choreographer and the decoder at nice 0.
Set `androidSetThreadPriority`/`setpriority` for VideoRecv/AudioRecv.

### 2.7 Double copy into the codec

Per frame: native `SetByteArrayRegion` into a reusable `jbyteArray`
(`callbacks.c:149-204`) then `nextInputBuffer.put(decodeUnitData, ...)`
(`MediaCodecDecoderRenderer.java:1700`). Two full-frame copies plus a JNI call per NAL.
A direct `ByteBuffer` view of the native buffer (or writing straight into the codec
input buffer) removes one copy and the per-NAL JNI round trips. Moderate win, not the
first priority.

### 2.8 Per-packet malloc/free

One ~1.4 KB `malloc` per RTP packet (`VideoStream.c:124-131`) and one `free` per NAL
entry (`VideoDepacketizer.c:329-333`). That is ~2.3k pairs/s at 25 Mbps and ~9k/s at
100 Mbps. A per-frame slab or a small fixed-size packet pool removes allocator churn
and improves cache locality. Moderate win.

### 2.9 Debug-only hazards to keep out of release builds

- `RtpVideoQueue.c:5-11`, `RtpAudioQueue.c:5-18`: FEC validation mode synthetically
  drops a packet and runs full RS validation per frame when `LC_DEBUG` is set.
  `Android.mk:91` defines `LC_DEBUG` for any `NDK_DEBUG=1` build. Never ship that.
- `AndroidManifest.xml:55` sets `android:gwpAsanMode="always"`. GWP-ASan is a
  sampling, guard-page allocator; it should not be enabled in a performance build.
- `ndk.debugSymbolLevel = 'FULL'` (`app/build.gradle:111`) is for symbolication, not
  runtime, but check the packaged `.so` is stripped.

### 2.10 Build configuration

- No `abiFilters` (`app/build.gradle:96-229`, `Application.mk`): the APK ships
  armeabi-v7a, arm64-v8a, x86 and x86_64 native libraries. Ship only `armeabi-v7a`
  **and** `arm64-v8a`: the Panasonic reference TV is 32-bit only, while the Sony is
  likely 64-bit. Drop x86/x86_64.
- Default stream setting is **720p60** (`PreferenceConfiguration.java:72-73`), and the
  USB driver service defaults on (`PreferenceConfiguration.java:82`,
  `preferences.xml:74-87`), so every stream start constructs it on a TV that does not
  need it.

## 3. Dead code and bloat

Full audit in the session; the short version:

### Delete now (provably unreferenced)

- `nvstream/av/ByteBufferDescriptor.java` (dead class).
- `res/layout/activity_configure_virtual_controller.xml` (OSC UI is built in code).
- `res/drawable/app_icon.png`, `ouya_icon.png`, `ic_lime_layer.xml`,
  `list_view_unselected.xml`.
- `res/values-v14/styles.xml` (unreachable with minSdk 21).
- `res/values/dimens.xml` `tv_channel_logo_height`.
- `preferences/WebLauncherPreference.java` (only referenced from a commented-out XML block).
- `PcView.doUnpair()` + `UNPAIR_ID` (no menu item is ever added with that id).
- OUYA launcher category in `AndroidManifest.xml:105`.
- 11 unreferenced strings (verify `title_disable_frame_drop` /
  `summary_disable_frame_drop` first: the preference is read but no longer rendered).

### Defer to 0.2.0 (real cost, coordinated removal)

| Area | Size | Why defer |
|---|---|---|
| root flavor (`app/src/root` + evdev_reader) | ~580 Java + 411 C | Flavor-isolated; just stop building it. Removing touches `Game`/`InputCaptureManager` signatures. |
| USB driver (`binding/input/driver`) | ~1.2k lines | Default-on service per stream; flip the default first, delete later. |
| touch/pen/mouse handling | ~700 lines in `Game` + 591 in `touch/` | Interleaved with controller dispatch. |
| on-screen controller | ~1.9k lines | Only reachable when `onscreenController` is set; hide the pref first. |
| Shield extras (`ShieldCaptureProvider`, `ShieldControllerExtensions`) | 93 + dep | No-op on non-NVIDIA hardware but constructed per stream. |
| legacy DB readers 1/2/3 | 308 lines | Only matter when upgrading from a pre-2016 Moonlight install. |
| jMDNS vs NSD | one agent + dep | Both reference TVs are API 34, where `DiscoveryService.java:64-71` already uses NSD. Delete `JmDNSDiscoveryAgent`, the jMDNS dependency, desugaring if nothing else needs it, and the API <= 33 multicast permission. |
| jcodec | dep | Only used for H.264 SPS patching, which several TV decoders need. Keep. |

### Keep (looks expendable, is not)

`MediaCodecHelper` TV-vendor heuristics (Amlogic/Realtek/BRAVIA/Amlogic-refs),
`ControllerHandler` gamepad logic, TV channels (`TvChannelHelper` + `PosterContentProvider`),
`StreamView` (SurfaceView is the right surface), pairing/HTTP/discovery core.

## 4. Roadmap

### 0.1.0 - "usable 4K30 / 1440p60"

Exit criteria on the reference TV: 1440p60 HEVC and 4K30 HEVC each stream for 30 minutes
with <1% dropped frames, stable audio, and no IDR storms.

**Workstream A - host policy and negotiation (omascreencast)**
1. Raise the mode cap: allow 60 fps up to 1440p, keep 4K at 30
   (`constants.rs:104-107`). Update the `clamp` tests.
2. Bitrate by mode instead of a global 25 Mbps: ~20 Mbps @1080p60, ~35-40 @1440p60,
   ~45-50 @4K30, still CBR (`gs-encode/src/lib.rs:106-112`, `rtsp.rs:1089`).
3. Tell the client the committed mode (already in SDP) and teach the client to use it.
4. HEVC encoder: `-refs 1`, 2-4 slices, keep `-bf 0`, `-async_depth 1`.
5. Throughput check at 1440p60: remove the second full-frame clone
   (`rtsp.rs:1030-1033`), and measure whether CPU BGRA->NV12 plus the pipe round trip
   sustains 60 fps. If not, feed BGRA and let VAAPI convert, or wire the dmabuf path.
6. Advertise real capabilities in `/serverinfo` (max mode, max bitrate) so the client
   can restrict its settings UI.

**Workstream B - client TV profile (this repo)**
1. Build: `abiFilters "arm64-v8a"`, remove `gwpAsanMode`, ensure release never sets
   `LC_DEBUG`.
2. Defaults for TV: prefer native display mode, native/1080p60 initial, USB driver off,
   HDR off, performance overlay available, frame pacing chosen from actual fps.
3. Codec policy: HEVC required above 1080p, warn and fall back to 1080p60 H.264
   otherwise; force adaptive playback on everything not blacklisted; try all
   decoders for `FEATURE_LowLatency` before choosing.
4. Parse the actual mode from SDP and reconfigure `KEY_FRAME_RATE`, pacing and
   stats from it (the `x-omascreencast-mode` attribute).
5. Receive path: read back `SO_RCVBUF`, raise thread priority, bound the codec
   input wait (or move submit off the receive thread - decision below).
6. Delete the "safe now" items from section 3; hide touch/OSC/HDR prefs on leanback;
   flip the USB default.
7. Startup: gate launcher-shortcut churn on `!FEATURE_LEANBACK`
   (`AppView.java:102-103`), and review the 1.5 s serverinfo poll
   (`ComputerManagerService.java:46-53`) for a single-host TV.

**Workstream C - measurement (do this first)**
- A repeatable soak: fixed 30-minute run per mode, collect the built-in
  `VideoStats` overlay, host encoder fps/dropped frames, `dumpsys media.codec`,
  thermals, and packet-loss counters.
- Establish the upstream-client baseline on the same TV and the same host before
  changing anything. Without this, 4K30 "optimization" is guesswork.
- Reproduce the current 1440p30 failure with logs and identify which link fails
  (host fps, codec negotiated, decoder name, frame drops).

### 0.2.0 - parity

Re-add, in rough order of user value: HDR10/10-bit (HEVC Main10 and AV1 Main10),
5.1/7.1 audio, mouse/pen/touch and on-screen controls, USB controller drivers,
root flavor if still wanted, both discovery agents, all ABIs and languages,
multi-host UI polish. Deeper performance work: single-copy codec submission,
packet slab, cached Reed-Solomon contexts, audio direct submit / AAudio,
full FEC compatibility with official Sunshine, and removal of the legacy
database migrations once no upgrade path from pre-2016 data is supported.

## 5. Risks

- **Cheap-TV HEVC decoders are the wild card.** If the reference decoder cannot do
  1440p60 or 4K30 in real time, no client-side change fixes it; 0.1.0 would have to
  define the max usable mode per device via capability probing.
- **Host throughput.** The 4K ceiling documented by the host is ~35 fps. 1440p60 is
  ~45% of 4K pixels, so it should fit, but this must be measured, not assumed.
- **Mode mismatch.** Until the client reads the committed mode, every measurement at
  a clamped mode is suspect.
- **Submodule drift.** moonlight-common-c is a submodule; patching it needs a
  deliberate fork strategy or the changes will be lost.
