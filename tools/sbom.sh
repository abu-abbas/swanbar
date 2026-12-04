#!/bin/bash
# Writes a CycloneDX 1.5 SBOM (JSON) for the VPN engine SwanBar bundles, from the pinned
# versions in engine/versions.env:
#
#   tools/sbom.sh [<engine id>] > sbom.cdx.json
#
# The engine is strongSwan with OpenSSL linked statically; nothing else is bundled. It also
# links macOS's own libSystem, which comes with macOS and isn't listed. The SwanBar app and
# helper use only Apple frameworks and have no third-party packages.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../engine/versions.env
source "$here/../engine/versions.env"
engine_id="${1:-strongswan-$STRONGSWAN_VERSION-$ENGINE_REVISION}"
serial="urn:uuid:$(uuidgen 2>/dev/null | tr 'A-Z' 'a-z' || cat /proc/sys/kernel/random/uuid)"
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

cat <<JSON
{
  "bomFormat": "CycloneDX",
  "specVersion": "1.5",
  "serialNumber": "$serial",
  "version": 1,
  "metadata": {
    "timestamp": "$now",
    "component": {
      "type": "application",
      "bom-ref": "swanbar-engine",
      "name": "SwanBar VPN engine",
      "version": "$engine_id",
      "description": "strongSwan charon and swanctl built by engine/build.sh, installed under /Library/SwanBar/engine"
    }
  },
  "components": [
    {
      "type": "application",
      "bom-ref": "strongswan",
      "name": "strongSwan",
      "version": "$STRONGSWAN_VERSION",
      "cpe": "cpe:2.3:a:strongswan:strongswan:$STRONGSWAN_VERSION:*:*:*:*:*:*:*",
      "purl": "pkg:generic/strongswan@$STRONGSWAN_VERSION?download_url=$STRONGSWAN_URL",
      "licenses": [{ "license": { "id": "GPL-2.0-or-later" } }],
      "hashes": [{ "alg": "SHA-256", "content": "$STRONGSWAN_SHA256" }],
      "externalReferences": [
        { "type": "distribution", "url": "$STRONGSWAN_URL" },
        { "type": "advisories", "url": "https://www.strongswan.org/security/" }
      ]
    },
    {
      "type": "library",
      "bom-ref": "openssl",
      "name": "OpenSSL",
      "version": "$OPENSSL_VERSION",
      "cpe": "cpe:2.3:a:openssl:openssl:$OPENSSL_VERSION:*:*:*:*:*:*:*",
      "purl": "pkg:generic/openssl@$OPENSSL_VERSION?download_url=$OPENSSL_URL",
      "licenses": [{ "license": { "id": "Apache-2.0" } }],
      "hashes": [{ "alg": "SHA-256", "content": "$OPENSSL_SHA256" }],
      "externalReferences": [
        { "type": "distribution", "url": "$OPENSSL_URL" },
        { "type": "advisories", "url": "https://openssl-library.org/news/vulnerabilities/" }
      ]
    }
  ],
  "dependencies": [
    { "ref": "swanbar-engine", "dependsOn": ["strongswan"] },
    { "ref": "strongswan", "dependsOn": ["openssl"] },
    { "ref": "openssl", "dependsOn": [] }
  ]
}
JSON
