#!/bin/bash
# Installs or upgrades SwanBar's privileged parts, and migrates from the Homebrew strongSwan
# older SwanBar versions drove. Run as root, from the admin prompt SwanBar shows, or by hand:
#
#   sudo /bin/bash install.sh [--allow-disconnect] /path/to/SwanBar.app
#
# It installs:
#   /Applications/SwanBar.app                      the app, root-owned
#   /Library/SwanBar/engine/versions/<id>          strongSwan, root-owned
#   /Library/SwanBar/engine/current -> versions/<id>
#   /Library/SwanBar/config/trusted-client         cdhash of the app build the helper trusts
#   /Library/SwanBar/state                         root-only: VICI socket, connection config
#   /Library/SwanBar/updates                       root-only staging area
#   /Library/PrivilegedHelperTools/io.github.abu-abbas.SwanBar.helper
#   /Library/LaunchDaemons/io.github.abu-abbas.SwanBar.{helper,charon}.plist
#
# How it treats what's already there:
#   - Everything is copied into a root-only staging directory and checked there first, so
#     nothing is read twice from the user-writable app bundle it came from.
#   - A running VPN engine (SwanBar's own charon, or a Homebrew charon an older SwanBar
#     started) is only stopped with --allow-disconnect, because stopping it drops any VPN
#     tunnel that's up. SwanBar asks before passing it.
#   - Homebrew's strongSwan is never run, changed or uninstalled. Its charon is stopped by
#     SIGTERM only. If it runs as a `brew services` job, which would restart it, nothing is
#     changed and the installer says how to stop it.
#   - Only SwanBar's own files are touched: its resolver files (first line
#     "# managed by SwanBar"), and /etc/resolver's mode only if it is exactly what older
#     SwanBar versions set (group admin, 775). Profiles and Keychain items aren't touched.
#   - Once anything is changed, a failure (including the final health check) puts the
#     previous install back. Running it again with the same app is safe.
#
# Exit codes: 0 installed; 1 failed, nothing changed or rolled back; 3 a VPN engine is
# running and --allow-disconnect wasn't given; 4 Homebrew's strongSwan runs as a system
# service and has to be stopped first; 5 rollback incomplete, recovery backups kept.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 022

label=io.github.abu-abbas.SwanBar
helper_label="$label.helper"
charon_label="$label.charon"
root=/Library/SwanBar
marker='# managed by SwanBar'
helper_dest="/Library/PrivilegedHelperTools/$helper_label"
apps_dest=/Applications/SwanBar.app
lock=/var/run/io.github.abu-abbas.SwanBar.install.lock

say() { echo "SwanBar install: $*"; }
die() { echo "SwanBar install: $*" >&2; exit 1; }

allow_disconnect=0
ota_id=""
recover=0
src=""
for arg in "$@"; do
  case "$arg" in
    --allow-disconnect) allow_disconnect=1 ;;
    --ota-install=*) ota_id="${arg#*=}" ;;
    --ota-recover=*) ota_id="${arg#*=}"; recover=1 ;;
    -*) die "unknown option $arg" ;;
    *) [ -z "$src" ] || die "usage: install.sh [--allow-disconnect] /path/to/SwanBar.app"; src="${arg%/}" ;;
  esac
done
[ "$(id -u)" -eq 0 ] || die "must run as root"
if [ -n "$ota_id" ]; then
  [[ "$ota_id" =~ ^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$ ]] \
    || die "invalid OTA transaction id"
  [ "$allow_disconnect" -eq 0 ] || die "OTA does not disconnect a VPN"
fi
if [ "$recover" -eq 0 ]; then
  [ -d "$src/Contents" ] && [ ! -L "$src" ] || die "$src isn't an app bundle"
fi
shlock -f "$lock" -p $$ || die "another SwanBar install or VPN operation is running"
lock_identity="$(stat -f '%d:%i' "$lock")"
release_owned_lock() {
  local identity owner
  identity="$(stat -f '%d:%i' "$lock" 2>/dev/null)" || return 0
  owner="$(tr -d '[:space:]' < "$lock")" || return 0
  if [ "$identity" = "$lock_identity" ] && [ "$owner" = "$$" ]; then rm -f "$lock"; fi
}

# Read only under the shared lock. No standalone setup may overwrite a
# pending transaction's install or invalidate its saved recovery files.
journal="$root/updates/ota-journal.plist"
pending=""
if [ -e "$journal" ]; then
  if ! plutil -lint "$journal" >/dev/null 2>&1; then
    release_owned_lock
    die "OTA journal is unreadable"
  fi
  pending="$(plutil -extract pending.id raw -o - "$journal" 2>/dev/null || true)"
fi
if [ "$pending" != "$ota_id" ]; then
  release_owned_lock
  die "another OTA update is awaiting verification or recovery"
fi
committing=0
installed_app=0
stage=""
on_exit() {
  local status=$?
  trap - EXIT
  if [ "$committing" -eq 1 ] && [ "$status" -ne 0 ]; then
    if [ -n "$ota_id" ]; then
      echo "SwanBar install: OTA coordinator retains recovery files in $stage" >&2
    elif ! rollback; then
      echo "SwanBar install: rollback failed. Recovery backups are in $stage/backup" >&2
      echo "SwanBar install: keep the backups and share this output with support before retrying setup." >&2
      stage=""
      status=5
    fi
  fi
  if [ -z "$ota_id" ]; then
    [ -n "$stage" ] && rm -rf "$stage"
  fi
  release_owned_lock
  exit "$status"
}
trap on_exit EXIT
# A command that fails without saying why still says where.
trap 'echo "SwanBar install: failed at line $LINENO: $BASH_COMMAND" >&2' ERR
trap 'exit 1' INT TERM HUP

# --- Helpers ---------------------------------------------------------------------------

# Path of a process's executable, from the kernel rather than its (settable) name.
# Both print nothing, and succeed, when there's no such process or job: under pipefail a
# failing lsof or launchctl would otherwise end the script silently at the assignment.
exe_of() { lsof -a -p "$1" -d txt -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1 || true; }

job_pid() { launchctl print "system/$1" 2>/dev/null | sed -n 's/^[[:space:]]*pid = \([0-9]*\)$/\1/p' | head -n 1 || true; }

# launchctl reports 113 when a service is absent. Other errors leave its state unknown.
job_registration() {
  local job="$1" output status
  if output="$(launchctl print "system/$job" 2>&1)"; then return 0; else status=$?; fi
  if [ "$status" -eq 113 ]; then return 1; fi
  echo "SwanBar install: could not inspect system/$job (launchctl exit $status): $output" >&2
  return 2
}

unload_job() {
  local job="$1" status
  if job_registration "$job"; then
    launchctl bootout "system/$job" || {
      status=$?
      echo "SwanBar install: could not unload system/$job (launchctl bootout exit $status)" >&2
      return 1
    }
  else
    [ "$?" -eq 1 ]
    return
  fi
  if job_registration "$job"; then
    echo "SwanBar install: system/$job is still registered after bootout" >&2
    return 1
  else
    [ "$?" -eq 1 ]
  fi
}

# charon/starter processes that aren't SwanBar's own engine: in practice the Homebrew
# charon an older SwanBar started with `ipsec start`.
legacy_pids() {
  local pid exe
  for pid in $(pgrep -x charon || true; pgrep -x starter || true); do
    exe="$(exe_of "$pid")"
    case "$exe" in
      "$root"/*) ;;
      *) echo "$pid" ;;
    esac
  done
}

any_alive() { local pid; for pid in "$@"; do kill -0 "$pid" 2>/dev/null && return 0; done; return 1; }

# "p<pid> c<command>" for each process holding UDP 500 or 4500.
udp_ike_holders() { lsof -nP -iUDP:500 -iUDP:4500 -Fpc 2>/dev/null | paste -sd ' ' - | sed 's/ p/\np/g' || true; }

# Fails if anything in the privileged install isn't root:wheel, is writable by group or
# others, is setuid/setgid, or carries an ACL, or if state/updates aren't root-only.
check_permissions() {
  local found
  # state/ and updates/ are root-only (700, checked below), so only their own modes are
  # checked, as the helper does: state/ holds charon's VICI socket, which strongSwan
  # creates group-writable, and updates/ this run's staging, including a backup of
  # whatever was at /Applications/SwanBar.app (often user-owned).
  found="$(find "$root" "$helper_dest" "/Library/LaunchDaemons/$helper_label.plist" "/Library/LaunchDaemons/$charon_label.plist" \
    \( -path "$root/updates/*" -prune \) -o \( -path "$root/state/*" -prune \) -o \
    \( ! -user root -o ! -group wheel -o -perm -g+w -o -perm -o+w -o -perm -u+s -o -perm -g+s \) -print 2>/dev/null | head -n 5)"
  [ -z "$found" ] || { echo "$found" >&2; return 1; }
  if ls -leRA "$root/engine" "$root/config" "$root/state" "$helper_dest" 2>/dev/null | grep -qE '^ [0-9]+: ' \
     || ls -led "$root" "$root/updates" | grep -qE '^ [0-9]+: '; then
    echo "an ACL was found in the install" >&2; return 1
  fi
  [ "$(stat -f '%Lp' "$root/state")" = 700 ] && [ "$(stat -f '%Lp' "$root/updates")" = 700 ]
}

# --- 1. Skeleton -----------------------------------------------------------------------

# Check each parent before using a child path. Reject ACLs before writing because they
# can grant more access than the directory mode indicates.
check_directory() {
  local dir="$1" mode="$2" permissions actual_mode listing
  [ -d "$dir" ] && [ ! -L "$dir" ] || die "expected a real directory at $dir"
  permissions="$(stat -f '%u:%g %Lp' "$dir")" || die "couldn't inspect $dir"
  actual_mode="${permissions#* }"
  [[ "$permissions" == "0:0 "* && "$actual_mode" =~ ^[0-7]{3,4}$ ]] || die "unsafe ownership or mode on $dir ($permissions)"
  if [ "$mode" = system ]; then
    (( (8#$actual_mode & 0022) == 0 )) || die "unsafe mode on $dir ($actual_mode)"
  else
    [ "$actual_mode" = "$mode" ] || die "unsafe mode on $dir ($actual_mode)"
  fi
  listing="$(ls -led "$dir")" || die "couldn't inspect ACLs on $dir"
  if ! awk -v mode="$mode" '
    /^[[:space:]]+[0-9]+: / && !(mode == "system" && $3 == "deny") { bad = 1 }
    END { exit bad }
  ' <<< "$listing"; then die "unexpected ACL on $dir"; fi
}

ensure_directory() {
  local dir="$1" mode="$2"
  if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then
    mkdir -m "$mode" "$dir"
    chown root:wheel "$dir"
  fi
  check_directory "$dir" "$mode"
}

# The caller has already normalized this private staging copy. Exclude hard
# links so a change to file metadata cannot affect an inode outside staging.
check_staged_permissions() {
  local path="$1" bad listing
  bad="$(find -P "$path" \( ! -user root -o ! -group wheel \
    -o \( ! -type l \( -perm -g+w -o -perm -o+w -o -perm -u+s -o -perm -g+s \) \) \
    -o \( -type f -links +1 \) \) -print -quit)" || die "could not inspect $path"
  [ -z "$bad" ] || die "unsafe staged ownership, permissions, or hard link at $bad"
  listing="$(ls -leRA "$path")" || die "could not inspect ACLs on $path"
  if grep -Eq '^[[:space:]]+[0-9]+: ' <<< "$listing"; then die "unexpected ACL under $path"; fi
}

# Only called on validated entries below the root-only staging directory.
# Work on the symlink itself when present and preserve all other attributes.
clear_staged_quarantine() {
  local path="$1" attrs
  attrs="$(xattr -s "$path")" || die "could not read extended attributes on $path"
  if grep -Fxq com.apple.quarantine <<< "$attrs"; then
    xattr -ds com.apple.quarantine "$path" || die "could not clear quarantine on $path"
  fi
}

restore() {
  local saved="$1" destination="$2" copy="$stage/restoring"
  # Keep the original backup in place until recovery is verified, including launchd.
  if [ -e "$saved" ] || [ -L "$saved" ]; then
    if cp -pPR "$saved" "$copy" && mv -fh "$copy" "$destination"; then return 0; fi
  else
    if rm -f "$destination"; then return 0; fi
  fi
  echo "SwanBar install: could not restore $destination (backup path: $saved)" >&2
  return 1
}

restore_job() {
  local job="$1" plist="/Library/LaunchDaemons/$1.plist" status
  case " $previous_jobs " in
    *" $job "*)
      if launchctl bootstrap system "$plist"; then
        if job_registration "$job"; then return 0; fi
        echo "SwanBar install: system/$job is not registered after restoring $plist" >&2
      else
        status=$?
        echo "SwanBar install: rollback bootstrap failed for $plist (exit $status)" >&2
      fi
      ;;
    *)
      if job_registration "$job"; then
        echo "SwanBar install: system/$job is registered but was absent before setup" >&2
      else
        [ "$?" -eq 1 ] && return 0
      fi
      ;;
  esac
  return 1
}

rollback() {
  local failed=0
  say "rolling back to the previous install"
  unload_job "$charon_label" || failed=1
  unload_job "$helper_label" || failed=1
  [ "$failed" -eq 0 ] || return 1
  if [ -d "$backup/engine" ]; then
    rm -rf "$engine_dest" || return 1
    restore "$backup/engine" "$engine_dest" || return 1
  elif [ ! -d "$engine" ]; then
    # A successful same-volume rename consumes the staged engine.
    rm -rf "$engine_dest" || return 1
  fi
  if [ -n "$prev_current" ]; then
    ln -sfh "$prev_current" "$root/engine/current" || return 1
  else
    rm -f "$root/engine/current" || return 1
  fi
  restore "$backup/helper" "$helper_dest" || return 1
  restore "$backup/$helper_label.plist" "/Library/LaunchDaemons/$helper_label.plist" || return 1
  restore "$backup/$charon_label.plist" "/Library/LaunchDaemons/$charon_label.plist" || return 1
  restore "$backup/trusted-client" "$root/config/trusted-client" || return 1
  restore "$backup/installed-release" "$root/config/installed-release" || return 1
  if [ -e "$backup/previous.app" ] || [ -L "$backup/previous.app" ]; then
    rm -rf "$apps_dest" || return 1
    restore "$backup/previous.app" "$apps_dest" || return 1
  elif [ "$installed_app" -eq 1 ]; then
    rm -rf "$apps_dest" || return 1
  fi
  if [ -n "$resolver_mode" ] && [ -d /etc/resolver ]; then
    chown "${resolver_mode% *}" /etc/resolver || return 1
    chmod "${resolver_mode#* }" /etc/resolver || return 1
  fi
  restore_job "$charon_label" || failed=1
  restore_job "$helper_label" || failed=1
  [ "$failed" -eq 0 ] || return 1
  # A Homebrew charon stopped above isn't restarted: that would mean running Homebrew's
  # code as root. An older SwanBar starts it again on its next connect.
  if [ -n "$ota_id" ]; then
    say "restored previous files and registrations; OTA coordinator must verify health"
  else
    say "the previous install is back in place"
  fi
}
check_directory / system
check_directory /Library system
check_directory /Library/LaunchDaemons system
if [ -e /Library/PrivilegedHelperTools ] || [ -L /Library/PrivilegedHelperTools ]; then
  check_directory /Library/PrivilegedHelperTools system
fi
for dir in "$root" "$root/engine" "$root/engine/versions" "$root/config"; do ensure_directory "$dir" 755; done
for dir in "$root/state" "$root/updates"; do ensure_directory "$dir" 700; done
if [ -n "$ota_id" ]; then
  stage="$root/updates/ota-$ota_id"
  check_directory "$stage" 700
else
  stage="$(mktemp -d "$root/updates/install.XXXXXX")"
  check_directory "$stage" 700
fi
if [ "$recover" -eq 1 ]; then
  backup="$stage/backup"
  check_directory "$backup" 755
  {
    IFS= read -r engine_id
    IFS= read -r prev_current
    IFS= read -r previous_jobs
    IFS= read -r resolver_mode
  } < "$stage/rollback-record"
  [[ "$engine_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid recovery engine id"
  [[ "$prev_current" =~ ^versions/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid previous engine id"
  [ -d "$backup/previous.app" ] && [ ! -L "$backup/previous.app" ] || die "missing rollback application"
  engine="$stage/engine/$engine_id"
  engine_dest="$root/engine/versions/$engine_id"
  # A previous failed restore can leave a partial scratch copy.
  rm -rf "$stage/restoring"
  rollback || exit 5
  exit 0
fi

# --- 2. Check the new app and engine in staging (changes nothing) ----------------------

ditto "$src" "$stage/SwanBar.app"
app="$stage/SwanBar.app"
chown -RP root:wheel "$app"
chmod -RP go-w "$app"
chmod -RN "$app"
check_staged_permissions "$app"

for dir in "$app/Contents" "$app/Contents/Resources" "$app/Contents/Resources/Install" \
           "$app/Contents/Library" "$app/Contents/Library/LaunchServices"; do
  check_directory "$dir" system
done

plist_value() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist"; }
[ "$(plist_value CFBundleIdentifier)" = "$label" ] || die "wrong bundle identifier"

codesign --verify --deep --strict "$app" || die "the app's code signature is broken"
sig="$(codesign -dvvv "$app" 2>&1)"
cdhash="$(printf '%s\n' "$sig" | sed -n 's/^CDHash=//p' | head -n 1)"
[[ "$cdhash" =~ ^[0-9a-f]{40}$ ]] || die "couldn't read the app's cdhash"
# The hardened runtime keeps code from being injected into the trusted app.
printf '%s\n' "$sig" | grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' \
  || die "the app isn't built with the hardened runtime"

res="$app/Contents/Resources/Install"
helper_bin="$app/Contents/Library/LaunchServices/$helper_label"
[ -f "$helper_bin" ] && [ ! -L "$helper_bin" ] || die "the helper is missing from the app"
codesign --verify --strict "$helper_bin" || die "the helper's code signature is broken"
helper_sig="$(codesign -dvvv "$helper_bin" 2>&1)"
grep -Fxq "Identifier=$helper_label" <<< "$helper_sig" || die "wrong helper signing identifier"
grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<< "$helper_sig" \
  || die "the helper isn't built with the hardened runtime"
for file in engine.tar.gz engine.tar.gz.sha256 engine-id required-plugins check-engine.sh \
            "$helper_label.plist" "$charon_label.plist"; do
  [ -f "$res/$file" ] && [ ! -L "$res/$file" ] || die "$file is missing from the app"
done

staged_jobs="$stage/jobs"
mkdir -m 700 "$staged_jobs"
install -o root -g wheel -m 755 "$helper_bin" "$staged_jobs/$helper_label"
cmp -s "$helper_bin" "$staged_jobs/$helper_label" || die "staged helper differs from signed payload"
for job in "$helper_label" "$charon_label"; do
  install -o root -g wheel -m 644 "$res/$job.plist" "$staged_jobs/$job.plist"
  cmp -s "$res/$job.plist" "$staged_jobs/$job.plist" || die "staged plist differs from signed payload: $job"
  plutil -lint "$staged_jobs/$job.plist" >/dev/null || die "invalid launchd plist: $job"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :Label' "$staged_jobs/$job.plist")" = "$job" ] || die "wrong launchd label: $job"
done
[ "$(/usr/libexec/PlistBuddy -c 'Print :Program' "$staged_jobs/$helper_label.plist")" = "$helper_dest" ] \
  || die "wrong launchd helper path"
[ "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$staged_jobs/$charon_label.plist")" = "$root/engine/current/libexec/ipsec/charon" ] \
  || die "wrong launchd charon path"
if /usr/libexec/PlistBuddy -c 'Print :Program' "$staged_jobs/$charon_label.plist" >/dev/null 2>&1; then
  die "unexpected launchd charon program override"
fi
check_staged_permissions "$staged_jobs"

expected_checksum="$(awk 'NR == 1 && NF == 2 && $2 == "engine.tar.gz" { print $1 }' "$res/engine.tar.gz.sha256")"
[[ "$expected_checksum" =~ ^[0-9a-f]{64}$ ]] || die "invalid engine archive checksum"
actual_checksum="$(shasum -a 256 "$res/engine.tar.gz" | awk '{ print $1 }')"
[ "$actual_checksum" = "$expected_checksum" ] || die "engine archive checksum mismatch"
engine_id="$(cat "$res/engine-id")"
[[ "$engine_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "bad engine id"
tar -tzf "$res/engine.tar.gz" > "$stage/engine-entries" || die "could not read engine archive"
while IFS= read -r entry; do
  case "$entry" in
    "$engine_id"|"$engine_id"/*) ;;
    *) die "engine archive has an entry outside $engine_id: $entry" ;;
  esac
  case "/$entry/" in
    */../*) die "engine archive has a .. path: $entry" ;;
  esac
done < "$stage/engine-entries"

mkdir "$stage/engine"
# Keep the existing extraction policy for archived ownership and metadata.
tar -xzf "$res/engine.tar.gz" -C "$stage/engine" --no-same-owner --no-same-permissions
engine="$stage/engine/$engine_id"
[ -d "$engine" ] && [ ! -L "$engine" ] || die "engine archive is empty or invalid"
# Symlinks may only point inside the engine (libtool's libfoo.dylib -> libfoo.0.dylib).
while IFS= read -r -d '' link; do
  target="$(readlink "$link")"
  case "$target" in
    /*|..|../*|*/..|*/../*) die "engine symlink points outside the engine: $link -> $target" ;;
  esac
done < <(find "$engine" -type l -print0)
special="$(find -P "$engine" ! -type f ! -type d ! -type l -print -quit)" || die "could not inspect the engine"
[ -z "$special" ] || die "engine has special files"
chown -RP root:wheel "$engine"
chmod -RP go-w,u-s,g-s "$engine"
chmod -RN "$engine"
check_staged_permissions "$engine"
/bin/bash "$res/check-engine.sh" "$engine" "$root/engine/versions/$engine_id" >/dev/null \
  || die "the engine depends on files outside its own directory"
required_plugins="$(tr -s '[:space:]' ' ' < "$res/required-plugins")"

# An OTA payload was authenticated against the pinned release key before staging
# and its archive format carries no extended attributes. It is installed exactly
# as verified: quarantine on it means it did not come from that path, so refuse
# it rather than strip anything.
if [ -n "$ota_id" ]; then
  find -P "$app" -print0 > "$stage/app-paths" || die "could not enumerate the OTA application"
  while IFS= read -r -d '' path; do
    attrs="$(xattr -s "$path")" || die "could not read extended attributes on $path"
    if grep -Fxq com.apple.quarantine <<< "$attrs"; then die "unexpected quarantine on the authenticated OTA application: $path"; fi
  done < "$stage/app-paths"
  rm -f "$stage/app-paths"
fi

# A manually installed app, including its bundled copies, retains quarantine. Only
# the validated private copies that launchd or the engine will use are changed.
for file in "$staged_jobs/"*; do clear_staged_quarantine "$file"; done
find -P "$engine" -print0 > "$stage/engine-paths" || die "could not enumerate the engine"
while IFS= read -r -d '' file; do clear_staged_quarantine "$file"; done < "$stage/engine-paths"

# --- 3. Look for conflicts (changes nothing) -------------------------------------------

if launchctl print system/homebrew.mxcl.strongswan >/dev/null 2>&1 \
   || [ -e /Library/LaunchDaemons/homebrew.mxcl.strongswan.plist ]; then
  echo "SwanBar install: Homebrew's strongSwan runs as a system service, which would restart its" >&2
  echo "charon and take the VPN ports from SwanBar. Stop it with" >&2
  echo "  sudo brew services stop strongswan" >&2
  echo "and run SwanBar's setup again. Nothing was changed." >&2
  exit 4
fi

swanbar_pid="$(job_pid "$charon_label")"
old_pids="$(legacy_pids | tr '\n' ' ')"
old_pids="${old_pids% }"
if { [ -n "$swanbar_pid" ] || [ -n "$old_pids" ]; } && [ "$allow_disconnect" -ne 1 ]; then
  echo "SwanBar install: a VPN engine is running${old_pids:+ (Homebrew strongSwan, pid $old_pids)}." >&2
  echo "Setting up stops it, which disconnects any VPN that is up. Nothing was changed." >&2
  exit 3
fi

# --- 4. Back up what's there, then change things ----------------------------------------

backup="$stage/backup"
mkdir "$backup"
prev_current="$(readlink "$root/engine/current" 2>/dev/null || true)"
previous_jobs=""
resolver_mode=""
if [ -d /etc/resolver ] && [ ! -L /etc/resolver ]; then
  resolver_mode="$(stat -f '%Su:%Sg %Lp' /etc/resolver)"
fi
if [ -e "$helper_dest" ]; then cp -p "$helper_dest" "$backup/helper"; fi
for plist in "$helper_label" "$charon_label"; do
  if [ -e "/Library/LaunchDaemons/$plist.plist" ]; then
    cp -p "/Library/LaunchDaemons/$plist.plist" "$backup/$plist.plist"
  fi
  if job_registration "$plist"; then
    [ -f "$backup/$plist.plist" ] || die "cannot back up the registered service system/$plist: its plist is missing"
    previous_jobs="$previous_jobs $plist"
  else
    [ "$?" -eq 1 ] || die "cannot establish the previous state of system/$plist"
  fi
done
if [ -e "$root/config/trusted-client" ]; then cp -p "$root/config/trusted-client" "$backup/trusted-client"; fi
if [ -e "$root/config/installed-release" ]; then
  cp -p "$root/config/installed-release" "$backup/installed-release"
fi

engine_dest="$root/engine/versions/$engine_id"
if [ -n "$ota_id" ]; then
  [[ "$prev_current" =~ ^versions/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid installed engine id"
  [ -d "$apps_dest" ] && [ ! -L "$apps_dest" ] || die "missing installed application"
  cp -pPR "$apps_dest" "$backup/previous.app"
  [ "$(stat -f '%d' "$stage")" = "$(stat -f '%d' "$root/engine/versions")" ] \
    || die "OTA staging and engine versions must share a volume"
  if [ -d "$engine_dest" ]; then cp -pPR "$engine_dest" "$backup/engine"; fi
  # Persist all recovery inputs before modifying the installed system. The
  # coordinator owns these files until a healthy commit or verified restoration.
  printf '%s\n' "$engine_id" "$prev_current" "$previous_jobs" "$resolver_mode" > "$stage/rollback-record.tmp"
  mv -fh "$stage/rollback-record.tmp" "$stage/rollback-record"
  sync
fi
committing=1

# 4a. Stop the running engines. SwanBar's: launchd stops charon, which removes its SAs,
#     routes and credentials. Homebrew's: SIGTERM, so charon removes its own SAs,
#     policies, routes and virtual IPs. Never SIGKILL, which would leave them behind.
unload_job "$charon_label" || die "cannot unload system/$charon_label"
unload_job "$helper_label" || die "cannot unload system/$helper_label"
if [ -n "$old_pids" ]; then
  say "stopping the Homebrew strongSwan an older SwanBar started (pid $old_pids)"
  # starter restarts charon when charon exits on its own, so stop starter first.
  for pid in $(pgrep -x starter || true); do
    case " $old_pids " in *" $pid "*) kill -TERM "$pid" 2>/dev/null || true ;; esac
  done
  for _ in $(seq 1 20); do any_alive $old_pids || break; sleep 0.5; done
  for pid in $old_pids; do kill -TERM "$pid" 2>/dev/null || true; done
  for _ in $(seq 1 30); do any_alive $old_pids || break; sleep 0.5; done
  if any_alive $old_pids; then die "Homebrew's charon didn't stop"; fi
fi
if [ -n "$swanbar_pid" ]; then
  for _ in $(seq 1 30); do kill -0 "$swanbar_pid" 2>/dev/null || break; sleep 0.5; done
  if kill -0 "$swanbar_pid" 2>/dev/null; then die "SwanBar's charon didn't stop"; fi
fi

# 4b. What the old engine left in shared places. Only stale files of a stopped daemon and
#     SwanBar's own files are removed.
if [ -z "$(pgrep -x charon || true)" ]; then
  if [ -S /var/run/charon.vici ]; then rm -f /var/run/charon.vici; fi
  for pidfile in /var/run/charon.pid /var/run/starter.charon.pid; do
    if [ -f "$pidfile" ] && [ ! -L "$pidfile" ]; then
      pid="$(head -c 16 "$pidfile" | tr -cd '0-9')"
      if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then rm -f "$pidfile"; fi
    fi
  done
fi
if [ -d /etc/resolver ] && [ ! -L /etc/resolver ]; then
  for file in /etc/resolver/*; do
    if [ -f "$file" ] && [ ! -L "$file" ] && [ "$(head -n 1 "$file")" = "$marker" ]; then rm -f "$file"; fi
  done
  # Older SwanBar versions opened the directory to the admin group so they could write
  # resolver files without root. The helper writes them now, so take that back, but only
  # if it is exactly what SwanBar set; anything else belongs to someone else.
  if [ "$resolver_mode" = "root:admin 775" ]; then
    chown root:wheel /etc/resolver
    chmod 755 /etc/resolver
    say "reset /etc/resolver to root:wheel 755"
  fi
fi
leftover_sas="$(setkey -D 2>/dev/null | grep -cE '^[0-9a-f:.]+ [0-9a-f:.]+$' || true)"
if [ "${leftover_sas:-0}" -gt 0 ]; then
  say "note: $leftover_sas IPsec SAs from another program are still in the kernel; they were left alone"
fi

# 4c. Put the new install in place.
if [ -d "$engine_dest" ]; then
  if [ -n "$ota_id" ]; then rm -rf "$engine_dest"; else mv "$engine_dest" "$backup/engine"; fi
fi
mv "$engine" "$engine_dest"
ln -s "versions/$engine_id" "$root/engine/current.new"
mv -fh "$root/engine/current.new" "$root/engine/current"

mkdir -p /Library/PrivilegedHelperTools
check_directory /Library/PrivilegedHelperTools system
mv -fh "$staged_jobs/$helper_label" "$helper_dest"
for plist in "$helper_label" "$charon_label"; do
  mv -fh "$staged_jobs/$plist.plist" "/Library/LaunchDaemons/$plist.plist"
done

# Replaces whatever is at /Applications/SwanBar.app (often the same app, user-owned,
# dragged there from the .dmg, or an older SwanBar) with the checked, root-owned copy.
if [ -e "$apps_dest" ] || [ -L "$apps_dest" ]; then
  if [ -n "$ota_id" ]; then rm -rf "$apps_dest"; else mv "$apps_dest" "$backup/previous.app"; fi
fi
build="$(plist_value CFBundleVersion 2>/dev/null || true)"
version="$(plist_value CFBundleShortVersionString 2>/dev/null || true)"
mv "$app" "$apps_dest"
installed_app=1

printf '%s\n' "$cdhash" > "$root/config/trusted-client.new"
chown root:wheel "$root/config/trusted-client.new"
chmod 644 "$root/config/trusted-client.new"
mv -f "$root/config/trusted-client.new" "$root/config/trusted-client"
if [[ "$build" =~ ^[1-9][0-9]{0,17}$ && "$version" =~ ^[0-9]{1,9}(\.[0-9]{1,9}){1,2}$ ]]; then
  # One rename publishes build, version and the sealed app identity together.
  printf '%s\n' "$build" "$version" "$cdhash" > "$stage/installed-release"
  chmod 600 "$stage/installed-release"
  mv -fh "$stage/installed-release" "$root/config/installed-release"
else
  # Old/manual builds may use a noninteger version. Keep setup working while
  # requiring a supported signed baseline before accepting an OTA update.
  rm -f "$root/config/installed-release"
fi

chmod -RN "$root" 2>/dev/null || true

check_permissions || die "the installed files have the wrong owner or permissions"
for path in "$helper_dest" "/Library/LaunchDaemons/$helper_label.plist" \
            "/Library/LaunchDaemons/$charon_label.plist" "$engine_dest/libexec/ipsec/charon"; do
  [ -f "$path" ] && [ ! -L "$path" ] || die "the installed launch target is missing or invalid: $path"
  attrs="$(xattr -s "$path")" || die "could not check installed extended attributes on $path"
  if grep -Fxq com.apple.quarantine <<< "$attrs"; then die "quarantine remained on installed launch target $path"; fi
done
for job in "$charon_label" "$helper_label"; do
  plist="/Library/LaunchDaemons/$job.plist"
  if launchctl bootstrap system "$plist"; then continue; else bootstrap_status=$?; fi
  die "launchctl bootstrap failed for $plist (exit $bootstrap_status)"
done

# --- 5. Health check: anything failing here rolls back ---------------------------------

launchctl print "system/$helper_label" >/dev/null || die "the helper didn't load"
launchctl kickstart "system/$charon_label" || die "charon didn't start"
swanctl="$root/engine/current/sbin/swanctl"
uri="unix://$root/state/charon.vici"
stats=""
for _ in $(seq 1 40); do
  if stats="$("$swanctl" --stats --uri "$uri" 2>/dev/null)"; then break; fi
  stats=""; sleep 0.25
done
[ -n "$stats" ] || die "charon didn't answer on its VICI socket"
loaded="$(printf '%s\n' "$stats" | sed -n 's/^loaded plugins: //p')"
for plugin in $required_plugins; do
  case " $loaded " in *" $plugin "*) ;; *) die "charon didn't load the $plugin plugin (loaded: $loaded)" ;; esac
done
charon_pid="$(job_pid "$charon_label")"
[ -n "$charon_pid" ] || die "charon isn't running"
case "$(exe_of "$charon_pid")" in
  "$root/engine/versions/$engine_id"/*) ;;
  *) die "the running charon isn't the installed engine" ;;
esac
outside="$(lsof -p "$charon_pid" -Fn 2>/dev/null | sed -n 's/^n//p' | grep -E '^/(opt/homebrew|usr/local|opt/local)/' || true)"
[ -z "$outside" ] || die "charon opened files outside the engine: $outside"
holders="$(udp_ike_holders | grep -v "^p$charon_pid " || true)"
if [ -n "$holders" ]; then say "warning: another program also uses the VPN ports (UDP 500/4500): $holders"; fi
[ -S "$root/state/charon.vici" ] && [ "$(stat -f '%Su' "$root/state/charon.vici")" = root ] \
  || die "charon's VICI socket isn't root's"
launchctl kill SIGTERM "system/$charon_label" || true
for _ in $(seq 1 40); do [ -z "$(job_pid "$charon_label")" ] && break; sleep 0.25; done
[ -z "$(job_pid "$charon_label")" ] || die "charon didn't stop after the health check"

# --- 6. Done: keep only the new engine -------------------------------------------------

committing=0
# An OTA candidate is still provisional until the new app authenticates
# startup. Its predecessor may have a different engine ID from engine_dest.
if [ -z "$ota_id" ]; then
  for old in "$root/engine/versions/"*; do
    [ "$(basename "$old")" = "$engine_id" ] || rm -rf "$old"
  done
fi
say "installed engine $engine_id for app cdhash $cdhash"
