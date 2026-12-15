<p align="center">
  <img src="Resources/AppIconSource.png" width="128" height="128" alt="WebM Player icon">
</p>

<h1 align="center">WebM Player</h1>

<p align="center">
  A lightweight native macOS video player built on AppKit and <code>libmpv</code> with smooth trackpad scrubbing, lossless native-frame PNG capture, and deterministic multi-frame 4x region export.
</p>

## Features

- **Native macOS player powered by `libmpv`** — opens WebM, MP4, MKV, MOV, AVI, MPEG-TS, FLV, OGV, WMV, and other containers via drag-and-drop, File → Open, Open Recent, or Finder "Open With".
- **Smooth QuickTime-style trackpad scrubbing** — background dense frame cache with exact frame landing and automatic cleanup on close.
- **One-click native lossless PNG frame capture** — saves the exact native-resolution video frame straight to your Desktop (with rotation preserved).
- **Exact Frame 4x** — captures the currently zoomed/visible viewport region, aligns neighboring frames with deterministic OpenCV Farneback optical flow + SSIM fidelity gating (falling back cleanly to the exact center frame if motion does not match), and writes a lossless 16-bit RGB48 PNG. Zero generative AI models are used.
- **Self-contained `.app` packaging** — `script/build_and_run.sh` bundles `libmpv`, `ffmpeg`, `ffprobe`, and their dylib dependencies into `Contents/Frameworks` using `@rpath` and ad-hoc signs the bundle.

## Requirements

- macOS 14.0+ (Apple Silicon `/opt/homebrew` by default)
- Swift 6 / Xcode Command Line Tools
- Homebrew dependencies:
  ```bash
  brew install mpv ffmpeg
  ```
- Optional (for **Exact Frame 4x** multi-frame fusion): Python 3 with `opencv-python` and `numpy` (set `WEBM_PLAYER_SOURCE_LOCKED_PYTHON` if using a custom interpreter).

## Build, Test & Run

Build and package `dist/WebM Player.app`:

```bash
./script/build_and_run.sh build
```

Build and launch immediately:

```bash
./script/build_and_run.sh run
```

Run the Swift and Python verification suites:

```bash
swift run WebMPlayerCoreChecks
python3 script/test_adaptive_multi_frame_fusion.py
python3 script/test_source_locked_temporal_runner.py
python3 script/test_source_locked_visible_crop.py
```

## Project Structure

- `Sources/WebMPlayer/` — AppKit UI, `libmpv` playback engine, scrub cache, and frame restoration runner
- `Sources/WebMPlayerCore/` — pure Swift scrubbing, timeline, supported format, and visible-crop geometry logic
- `Sources/WebMPlayerMpvShim/` — thin C shim bridging `libmpv` and OpenGL callbacks
- `Sources/WebMPlayerCoreChecks/` & `Sources/WebMPlayerMpvChecks/` — executable check suites
- `script/` — packaging scripts (`build_and_run.sh`, `bundle_mpv_ffmpeg.sh`), deterministic multi-frame restoration scripts, and Python integration tests
- `Resources/` — `Info.plist` and app icon

## License

MIT License — see [LICENSE](LICENSE). External runtime dependencies (`libmpv`, `FFmpeg`, `OpenCV`) are not committed; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
