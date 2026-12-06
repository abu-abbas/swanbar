# OTA and Gatekeeper (v1.2.4)

Issue #14. Physical UAT of v1.2.2 (build 107) to v1.2.3 (build 123):
macOS blocked the updated app and asked for Open Anyway, the transaction
rolled back, and the restored v1.2.2 app reported its helper unreachable
(XPC -67050) until it was quit and reopened.

## What is established and what is not

Established from the code:

- The privileged coordinator itself set `com.apple.quarantine` on the
  authenticated candidate, and `install.sh` kept it on the installed app.
  An ad-hoc signed, quarantined app is assessed by Gatekeeper on launch.
- The 60 second startup window cannot fit Open Anyway, which macOS only
  offers after a blocked launch.
- Opening the candidate without `--ota-startup=<id>` exited silently.
- After a failed install the predecessor kept its cached helper
  connection and never re-verified the helper or the engine.
- During the window `trusted-client` holds the candidate CDHash, so any
  predecessor call fails the listener requirement (-67050).

Not established:

- Which of these left XPC broken after rollback: a cached connection or
  stale state from the window, the running process no longer validating
  after its bundle was replaced by a copy, or the helper endpoint being
  replaced twice. Recovery handles all three and logs, under the
  `OTARecovery` category, which branch succeeded.
- Why CI stayed green while the physical Mac blocked. Hosted runners
  apparently do not block on assessment; this has not been verified.

## Design

1. **No quarantine on an authenticated OTA install.** The app is only
   installed after Ed25519 manifest signature, SHA-256, archive
   validation, privileged re-verification and the CDHash check.
   Quarantine added nothing to that apart from a second approval of a
   build root had already authenticated. Sparkle treats verified updates
   the same way. The coordinator refuses a staged OTA app that still
   carries quarantine, and `install.sh` refuses an OTA payload with
   quarantine on any file. Manual DMG installs keep quarantine.
2. **Confirmation without the launch argument.** If a coordinated launch
   is still blocked, opening SwanBar from Applications during the window
   confirms the pending transaction. The helper accepts it only from the
   installed candidate CDHash (the existing listener requirement) and
   from the user recorded as authorizing the update. Transactions begun
   by v1.2.3 or earlier coordinators have no such record and are refused.
3. **Post-rollback recovery.** After a failed update the predecessor
   drops its connection, waits for the recovery job to finish, checks
   that Applications, the helper, the engine and `trusted-client` match
   this process, then retries a fresh authenticated connection up to four
   times. Connect stays disabled until that succeeds. On success the
   VPN session is reconciled like a cold start. If identity matches but
   every fresh connection is refused, SwanBar relaunches itself once from
   Applications through the existing duplicate-safe handover. On an
   identity mismatch it asks for the official DMG.

Gatekeeper is not disabled, its approval is not bypassed for anything
the user downloads, and no paid Developer ID is required.

## Platform limitations

- The first install from the DMG still needs Open Anyway once.
- An update to v1.2.4 is installed by the v1.2.3 coordinator, which
  still quarantines it. Use the v1.2.4 DMG for that step. The fixes apply
  to updates that start from v1.2.4.
- Builds stay ad-hoc signed. A future change of signing identity changes
  the CDHash rules and needs its own transition plan.

## CI coverage (simulated Gatekeeper)

`ci/ota-install-test.sh`, all with real processes and the real helper:

- `startup`: every OTA install leaves no quarantine on the app; a
  predecessor process that connected before a failed update reconnects
  after rollback without a restart (`--post-update-recovery`); plus the
  existing failure and rollback cases.
- `gatekeeper`: a blocked coordinated launch is simulated by holding the
  successor's handover lease, so the app started with the transaction
  argument exits without confirming. A build launched outside
  Applications does not confirm. Opening SwanBar from Applications with
  no arguments confirms; the update commits with one GUI instance, user
  data intact and no quarantine.
- `recovery` and `legacy`: unchanged, including reboot and coordinator
  crash recovery and the v1.2.2 coordinator transition.

CI cannot reproduce Gatekeeper assessment itself. That is covered only
by the physical procedure below.

## Physical Mac procedure (owner)

Use an unpublished candidate built by the release workflow. Do not
change published releases or tags.

1. Install v1.2.4 from its DMG over v1.2.3. Open Anyway is expected once.
   Confirm the VPN connects without re-entering credentials.
2. Install a v1.2.5 candidate through Settings → Software Update.
   - [ ] No Open Anyway prompt.
   - [ ] `xattr -l /Applications/SwanBar.app` shows no
     `com.apple.quarantine`.
   - [ ] One SwanBar in the menu bar; the VPN reconnects; profiles and
     credentials are intact.
3. Failure path with a candidate whose startup is made to fail (for
   example, deny the helper prompt or stop the app during the window).
   - [ ] The previous version is restored.
   - [ ] The menu shows the reconnect message, then clears it without
     quitting SwanBar, and Connect works.
   - [ ] Record the `OTARecovery` log line:
     `log show --last 10m --predicate 'subsystem == "io.github.abu-abbas.SwanBar" AND category == "OTARecovery"'`
4. With Gatekeeper on, if macOS still blocks an OTA launch: approve with
   Open Anyway, then open SwanBar from Applications within a minute.
   - [ ] The update completes instead of rolling back.
