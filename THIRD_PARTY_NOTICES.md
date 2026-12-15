# Third-Party Notices

WebM Player's Swift source code and helper scripts are licensed under the MIT License (see [LICENSE](LICENSE)). Building and running the packaged macOS app depends on external open-source tools installed via Homebrew (not committed to this repository):

## mpv (`libmpv`)

- **Project URL:** https://mpv.io/
- **License:** GPL-2.0-or-later / LGPL-2.1-or-later (depending on build configuration)
- **Usage:** Embedded video playback engine linked dynamically and bundled into `WebM Player.app/Contents/Frameworks` at package time by `script/bundle_mpv_ffmpeg.sh`.

## FFmpeg (`ffmpeg`, `ffprobe`)

- **Project URL:** https://ffmpeg.org/
- **License:** LGPL-2.1-or-later / GPL-2.0-or-later (depending on build configuration)
- **Usage:** Frame metadata inspection, scrub cache extraction, and deterministic Lanczos RGB48 export.

## OpenCV & NumPy (optional, for Exact Frame 4x)

- **OpenCV:** Apache-2.0 — https://opencv.org/
- **NumPy:** BSD-3-Clause — https://numpy.org/
- **Usage:** Optical-flow neighbor alignment and multi-frame fusion in `script/adaptive_multi_frame_fusion.py`.

If you distribute a compiled `WebM Player.app` bundle containing `libmpv` and `FFmpeg`, ensure compliance with the license terms of the specific Homebrew builds bundled.
