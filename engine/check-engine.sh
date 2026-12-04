#!/bin/bash
# Checks that a strongSwan engine depends on nothing but itself and macOS:
#
#   engine/check-engine.sh <engine dir> [<install prefix>] [<build dir>]
#
# <engine dir> is where the files are now; <install prefix> is where they'll run from
# (defaults to <engine dir>). Fails when any Mach-O file links a library or has an LC_RPATH
# outside the prefix or the system, or when any file (binary, plugin or config) mentions
# Homebrew, /usr/local or the build directory. Used by the engine build, by CI on the
# installed engine, and safe to run by hand.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

root="${1:?usage: check-engine.sh <engine dir> [<install prefix>] [<build dir>]}"
prefix="${2:-$root}"
build="${3:-}"
bad=0
fail() { echo "::error::$*"; bad=1; }

allowed_path() {
  case "$1" in
    /usr/lib/*|/System/Library/*|"$prefix"/*|@loader_path|@loader_path/*|@executable_path|@executable_path/*) return 0 ;;
    @rpath/*) return 0 ;; # resolved through LC_RPATH, which is checked separately
    *) return 1 ;;
  esac
}

machos=0
while IFS= read -r -d '' file; do
  file -b "$file" | grep -q 'Mach-O' || continue
  machos=$((machos + 1))
  while read -r lib; do
    allowed_path "$lib" || fail "$file links $lib"
  done < <(otool -L "$file" | tail -n +2 | awk '{print $1}')
  # LC_RPATH entries are listed as "path <dir> (offset N)" after "cmd LC_RPATH".
  while read -r rpath; do
    [ -n "$rpath" ] || continue
    case "$rpath" in
      @rpath*) fail "$file has a recursive LC_RPATH $rpath" ;;
      *) allowed_path "$rpath" || fail "$file has LC_RPATH $rpath" ;;
    esac
  done < <(otool -l "$file" | awk '/cmd LC_RPATH/ {getline; getline; print $2}')
done < <(find "$root" -type f -print0)
[ "$machos" -gt 0 ] || fail "no Mach-O files under $root"

# Paths compiled into binaries and plugins, and paths in strongswan.conf and its includes.
patterns=(-e /opt/homebrew -e /usr/local -e /opt/local -e /sw/lib)
[ -n "$build" ] && patterns+=(-e "$build")
while IFS= read -r file; do
  fail "$file mentions an outside path: $(grep -aoE '/(opt/homebrew|usr/local|opt/local|sw/lib)[^[:space:][:cntrl:]"]*' "$file" | sort -u | head -n 3 | tr '\n' ' ')"
done < <(grep -rlaF "${patterns[@]}" "$root" || true)

# Config may only include files from the engine's own etc directory.
if [ -d "$root/etc" ]; then
  while IFS= read -r line; do
    target="$(printf '%s\n' "$line" | sed -E 's/^[^:]*:[0-9]+:[[:space:]]*include[[:space:]]+//')"
    case "$target" in
      /*) case "$target" in "$prefix"/*) ;; *) fail "config includes $target ($line)" ;; esac ;;
    esac
  done < <(grep -rnE '^[[:space:]]*include[[:space:]]' "$root/etc" || true)
fi

[ "$bad" -eq 0 ] || { echo "The engine depends on files outside $prefix and the system." >&2; exit 1; }
echo "Checked $machos Mach-O files and every config file: nothing outside $prefix and the system."
