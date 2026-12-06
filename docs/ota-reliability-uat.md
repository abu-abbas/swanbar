# Secure OTA reliability validation

## Production incident evidence

SwanBar 1.1.0 accepted the signed manifest for 1.2.0. The first download
returned HTTP 404 because the published release used an `untagged-*` ref.
After the owner repaired the release tag, the native client repeatedly
timed out at the GitHub CDN. On the same Mac, curl received all 6,025,882
bytes in about 2.84 seconds, with the expected SHA-256.

A separate Linux cloud run using curl with HTTPS-only redirects received
HTTP 200 over HTTP/2 after one redirect. It downloaded the same 6,025,882
bytes in 0.720 seconds. SHA-256 matched
`7a469db476433ee3058999577c8ef33ca197e8bcbcc5b3e57b32b38ec2ad95cc`.
To repeat the check, use the canonical GitHub release asset URL and
`curl --disable --proto '=https' --proto-redir '=https' --location --fail
--silent --show-error --max-time 25 --output <private-temporary-file>`.
Record the HTTP result, duration, bytes and file hash. Avoid verbose
headers or the effective redirect URL.

The original Mac measurements are owner observations. They do not establish a
cause for the Native Foundation timeout. The original artifact code
iterated one asynchronous byte at a time and awaited UI progress for each
64 KiB block. The new delegate processes Foundation data chunks on a
serial delegate queue, limits bytes before writing, and publishes measured
progress at most five times per second during normal transfer. It waits
for HTTP completion before authenticating the private snapshot. The 120-second budget covers the
transfer attempts and retry backoff. Local verification checks cancellation
between chunks and closes the partial anonymous snapshot if cancelled. The
artifact size is independent of in-memory buffering. A controlled loopback
server covers exact length, chunking, late EOF, truncation and timeout;
it does not model GitHub CDN routing or HTTP protocol negotiation.

## Owner-only release validation

- [ ] On reviewed `main`, dispatch release preparation. Confirm the tag is
  present at the full build SHA and the draft lists that tag.
- [ ] Confirm the workflow has cleared the unverified warning, published
  asset names and digests match the prepared inventory, and the authenticated
  manifest points to the versioned asset path. Check access after publication.
- [ ] If interrupted, follow the README recovery procedure. Never publish
  a draft still marked unverified.

## Physical Mac UAT

- [ ] Install the corrected 1.2.1 DMG if the predecessor cannot download it.
- [ ] Offer a genuinely newer signed release and check manually in Settings.
- [ ] Verify determinate bytes, speed, percent, verifying state and explicit
  install confirmation with the VPN inactive.
- [ ] Cancel once during transfer and once during a retry. Cancel during verification if the package size allows
  time to do so. Verify no install action becomes available and a fresh download works.
- [ ] Install and relaunch. Check version, menu icon, profiles and Keychain.
- [ ] Connect via IKEv1 PSK+XAuth, verify split DNS and internal applications
  and database access, disconnect and verify cleanup.
- [ ] Compare process memory and connection behavior before and after transfer.
- [ ] On a disposable Mac, exercise rollback and confirm the prior app,
  helper, engine, icon, baseline, profiles and credentials are intact.
- [ ] If a failure occurs, record its stage, code, HTTP status, hostname,
  elapsed time and byte counts. Avoid copying signed CDN URLs or raw errors.

### Native menu bar image

- [ ] The approved swan and orange beak appear in the status item, with no
  enclosing shape or fill. Clicking it opens the same popover.
- [ ] Verify the swan on light and dark menu-bar backgrounds, including
  switching macOS appearance while SwanBar is open.
- [ ] Check sizing and edges on a Retina display and, if available, 1× output.
- [ ] Verify a muted swan when disconnected, the signal arc while connecting,
  and a high-contrast swan after connection. Check disconnect and reconnect.
- [ ] Check the SwanBar accessibility label and current connection status
  with VoiceOver.
