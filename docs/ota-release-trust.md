# OTA signing and recovery

The production verifier must pin a maintainer-reviewed Ed25519 public key. The
release preparation workflow fails closed with a missing or mismatched key and uploads artifacts for manual review.
Build and test fixtures generate ephemeral keys and pass them directly to the
verifier. Fixture keys are never production trust anchors.

## Provisioning

Use an offline, trusted Mac with a private working directory. Run the following
once there. The private file is base64 of the raw 32-byte CryptoKit signing key
and is created with permissions restricted by the process umask.

```bash
umask 077
keydir="$(mktemp -d)"
cd "$keydir"
swift - <<'SWIFT'
import CryptoKit
import Foundation

let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedData().write(
    to: URL(fileURLWithPath: "signing-key.b64"), options: .withoutOverwriting
)
try key.publicKey.rawRepresentation.base64EncodedData().write(
    to: URL(fileURLWithPath: "verification-key.b64"), options: .withoutOverwriting
)
SWIFT
```

Transfer only the public file for source review and pin its contents in
`SwanBar/OTAReleaseTrust.swift`. Provision the private file
through the authenticated GitHub CLI on a trusted system.

```bash
gh secret set SWANBAR_OTA_SIGNING_KEY --repo abu-abbas/swanbar < signing-key.b64
```

Keep an encrypted offline recovery copy under maintainer control and remove the
working private file after provisioning is verified. Never pass the secret in a
command-line argument or print it. The release signer derives the
public key from the secret and compare it to the committed production anchor
before signing. The release workflow runs only by manual dispatch on main.
Download the complete workflow artifact and verify the asset checksums before
attaching its unchanged files to a manually created release for that exact tag.
The workflow has read-only contents access and cannot tag or publish.

## Rotation, expiry and recovery

A planned rotation requires a reviewed application release that recognizes the
new key while it can still be authenticated by the previous key. Continue
signing with the old key until that transition build has been distributed.
Keep the source trust configuration and the Actions secret in sync.

For suspected compromise, halt releases, revoke the Actions secret, and
distribute a reviewed recovery DMG whose integrity is authenticated through a
separate maintainer-controlled channel. A new key approved only by the
compromised key is insufficient for recovery. Preserve the local build floor
across key rotation. An authorized rollback is restoration of the exact local
snapshot from the pending installation transaction, with the committed floor
preserved.

Expire OTA manifests without extending them on the client. An older installation
can use a newer, unexpired signed release if its platform and trust anchor
remain compatible. Where an expired manifest is the only available candidate,
publish a newer signed build or use a separately authenticated recovery DMG.
A signed release identity must agree with the staged bundle version, build,
bundle identifier and architecture before privileged installation.
