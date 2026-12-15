#!/usr/bin/env bash
# Report item 40: puts mpv and ffmpeg inside the player, so a Homebrew update cannot change or
# break it.
#
# Usage: bundle_mpv_ffmpeg.sh <player executable> <frameworks folder>
#
# ffmpeg and ffprobe go next to the player executable (Contents/MacOS in the app). libmpv,
# ffmpeg's libraries and every Homebrew library they load go into the frameworks folder
# (Contents/Frameworks). Every link is pointed at @rpath, the executables find the folder through
# @executable_path/../Frameworks, and every changed file is signed again. The script ends with an
# error if any of these files still links to Homebrew.
set -euo pipefail

PLAYER_BINARY="$1"
FRAMEWORKS="$2"
TOOLS_DIR="$(dirname "$PLAYER_BINARY")"
HOMEBREW_PREFIX="${WEBMPLAYER_HOMEBREW_PREFIX:-/opt/homebrew}"
mkdir -p "$FRAMEWORKS"

quiet() {
  # Runs a command and shows its messages, except the expected notes about signatures:
  # install_name_tool warns on every change that the old signature breaks, and codesign says it
  # replaces the old one. The script signs every changed file again, so these notes say nothing.
  local output status=0
  output="$("$@" 2>&1)" || status=$?
  output="$(printf '%s\n' "$output" | grep -v 'will invalidate the code signature\|replacing existing signature' || true)"
  if [ -n "$output" ]; then
    echo "$output" >&2
  fi
  return "$status"
}

homebrew_links() {
  # The Homebrew libraries a Mach-O file links to, plus @rpath/@loader_path refs resolvable under Homebrew.
  local file="$1"
  local source_dir="${2:-}"
  local own dep base candidate
  own="$(/usr/bin/otool -D "$file" | tail -n +2)"
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    [ "$dep" = "${own:-}" ] && continue
    case "$dep" in
      "$HOMEBREW_PREFIX/"*)
        printf '%s\n' "$dep"
        ;;
      @rpath/*)
        base="${dep#@rpath/}"
        if [ -n "$source_dir" ] && [ -e "$source_dir/$base" ]; then
          printf '%s\n' "$source_dir/$base"
        elif [ -e "$HOMEBREW_PREFIX/lib/$base" ]; then
          printf '%s\n' "$HOMEBREW_PREFIX/lib/$base"
        fi
        ;;
      @loader_path/*)
        base="${dep#@loader_path/}"
        if [ -n "$source_dir" ] && [ -e "$source_dir/$base" ]; then
          printf '%s\n' "$source_dir/$base"
        fi
        ;;
    esac
  done < <(/usr/bin/otool -L "$file" | tail -n +2 | awk '{print $1}')
}

copy_homebrew_library() {
  # Copies one library into the frameworks folder under its link name, then every library it needs.
  local link="$1" real_src src_dir copy dep
  copy="$FRAMEWORKS/$(basename "$link")"
  [ -e "$copy" ] && return 0
  real_src="$(/usr/bin/readlink -f "$link")"
  src_dir="$(dirname "$real_src")"
  cp "$real_src" "$copy"
  chmod u+w "$copy"
  for dep in $(homebrew_links "$copy" "$src_dir"); do
    copy_homebrew_library "$dep"
  done
}

point_links_at_bundle() {
  # Rewrites every Homebrew link of a Mach-O file to @rpath/<library name>.
  local file="$1" dep own
  own="$(/usr/bin/otool -D "$file" | tail -n +2)"
  for dep in $(/usr/bin/otool -L "$file" | tail -n +2 | awk '{print $1}' | grep "^$HOMEBREW_PREFIX/" | grep -vxF -- "${own:-/nonexistent}" || true); do
    quiet /usr/bin/install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$file"
  done
}

for tool in ffmpeg ffprobe; do
  cp "$(/usr/bin/readlink -f "$HOMEBREW_PREFIX/bin/$tool")" "$TOOLS_DIR/$tool"
  chmod u+w,a+x "$TOOLS_DIR/$tool"
done
EXECUTABLES=("$PLAYER_BINARY" "$TOOLS_DIR/ffmpeg" "$TOOLS_DIR/ffprobe")

for file in "${EXECUTABLES[@]}"; do
  for dep in $(homebrew_links "$file"); do
    copy_homebrew_library "$dep"
  done
done
# Every file in the folder is a library this script copied, whatever its name ends with.
for library in "$FRAMEWORKS"/*; do
  quiet /usr/bin/install_name_tool -id "@rpath/$(basename "$library")" "$library"
  point_links_at_bundle "$library"
done
for file in "${EXECUTABLES[@]}"; do
  point_links_at_bundle "$file"
  # The text is read whole first: grep -q under pipefail could stop otool early and fail the test.
  load_commands="$(/usr/bin/otool -l "$file")"
  case "$load_commands" in
    *"path @executable_path/../Frameworks "*) ;;
    *) quiet /usr/bin/install_name_tool -add_rpath "@executable_path/../Frameworks" "$file" ;;
  esac
done

# install_name_tool breaks the signatures of the changed files, and macOS on Apple silicon does not
# run unsigned code.
for file in "$FRAMEWORKS"/* "${EXECUTABLES[@]}"; do
  quiet /usr/bin/codesign --force --sign - "$file"
done

STILL_HOMEBREW="$(/usr/bin/otool -L "${EXECUTABLES[@]}" "$FRAMEWORKS"/* | grep "$HOMEBREW_PREFIX/" || true)"
if [ -n "$STILL_HOMEBREW" ]; then
  echo "error: files still link to $HOMEBREW_PREFIX:" >&2
  echo "$STILL_HOMEBREW" >&2
  exit 1
fi
echo "bundled ffmpeg, ffprobe and $(find "$FRAMEWORKS" -type f | wc -l | tr -d ' ') libraries"
