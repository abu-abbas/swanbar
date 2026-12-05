#!/bin/bash
# Removes SwanBar's privileged parts: the helper, the bundled engine under /Library/SwanBar,
# their LaunchDaemons and the split-DNS files SwanBar wrote. Run as root.
#
#   uninstall.sh [--allow-disconnect]
#
# Leaves /Applications/SwanBar.app, profiles, Keychain items, Homebrew and anything else
# that isn't SwanBar's alone. If SwanBar's VPN engine is running (a tunnel may be up), it
# stops only with --allow-disconnect; otherwise it exits 3 and changes nothing.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
label=io.github.abu-abbas.SwanBar
root=/Library/SwanBar
allow_disconnect=0
for arg in "$@"; do
  case "$arg" in
    --allow-disconnect) allow_disconnect=1 ;;
    *) echo "usage: uninstall.sh [--allow-disconnect]" >&2; exit 1 ;;
  esac
done
[ "$(id -u)" -eq 0 ] || { echo "must run as root" >&2; exit 1; }

lock="/var/run/$label.install.lock"
shlock -f "$lock" -p $$ || { echo "SwanBar setup or a VPN operation is already running." >&2; exit 1; }
lock_identity="$(stat -f '%d:%i' "$lock")"
release_owned_lock() {
  local identity owner
  identity="$(stat -f '%d:%i' "$lock" 2>/dev/null)" || return 0
  owner="$(tr -d '[:space:]' < "$lock")" || return 0
  if [ "$identity" = "$lock_identity" ] && [ "$owner" = "$$" ]; then rm -f "$lock"; fi
}

trap 'release_owned_lock' EXIT
journal="$root/updates/ota-journal.plist"
if [ -e "$journal" ]; then
  if ! plutil -lint "$journal" >/dev/null 2>&1 || plutil -extract pending.id raw -o - "$journal" >/dev/null 2>&1; then
    echo "SwanBar has an update awaiting verification or recovery. Uninstall would remove the recovery files." >&2
    exit 1
  fi
fi

charon_pid=$(launchctl print "system/$label.charon" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }' || true)
if [ -n "$charon_pid" ] && [ "$allow_disconnect" -ne 1 ]; then
  echo "SwanBar's VPN engine is running (pid $charon_pid). Disconnect first, or pass --allow-disconnect." >&2
  exit 3
fi

# The helper first, so it can't start charon again; then charon (bootout sends SIGTERM,
# which brings the tunnel down and drops the credentials it holds).
for job in "$label.helper" "$label.charon"; do
  launchctl bootout "system/$job" 2>/dev/null || true
  rm -f "/Library/LaunchDaemons/$job.plist"
done
if [ -n "$charon_pid" ]; then
  for _ in $(seq 1 40); do kill -0 "$charon_pid" 2>/dev/null || break; sleep 0.25; done
  if kill -0 "$charon_pid" 2>/dev/null; then
    exe=$(lsof -a -p "$charon_pid" -d txt -Fn 2>/dev/null | awk '/^n/ { print substr($0, 2); exit }' || true)
    case "$exe" in
      "$root"/*) kill -KILL "$charon_pid" 2>/dev/null || true ;;
    esac
  fi
fi
rm -f "/Library/PrivilegedHelperTools/$label.helper"
# Only a real directory; a symlink here isn't ours to follow.
if [ -L "$root" ]; then rm -f "$root"; elif [ -d "$root" ]; then rm -rf "$root"; fi
if [ -d /etc/resolver ]; then
  for file in /etc/resolver/*; do
    if [ -f "$file" ] && [ ! -L "$file" ] && head -n 1 "$file" | grep -qx '# managed by SwanBar'; then rm -f "$file"; fi
  done
fi
echo "SwanBar's helper and VPN engine were removed. Homebrew, if installed, wasn't touched."
