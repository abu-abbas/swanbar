#!/bin/bash
# Builds SwanBar.app with its privileged helper and bundled VPN engine, ad-hoc signed with
# the hardened runtime.
#
#   tools/build-app.sh <engine dir> <output dir> [xcodebuild settings...]
#
# <engine dir> is what engine/build.sh wrote (a production build, never --sanitize).
# Writes <output dir>/SwanBar.app.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
engine="$(cd "${1:?usage: build-app.sh <engine dir> <output dir> [settings...]}" && pwd)"
out="$(mkdir -p "${2:?usage: build-app.sh <engine dir> <output dir> [settings...]}" && cd "$2" && pwd)"
shift 2
label=io.github.abu-abbas.SwanBar
helper_label="$label.helper"

engine_id="$(cat "$engine/engine-id")"
case "$engine_id" in
  *-asan*) echo "::error::$engine_id is a sanitizer build and can't be packaged." >&2; exit 1 ;;
esac
(cd "$engine" && shasum -a 256 -c engine.tar.gz.sha256)

cd "$repo"
xcodebuild -project SwanBar.xcodeproj -scheme SwanBar -configuration Release \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  ENABLE_HARDENED_RUNTIME=YES \
  "$@" build
swift build -c release --product SwanBarHelper
helper_bin="$(swift build -c release --show-bin-path)/SwanBarHelper"

app="$out/SwanBar.app"
rm -rf "$app"
ditto build/DerivedData/Build/Products/Release/SwanBar.app "$app"

mkdir -p "$app/Contents/Library/LaunchServices"
install -m 0755 "$helper_bin" "$app/Contents/Library/LaunchServices/$helper_label"

resources="$app/Contents/Resources/Install"
mkdir -p "$resources/licenses"
install -m 0644 Helper/install.sh Helper/uninstall.sh "$resources/"
install -m 0644 Helper/LaunchDaemons/"$label".helper.plist Helper/LaunchDaemons/"$label".charon.plist "$resources/"
for file in engine.tar.gz engine.tar.gz.sha256 engine-id required-plugins check-engine.sh sbom.cdx.json; do
  install -m 0644 "$engine/$file" "$resources/$file"
done
# Licenses and where the corresponding source is (GPL-2.0-or-later for strongSwan).
tar -xzf "$engine/engine.tar.gz" -C "$resources/licenses" --strip-components 3 \
  "$engine_id/share/licenses"
[ -f "$resources/licenses/strongswan-COPYING" ] || { echo "::error::engine licenses missing" >&2; exit 1; }
cat > "$resources/licenses/SOURCE-OFFER.txt" <<NOTE
SwanBar includes strongSwan $(sed -n 's/^STRONGSWAN_VERSION=//p' engine/versions.env), licensed under the
GNU General Public License version 2 or later, and OpenSSL $(sed -n 's/^OPENSSL_VERSION=//p' engine/versions.env),
licensed under the Apache License 2.0. The exact source archives used for this build are
attached to the same GitHub release as this app: https://github.com/abu-abbas/swanbar/releases
The scripts that build them, including the changes they make to strongSwan's source, are in
engine/ of the SwanBar repository at that release's tag.
NOTE

# No sanitizer runtime may ship in the production app or engine.
if otool -L "$app/Contents/MacOS/SwanBar" "$app/Contents/Library/LaunchServices/$helper_label" | grep -E 'clang_rt|asan|ubsan'; then
  echo "::error::A sanitizer runtime is linked into the app or helper." >&2
  exit 1
fi
check="$(mktemp -d)"
trap 'rm -rf "$check"' EXIT
tar -xzf "$engine/engine.tar.gz" -C "$check"
if find "$check" -type f -print0 | xargs -0 otool -L 2>/dev/null | grep -E 'clang_rt|asan|ubsan'; then
  echo "::error::A sanitizer runtime is linked into the engine." >&2
  exit 1
fi

# Inside out: the helper with its own identifier (the app's XPC check requires it), then
# the app. Both ad-hoc with the hardened runtime.
codesign --force --sign - --identifier "$helper_label" --options runtime --timestamp=none \
  "$app/Contents/Library/LaunchServices/$helper_label"
codesign --force --sign - --options runtime --timestamp=none "$app"
codesign --verify --strict --deep "$app"
codesign -dv "$app" 2>&1 | grep -q 'flags=.*runtime' || { echo "::error::app is missing the hardened runtime" >&2; exit 1; }
echo "Built $app with engine $engine_id"
