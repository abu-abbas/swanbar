# Secure OTA reliability validation

## Production incident evidence

SwanBar 1.1.0 accepted the signed manifest for 1.2.0. The first download
returned HTTP 404 because the published release used an `untagged-*` ref.
After the owner repaired the release tag, the native client repeatedly
timed out at the GitHub CDN. On the same Mac, curl received all 6,025,882
bytes in about 2.84 seconds, with the expected SHA-256.

The duration and hash are owner observations. They do not establish a
cause for the Native Foundation timeout. The original artifact code
iterated one asynchronous byte at a time and awaited UI progress for each
64 KiB block. The new delegate processes Foundation data chunks on a
serial delegate queue, limits bytes before writing, and publishes measured
progress at most five times per second during normal transfer. It waits
for HTTP completion before authenticating the private snapshot. The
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
- [ ] Cancel once during transfer and once during a retry. Verify clean retry.
- [ ] Install and relaunch. Check version, menu icon, profiles and Keychain.
- [ ] Connect via IKEv1 PSK+XAuth, verify split DNS and internal applications
  and database access, disconnect and verify cleanup.
- [ ] Compare process memory and connection behavior before and after transfer.
- [ ] On a disposable Mac, exercise rollback and confirm the prior app,
  helper, engine, icon, baseline, profiles and credentials are intact.
- [ ] If a failure occurs, record its stage, code, HTTP status, hostname,
  elapsed time and byte counts. Avoid copying signed CDN URLs or raw errors.
