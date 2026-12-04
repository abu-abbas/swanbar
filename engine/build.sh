#!/bin/bash
# Builds the strongSwan engine SwanBar installs under /Library/SwanBar, from pinned sources.
#
#   engine/build.sh [--sanitize] <output dir>
#
# --sanitize builds a CI-only variant with AddressSanitizer and UndefinedBehaviorSanitizer
# (engine ID suffix "-asan"). It links the sanitizer runtime from Xcode, so it's never
# packaged into the app or a release.
#
# Writes <output dir>/engine.tar.gz (one top-level directory named after the engine ID),
# engine.tar.gz.sha256, engine-id, and the source tarballs (kept for the GPL source offer).
#
# OpenSSL is linked statically and nothing may link against Homebrew or /usr/local: the
# engine runs as root, so everything it loads has to live in its own root-owned directory.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=versions.env
source "$here/versions.env"

sanitize=0
if [ "${1:-}" = "--sanitize" ]; then sanitize=1; shift; fi
out="$(mkdir -p "${1:?usage: build.sh [--sanitize] <output dir>}" && cd "$1" && pwd)"
engine_id="strongswan-$STRONGSWAN_VERSION-$ENGINE_REVISION"
if [ "$sanitize" -eq 1 ]; then engine_id="$engine_id-asan"; fi
install_root="/Library/SwanBar"
prefix="$install_root/engine/versions/$engine_id"
# The sanitizer build keeps its pid file and VICI socket apart, so CI can run it next to a
# production charon (the test gateway) without the two clashing.
piddir="$install_root/state"
if [ "$sanitize" -eq 1 ]; then piddir="$install_root/state-asan"; fi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fetch() { # url sha256 file
  local url="$1" sum="$2" file="$out/$3"
  if [ ! -f "$file" ] || ! echo "$sum  $file" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl -fsSL --retry 3 -o "$file.part" "$url"
    mv "$file.part" "$file"
  fi
  echo "$sum  $file" | shasum -a 256 -c -
}

fetch "$STRONGSWAN_URL" "$STRONGSWAN_SHA256" "strongswan-$STRONGSWAN_VERSION.tar.bz2"
fetch "$OPENSSL_URL" "$OPENSSL_SHA256" "openssl-$OPENSSL_VERSION.tar.gz"

# Keep the build away from anything Homebrew or the runner put in the usual search paths.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
unset PKG_CONFIG_PATH CPATH LIBRARY_PATH DYLD_LIBRARY_PATH CPPFLAGS LDFLAGS CFLAGS
# strongSwan's configure insists on a pkg-config. This stand-in knows no packages, so
# nothing is ever found through Homebrew's .pc files; OpenSSL comes from CPPFLAGS/LDFLAGS.
mkdir -p "$work/bin"
cat > "$work/bin/pkg-config" <<'STUB'
#!/bin/sh
case "$1" in
  --version) echo 0.29.2 ;;
  --atleast-pkgconfig-version) exit 0 ;;
  *) exit 1 ;;
esac
STUB
chmod 755 "$work/bin/pkg-config"
export PKG_CONFIG="$work/bin/pkg-config" PKG_CONFIG_LIBDIR=/var/empty
jobs="$(sysctl -n hw.ncpu)"

# Compiler hardening that Apple clang supports on arm64. Each flag is tried first, so one a
# newer or older clang doesn't know is left out instead of breaking the build. PIE and
# ASLR are always on for arm64 macOS; _FORTIFY_SOURCE adds checked string and memory
# functions; -ftrivial-auto-var-init=zero zeroes uninitialised stack variables.
# The probe links a real file: some linker modes (sanitizer runtimes, code signing) can't
# write their output to /dev/null.
supported() {
  echo 'int main(void){return 0;}' > "$work/probe.c"
  cc -Werror "$@" "$work/probe.c" -o "$work/probe" > "$work/probe.log" 2>&1
}
# The sanitizer build leaves _FORTIFY_SOURCE out: its checked builtins hide memory accesses
# from ASan, and the headers declare some functions differently under it.
harden_flags="-fstack-protector-strong -D_FORTIFY_SOURCE=2 -ftrivial-auto-var-init=zero -fno-delete-null-pointer-checks"
if [ "$sanitize" -eq 1 ]; then harden_flags="${harden_flags/ -D_FORTIFY_SOURCE=2/}"; fi
harden=""
for flag in $harden_flags; do
  if supported -O2 $flag; then harden="$harden $flag"; fi
done
sanitizers=""
if [ "$sanitize" -eq 1 ]; then
  sanitizers="-fsanitize=address,undefined -fno-sanitize-recover=undefined -fno-omit-frame-pointer -g"
  if ! supported $sanitizers; then
    cat "$work/probe.log" >&2
    echo "::error::this clang can't build with ASan and UBSan" >&2
    exit 1
  fi
fi
if [ "$sanitize" -eq 1 ]; then
  cflags="-O1${harden} $sanitizers"
else
  cflags="-O2${harden}"
fi
echo "Compiler flags: $cflags"

echo "::group::OpenSSL $OPENSSL_VERSION"
tar -xzf "$out/openssl-$OPENSSL_VERSION.tar.gz" -C "$work"
ssl="$work/openssl$prefix"
(
  cd "$work/openssl-$OPENSSL_VERSION"
  # The prefix is the engine's own directory, so every path OpenSSL compiles in (its
  # config, engines and provider modules) points somewhere only root can write, never at
  # the build machine. no-module builds the legacy provider into libcrypto, so nothing is
  # ever loaded from those paths anyway. The headers and static libraries are installed
  # under $work and only used to link strongSwan.
  # shellcheck disable=SC2086 # $cflags is a list of flags
  ./Configure darwin64-arm64-cc no-shared no-module no-tests no-docs no-apps \
    --prefix="$prefix" --libdir=lib --openssldir="$prefix/ssl" $cflags
  make -j"$jobs" build_libs
  make install_dev DESTDIR="$work/openssl"
)
echo "::endgroup::"

echo "::group::strongSwan $STRONGSWAN_VERSION"
tar -xjf "$out/strongswan-$STRONGSWAN_VERSION.tar.bz2" -C "$work"
stage="$work/stage"
(
  cd "$work/strongswan-$STRONGSWAN_VERSION"
  # Source fixes for bugs the ASan/UBSan build found in strongSwan itself. Each one must
  # match exactly once, so a new upstream version that changed the line fails the build
  # here instead of shipping without the fix. These run for the production build too.
  source_fix() { # file old new
    [ "$(grep -cF -- "$2" "$1")" = 1 ] \
      || { echo "::error::source fix no longer applies to $STRONGSWAN_VERSION: $1: $2" >&2; exit 1; }
    OLD="$2" NEW="$3" perl -0pi -e 's/\Q$ENV{OLD}\E/$ENV{NEW}/' "$1"
    grep -qF -- "$3" "$1"
  }
  # kernel-pfroute copies IFNAMSIZ bytes from each interface name getifaddrs returns,
  # reading past the end of shorter names. Copy the string instead; the struct is zeroed,
  # so the name stays NUL-terminated.
  pfroute=src/libcharon/plugins/kernel_pfroute/kernel_pfroute_net.c
  source_fix "$pfroute" 'memcpy(iface->ifname, ifa->ifa_name, IFNAMSIZ);' \
    'strncpy(iface->ifname, ifa->ifa_name, IFNAMSIZ - 1);'
  # kernel-pfkey's query_sa reads the SA's byte, packet and use-time counters from the
  # CURRENT lifetime extension without checking it's there. macOS leaves it out of the
  # SADB_GET reply (for an SA that hasn't carried traffic yet), and charon dereferences NULL
  # and crashes on `swanctl --list-sas`. query_policy already checks; do the same here and
  # report zero, which is what an SA without that extension has carried.
  pfkey=src/libcharon/plugins/kernel_pfkey/kernel_pfkey_ipsec.c
  source_fix "$pfkey" '*bytes = response.lft_current->sadb_lifetime_bytes;' \
    '*bytes = response.lft_current ? response.lft_current->sadb_lifetime_bytes : 0;'
  source_fix "$pfkey" '*packets = response.lft_current->sadb_lifetime_allocations;' \
    '*packets = response.lft_current ? response.lft_current->sadb_lifetime_allocations : 0;'
  source_fix "$pfkey" '*time = response.lft_current->sadb_lifetime_usetime;' \
    '*time = response.lft_current ? response.lft_current->sadb_lifetime_usetime : 0;'
  # VICI values are length-delimited, not NUL-terminated. LLVM 21's strndup
  # interceptor with strict_string_checks uses strlen even for bounded inputs.
  # Copy the exact validated bytes and add the terminator ourselves, keeping
  # strict ASan checks enabled in CI and identical source in production.
  vici=src/libcharon/plugins/vici/vici_message.c
  source_fix "$vici" 'str = strndup(value.ptr, value.len);' \
      # config, unity split-include and DNS on macOS. --disable-defaults turns everything else
  # off, so certificate parsing (x509, pem, pkcs*), EAP and IKEv2 aren't there to attack.
  # The kernel plugins are the ones Homebrew's strongSwan uses (kernel-pfkey and
  # kernel-pfroute, no kernel-libipsec), which the older SwanBar versions connected with,
  # so ESP runs in the macOS kernel as before. kernel-libipsec would also make charon
  # unload kernel-pfkey and handle ESP itself, as root.
  ./configure \
    --prefix="$prefix" \
    --sysconfdir="$prefix/etc" \
    --with-piddir="$piddir" \
    --disable-dependency-tracking \
    --disable-static \
    --disable-defaults \
    --enable-charon \
    --enable-swanctl \
    --enable-vici \
    --enable-ikev1 \
    --disable-ikev2 \
    --enable-openssl \
    --enable-nonce \
    --enable-random \
    --enable-kernel-pfkey \
    --enable-kernel-pfroute \
    --enable-osx-attr \
    --enable-socket-default \
    --enable-xauth-generic \
    --enable-unity \
    CFLAGS="$cflags" \
    CPPFLAGS="-I$ssl/include" \
    LDFLAGS="-L$ssl/lib${sanitizers:+ $sanitizers}" \
    || { echo "::error::strongSwan's configure failed; the end of config.log:" >&2; tail -n 150 config.log >&2; exit 1; }
  # strongSwan 6 builds without IKEv1 unless asked; SwanBar's connections need it.
  for flag in USE_IKEV1; do
    grep -qE "^#define $flag( |\$)" config.h || grep -q -- "-D$flag" src/libcharon/Makefile \
      || { echo "::error::strongSwan was configured without $flag" >&2; exit 1; }
  done
  make -j"$jobs"
  make install DESTDIR="$stage"
)
echo "::endgroup::"

root="$stage$prefix"
[ -x "$root/libexec/ipsec/charon" ] || { echo "charon wasn't built" >&2; exit 1; }
[ -x "$root/sbin/swanctl" ] || { echo "swanctl wasn't built" >&2; exit 1; }

# Drop what SwanBar never uses, so less ends up root-owned on the user's Mac.
rm -rf "$root/share/man" "$root/include"
find "$root" -name '*.la' -delete

if [ "$sanitize" -eq 0 ]; then
  echo "::group::Check the engine only depends on itself and the system"
  "$here/check-engine.sh" "$root" "$prefix" "$work"
  echo "::endgroup::"
fi

# Licenses and where the exact sources came from, for the GPL source offer.
mkdir -p "$root/share/licenses"
cp "$work/strongswan-$STRONGSWAN_VERSION/COPYING" "$root/share/licenses/strongswan-COPYING"
cp "$work/openssl-$OPENSSL_VERSION/LICENSE.txt" "$root/share/licenses/openssl-LICENSE.txt"
cat > "$root/share/licenses/SOURCES" <<SOURCES
strongSwan $STRONGSWAN_VERSION  $STRONGSWAN_URL  sha256 $STRONGSWAN_SHA256
OpenSSL $OPENSSL_VERSION  $OPENSSL_URL  sha256 $OPENSSL_SHA256
Build script: engine/build.sh in https://github.com/abu-abbas/swanbar
SOURCES
echo "$engine_id" > "$root/share/engine-id"

printf '%s\n' $REQUIRED_PLUGINS > "$root/share/required-plugins"
"$here/../tools/sbom.sh" "$engine_id" > "$root/share/sbom.cdx.json"
cp "$root/share/sbom.cdx.json" "$out/sbom.cdx.json"

# The plugins SwanBar's connections need, checked again at runtime by the helper's self-test.
for plugin in $REQUIRED_PLUGINS; do
  [ -f "$root/lib/ipsec/plugins/libstrongswan-$plugin.so" ] \
    || [ -f "$root/etc/strongswan.d/charon/$plugin.conf" ] \
    || { echo "::error::plugin $plugin wasn't built" >&2; exit 1; }
done

tar -C "$stage$install_root/engine/versions" -czf "$out/engine.tar.gz" "$engine_id"
(cd "$out" && shasum -a 256 engine.tar.gz > engine.tar.gz.sha256)
echo "$engine_id" > "$out/engine-id"
cp "$root/share/required-plugins" "$out/required-plugins"
cp "$here/check-engine.sh" "$out/check-engine.sh"
echo "Built $engine_id"
str = malloc(value.len + 1);\n\t\t\tif (!str)\n\t\t\t{\n\t\t\t\treturn def;\n\t\t\t}\n\t\t\tif (value.len)\n\t\t\t{\n\t\t\t\tmemcpy(str, value.ptr, value.len);\n\t\t\t}\n\t\t\tstr[value.len] = 0;'
  # Only what SwanBar's connections use: IKEv1 Aggressive Mode with a PSK, XAuth, mode
  # config, unity split-include and DNS on macOS. --disable-defaults turns everything else
  # off, so certificate parsing (x509, pem, pkcs*), EAP and IKEv2 aren't there to attack.
  # The kernel plugins are the ones Homebrew's strongSwan uses (kernel-pfkey and
  # kernel-pfroute, no kernel-libipsec), which the older SwanBar versions connected with,
  # so ESP runs in the macOS kernel as before. kernel-libipsec would also make charon
  # unload kernel-pfkey and handle ESP itself, as root.
  ./configure \
    --prefix="$prefix" \
    --sysconfdir="$prefix/etc" \
    --with-piddir="$piddir" \
    --disable-dependency-tracking \
    --disable-static \
    --disable-defaults \
    --enable-charon \
    --enable-swanctl \
    --enable-vici \
    --enable-ikev1 \
    --disable-ikev2 \
    --enable-openssl \
    --enable-nonce \
    --enable-random \
    --enable-kernel-pfkey \
    --enable-kernel-pfroute \
    --enable-osx-attr \
    --enable-socket-default \
    --enable-xauth-generic \
    --enable-unity \
    CFLAGS="$cflags" \
    CPPFLAGS="-I$ssl/include" \
    LDFLAGS="-L$ssl/lib${sanitizers:+ $sanitizers}" \
    || { echo "::error::strongSwan's configure failed; the end of config.log:" >&2; tail -n 150 config.log >&2; exit 1; }
  # strongSwan 6 builds without IKEv1 unless asked; SwanBar's connections need it.
  for flag in USE_IKEV1; do
    grep -qE "^#define $flag( |\$)" config.h || grep -q -- "-D$flag" src/libcharon/Makefile \
      || { echo "::error::strongSwan was configured without $flag" >&2; exit 1; }
  done
  make -j"$jobs"
  make install DESTDIR="$stage"
)
echo "::endgroup::"

root="$stage$prefix"
[ -x "$root/libexec/ipsec/charon" ] || { echo "charon wasn't built" >&2; exit 1; }
[ -x "$root/sbin/swanctl" ] || { echo "swanctl wasn't built" >&2; exit 1; }

# Drop what SwanBar never uses, so less ends up root-owned on the user's Mac.
rm -rf "$root/share/man" "$root/include"
find "$root" -name '*.la' -delete

if [ "$sanitize" -eq 0 ]; then
  echo "::group::Check the engine only depends on itself and the system"
  "$here/check-engine.sh" "$root" "$prefix" "$work"
  echo "::endgroup::"
fi

# Licenses and where the exact sources came from, for the GPL source offer.
mkdir -p "$root/share/licenses"
cp "$work/strongswan-$STRONGSWAN_VERSION/COPYING" "$root/share/licenses/strongswan-COPYING"
cp "$work/openssl-$OPENSSL_VERSION/LICENSE.txt" "$root/share/licenses/openssl-LICENSE.txt"
cat > "$root/share/licenses/SOURCES" <<SOURCES
strongSwan $STRONGSWAN_VERSION  $STRONGSWAN_URL  sha256 $STRONGSWAN_SHA256
OpenSSL $OPENSSL_VERSION  $OPENSSL_URL  sha256 $OPENSSL_SHA256
Build script: engine/build.sh in https://github.com/abu-abbas/swanbar
SOURCES
echo "$engine_id" > "$root/share/engine-id"

printf '%s\n' $REQUIRED_PLUGINS > "$root/share/required-plugins"
"$here/../tools/sbom.sh" "$engine_id" > "$root/share/sbom.cdx.json"
cp "$root/share/sbom.cdx.json" "$out/sbom.cdx.json"

# The plugins SwanBar's connections need, checked again at runtime by the helper's self-test.
for plugin in $REQUIRED_PLUGINS; do
  [ -f "$root/lib/ipsec/plugins/libstrongswan-$plugin.so" ] \
    || [ -f "$root/etc/strongswan.d/charon/$plugin.conf" ] \
    || { echo "::error::plugin $plugin wasn't built" >&2; exit 1; }
done

tar -C "$stage$install_root/engine/versions" -czf "$out/engine.tar.gz" "$engine_id"
(cd "$out" && shasum -a 256 engine.tar.gz > engine.tar.gz.sha256)
echo "$engine_id" > "$out/engine-id"
cp "$root/share/required-plugins" "$out/required-plugins"
cp "$here/check-engine.sh" "$out/check-engine.sh"
echo "Built $engine_id"
