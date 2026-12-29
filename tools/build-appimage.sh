#!/usr/bin/env bash
# Build a Linux AppImage from a host binary or a packaged game executable.
#
# Usage:
#   tools/build-appimage.sh game <packaged-exe> <out.AppImage> [--name NAME] [--icon PNG]
#   tools/build-appimage.sh host <scratchhost>  <out.AppImage> [--name NAME] [--icon PNG]
#   tools/build-appimage.sh s2l  <s2l>          <out.AppImage> [--name NAME] [--icon PNG]
#
#   game  a standalone executable produced by `scratchhost build`; the payload
#         already carries the project and stdlib, so only the binary and fonts
#         are bundled.
#   host  the scratchhost player; bundles stdlib/ next to the binary so `run`
#         finds it, plus the Liberation fonts.
#   s2l   the C CLI; bundles src/lua/ and stdlib/ so decompile/compile work
#         from the read-only AppImage mount.
#
# The AppImage is the type-2 runtime followed by a zstd squashfs image built
# with mksquashfs, so no appimagetool download is needed. Run it directly
# (FUSE) or with --appimage-extract-and-run on machines without FUSE.
#
# Environment:
#   S2L_APPIMAGE_RUNTIME  type-2 runtime (required), e.g.
#                         https://github.com/AppImage/type2-runtime/releases/download/continuous/runtime-x86_64
#                         sha256 617aa77314d57c8b8e4fae9c3f0b35af7b30d5529cb69e98f64f92510ed98a46
#   S2L_REPO              repository root (default: parent of this script)
#   S2L_FONT_DIR          directory holding Liberation/DejaVu TTF files
#   MKSQUASHFS            mksquashfs binary (default: mksquashfs)
set -euo pipefail

script_dir="$(cd "${BASH_SOURCE[0]%/*}" 2>/dev/null && pwd || pwd)"
if [ "${BASH_SOURCE[0]%/*}" = "${BASH_SOURCE[0]}" ]; then script_dir="$(pwd)"; fi
repo="${S2L_REPO:-$(cd "$script_dir/.." && pwd)}"
mksquashfs_bin="${MKSQUASHFS:-mksquashfs}"

usage() {
  cat <<'EOF'
usage: tools/build-appimage.sh <game|host|s2l> <input> <out.AppImage> [--name NAME] [--icon PNG] [--terminal|--no-terminal]
  game  packaged standalone executable from `scratchhost build`
  host  scratchhost player binary
  s2l   s2l CLI binary
EOF
  exit 2
}

if [ $# -lt 3 ]; then usage; fi
kind="$1"; input="$2"; output="$3"; shift 3
case "$kind" in
  game|host|s2l) ;;
  *) echo "build-appimage: unknown kind '$kind' (expected game, host or s2l)" >&2; exit 2 ;;
esac

name=""
icon=""
terminal=""
while [ $# -gt 0 ]; do
  case "$1" in
    --name) [ $# -ge 2 ] || usage; name="$2"; shift 2 ;;
    --icon) [ $# -ge 2 ] || usage; icon="$2"; shift 2 ;;
    --terminal) terminal=1; shift ;;
    --no-terminal) terminal=0; shift ;;
    -h|--help) usage ;;
    *) echo "build-appimage: unexpected argument '$1'" >&2; exit 2 ;;
  esac
done

if [ ! -f "$input" ]; then
  echo "build-appimage: input '$input' does not exist" >&2
  exit 1
fi
runtime="${S2L_APPIMAGE_RUNTIME:-}"
if [ -z "$runtime" ] || [ ! -f "$runtime" ]; then
  echo "build-appimage: set S2L_APPIMAGE_RUNTIME to a type-2 runtime file" >&2
  echo "  curl -L -o runtime-x86_64 https://github.com/AppImage/type2-runtime/releases/download/continuous/runtime-x86_64" >&2
  echo "  sha256 617aa77314d57c8b8e4fae9c3f0b35af7b30d5529cb69e98f64f92510ed98a46" >&2
  exit 1
fi
if ! command -v "$mksquashfs_bin" >/dev/null 2>&1; then
  echo "build-appimage: '$mksquashfs_bin' not found (install squashfs-tools)" >&2
  exit 1
fi

out_dir="$(dirname "$output")"
if [ -z "$name" ]; then
  name="$(basename "$output")"
  name="${name%.AppImage}"
fi
name="$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '_')"
if [ -z "$terminal" ]; then
  case "$kind" in
    game) terminal=0 ;;
    *) terminal=1 ;;
  esac
fi
pretty="$name"
case "$kind" in
  game) pretty="$(printf '%s' "$name" | tr 'a-z' 'A-Z' | cut -c1-1)$(printf '%s' "$name" | cut -c2-)" ;;
  host) pretty="Scratch2Lua Host" ;;
  s2l) pretty="s2l" ;;
esac

work="$(mktemp -d "${TMPDIR:-/tmp}/s2l-appimage.XXXXXX")"
cleanup() { [ -n "${work:-}" ] && rm -rf "$work"; }
trap cleanup EXIT
appdir="$work/AppDir"
mkdir -p "$appdir/usr/bin"

copy_fonts() {
  local dst="$1" dir file found
  mkdir -p "$dst"
  for file in LiberationSans-Regular.ttf LiberationSans-Bold.ttf \
              LiberationSerif-Regular.ttf LiberationSerif-Bold.ttf \
              LiberationMono-Regular.ttf LiberationMono-Bold.ttf DejaVuSans.ttf; do
    found=""
    for dir in "${S2L_FONT_DIR:-}" /usr/share/fonts/liberation-sans-fonts \
               /usr/share/fonts/liberation-serif-fonts /usr/share/fonts/liberation-mono-fonts \
               /usr/share/fonts/liberation /usr/share/fonts/truetype/liberation \
               /usr/share/fonts/truetype/liberation2 /usr/share/fonts/dejavu \
               /usr/share/fonts/truetype/dejavu /usr/share/fonts/TTF; do
      [ -n "$dir" ] || continue
      if [ -f "$dir/$file" ]; then found="$dir/$file"; break; fi
    done
    if [ -n "$found" ]; then cp "$found" "$dst/$file"; fi
  done
}

make_icon() {
  local dst="$1" im
  im="$(command -v magick || command -v convert || true)"
  if [ -n "$icon" ]; then
    if [ -n "$im" ]; then
      "$im" "$icon" -resize 256x256^ -gravity center -extent 256x256 "$dst"
    else
      cp "$icon" "$dst"
    fi
    return
  fi
  if [ -n "$im" ]; then
    "$im" -size 256x256 xc:'#1b1f2a' -fill '#e8ecf4' -gravity center \
      -font "${S2L_FONT_DIR:-/usr/share/fonts/liberation-sans-fonts}/LiberationSans-Bold.ttf" \
      -pointsize 72 -annotate 0 "$(printf '%s' "$name" | cut -c1-4)" "$dst" 2>/dev/null \
      || "$im" -size 256x256 xc:'#1b1f2a' "$dst"
  else
    echo "build-appimage: pass --icon PNG (ImageMagick not found)" >&2
    exit 1
  fi
}

write_apprun() {
  local exec_path="$1" font_env="$2"
  {
    printf '%s\n' '#!/bin/sh'
    printf '%s\n' 'HERE="${APPDIR:-$(dirname "$(readlink -f "$0")")}"'
    if [ "$font_env" = 1 ]; then
      printf '%s\n' '[ -d "$HERE/fonts" ] && export S2L_FONT_DIR="$HERE/fonts"'
    fi
    printf 'exec "$HERE/%s" "$@"\n' "$exec_path"
  } > "$appdir/AppRun"
  chmod +x "$appdir/AppRun"
}

write_desktop() {
  {
    printf '%s\n' '[Desktop Entry]'
    printf '%s\n' 'Type=Application'
    printf 'Name=%s\n' "$pretty"
    printf 'Exec=%s\n' "$name"
    printf 'Icon=%s\n' "$name"
    printf 'Categories=%s;\n' "$([ "$kind" = game ] && echo Game || echo Development)"
    printf 'Terminal=%s\n' "$([ "$terminal" = 1 ] && echo true || echo false)"
  } > "$appdir/$name.desktop"
}

case "$kind" in
  game)
    cp "$input" "$appdir/usr/bin/$name"
    chmod +x "$appdir/usr/bin/$name"
    copy_fonts "$appdir/fonts"
    write_apprun "usr/bin/$name" 1
    ;;
  host)
    cp "$input" "$appdir/usr/bin/scratchhost"
    chmod +x "$appdir/usr/bin/scratchhost"
    copy_fonts "$appdir/fonts"
    cp -R "$repo/stdlib" "$appdir/stdlib"
    write_apprun "usr/bin/scratchhost" 1
    ;;
  s2l)
    mkdir -p "$appdir/bin"
    cp "$input" "$appdir/bin/s2l"
    chmod +x "$appdir/bin/s2l"
    mkdir -p "$appdir/src"
    cp -R "$repo/src/lua" "$appdir/src/lua"
    cp -R "$repo/stdlib" "$appdir/stdlib"
    write_apprun "bin/s2l" 0
    ;;
esac
write_desktop
make_icon "$appdir/$name.png"

mkdir -p "$out_dir"
squash="$work/out.squashfs"
"$mksquashfs_bin" "$appdir" "$squash" -root-owned -noappend -comp zstd -quiet >/dev/null
cat "$runtime" "$squash" > "$output"
chmod +x "$output"
echo "wrote $output ($(stat -c '%s' "$output") bytes)"
