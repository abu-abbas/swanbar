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
python3 - "$app" "$archive" <<'PYTHON'
from pathlib import Path
import sys
import zipfile

app, archive = sys.argv[1:]
icon = Path("Contents/Resources/AppIcon.icns")
with zipfile.ZipFile(archive) as package:
    assert package.read(f"SwanBar.app/{icon}") == (Path(app) / icon).read_bytes()
    catalog = Path("Contents/Resources/Assets.car")
    if (Path(app) / catalog).is_file():
        assert package.read(f"SwanBar.app/{catalog}") == (Path(app) / catalog).read_bytes()
PYTHON
# The release's own generator writes the in-app change list from git history.
python3 -I tools/ota-release-notes.py "$version" "$(git rev-parse HEAD)" "$fixture/notes.txt"
test -s "$fixture/notes.txt"
printf -- '- Hidden \342\200\256 override\n' > "$fixture/bidi-notes.txt"
printf -- '- Escape \033[31m\n' > "$fixture/control-notes.txt"
head -c 4001 /dev/zero | tr '\0' 'a' > "$fixture/long-notes.txt"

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
# The release preflight must reject all misconfiguration before artifact work.
for invalid in '' 'not-base64!' 'AA=='; do
  if SWANBAR_OTA_SIGNING_KEY="$invalid" "$fixture/test-signer" --check-key > "$fixture/preflight.log" 2>&1; then
    echo "OTA preflight accepted an empty or malformed key" >&2
    exit 1
  fi
done
xcrun swift "$fixture/keygen.swift" "$fixture/other-key" >/dev/null
if SWANBAR_OTA_SIGNING_KEY="$(cat "$fixture/other-key")" "$fixture/test-signer" --check-key > "$fixture/preflight.log" 2>&1; then
  echo "OTA preflight accepted an unrelated signing key" >&2
  exit 1
fi
SWANBAR_OTA_SIGNING_KEY="$(cat "$fixture/key")" "$fixture/test-signer" --check-key
# Notes that are not plain text within the client limit never get signed.
for bad in bidi control long; do
  if SWANBAR_OTA_SIGNING_KEY="$(cat "$fixture/key")" "$fixture/test-signer" \
      "$version" "$build" "$archive" "$fixture" "$fixture/$bad-notes.txt" > "$fixture/notes.log" 2>&1; then
    echo "OTA signer accepted $bad release notes" >&2
    exit 1
  fi
  test ! -e "$fixture/manifest.json" && test ! -e "$fixture/manifest.sig"
done
SWANBAR_OTA_SIGNING_KEY="$(cat "$fixture/key")" "$fixture/test-signer" \
  "$version" "$build" "$archive" "$fixture" "$fixture/notes.txt"
test -s "$fixture/manifest.json"
test "$(stat -f '%z' "$fixture/manifest.sig")" -eq 64
python3 - "$fixture/manifest.json" "$fixture/notes.txt" <<'PYTHON'
import json
import sys

manifest, notes = sys.argv[1:]
with open(manifest, encoding="utf-8") as handle, open(notes, encoding="utf-8") as expected:
    assert json.load(handle)["releaseNotes"] == expected.read()
PYTHON
echo "OTA signer rejected a missing secret and validated a signed-app archive using an ephemeral trust anchor."
