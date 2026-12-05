#!/bin/bash
# Exercise the real packager and signer with a disposable key. The key and
# alternate trust source live only in this temporary test directory.
set -euo pipefail
umask 077
app="$(cd "${1:?pass the built SwanBar.app}" && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
archive="$fixture/SwanBar-$version-ota.zip"
python3 tools/pack-ota.py "$app" "$archive"
printf '%s\n' 'OTA CI signing fixture' > "$fixture/notes.txt"

# Compile the production signer against the real, fail-closed trust source first.
sources=(SwanBar/OTARelease.swift SwanBar/OTAArchive.swift SwanBar/OTAApplication.swift tools/SignOTA.swift)
xcrun swiftc "${sources[@]}" SwanBar/OTAReleaseTrust.swift -o "$fixture/production-signer"
if env -u SWANBAR_OTA_SIGNING_KEY "$fixture/production-signer" \
    "$version" "$build" "$archive" "$fixture" "$fixture/notes.txt" > "$fixture/rejected.log" 2>&1; then
  echo "Release signer unexpectedly accepted a missing secret" >&2
  exit 1
fi
test ! -e "$fixture/manifest.json" && test ! -e "$fixture/manifest.sig"

cat > "$fixture/keygen.swift" <<'SWIFT'
import CryptoKit
import Foundation

let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedData().write(
    to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .withoutOverwriting
)
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
pin="$(xcrun swift "$fixture/keygen.swift" "$fixture/key")"
# This compilation never changes the checkout or the app embedded in the ZIP.
sed -E "s@private static let productionKeyBase64 = .*@private static let productionKeyBase64 = \"$pin\"@" \
  SwanBar/OTAReleaseTrust.swift > "$fixture/OTAReleaseTrust.swift"
xcrun swiftc "${sources[@]}" "$fixture/OTAReleaseTrust.swift" -o "$fixture/test-signer"
SWANBAR_OTA_SIGNING_KEY="$(cat "$fixture/key")" "$fixture/test-signer" \
  "$version" "$build" "$archive" "$fixture" "$fixture/notes.txt"
test -s "$fixture/manifest.json"
test "$(stat -f '%z' "$fixture/manifest.sig")" -eq 64
echo "OTA signer rejected a missing secret and validated a signed-app archive using an ephemeral trust anchor."
