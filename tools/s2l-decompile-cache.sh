#!/usr/bin/env bash
# Shared decompile cache for s2l.
#
# One decompile per (HEAD sha, project, flags) is stored under
#   ${S2L_DECOMPILE_CACHE_DIR:-$HOME/.capy/work/cache}/<sha>/<project>
# and copied into the requested output directory.  A cache entry for the exact
# sha + project content + flags is reused as-is.
#
# Usage:
#   tools/s2l-decompile-cache.sh [decompile] PROJECT.sb3 -o OUT_DIR [s2l flags...]
#   tools/s2l-decompile-cache.sh PROJECT.sb3 OUT_DIR [s2l flags...]
#
# Environment:
#   S2L_REPO                  repository root (default: parent of this script)
#   S2L_BIN                   s2l executable (default: $S2L_REPO/bin/s2l[.exe])
#   S2L_DECOMPILE_CACHE_DIR   cache root (default: $HOME/.capy/work/cache)
set -euo pipefail

script_dir="$(cd "${BASH_SOURCE[0]%/*}" 2>/dev/null && pwd || pwd)"
if [ "${BASH_SOURCE[0]%/*}" = "${BASH_SOURCE[0]}" ]; then script_dir="$(pwd)"; fi
repo="${S2L_REPO:-$(cd "$script_dir/.." && pwd)}"

if [ "${1:-}" = "decompile" ]; then shift; fi

input=""
out_dir=""
flags=()
while [ $# -gt 0 ]; do
  case "$1" in
    -o|--out-dir)
      if [ $# -lt 2 ]; then echo "s2l-decompile-cache: $1 needs a value" >&2; exit 2; fi
      out_dir="$2"
      shift 2
      ;;
    --opt|-O|--fps|--description|--credits)
      if [ $# -lt 2 ]; then echo "s2l-decompile-cache: $1 needs a value" >&2; exit 2; fi
      flags+=("$1" "$2")
      shift 2
      ;;
    -*)
      flags+=("$1")
      shift
      ;;
    *)
      if [ -z "$input" ]; then
        input="$1"
      elif [ -z "$out_dir" ]; then
        out_dir="$1"
      else
        echo "s2l-decompile-cache: unexpected argument $1" >&2
        exit 2
      fi
      shift
      ;;
  esac
done

if [ -z "$input" ] || [ -z "$out_dir" ]; then
  echo "usage: s2l-decompile-cache.sh [decompile] PROJECT.sb3 -o OUT_DIR [s2l flags...]" >&2
  exit 2
fi

s2l_bin="${S2L_BIN:-}"
if [ -z "$s2l_bin" ]; then
  if [ -x "$repo/bin/s2l.exe" ]; then s2l_bin="$repo/bin/s2l.exe"
  elif [ -x "$repo/bin/s2l" ]; then s2l_bin="$repo/bin/s2l"
  else echo "s2l-decompile-cache: no s2l binary under $repo/bin" >&2; exit 1
  fi
fi

winpath() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

# Resolve HEAD without spawning git in the common case: the cache hit path
# should not pay process-startup costs for a read of two tiny ref files.
resolve_head_file() {
  local dir="$1" ref="$2" sha=""
  local base
  for base in "$gdir" "$commondir"; do
    if [ -f "$base/$ref" ]; then
      IFS= read -r sha < "$base/$ref" || true
      sha="${sha%$'\r'}"
      if [ -n "$sha" ]; then printf '%s\n' "$sha"; return 0; fi
    fi
  done
  if [ -f "$commondir/packed-refs" ]; then
    while IFS=' ' read -r sha ref_name; do
      if [ "$ref_name" = "$ref" ]; then printf '%s\n' "$sha"; return 0; fi
    done < "$commondir/packed-refs"
  fi
  return 1
}

git_sha() {
  local gitpath="$repo/.git" gdir="" commondir="" head="" ref=""
  if [ -f "$gitpath" ]; then
    IFS= read -r head < "$gitpath" || true
    head="${head%$'\r'}"
    case "$head" in
      gitdir:*) gdir="${head#gitdir: }" ;;
    esac
  elif [ -d "$gitpath" ]; then
    gdir="$gitpath"
  fi
  if [ -n "$gdir" ]; then
    case "$gdir" in
      /*|[A-Za-z]:[\\/]*) ;;
      *) gdir="$repo/$gdir" ;;
    esac
    commondir="$gdir"
    if [ -f "$gdir/commondir" ]; then
      IFS= read -r commondir < "$gdir/commondir" || true
      commondir="${commondir%$'\r'}"
      case "$commondir" in
        /*|[A-Za-z]:[\\/]*) ;;
        *) commondir="$gdir/$commondir" ;;
      esac
    fi
    if [ -f "$gdir/HEAD" ]; then
      IFS= read -r head < "$gdir/HEAD" || true
      head="${head%$'\r'}"
      case "$head" in
        'ref: '*)
          ref="${head#ref: }"
          resolve_head_file "$gdir" "$ref" && return 0
          ;;
        *)
          if [ -n "$head" ]; then printf '%s\n' "$head"; return 0; fi
          ;;
      esac
    fi
  fi
  local repo_win
  repo_win="$(winpath "$repo")"
  git -C "$repo_win" rev-parse HEAD 2>/dev/null || printf 'unknown\n'
}

sha="$(git_sha)"

content_hash="$(sha256sum "$input" 2>/dev/null || true)"
if [ -n "$content_hash" ]; then
  content_hash="${content_hash%% *}"
else
  content_hash="$(cksum "$input" | { read -r h _; printf '%s' "$h"; })"
fi

case "$input" in
  *[/\\]*) stem="${input##*[/\\]}" ;;
  *) stem="$input" ;;
esac
stem="${stem%.sb3}"
stem="${stem%.SB3}"
stem="${stem//[!A-Za-z0-9._-]/_}"

flag_key=""
flag_hash=""
if [ ${#flags[@]} -gt 0 ]; then
  flag_key="$(printf '%s\n' "${flags[@]}" | sort | tr '\n' ' ')"
  flag_hash="$(printf '%s' "$flag_key" | sha256sum | { read -r h _; printf '%s' "${h:0:8}"; })"
fi

cache_root="${S2L_DECOMPILE_CACHE_DIR:-${HOME:-$repo}/.capy/work/cache}"
cache_base="$cache_root/$sha/$stem"
if [ -n "$flag_key" ]; then
  cache_base="${cache_base}__${flag_hash}"
fi
meta="${cache_base}.meta"

valid_entry() {
  [ -d "$cache_base" ] || return 1
  [ -f "$meta" ] || return 1
  local m_sha="" m_hash="" m_flags=""
  { IFS= read -r m_sha || true; IFS= read -r m_hash || true; IFS= read -r m_flags || true; } < "$meta"
  [ "$m_sha" = "$sha" ] && [ "$m_hash" = "$content_hash" ] && [ "$m_flags" = "$flag_key" ]
}

copy_tree() {
  local src="$1" dst="$2"
  if [ -e "$dst" ]; then rm -rf "$dst"; fi
  local parent="${dst%[/\\]*}"
  if [ -n "$parent" ] && [ "$parent" != "$dst" ] && [ ! -d "$parent" ]; then
    mkdir -p "$parent"
  fi
  cp -R "$src" "$dst"
}

if valid_entry; then
  copy_tree "$cache_base" "$out_dir"
  exit 0
fi

mkdir -p "$cache_root/$sha"
tmp="$(mktemp -d "$cache_root/$sha/.tmp-${stem}-XXXXXX")"
cleanup() { [ -n "${tmp:-}" ] && rm -rf "$tmp"; }
trap cleanup EXIT

in_win="$(winpath "$input")"
out_win="$(winpath "$tmp")"
if [ ${#flags[@]} -gt 0 ]; then
  "$s2l_bin" decompile "$in_win" -o "$out_win" "${flags[@]}"
else
  "$s2l_bin" decompile "$in_win" -o "$out_win"
fi

if [ ! -d "$cache_base" ]; then
  if ! mv "$tmp" "$cache_base" 2>/dev/null; then
    rm -rf "$tmp"
  fi
else
  rm -rf "$tmp"
fi
tmp=""
trap - EXIT
if [ ! -d "$cache_base" ]; then
  echo "s2l-decompile-cache: failed to publish cache entry $cache_base" >&2
  exit 1
fi
{
  printf '%s\n' "$sha"
  printf '%s\n' "$content_hash"
  printf '%s\n' "$flag_key"
} > "$meta"

copy_tree "$cache_base" "$out_dir"
