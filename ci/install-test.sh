#!/bin/bash
# Installs a built SwanBar.app the way the app's setup does, and checks the result.
#
#   ci/install-test.sh clean   <SwanBar.app>   on a Mac with Homebrew hidden away
#   ci/install-test.sh upgrade <SwanBar.app>   over the state an older SwanBar left with
#                                              Homebrew's strongSwan
#   ci/install-test.sh quarantine <SwanBar.app> from a quarantined bundle and release DMG
#
# CI only: it changes /Library, /Applications, /etc/resolver and (clean) moves /opt/homebrew.
set -euo pipefail
mode="${1:?usage: install-test.sh clean|upgrade|quarantine <SwanBar.app>}"
app_src="$(cd "${2:?usage: install-test.sh clean|upgrade <SwanBar.app>}" && pwd)"
label=io.github.abu-abbas.SwanBar
root=/Library/SwanBar
app=/Applications/SwanBar.app
bin="$app/Contents/MacOS/SwanBar"
marker='# managed by SwanBar'
failures=0
check() { # description command...
  local description="$1"; shift
  if "$@"; then echo "ok: $description"; else echo "::error::$description"; failures=$((failures + 1)); fi
}
job_pid() { sudo launchctl print "system/$1" 2>/dev/null | sed -n 's/^[[:space:]]*pid = \([0-9]*\)$/\1/p' | head -n 1 || true; }

# Like EngineSetup.install: copy into a root-only folder, check the signature, run from there.
install_app() { # [--allow-disconnect]
  local t status=0
  t="$(sudo mktemp -d /private/var/tmp/swanbar-install.XXXXXX)" || return 1
  sudo ditto "$app_src" "$t/SwanBar.app" || return 1
  sudo chown -R root:wheel "$t/SwanBar.app" || return 1
  sudo codesign --verify --deep --strict "$t/SwanBar.app" || return 1
  sudo /bin/bash "$t/SwanBar.app/Contents/Resources/Install/install.sh" "$@" "$t/SwanBar.app" || status=$?
  sudo rm -rf "$t"
  return "$status"
}

has_quarantine() { xattr -ps com.apple.quarantine "$1" >/dev/null 2>&1; }

privileged_quarantine_clear() {
  local path attrs
  for path in "/Library/PrivilegedHelperTools/$label.helper" \
              "/Library/LaunchDaemons/$label.helper.plist" "/Library/LaunchDaemons/$label.charon.plist"; do
    attrs="$(sudo xattr -s "$path")" || return 1
    if grep -Fxq com.apple.quarantine <<< "$attrs"; then return 1; fi
  done
  attrs="$(sudo xattr -rs "$root/engine/versions")" || return 1
  ! grep -Eq '(^|: )com\.apple\.quarantine$' <<< "$attrs"
}

verify_installed() {
  local id
  id="$(cat "$app_src/Contents/Resources/Install/engine-id")"
  check "engine $id is current" test "$(readlink "$root/engine/current")" = "versions/$id"
  check "helper job loaded" sudo launchctl print "system/$label.helper"
  check "charon job loaded" sudo launchctl print "system/$label.charon"
  check "privileged copies and engine dependencies have no quarantine" privileged_quarantine_clear
  local wrong
  # state/ is checked as root-only below; the VICI socket in it is group-writable.
  wrong="$(sudo find "$root" "/Library/PrivilegedHelperTools/$label.helper" "/Library/LaunchDaemons/$label.helper.plist" \
    "/Library/LaunchDaemons/$label.charon.plist" "$app" \
    \( -path "$root/state/*" -prune \) -o \( ! -user root -o ! -group wheel -o -perm -g+w -o -perm -o+w -o -perm -u+s -o -perm -g+s \) -print | head -n 5)"
  check "everything privileged is root:wheel, not group/other-writable, no setuid ($wrong)" test -z "$wrong"
  check "no ACLs" bash -c "! sudo ls -leRA '$root' | grep -qE '^ [0-9]+: '"
  check "state is root-only" test "$(sudo stat -f '%Lp' "$root/state")" = 700
  check "updates is root-only" test "$(sudo stat -f '%Lp' "$root/updates")" = 700
  check "engine doesn't depend on Homebrew or /usr/local" \
    sudo bash "$app/Contents/Resources/Install/check-engine.sh" "$root/engine/versions/$id" "$root/engine/versions/$id"
  check "charon isn't left running after install" test -z "$(job_pid "$label.charon")"
  check "engine status" "$bin" --engine-status
  check "helper self-test (starts charon, checks plugins and files, stops it)" "$bin" --helper-self-test
  check "charon stopped again after the self-test" test -z "$(job_pid "$label.charon")"
}

verify_idle_exit() {
  # The helper exits once no client is connected for 30 seconds, leaving nothing running.
  for _ in $(seq 1 30); do [ -z "$(job_pid "$label.helper")" ] && break; sleep 2; done
  check "helper exited when idle" test -z "$(job_pid "$label.helper")"
  check "no charon left running" test -z "$(job_pid "$label.charon")"
  check "no orphan SwanBar charon" bash -c "! pgrep -f '$root/engine' >/dev/null"
}

verify_uninstall() {
  sudo mkdir -p /etc/resolver # not there on a Mac that never had split DNS
  echo "$marker" | sudo tee /etc/resolver/swanbar-ci.test >/dev/null
  echo "nameserver 192.0.2.53" | sudo tee /etc/resolver/foreign-ci.test >/dev/null
  check "uninstall" sudo bash "$app/Contents/Resources/Install/uninstall.sh"
  check "/Library/SwanBar removed" test ! -e "$root"
  check "helper removed" test ! -e "/Library/PrivilegedHelperTools/$label.helper"
  check "LaunchDaemons removed" test ! -e "/Library/LaunchDaemons/$label.helper.plist" -a ! -e "/Library/LaunchDaemons/$label.charon.plist"
  check "SwanBar's resolver file removed" test ! -e /etc/resolver/swanbar-ci.test
  check "someone else's resolver file kept" test -f /etc/resolver/foreign-ci.test
  check "the app is left in place" test -d "$app"
  sudo rm -f /etc/resolver/foreign-ci.test
}

case "$mode" in
clean)
  # The definition of done: install, check and run the engine with no Homebrew at all.
  hidden=""
  for brew in /opt/homebrew /usr/local/Homebrew; do
    if [ -e "$brew" ]; then sudo mv "$brew" "$brew.ci-hidden"; hidden="$hidden $brew"; fi
  done
  restore() { for brew in $hidden; do sudo mv "$brew.ci-hidden" "$brew"; done; }
  trap restore EXIT
  check "no Homebrew on this Mac now" bash -c "! command -v brew >/dev/null && [ ! -e /opt/homebrew ]"
  check "install" install_app
  verify_installed
  check "installing the same app again is a no-op that succeeds" install_app
  verify_installed
  verify_idle_exit
  verify_uninstall
  ;;

quarantine)
  fixture="$(mktemp -d /private/tmp/swanbar-quarantine.XXXXXX)"
  mount="$fixture/mounted"
  mounted=0
  cleanup_fixture() {
    if [ "$mounted" -eq 1 ]; then hdiutil detach "$mount" >/dev/null || return 1; fi
    rm -rf "$fixture"
  }
  trap cleanup_fixture EXIT
  bundle="$fixture/SwanBar.app"
  ditto "$app_src" "$bundle"
  res="$bundle/Contents/Resources/Install"
  id="$(cat "$res/engine-id")"
  quarantine='0083;00000000;SwanBar CI;'

  # Put attributes inside the signed archive as well as on the outer bundle.
  mkdir "$fixture/engine" "$fixture/archive-check"
  tar -xzf "$res/engine.tar.gz" -C "$fixture/engine"
  charon="$id/libexec/ipsec/charon"
  dylib="$(cd "$fixture/engine" && find "$id" -name '*.dylib' -type f -print -quit)"
  [ -n "$dylib" ]
  for path in "$charon" "$dylib"; do
    xattr -w com.apple.quarantine "$quarantine" "$fixture/engine/$path"
  done
  tar -C "$fixture/engine" -czf "$res/engine.tar.gz" "$id"
  (cd "$res" && shasum -a 256 engine.tar.gz > engine.tar.gz.sha256)
  tar -xzf "$res/engine.tar.gz" -C "$fixture/archive-check"
  has_quarantine "$fixture/archive-check/$charon"
  has_quarantine "$fixture/archive-check/$dylib"
  codesign --force --sign - --options runtime --timestamp=none "$bundle"
  for path in "$bundle" "$res/engine.tar.gz" "$res/$label.charon.plist" "$res/$label.helper.plist" \
              "$bundle/Contents/Library/LaunchServices/$label.helper"; do
    xattr -w com.apple.quarantine "$quarantine" "$path"
  done
  xattr -w io.github.abu-abbas.SwanBar.ci "preserve this attribute" \
    "$bundle/Contents/Library/LaunchServices/$label.helper"
  codesign --verify --deep --strict "$bundle"
  app_src="$bundle"
  check "install from a quarantined signed app" install_app
  verify_installed
  check "source app keeps quarantine" has_quarantine "$bundle"
  check "installed app keeps quarantine" has_quarantine "$app"
  check "bundled LaunchDaemon plist keeps quarantine" has_quarantine "$app/Contents/Resources/Install/$label.charon.plist"
  check "installed helper retains unrelated xattr" test \
    "$(sudo xattr -p io.github.abu-abbas.SwanBar.ci "/Library/PrivilegedHelperTools/$label.helper")" = "preserve this attribute"

  # Recreate release packaging from the downloaded CI artifact. Apply the
  # browser marker deterministically instead of relying on a GUI download.
  mkdir "$fixture/release" "$mount"
  ditto "$bundle" "$fixture/release/SwanBar.app"
  ln -s /Applications "$fixture/release/Applications"
  dmg="$fixture/SwanBar-hotfix.dmg"
  hdiutil create -volname SwanBar -srcfolder "$fixture/release" -fs HFS+ -format UDZO "$dmg" >/dev/null
  xattr -w com.apple.quarantine "$quarantine" "$dmg"
  hdiutil attach -nobrowse -readonly -mountpoint "$mount" "$dmg" >/dev/null
  mounted=1
  app_src="$mount/SwanBar.app"
  check "downloaded DMG remains quarantined" has_quarantine "$dmg"
  check "read-only release payload carries a quarantined charon plist" has_quarantine \
    "$app_src/Contents/Resources/Install/$label.charon.plist"
  check "reinstall from a quarantined release DMG" install_app
  verify_installed

  # A correctly signed fixture can fail at the final engine check. Verify the
  # previous app and privileged jobs are restored and still usable.
  before="$(shasum -a 256 "$app/Contents/_CodeSignature/CodeResources")"
  broken="$fixture/Broken/SwanBar.app"
  mkdir "$fixture/Broken"
  ditto "$bundle" "$broken"
  printf '\nci-missing-plugin\n' >> "$broken/Contents/Resources/Install/required-plugins"
  codesign --force --sign - --options runtime --timestamp=none "$broken"
  app_src="$broken"
  if output="$(install_app 2>&1)"; then
    echo "::error::Expected the invalid engine health check to fail"
    exit 1
  fi
  printf '%s\n' "$output"
  check "failure occurred in the engine health check" grep -Fq "charon didn't load the ci-missing-plugin plugin" <<< "$output"
  check "the prior install was restored" grep -Fq "the previous install is back in place" <<< "$output"
  check "rollback restored the previous signed app" test "$(shasum -a 256 "$app/Contents/_CodeSignature/CodeResources")" = "$before"
  app_src="$bundle"
  verify_installed
  verify_idle_exit
  verify_uninstall
  ;;

upgrade)
  # What an older SwanBar left: Homebrew's strongSwan with its charon running as root, the
  # VICI socket opened to admin, /etc/resolver group-writable, SwanBar's resolver file, and
  # swanbar.conf (with secrets) in Homebrew's swanctl folder.
  command -v brew >/dev/null || { echo "::error::this job needs Homebrew to set up the old state"; exit 1; }
  brew install strongswan
  prefix="$(brew --prefix)"
  sudo mkdir -p /Applications
  if gh release download --repo "$GITHUB_REPOSITORY" --pattern 'SwanBar-*.dmg' --dir /private/tmp/old-swanbar 2>/dev/null; then
    dmg="$(ls /private/tmp/old-swanbar/SwanBar-*.dmg | head -n 1)"
    mount="$(hdiutil attach -nobrowse -readonly "$dmg" | awk -F '\t' '/\/Volumes\// { print $NF; exit }')"
    ditto "$mount/SwanBar.app" "$app"
    hdiutil detach "$mount" >/dev/null
    echo "Old SwanBar from $(basename "$dmg") is in /Applications."
  else
    echo "::warning::No earlier SwanBar release to install; testing the leftover state only."
  fi
  charon="$(find "$prefix/opt/strongswan/" -path '*libexec/ipsec/charon' -type f | head -n 1)"
  [ -x "$charon" ] || { echo "::error::Homebrew's charon wasn't found"; exit 1; }
  sudo "$charon" >/private/tmp/legacy-charon.log 2>&1 &
  for _ in $(seq 1 40); do pgrep -x charon >/dev/null && break; sleep 0.25; done
  legacy_pid="$(pgrep -x charon | head -n 1)"
  check "legacy Homebrew charon running" test -n "$legacy_pid"
  for socket in /var/run/charon.vici "$prefix/var/run/charon.vici"; do
    for _ in $(seq 1 20); do [ -S "$socket" ] && break; sleep 0.25; done
    if [ -S "$socket" ]; then sudo chgrp admin "$socket"; sudo chmod 770 "$socket"; fi
  done
  sudo mkdir -p /etc/resolver
  sudo chgrp admin /etc/resolver
  sudo chmod 775 /etc/resolver
  printf '%s\nnameserver 10.0.0.53\n' "$marker" | sudo tee /etc/resolver/corp.example >/dev/null
  echo "nameserver 192.0.2.53" | sudo tee /etc/resolver/foreign.example >/dev/null
  mkdir -p "$prefix/etc/swanctl/conf.d"
  ( umask 077; printf 'connections {\n}\nsecrets {\n  ike-x {\n    secret = 0sY2k=\n  }\n}\n' > "$prefix/etc/swanctl/conf.d/swanbar.conf" )
  support="$HOME/Library/Application Support/SwanBar"
  mkdir -p "$support"
  printf '{"activeProfileID":"ci","profiles":[{"id":"ci","displayName":"CI"}]}\n' > "$support/profiles.json"
  profiles_sum="$(shasum -a 256 "$support/profiles.json")"
  security add-generic-password -U -s com.swanbar.vpn -a ci-keychain-check -w ci-secret
  keychain_before="$(security find-generic-password -s com.swanbar.vpn -a ci-keychain-check -w)"

  echo "::group::Without consent nothing running is stopped"
  status=0
  install_app || status=$?
  check "installer refuses with exit 3 while an engine runs (got $status)" test "$status" -eq 3
  check "legacy charon still running" sudo kill -0 "$legacy_pid"
  check "helper not installed" test ! -e "/Library/PrivilegedHelperTools/$label.helper"
  check "/etc/resolver mode unchanged" test "$(stat -f '%Sg %Lp' /etc/resolver)" = "admin 775"
  check "SwanBar's old resolver file unchanged" test -f /etc/resolver/corp.example
  echo "::endgroup::"

  echo "::group::With consent"
  check "install with --allow-disconnect" install_app --allow-disconnect
  check "legacy charon stopped" bash -c "! sudo kill -0 $legacy_pid 2>/dev/null"
  check "Homebrew's strongSwan still installed" brew list strongswan
  check "/etc/resolver back to root:wheel 755" test "$(stat -f '%Su:%Sg %Lp' /etc/resolver)" = "root:wheel 755"
  check "SwanBar's old resolver file removed" test ! -e /etc/resolver/corp.example
  check "someone else's resolver file kept" test -f /etc/resolver/foreign.example
  check "profiles unchanged" test "$(shasum -a 256 "$support/profiles.json")" = "$profiles_sum"
  check "Keychain item unchanged" test "$(security find-generic-password -s com.swanbar.vpn -a ci-keychain-check -w)" = "$keychain_before"
  verify_installed
  check "legacy cleanup removes the old swanbar.conf" "$bin" --legacy-cleanup
  check "old swanbar.conf gone" test ! -e "$prefix/etc/swanctl/conf.d/swanbar.conf"
  running="$(for pid in $(pgrep -x charon); do lsof -a -p "$pid" -d txt -Fn | sed -n 's/^n//p' || true; done)"
  check "no Homebrew charon running ($running)" bash -c "! grep -q '$prefix' <<< '$running'"
  echo "::endgroup::"

  echo "::group::Again (idempotent)"
  check "second install succeeds" install_app
  verify_installed
  echo "::endgroup::"
  verify_idle_exit
  verify_uninstall
  check "Homebrew's strongSwan still installed after uninstall" brew list strongswan
  sudo rm -f /etc/resolver/foreign.example
  security delete-generic-password -s com.swanbar.vpn -a ci-keychain-check >/dev/null || true
  ;;
*)
  echo "usage: install-test.sh clean|upgrade|quarantine <SwanBar.app>" >&2; exit 1 ;;
esac

[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "All $mode install checks passed."
