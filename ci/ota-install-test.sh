#!/bin/bash
# Destructive only on the disposable macOS CI runner.
set -euo pipefail
umask 077
source_app="$(cd "${1:?pass the bundled app}" && pwd)"
scenario="${2:?pass startup, recovery, gatekeeper or legacy}"
case "$scenario" in startup|recovery|gatekeeper|legacy) ;; *) exit 2 ;; esac
alternate="$(cd "${3:?pass the alternate engine}" && pwd)"
original_id="$(cat "$source_app/Contents/Resources/Install/engine-id")"
alternate_id="$(cat "$alternate/engine-id")"
test "$original_id" != "$alternate_id"
engine_root=/Library/SwanBar/engine
work="$(mktemp -d)"
label=io.github.abu-abbas.SwanBar
installed=/Applications/SwanBar.app
privileged="/Library/PrivilegedHelperTools/$label.helper"
app_bin="$installed/Contents/MacOS/SwanBar"
journal=/Library/SwanBar/updates/ota-journal.plist
replacing_marker="SwanBar OTA transaction: replacing application"
restored_marker="SwanBar OTA outcome: previous version restored"
bounded() {
  python3 -c 'import subprocess, sys; sys.exit(subprocess.call(sys.argv[1:], timeout=25))' "$@"
}
cleanup() {
  if [ "${fixture_keychain:-}" ]; then security delete-keychain "$fixture_keychain" >/dev/null 2>&1 || true; fi
  if [ "${lease_holder_pid:-}" ]; then kill "$lease_holder_pid" 2>/dev/null || true; fi
  if [ "${download_server_pid:-}" ]; then kill "$download_server_pid" 2>/dev/null || true; fi
  if [ "${coordinator_pid:-}" ]; then sudo kill -KILL "$coordinator_pid" 2>/dev/null || true; fi
  bounded sudo -n launchctl bootout "system/$label.ota-recovery" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
test "$(stat -f %u /dev/console)" = "$(id -u)" || {
  echo "OTA lifecycle test requires the macOS runner's signed-in GUI session." >&2
  exit 1
}

# The production sources are copied into an isolated directory. The test pin
# only exists there and is never written to a distributed app or the checkout.
mkdir "$work/core" "$work/old" "$work/new"
cp Package.swift "$work/core/"
ditto SwanBar "$work/core/SwanBar"
ditto Helper "$work/core/Helper"
ditto SwanBarTests "$work/core/SwanBarTests"
ditto SwanBarPresentationTests "$work/core/SwanBarPresentationTests"
cat > "$work/key.swift" <<'SWIFT'
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
pin="$(xcrun swift "$work/key.swift" "$work/key")"
sed -E "s@private static let productionKeyBase64 = .*@private static let productionKeyBase64 = \"$pin\"@" \
  SwanBar/OTAReleaseTrust.swift > "$work/core/SwanBar/OTAReleaseTrust.swift"
swift build --package-path "$work/core" -c release --product SwanBarHelper
helper="$(swift build --package-path "$work/core" -c release --show-bin-path)/SwanBarHelper"
xcrun swiftc SwanBar/OTARelease.swift SwanBar/OTAArchive.swift SwanBar/OTAApplication.swift \
  "$work/core/SwanBar/OTAReleaseTrust.swift" tools/SignOTA.swift -o "$work/sign"
printf '%s\n' "End-to-end OTA CI fixture." > "$work/notes"

stage_app() {
  local output="$1" version="$2" build="$3" helper_path
  ditto "$source_app" "$output"
  if [ "${4:-}" = alternate ]; then
    for resource in engine-id engine.tar.gz engine.tar.gz.sha256 required-plugins check-engine.sh sbom.cdx.json; do
      cp "$alternate/$resource" "$output/Contents/Resources/Install/$resource"
    done
  fi
  helper_path="$output/Contents/Library/LaunchServices/$label.helper"
  install -m 755 "$helper" "$helper_path"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$output/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$output/Contents/Info.plist"
  codesign --force --sign - --identifier "$label.helper" --options runtime "$helper_path"
  codesign --force --sign - --options runtime "$output"
  codesign --verify --deep --strict "$output"
}
release() {
  local app="$1" version="$2" build="$3" request="$4" archive
  mkdir -m 700 "$request"
  archive="$work/SwanBar-$version-ota.zip"
  python3 tools/pack-ota.py "$app" "$archive"
  SWANBAR_OTA_SIGNING_KEY="$(cat "$work/key")" "$work/sign" \
    "$version" "$build" "$archive" "$request" "$work/notes"
  mv "$request/manifest.json" "$request/manifest"
  mv "$request/manifest.sig" "$request/signature"
  mv "$archive" "$request/archive"
  chmod 600 "$request/"*
}
baseline() { sudo sed -n '1p' /Library/SwanBar/config/installed-release; }
attempt() { sudo "$privileged" --ota-install "$1"; }
stop_fixture_app() {
  # The CI harness invokes the coordinator directly, so it owns the GUI instance
  # that the old application normally terminates after a successful update.
  pkill -TERM -x SwanBar || true
  for i in {1..40}; do
    if ! pgrep -x SwanBar >/dev/null; then return; fi
    sleep 0.25
  done
  echo "The fixture SwanBar process did not stop." >&2
  return 1
}

# The freshly bootstrapped helper can still hold the installation lock for
# its own startup work right after setup. A user cannot start an update in
# that moment; the CI request must not either.
await_install_lock_free() {
  install_lock=/var/run/io.github.abu-abbas.SwanBar.install.lock
  for i in {1..120}; do
    if ! sudo test -e "$install_lock"; then return; fi
    holder="$(sudo cat "$install_lock" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$holder" =~ ^[0-9]+$ ]] && ! sudo kill -0 "$holder" 2>/dev/null; then return; fi
    sleep 0.25
  done
  echo "The installation lock stayed held by: $(ps -o pid=,command= -p "$holder" 2>/dev/null || echo "$holder")" >&2
  return 1
}

# The pinned v1.2.2 helper briefly takes the same lock for its own idle exit
# and resolver work, and refuses an update that starts in that moment before
# changing anything. Only that refusal is retried, after checking nothing
# changed; any other result is returned for the scenario to judge.
legacy_busy="SwanBar OTA: SwanBar setup or a VPN operation is already in progress."
run_legacy_request() {
  request_dir="$1"
  for attempt_number in 1 2 3; do
    await_install_lock_free
    rm -f "$request_dir/legacy-result"
    open -n -a "$installed" --args "--ota-ci-request=$request_dir"
    for i in {1..240}; do
      if [ -s "$request_dir/legacy-result" ]; then break; fi
      sleep 0.5
    done
    if [ "$(cat "$request_dir/legacy-result" 2>/dev/null)" != "$legacy_busy" ]; then return 0; fi
    test "$(baseline)" = 100
    test ! -e "/Library/LaunchDaemons/$label.ota-recovery.plist"
    for i in {1..60}; do
      if ! pgrep -x SwanBar >/dev/null; then break; fi
      sleep 0.25
    done
    echo "The legacy helper was busy before the update started (attempt $attempt_number); nothing changed."
    sleep 2
  done
}

if [ "$scenario" = legacy ]; then
  legacy="$PWD/build/legacy-source"
  test "$(git -C "$legacy" rev-parse HEAD)" = cc69afabe3e8e66dbe7c2c6962a2a714f4ea46b8
  python3 ci/build-legacy-ota-fixture.py "$legacy" "$pin"
  # Build with the release runner's normal mode mask. The test's private
  # staging parent is still 0700, but the installed bundle must be readable.
  (umask 022; bash "$legacy/tools/build-app.sh" "$alternate" "$work/old" MARKETING_VERSION=1.2.2 CURRENT_PROJECT_VERSION=100)
  stage_app "$work/new/SwanBar.app" 1.2.3 101
  legacy_app="$work/old/SwanBar.app"
  new_app="$work/new/SwanBar.app"
  legacy_binary_hash="$(shasum -a 256 "$legacy_app/Contents/MacOS/SwanBar" | cut -d ' ' -f 1)"
  new_binary_hash="$(shasum -a 256 "$new_app/Contents/MacOS/SwanBar" | cut -d ' ' -f 1)"
  test "$legacy_binary_hash" != "$new_binary_hash"
  sudo /bin/bash "$legacy_app/Contents/Resources/Install/install.sh" "$legacy_app"
  test "$(baseline)" = 100
  cmp "$legacy_app/Contents/MacOS/SwanBar" "$app_bin"
  cmp "$legacy_app/Contents/Library/LaunchServices/$label.helper" "$privileged"
  mkdir "$work/legacy-failure"
  stage_app "$work/legacy-failure/SwanBar.app" 1.2.3 101
  printf '%s\n' 'import Darwin' 'exit(1)' > "$work/legacy-fail.swift"
  xcrun swiftc "$work/legacy-fail.swift" -o "$work/legacy-failure/SwanBar.app/Contents/MacOS/SwanBar"
  codesign --force --sign - --options runtime "$work/legacy-failure/SwanBar.app"
  release "$work/legacy-failure/SwanBar.app" 1.2.3 101 "$work/legacy-failed-request"
  run_legacy_request "$work/legacy-failed-request"
  if ! grep -E "did not confirm successful startup|launchctl asuser failed" "$work/legacy-failed-request/legacy-result"; then
    echo "Unexpected legacy failure result:" >&2
    cat "$work/legacy-failed-request/legacy-result" >&2 || true
    exit 1
  fi
  test "$(baseline)" = 100
  cmp "$legacy_app/Contents/MacOS/SwanBar" "$app_bin"
  cmp "$legacy_app/Contents/Library/LaunchServices/$label.helper" "$privileged"
  test "$(readlink "$engine_root/current")" = "versions/$alternate_id"
  test ! -e "/Library/LaunchDaemons/$label.ota-recovery.plist"
  for i in {1..60}; do
    if ! pgrep -x SwanBar >/dev/null; then break; fi
    sleep 0.25
  done
  ! pgrep -x SwanBar >/dev/null
  echo "The legacy coordinator restored the exact v1.2.2 app, helper and engine after failed startup."
  release "$new_app" 1.2.3 101 "$work/request"

  # The app drives the legacy installer and terminates itself after its call
  # returns. No CI signal stands in for the old Settings termination path.
  run_legacy_request "$work/request"
  if ! grep -Fx committed "$work/request/legacy-result"; then
    if [ -f "$work/request/legacy-result" ]; then cat "$work/request/legacy-result"; fi
    sudo /usr/bin/log show --last 3m --style compact \
      --predicate 'subsystem == "io.github.abu-abbas.SwanBar"' || true
    exit 1
  fi
  predecessor="$(cat "$work/request/legacy-pid")"
  for i in {1..60}; do
    running="$(pgrep -x SwanBar || true)"
    if [[ "$running" =~ ^[0-9]+$ ]] && [ "$running" != "$predecessor" ] &&
       lsof -a -p "$running" -Fn | grep -F 'io.github.abu-abbas.SwanBar.gui.lock' >/dev/null; then break; fi
    sleep 0.25
  done
  [[ "$running" =~ ^[0-9]+$ ]]
  test "$running" != "$predecessor"
  lsof -a -p "$running" -Fn | grep -F 'io.github.abu-abbas.SwanBar.gui.lock' >/dev/null
  open -n -a "$installed"
  sleep 1
  for i in {1..60}; do
    if [ "$(pgrep -x SwanBar || true)" = "$running" ]; then break; fi
    sleep 0.25
  done
  test "$(pgrep -x SwanBar)" = "$running"
  test "$(baseline)" = 101
  cmp "$new_app/Contents/MacOS/SwanBar" "$app_bin"
  cmp "$new_app/Contents/Library/LaunchServices/$label.helper" "$privileged"
  test "$(readlink "$engine_root/current")" = "versions/$original_id"
  codesign --verify --deep --strict "$installed"
  test ! -e "/Library/LaunchDaemons/$label.ota-recovery.plist"
  "$app_bin" --engine-status
  "$app_bin" --helper-self-test
  stop_fixture_app
  echo "The v1.2.2 source fixture installed v1.2.3, exited through its app path, and left one successor."
  exit 0
fi

# Use a distinct, valid icon representation for the predecessor and the failed
# candidates so restoration cannot pass merely because fixture assets matched.
fixture_icon="$work/alternate.icns"
mkdir "$work/alternate.iconset"
for rendition in SwanBar/Assets.xcassets/AppIcon.appiconset/dark_icon_*.png; do
  filename="${rendition##*/}"
  cp "$rendition" "$work/alternate.iconset/${filename#dark_}"
done
iconutil -c icns "$work/alternate.iconset" -o "$fixture_icon"
replace_fixture_icon() {
  local bundle="$1"
  cp "$fixture_icon" "$bundle/Contents/Resources/AppIcon.icns"
  codesign --force --sign - --options runtime "$bundle"
  codesign --verify --deep --strict "$bundle"
}
stage_app "$work/old/SwanBar.app" 1.0.0 100 alternate
replace_fixture_icon "$work/old/SwanBar.app"
stage_app "$work/new/SwanBar.app" 1.0.1 101
icon_path=Contents/Resources/AppIcon.icns
if cmp -s "$work/old/SwanBar.app/$icon_path" "$work/new/SwanBar.app/$icon_path"; then
  echo "OTA icon fixtures must differ" >&2
  exit 1
fi
release "$work/new/SwanBar.app" 1.0.1 101 "$work/request"
sudo /bin/bash "$work/old/SwanBar.app/Contents/Resources/Install/install.sh" "$work/old/SwanBar.app"
test "$(baseline)" = 100
test "$(readlink "$engine_root/current")" = "versions/$alternate_id"
sudo test -x "$engine_root/versions/$alternate_id/libexec/ipsec/charon"

sudo launchctl kickstart "system/$label.charon"
for i in {1..20}; do
  if sudo launchctl print "system/$label.charon" | grep -q 'pid ='; then break; fi
  sleep 0.5
done
if attempt "$work/request" > "$work/active" 2>&1; then exit 1; fi
grep -F "Disconnect the VPN" "$work/active"
if grep -F "$replacing_marker" "$work/active"; then exit 1; fi
sudo launchctl kill SIGTERM "system/$label.charon"
for i in {1..40}; do
  if ! sudo launchctl print "system/$label.charon" | grep -q 'pid ='; then break; fi
  sleep 0.5
done

cp -p "$work/request/archive" "$work/original"
printf x >> "$work/request/archive"
if attempt "$work/request" > "$work/tampered" 2>&1; then exit 1; fi
grep -F "artifactSizeMismatch" "$work/tampered"
# The app reports "nothing changed" only when replacement never began.
if grep -F "$replacing_marker" "$work/tampered"; then exit 1; fi
test "$(baseline)" = 100
mv "$work/original" "$work/request/archive"

# Stream the actual signed candidate through the production downloader before
# the successful privileged install. Tampering above still exercises root verification.
mkdir "$work/served"
mv "$work/request/archive" "$work/served/update.zip"
python3 ci/ota-http-fixture.py "$work/served" "$work/download-port" > "$work/download-server.log" 2>&1 &
download_server_pid=$!
for i in {1..50}; do
  if [ -s "$work/download-port" ]; then break; fi
  sleep 0.1
done
xcrun swiftc SwanBar/OTARelease.swift SwanBar/OTAArchive.swift SwanBar/OTAApplication.swift SwanBar/OTADownload.swift \
  "$work/core/SwanBar/OTAReleaseTrust.swift" ci/OTAFixtureDownload.swift -o "$work/download-fixture"
"$work/download-fixture" "http://127.0.0.1:$(cat "$work/download-port")/update.zip" "$work/request"
kill "$download_server_pid"
download_server_pid=
profile_directory="$HOME/Library/Application Support/SwanBar"
mkdir -p "$profile_directory"
cat > "$work/profiles.json" <<'JSON'
{"profiles":[{"id":"ota-fixture","displayName":"OTA fixture","connectionName":"swanbar-fixture","gateway":"192.0.2.1","xauthUsername":"fixture"}],"activeProfileID":"ota-fixture"}
JSON
cp "$work/profiles.json" "$profile_directory/profiles.json"
# An isolated Keychain covers data preservation across actual replacement
# and rollback. The updated app's login-Keychain ACL remains physical UAT.
fixture_keychain="$work/ota-test.keychain"
security create-keychain -p ota-fixture-only "$fixture_keychain"
security unlock-keychain -p ota-fixture-only "$fixture_keychain"
for kind in psk xauth-password; do
  security add-generic-password -s com.swanbar.vpn -a "ota-fixture.$kind" \
    -w "test-only-$kind" -T /usr/bin/security "$fixture_keychain"
done
assert_user_data() {
  cmp "$work/profiles.json" "$profile_directory/profiles.json"
  for kind in psk xauth-password; do
    test "$(security find-generic-password -s com.swanbar.vpn -a "ota-fixture.$kind" \
      -w "$fixture_keychain")" = "test-only-$kind"
  done
}
await_only_app() {
  local expected="$1" actual=""
  for i in {1..40}; do
    actual="$(pgrep -x SwanBar || true)"
    if [ "$actual" = "$expected" ]; then return 0; fi
    sleep 0.25
  done
  echo "Expected only SwanBar PID $expected; observed: $actual" >&2
  sudo /usr/bin/log show --last 2m --style compact \
    --predicate 'subsystem == "io.github.abu-abbas.SwanBar" AND category == "OTAStartup"' || true
  return 1
}
# Start the real predecessor before replacement and verify a repeated launch
# does not create a second lasting GUI process.
open -a "$installed"
for i in {1..40}; do
  predecessor_pid="$(pgrep -x SwanBar || true)"
  if [[ "$predecessor_pid" =~ ^[0-9]+$ ]]; then break; fi
  sleep 0.25
done
[[ "$predecessor_pid" =~ ^[0-9]+$ ]]
sleep 1
open -n -a "$installed"
sleep 1
await_only_app "$predecessor_pid"
ps -o rss= -p "$predecessor_pid" | awk '{print "Predecessor app RSS (KiB): " $1}'
if ! attempt "$work/request"; then
  stat -f '%Sp %N' "$installed" "$installed/Contents/MacOS" "$app_bin"
  sudo /usr/bin/log show --last 3m --style compact \
    --predicate 'subsystem == "io.github.abu-abbas.SwanBar" AND category == "OTAStartup"' || true
  exit 1
fi
# The coordinator installs the authenticated candidate without quarantine,
# so Gatekeeper does not ask the user to approve a build that root verified.
assert_no_quarantine() {
  if xattr -rl "$installed" | grep -F com.apple.quarantine; then
    echo "The OTA-installed application carries quarantine." >&2
    return 1
  fi
}
assert_no_quarantine
# The successor must have acknowledged while the predecessor was alive.
kill -0 "$predecessor_pid"
# In production the predecessor terminates when its install call returns.
kill -TERM "$predecessor_pid"
for i in {1..60}; do
  successor_pid="$(pgrep -x SwanBar || true)"
  if [[ "$successor_pid" =~ ^[0-9]+$ ]] && [ "$successor_pid" != "$predecessor_pid" ]; then break; fi
  sleep 0.25
done
[[ "$successor_pid" =~ ^[0-9]+$ ]]
test "$successor_pid" != "$predecessor_pid"
open -n -a "$installed"
sleep 1
await_only_app "$successor_pid"
ps -o rss= -p "$successor_pid" | awk '{print "Successor app RSS (KiB): " $1}'
assert_user_data
test "$(baseline)" = 101
cmp "$installed/$icon_path" "$work/new/SwanBar.app/$icon_path"
test "$(readlink "$engine_root/current")" = "versions/$original_id"
sudo test ! -e "$engine_root/versions/$alternate_id"
expected_engine_directory="$(stat -f '%d:%i' "$engine_root/versions/$original_id")"
expected_engine="$(shasum -a 256 "$engine_root/current/libexec/ipsec/charon" | awk '{print $1}')"
assert_restored_engine() {
  assert_user_data
  cmp "$installed/$icon_path" "$work/new/SwanBar.app/$icon_path"
  codesign --verify --deep --strict "$installed"
  test "$(stat -f '%d:%i' "$engine_root/versions/$original_id")" = "$expected_engine_directory"
  test "$(readlink "$engine_root/current")" = "versions/$original_id"
  test "$(shasum -a 256 "$engine_root/current/libexec/ipsec/charon" | awk '{print $1}')" = "$expected_engine"
  test "$(cat "$engine_root/current/share/engine-id")" = "$original_id"
  sudo test ! -e "$engine_root/versions/$alternate_id"
  sudo plutil -extract acceptedBuild raw -o - "$journal" | grep -Fx 101
  echo "Verified the exact preceding engine and accepted build floor."
}
test ! -e "/Library/LaunchDaemons/$label.ota-recovery.plist"
stop_fixture_app
sudo plutil -extract acceptedBuild raw -o - "$journal" | grep -Fx 101
"$app_bin" --engine-status

test_startup() {
  printf '%s\n' 'import Darwin' 'exit(1)' > "$work/fail.swift"
  # Detect inconsistency using the actual installed application and root-owned
  # identity record, then restore the fixture before any installation request.
  trusted="/Library/SwanBar/config/trusted-client"
  sudo cp -p "$trusted" "$work/trusted-original"
  printf '%040d\n' 0 | sudo tee "$trusted" >/dev/null
  mismatch_result=0
  "$app_bin" --engine-status > "$work/trusted-mismatch" 2>&1 || mismatch_result=$?
  sudo cp -p "$work/trusted-original" "$trusted"
  test "$mismatch_result" = 1
  grep -F "helper was set up for another build" "$work/trusted-mismatch"

  # Swap whole inodes. Writing into a previously mapped signed executable
  # invalidates the original vnode's code-signing state on macOS.
  sudo install -o root -g wheel -m 755 "$source_app/Contents/Library/LaunchServices/$label.helper" "$privileged.mismatch-fixture"
  sudo mv "$privileged" "$privileged.original-fixture"
  sudo mv "$privileged.mismatch-fixture" "$privileged"
  mismatch_result=0
  "$app_bin" --engine-status > "$work/helper-mismatch" 2>&1 || mismatch_result=$?
  sudo mv -f "$privileged.original-fixture" "$privileged"
  test "$mismatch_result" = 1
  grep -F "different helper" "$work/helper-mismatch"

  # The helper can be registered in launchd without answering XPC. A signed
  # candidate with that behavior must never be considered healthy.
  mkdir "$work/bad-helper"
  stage_app "$work/bad-helper/SwanBar.app" 1.0.5 105 alternate
  faulty_helper="$work/bad-helper/SwanBar.app/Contents/Library/LaunchServices/$label.helper"
  xcrun swiftc "$work/fail.swift" -o "$faulty_helper"
  codesign --force --sign - --identifier "$label.helper" --options runtime "$faulty_helper"
  codesign --force --sign - --options runtime "$work/bad-helper/SwanBar.app"
  release "$work/bad-helper/SwanBar.app" 1.0.5 105 "$work/helper-request"
  stop_fixture_app
  if attempt "$work/helper-request" > "$work/failed-helper" 2>&1; then exit 1; fi
  cat "$work/failed-helper"
  grep -F "did not confirm successful startup and engine health" "$work/failed-helper"
  test "$(baseline)" = 101
  assert_restored_engine
  sudo plutil -extract acceptedBuild raw -o - "$journal" | grep -Fx 101
  "$app_bin" --helper-self-test

  # The installer must roll back even before relaunch when the authenticated
  # candidate engine fails its required-plugin check.
  mkdir "$work/bad-engine"
  stage_app "$work/bad-engine/SwanBar.app" 1.0.3 103 alternate
  printf '\nota-ci-missing-plugin\n' >> "$work/bad-engine/SwanBar.app/Contents/Resources/Install/required-plugins"
  codesign --force --sign - --options runtime "$work/bad-engine/SwanBar.app"
  release "$work/bad-engine/SwanBar.app" 1.0.3 103 "$work/engine-request"
  if attempt "$work/engine-request" > "$work/failed-engine" 2>&1; then exit 1; fi
  grep -F "charon didn't load the ota-ci-missing-plugin plugin" "$work/failed-engine"
  grep -F "$replacing_marker" "$work/failed-engine"
  grep -F "$restored_marker" "$work/failed-engine"
  test "$(baseline)" = 101
  assert_restored_engine
  "$app_bin" --helper-self-test

  # An authentic bundle whose executable exits immediately must time out and
  # restore the previous working app, helper, engine and baseline.
  mkdir "$work/broken"
  stage_app "$work/broken/SwanBar.app" 1.0.2 102 alternate
  xcrun swiftc "$work/fail.swift" -o "$work/broken/SwanBar.app/Contents/MacOS/SwanBar"
  codesign --force --sign - --options runtime "$work/broken/SwanBar.app"
  replace_fixture_icon "$work/broken/SwanBar.app"
  release "$work/broken/SwanBar.app" 1.0.2 102 "$work/bad-request"
  # A real predecessor process connects to the helper before the update and
  # keeps running from its replaced bundle. After rollback it must reconnect
  # itself, as the app does, without a restart, setup or credentials.
  mkfifo "$work/recovery-gate"
  "$app_bin" --post-update-recovery < "$work/recovery-gate" > "$work/recovery-check" 2>&1 &
  recovery_check=$!
  exec 7> "$work/recovery-gate"
  for i in {1..80}; do
    if grep -Fxq connected "$work/recovery-check"; then break; fi
    kill -0 "$recovery_check" 2>/dev/null || break
    sleep 0.25
  done
  if ! grep -Fxq connected "$work/recovery-check"; then cat "$work/recovery-check"; exit 1; fi
  if attempt "$work/bad-request" > "$work/failed-startup" 2>&1; then exit 1; fi
  cat "$work/failed-startup"
  grep -E "launchctl asuser failed|did not confirm successful startup" "$work/failed-startup"
  grep -F "$restored_marker" "$work/failed-startup"
  exec 7>&-
  recovery_result=0
  wait "$recovery_check" || recovery_result=$?
  cat "$work/recovery-check"
  if [ "$recovery_result" != 0 ]; then
    sudo /usr/bin/log show --last 3m --style compact \
      --predicate 'subsystem == "io.github.abu-abbas.SwanBar"' || true
    exit 1
  fi
  grep -E '^recovery: recovered\(attempt: [0-9]+\)$' "$work/recovery-check"
  echo "The predecessor process reconnected to the helper after rollback without a restart."
  test "$(baseline)" = 101
  assert_restored_engine
  sudo plutil -extract acceptedBuild raw -o - "$journal" | grep -Fx 101
  "$app_bin" --helper-self-test
  # An independent second verified update must come up with matching engine
  # and helper without running standalone setup.
  mkdir "$work/second"
  stage_app "$work/second/SwanBar.app" 1.0.6 106 alternate
  release "$work/second/SwanBar.app" 1.0.6 106 "$work/second-request"
  # LaunchServices may retain the replaced bundle's URL after recovery.
  # Confirm the executable exists and retry only stale-path/busy errors,
  # as the production coordinator does for an authenticated bundle.
  for launch_attempt in 1 2 3 4 5; do
    test -x "$app_bin"
    codesign --verify --deep --strict "$installed"
    if open -n -a "$installed" >"$work/second-launch" 2>&1; then break; fi
    cat "$work/second-launch" >&2
    if [ "$launch_attempt" -eq 5 ] ||
       ! grep -Eq 'NSPOSIXErrorDomain Code=(2|16) ' "$work/second-launch"; then exit 1; fi
    sleep "$launch_attempt"
  done
  for i in {1..40}; do
    crashing_pid="$(pgrep -x SwanBar || true)"
    if [[ "$crashing_pid" =~ ^[0-9]+$ ]]; then break; fi
    sleep 0.25
  done
  [[ "$crashing_pid" =~ ^[0-9]+$ ]]
  attempt "$work/second-request" >"$work/second-install" 2>&1 &
  second_installer=$!
  for i in {1..150}; do
    if [ -e "/Library/LaunchDaemons/$label.ota-recovery.plist" ]; then break; fi
    kill -0 "$second_installer" 2>/dev/null || break
    sleep 0.2
  done
  test -e "/Library/LaunchDaemons/$label.ota-recovery.plist"
  kill -KILL "$crashing_pid"
  if ! wait "$second_installer"; then cat "$work/second-install"; exit 1; fi
  test "$(baseline)" = 106
  assert_user_data
  test ! -e "/Library/LaunchDaemons/$label.ota-recovery.plist"
  test -z "$(sudo find /Library/SwanBar/updates -mindepth 1 -maxdepth 1 -type d -name 'ota-*' -print)"
  test "$(readlink "$engine_root/current")" = "versions/$alternate_id"
  "$app_bin" --engine-status
  "$app_bin" --helper-self-test
  stop_fixture_app

}

test_recovery() {
  mkdir "$work/interruption"
  stage_app "$work/interruption/SwanBar.app" 1.0.4 104 alternate
  printf '%s\n' 'import AppKit' 'NSApplication.shared.run()' > "$work/interruption.swift"
  xcrun swiftc "$work/interruption.swift" -o "$work/interruption/SwanBar.app/Contents/MacOS/SwanBar"
  codesign --force --sign - --options runtime "$work/interruption/SwanBar.app"
  replace_fixture_icon "$work/interruption/SwanBar.app"
  release "$work/interruption/SwanBar.app" 1.0.4 104 "$work/interruption-request"

  pending_phase() { sudo plutil -extract pending.phase raw -o - "$journal" 2>/dev/null || true; }
  await_phase() {
    for i in {1..200}; do
      if [ "$(pending_phase)" = "$1" ]; then return; fi
      sleep 0.25
    done
    echo "Timed out waiting for transaction phase $1" >&2
    sudo plutil -p "$journal" || true
    return 1
  }
  await_restoration() {
    for i in {1..200}; do
      if [ -z "$(pending_phase)" ] && [ "$(baseline)" = 101 ] && \
         [ ! -e "/Library/LaunchDaemons/$label.ota-recovery.plist" ]; then return; fi
      sleep 0.25
    done
    echo "Interrupted OTA was not restored" >&2
    sudo launchctl print "system/$label.ota-recovery" 2>/dev/null || true
    local id
    id="$(sudo plutil -extract pending.id raw -o - "$journal" 2>/dev/null || true)"
    if [[ "$id" =~ ^[0-9A-F-]{36}$ ]]; then
      sudo cat "/Library/SwanBar/updates/ota-$id/recovery.log" 2>/dev/null || true
    fi
    return 1
  }

  # Drive an actual replacement and kill the root coordinator while the app
  # has not acknowledged startup. Its independent launchd watchdog must restore.
  terminate_coordinator() {
    bounded sudo -n kill -KILL "$coordinator_pid"
    coordinator_pid=""
    # Do not wait indefinitely for a sudo monitor or its inherited pipes.
    for i in {1..40}; do
      if ! kill -0 "$launch_pid" 2>/dev/null; then return; fi
      sleep 0.25
    done
    echo "The sudo monitor did not exit after the coordinator was killed." >&2
    return 1
  }
  start_interruption() {
    coordinator_pid=""
    rm -f "$work/pid"
    sudo /bin/bash -c 'echo "$$" > "$1"; exec "$2" --ota-install "$3"' _ \
      "$work/pid" "$privileged" "$work/interruption-request" > "$work/interrupted" 2>&1 &
    launch_pid=$!
    local id=""
    for i in {1..150}; do
      id="$(sudo plutil -extract pending.id raw -o - "$journal" 2>/dev/null || true)"
      if [[ "$id" =~ ^[0-9A-F-]{36}$ ]] &&
         sudo test -f "/Library/SwanBar/updates/ota-$id/rollback-record" &&
         [ "$(readlink "$engine_root/current")" = "versions/$alternate_id" ]; then
        coordinator_pid="$(sudo cat "$work/pid")"
        sudo test -x "$engine_root/versions/$original_id/libexec/ipsec/charon"
        echo "Durable rollback record and predecessor engine visible for $id"
        break
      fi
      if ! kill -0 "$launch_pid" 2>/dev/null; then break; fi
      sleep 0.2
    done
    if ! [ "${coordinator_pid:-}" ] || ! sudo kill -0 "$coordinator_pid"; then
      cat "$work/interrupted"
      echo "The OTA installer did not persist its recovery record." >&2
      return 1
    fi
    # The installer owns the shared lock and may still be replacing files.
    # Kill its coordinator without stopping sudo or its job-control monitor.
    case "$(pending_phase)" in replacing|awaitingHealth) ;; *) return 1 ;; esac
    # An ordinary launch of the production executable during replacement must
    # exit without opening a status item or touching VPN state.
    for i in 1 2; do bounded "$source_app/Contents/MacOS/SwanBar"; done
    if bounded sudo -n "$privileged" --ota-install "$work/interruption-request" > "$work/concurrent-refused" 2>&1; then
      echo "A second OTA coordinator entered the pending transaction." >&2
      return 1
    fi
    grep -F "Another OTA installation or recovery is already running" "$work/concurrent-refused"
    if bounded sudo -n /bin/bash "$work/old/SwanBar.app/Contents/Resources/Install/uninstall.sh" > "$work/uninstall-refused" 2>&1; then
      echo "Uninstall removed a pending OTA transaction." >&2
      return 1
    fi
    grep -E "awaiting verification or recovery|setup or a VPN operation is already running" "$work/uninstall-refused"
  }
  start_interruption
  terminate_coordinator
  await_restoration
  assert_restored_engine
  stop_fixture_app
  echo "The independent watchdog restored an interrupted update."

  # Unload the watchdog while the coordinator is alive, then start a new
  # launchd instance from the persistent descriptor. This exercises the same
  # startup entry point used after boot. Inject a rollback bootstrap failure
  # and prove that a further retry can retain and then recover the same backup.
  start_interruption
  recovery_job="/Library/LaunchDaemons/$label.ota-recovery.plist"
  recovery_id="$(sudo plutil -extract pending.id raw -o - "$journal")"
  backup="/Library/SwanBar/updates/ota-$recovery_id/backup"
  charon_plist="$label.charon.plist"
  bounded sudo -n launchctl bootout "system/$label.ota-recovery"
  terminate_coordinator
  # A killed process may leave a stale shlock pathname. Acquire the
  # lock with the same primitive so the fixture never races the installer.
  lock="/var/run/$label.install.lock"
  acquired=false
  for i in {1..120}; do
    if sudo shlock -f "$lock" -p "$$"; then acquired=true; break; fi
    sleep 0.25
  done
  if [ "$acquired" != true ]; then
    echo "Installer still owns the lock after coordinator termination." >&2
    cat "$work/interrupted"
    return 1
  fi
  sudo cp -p "$backup/$charon_plist" "$work/prior-charon.plist"
  printf 'bad plist fixture\n' | sudo tee "$backup/$charon_plist" >/dev/null
  sudo rm -f "$lock"
  echo "Reboot fixture restarting watchdog with an invalid backup plist."
  bounded sudo -n launchctl bootstrap system "$recovery_job"
  await_phase recovering
  for i in {1..100}; do
    if sudo launchctl print "system/$label.ota-recovery" | grep -Fq 'last exit code = 1'; then break; fi
    sleep 0.25
  done
  sudo cat "/Library/SwanBar/updates/ota-$recovery_id/recovery.log"
  sudo launchctl print "system/$label.ota-recovery" | grep -F 'last exit code = 1'
  test "$(pending_phase)" = recovering
  sudo test -d "$backup/previous.app"
  sudo cp -p "$work/prior-charon.plist" "$backup/$charon_plist"
  bounded sudo -n launchctl bootout "system/$label.ota-recovery"
  bounded sudo -n launchctl bootstrap system "$recovery_job"
  await_restoration
  assert_restored_engine
  stop_fixture_app
  "$app_bin" --helper-self-test
  echo "OTA launchd recovery kept backups on failure and completed on retry."

  # Restart after bootout succeeded but before either the assets or journal
  # were removed. The regular helper must finish the durable terminal state.
  cleanup_id="$(uuidgen)"
  cleanup_dir="/Library/SwanBar/updates/ota-$cleanup_id"
  sudo install -d -m 700 "$cleanup_dir"
  sudo touch "$cleanup_dir/retained-backup"
  # Simulate interruption after a previous rename, with another obsolete
  # version still in the live versions directory.
  sudo install -d -m 700 "$cleanup_dir/retired-engines/previously-retired"
  sudo install -d -m 755 "$engine_root/versions/$alternate_id"
  sudo touch "$engine_root/versions/$alternate_id/still-obsolete"
  sudo /bin/bash -c '
    /usr/libexec/PlistBuddy -c "Add :pending dict" "$1"
    /usr/libexec/PlistBuddy -c "Add :pending:id string $2" "$1"
    /usr/libexec/PlistBuddy -c "Add :pending:build integer 101" "$1"
    /usr/libexec/PlistBuddy -c "Add :pending:phase string committedCleanup" "$1"
  ' _ "$journal" "$cleanup_id"
  sudo chmod 600 "$journal"
  sudo test -f "$cleanup_dir/retained-backup"
  bounded sudo -n launchctl kickstart -k "system/$label.helper"
  await_restoration
  assert_restored_engine
  sudo test ! -e "$cleanup_dir"
  sudo plutil -extract acceptedBuild raw -o - "$journal" | grep -Fx 101
  echo "The normal helper resumed committed engine pruning after confirmed deregistration."
}

# Simulated Gatekeeper: macOS refusing the coordinated launch is modelled by
# holding the successor's handover lease, so the app started with the
# transaction argument exits without confirming, as a blocked launch would.
# The real predecessor GUI stays alive throughout, as in production.
# Physical Gatekeeper assessment is covered by docs/ota-gatekeeper-uat.md.
test_gatekeeper() {
  pending_phase() { sudo plutil -extract pending.phase raw -o - "$journal" 2>/dev/null || true; }
  lease_dir="$(getconf DARWIN_USER_TEMP_DIR)"
  hold_handover_lease() {
    rm -f "$work/lease-held"
    python3 -c '
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").write("held\n")
time.sleep(600)
' "${lease_dir%/}/io.github.abu-abbas.SwanBar.handover.lock" "$work/lease-held" &
    lease_holder_pid=$!
    for i in {1..40}; do
      if [ -s "$work/lease-held" ]; then return; fi
      sleep 0.25
    done
    return 1
  }
  release_handover_lease() {
    kill "$lease_holder_pid"
    wait "$lease_holder_pid" 2>/dev/null || true
    lease_holder_pid=
  }
  open -a "$installed"
  for i in {1..60}; do
    predecessor_pid="$(pgrep -x SwanBar || true)"
    if [[ "$predecessor_pid" =~ ^[0-9]+$ ]] &&
       lsof -a -p "$predecessor_pid" -Fn | grep -F 'io.github.abu-abbas.SwanBar.gui.lock' >/dev/null; then break; fi
    sleep 0.25
  done
  [[ "$predecessor_pid" =~ ^[0-9]+$ ]]

  # Late approval: the launch stays blocked for the whole window. The update
  # rolls back, and opening SwanBar afterwards must not install anything.
  mkdir "$work/late"
  # Like the other failed candidates, carry the alternate engine so the
  # check below proves the exact preceding engine directory came back.
  stage_app "$work/late/SwanBar.app" 1.0.7 107 alternate
  release "$work/late/SwanBar.app" 1.0.7 107 "$work/late-request"
  hold_handover_lease
  if attempt "$work/late-request" > "$work/late-install" 2>&1; then
    echo "The update committed without startup confirmation." >&2
    exit 1
  fi
  cat "$work/late-install"
  grep -F "did not confirm successful startup" "$work/late-install"
  grep -F "$replacing_marker" "$work/late-install"
  grep -F "$restored_marker" "$work/late-install"
  release_handover_lease
  open -a "$installed"
  sleep 2
  await_only_app "$predecessor_pid"
  test "$(baseline)" = 101
  # The regular helper finishes restored cleanup after the watchdog exits.
  for i in {1..200}; do
    if [ -z "$(pending_phase)" ] && [ ! -e "/Library/LaunchDaemons/$label.ota-recovery.plist" ]; then break; fi
    sleep 0.25
  done
  if [ -n "$(pending_phase)" ] || [ -e "/Library/LaunchDaemons/$label.ota-recovery.plist" ]; then
    echo "Late-approval rollback did not finish: phase '$(pending_phase)'" >&2
    exit 1
  fi
  assert_restored_engine
  assert_no_quarantine
  echo "A launch approved after the window left the restored version and its process in place."

  # Blocked coordinated launch inside the window, then the user opens
  # SwanBar from Applications while the predecessor is still running.
  mkdir "$work/gatekeeper"
  stage_app "$work/gatekeeper/SwanBar.app" 1.0.8 108
  release "$work/gatekeeper/SwanBar.app" 1.0.8 108 "$work/gatekeeper-request"
  hold_handover_lease
  attempt "$work/gatekeeper-request" > "$work/gatekeeper-install" 2>&1 &
  gatekeeper_installer=$!
  for i in {1..150}; do
    if [ "$(pending_phase)" = awaitingHealth ]; then break; fi
    kill -0 "$gatekeeper_installer" 2>/dev/null || break
    sleep 0.2
  done
  if [ "$(pending_phase)" != awaitingHealth ]; then cat "$work/gatekeeper-install"; exit 1; fi
  assert_no_quarantine
  # The coordinated launch could not take its turn; only the predecessor runs.
  for i in {1..60}; do
    if [ "$(pgrep -x SwanBar || true)" = "$predecessor_pid" ]; then break; fi
    sleep 0.25
  done
  test "$(pgrep -x SwanBar)" = "$predecessor_pid"
  test "$(pending_phase)" = awaitingHealth
  # A launch of another build outside Applications must not confirm.
  bounded "$work/old/SwanBar.app/Contents/MacOS/SwanBar" || true
  test "$(pending_phase)" = awaitingHealth
  release_handover_lease
  # LaunchServices may start the new bundle or reopen the running
  # predecessor, which then starts the installed build. Either must confirm.
  open -a "$installed"
  if ! wait "$gatekeeper_installer"; then
    cat "$work/gatekeeper-install"
    sudo /usr/bin/log show --last 3m --style compact \
      --predicate 'subsystem == "io.github.abu-abbas.SwanBar"' || true
    exit 1
  fi
  test "$(baseline)" = 108
  test -z "$(pending_phase)"
  test ! -e "/Library/LaunchDaemons/$label.ota-recovery.plist"
  # In production the predecessor terminates when its install call returns.
  kill -0 "$predecessor_pid"
  kill -TERM "$predecessor_pid"
  for i in {1..80}; do
    confirmed_pid="$(pgrep -x SwanBar || true)"
    if [[ "$confirmed_pid" =~ ^[0-9]+$ ]] && [ "$confirmed_pid" != "$predecessor_pid" ] &&
       lsof -a -p "$confirmed_pid" -Fn | grep -F 'io.github.abu-abbas.SwanBar.gui.lock' >/dev/null; then break; fi
    sleep 0.25
  done
  [[ "$confirmed_pid" =~ ^[0-9]+$ ]]
  test "$confirmed_pid" != "$predecessor_pid"
  open -n -a "$installed"
  sleep 1
  await_only_app "$confirmed_pid"
  cmp "$work/gatekeeper/SwanBar.app/Contents/MacOS/SwanBar" "$app_bin"
  assert_no_quarantine
  assert_user_data
  "$app_bin" --engine-status
  "$app_bin" --helper-self-test
  stop_fixture_app
  echo "A blocked coordinated launch was confirmed by opening SwanBar from Applications with the predecessor running."
}

case "$scenario" in
  startup) test_startup ;;
  recovery) test_recovery ;;
  gatekeeper) test_gatekeeper ;;
esac
