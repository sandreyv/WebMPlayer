#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
PLAYER_EXECUTABLE="WebMPlayer"
PLAYER_DISPLAY_NAME="WebM Player"
PLAYER_BUNDLE_ID="local.webmplayer.app"
BUILD_ARCH="${WEBMPLAYER_ARCH:-arm64}"
BUILD_CONFIGURATION="${WEBMPLAYER_CONFIGURATION:-release}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# WEBMPLAYER_DIST_DIR and WEBMPLAYER_SCRATCH_PATH let a check build and package the app elsewhere,
# without touching dist/ and .build/ in this folder. Without them everything goes where it always went.
DIST_DIR="${WEBMPLAYER_DIST_DIR:-$ROOT_DIR/dist}"
PLAYER_APP_BUNDLE="$DIST_DIR/$PLAYER_DISPLAY_NAME.app"
PLAYER_CONTENTS="$PLAYER_APP_BUNDLE/Contents"
PLAYER_MACOS="$PLAYER_CONTENTS/MacOS"
PLAYER_RESOURCES="$PLAYER_CONTENTS/Resources"
PLAYER_BINARY="$PLAYER_MACOS/$PLAYER_EXECUTABLE"
PLAYER_INFO_PLIST="$PLAYER_CONTENTS/Info.plist"

cd "$ROOT_DIR"

case "$MODE" in
  run|--debug|debug|--logs|logs|--telemetry|telemetry|--verify|verify)
    pkill -x "$PLAYER_EXECUTABLE" >/dev/null 2>&1 || true
    ;;
esac

SWIFT_BUILD_ARGS=(-c "$BUILD_CONFIGURATION" --arch "$BUILD_ARCH")
if [ -n "${WEBMPLAYER_SCRATCH_PATH:-}" ]; then
  SWIFT_BUILD_ARGS+=(--scratch-path "$WEBMPLAYER_SCRATCH_PATH")
fi
swift build "${SWIFT_BUILD_ARGS[@]}"
BUILD_BINARY="$(swift build "${SWIFT_BUILD_ARGS[@]}" --show-bin-path)/$PLAYER_EXECUTABLE"

rm -rf "$PLAYER_APP_BUNDLE"
mkdir -p "$PLAYER_MACOS" "$PLAYER_RESOURCES"

cp "$BUILD_BINARY" "$PLAYER_BINARY"
chmod +x "$PLAYER_BINARY"
cp "$ROOT_DIR/Resources/Info.plist" "$PLAYER_INFO_PLIST"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$PLAYER_RESOURCES/AppIcon.icns"

# Exact Frame 4x: deterministic OpenCV optical flow + FFmpeg Lanczos scripts ship inside the app.
PLAYER_FRAME_RESTORATION="$PLAYER_RESOURCES/FrameRestoration"
mkdir -p "$PLAYER_FRAME_RESTORATION"
for formula in webmplayer-source-locked-restorer source_locked_frame_runner.py adaptive_multi_frame_fusion.py; do
  cp "$ROOT_DIR/script/$formula" "$PLAYER_FRAME_RESTORATION/$formula"
done
chmod +x "$PLAYER_FRAME_RESTORATION/webmplayer-source-locked-restorer"

# Bundle mpv and ffmpeg inside the app so Homebrew upgrades cannot break the installed player.
# Python with OpenCV for Exact Frame 4x is resolved at runtime (see webmplayer-source-locked-restorer).
PLAYER_FRAMEWORKS="$PLAYER_CONTENTS/Frameworks"
"$ROOT_DIR/script/bundle_mpv_ffmpeg.sh" "$PLAYER_BINARY" "$PLAYER_FRAMEWORKS"

# Sign only after every executable and resource has reached its final bundle path.
# Packaging after signing invalidates the sealed resource envelope and makes the
# installed app fail strict verification even when the Swift binary itself is valid.
/usr/bin/plutil -lint "$PLAYER_INFO_PLIST" >/dev/null
/usr/bin/codesign --force --deep --sign - "$PLAYER_APP_BUNDLE"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$PLAYER_APP_BUNDLE"

open_player() {
  /usr/bin/open "$PLAYER_APP_BUNDLE"
}

case "$MODE" in
  build)
    ;;
  run)
    open_player
    ;;
  --debug|debug)
    lldb -- "$PLAYER_BINARY"
    ;;
  --logs|logs)
    open_player
    /usr/bin/log stream --info --style compact --predicate "process == \"$PLAYER_EXECUTABLE\""
    ;;
  --telemetry|telemetry)
    open_player
    /usr/bin/log stream --info --style compact --predicate "subsystem == \"$PLAYER_BUNDLE_ID\""
    ;;
  --verify|verify)
    open_player
    sleep 2
    pgrep -x "$PLAYER_EXECUTABLE" >/dev/null
    ;;
  *)
    echo "usage: $0 [build|run|--debug|--logs|--telemetry|--verify]" >&2
    exit 2
    ;;
esac
