#!/bin/bash
set -Eeuo pipefail
trap 'echo "App icon validation failed at line $LINENO: $BASH_COMMAND" >&2' ERR
app="$(cd "${1:?pass built SwanBar.app}" && pwd)"
python3 ci/check-icon-catalog.py
python3 tools/make_app_icon.py --check-geometry
scratch="$(mktemp -d)"
mounted=false
cleanup() {
    if "$mounted"; then hdiutil detach "$scratch/mount" >/dev/null || return; fi
    rm -rf "$scratch"
}
trap cleanup EXIT

check_bundle() {
    local bundle="$1" plist icon
    plist="$bundle/Contents/Info.plist"
    test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist")" = io.github.abu-abbas.SwanBar
    icon="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIconFile' "$plist")"
    test "${icon%.icns}" = AppIcon
    test -s "$bundle/Contents/Resources/AppIcon.icns"
    codesign --verify --deep --strict "$bundle"
}

check_bundle "$app"
mkdir "$scratch/staging" "$scratch/mount"
ditto "$app" "$scratch/staging/SwanBar.app"
# The hosted macOS disk-image service can fail to create a scratch
# image transiently. Retry only creation, and preserve validation failures.
for attempt in 1 2 3; do
    if hdiutil create -srcfolder "$scratch/staging" -fs HFS+ -format UDZO -ov "$scratch/test.dmg"; then
        break
    fi
    if [ "$attempt" -eq 3 ]; then exit 1; fi
    sleep "$attempt"
done
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$scratch/mount" "$scratch/test.dmg"
mounted=true
check_bundle "$scratch/mount/SwanBar.app"
cmp "$app/Contents/Resources/AppIcon.icns" "$scratch/mount/SwanBar.app/Contents/Resources/AppIcon.icns"
if [ -f "$app/Contents/Resources/Assets.car" ]; then
    cmp "$app/Contents/Resources/Assets.car" "$scratch/mount/SwanBar.app/Contents/Resources/Assets.car"
fi
