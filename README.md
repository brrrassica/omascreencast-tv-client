# Omascreencast TV client

A TV-first fork of [Moonlight Android](https://github.com/moonlight-stream/moonlight-android)
that streams from the [Omascreencast host](https://github.com/brrrassica/omascreencast)
(`omascreencastd`). 0.1.0 is a deliberately narrow release: keyboard/remote
input, stereo audio, and everything else removed in favour of squeezing out
latency and frame pacing on underpowered TV panels. Removed features return in
0.2.0 if a use case appears.

## 0.1.0 scope

**Client**

- Keyboard-only input: HDMI-CEC remotes and USB keyboards. Gamepads, touch,
  on-screen controls, mouse capture and vibration are removed outright.
- Stereo audio only; the renderer rejects any other channel configuration.
- Applies the mode the host actually committed (`a=x-omascreencast-mode:WxHxFPS`
  in the DESCRIBE SDP) so pacing and decoder setup match the real stream.
- Two-frame decode queue with backpressure into the kernel receive buffer,
  instead of letting a slow decoder fall behind.
- minSdk 30; ABIs `armeabi-v7a` + `arm64-v8a` (the Panasonic reference TV is
  32-bit only).

**Host (separate repo, `omascreencastd`)**

- 60 fps up to 1440p, 30 fps at 4K; the committed mode is reported to the client.
- Bitrate tiers: 20 Mbps at ≤1080p60, 40 Mbps above, CBR.
- HEVC policy: `-refs 1`, 4 slices, `-bf 0` for TV decoders.

## Reference hardware

- Panasonic RTD2851M (Android 14, 32-bit OMX decoder, 2 GB RAM), 1920x1080.
- Sony BRAVIA KD50X75J.
- Host: Ryzen 7 5825U, VAAPI. Measured 41.5 fps at 1080p60 H.264 after the
  capture-recycling pass; the phase doc in `docs/` has the numbers.

## Building

* Install the Android SDK and NDK
* `git submodule update --init --recursive`
* `./gradlew assembleDebug` (applicationId `com.limelight.unofficial`, debug
  builds get the `.debug` suffix)

There is no prebuilt APK in early 0.1.0 development; CI builds it from this
repository.

## Validation

`scripts/tv-soak.sh` runs a timed soak against a TV over adb (app ids are
resolved from the release/debug application ids) and reports decoder/renderer
counters. Host-side measurements live in the host repo's `metrics/` directory.

## Docs

* [`docs/0.1.0-phases.md`](docs/0.1.0-phases.md) — the 0.1.0 phase plan,
  measurements, and prune record
* [`docs/tv-optimization-roadmap.md`](docs/tv-optimization-roadmap.md) — the
  longer-horizon TV optimization roadmap

## Authors

Omascreencast TV client is maintained by Sam Ralial. It is based on Moonlight
for Android:

* [Cameron Gutman](https://github.com/cgutman)
* [Diego Waxemberg](https://github.com/dwaxemberg)
* [Aaron Neyer](https://github.com/Aaronneyer)
* [Andrew Hennessy](https://github.com/yetanothername)
