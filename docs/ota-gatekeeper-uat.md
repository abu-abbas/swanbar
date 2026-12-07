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

- Which of these left XPC broken after rollback on the physical Mac: a
  cached connection or stale state from the window, the running process
  no longer validating after its bundle was replaced by a copy, or the
  helper endpoint being replaced twice. In CI a real process that kept
  running from its replaced bundle reconnected on the first fresh
  connection after rollback (`recovered(attempt: 1)`), which points at
  the cached connection and argues against the second cause, but CI does
  not reproduce the physical Mac. Recovery handles all three and logs,
  under the `OTARecovery` category, which branch succeeded.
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
2. **Confirmation without the launch argument (best effort).** If the
   coordinated launch is refused or exits, the coordinator no longer rolls
   back at once; it keeps the same 60 second window. Opening SwanBar from
   Applications during that window can confirm the pending transaction,
   whether macOS starts the new bundle or only reopens or activates the
   running predecessor, which then starts the installed build. The
   predecessor compares the CDHash it recorded at launch with the installed
   bundle: signing information is read through the bundle on disk, so a
   later read would already return the replacement's hash. The helper accepts confirmation
   only from the installed candidate CDHash (the existing listener
   requirement) and from the user recorded as authorizing the update.
   Transactions begun by v1.2.3 or earlier coordinators have no such
   record and are refused. This does not extend the window and is not a
   durable approval state: if approval comes later, the update rolls back
   and must be retried. It is a fallback, not a promise.
3. **Post-rollback recovery.** After a failed update the predecessor
   drops its connection, waits for the recovery job to finish, checks
   that Applications, the helper, the engine and `trusted-client` match
   this process, then retries a fresh authenticated connection up to four
   times. Connect stays disabled until that succeeds. On success the
   VPN session is reconciled like a cold start. If identity matches but
   every fresh connection is refused, SwanBar relaunches itself once from
   Applications through the existing duplicate-safe handover. On an
   identity mismatch it asks for the official DMG.

4. **Honest failure reporting.** The coordinator marks when it starts
   replacing the app and when it restored the previous version. The app
   says nothing changed only when replacement never began (cancelled or
   denied authorization, preflight, verification). It starts post-rollback
   recovery only when replacement began, and says the previous version is
   back only after recovery has verified identity and helper health.
5. **Owner test path.** Settings → Software Update → Install From Files…
   takes `manifest.json`, `manifest.sig` and the OTA archive from a
   folder, for example the assets of an unpublished draft release. They
   pass the same production key, build floor, size and SHA-256 checks as
   a published update, then the same privileged installer. There is no
   trust override.

Removing synthetic quarantine is a trust-policy change for authenticated
OTA artifacts only. It is not equivalent to notarization, and macOS may
still assess a build in situations this project does not control.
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
- `startup` also asserts the replacement and restore markers on failed
  installs, and that preflight and verification failures never report a
  replacement.
- `gatekeeper`: a blocked coordinated launch is simulated by holding the
  successor's handover lease, so the app started with the transaction
  argument exits without confirming. The real predecessor GUI runs
  throughout. Late approval (blocked for the whole window) rolls back and
  a later open installs nothing. Within the window, a build launched
  outside Applications does not confirm; opening SwanBar from
  Applications confirms, and the update commits with one GUI instance,
  user data intact and no quarantine.
- Unit tests: outcome classification (cancelled, preflight, restored,
  unknown, pending recovery) and the local-file verifier (wrong key,
  rollback, tampered archive, symlink, missing files).

Not covered by CI: a launch that `launchctl asuser` itself refuses.
That path now only logs and keeps waiting; it is covered by code review
and the physical procedure.
- `recovery` and `legacy`: unchanged, including reboot and coordinator
  crash recovery and the v1.2.2 coordinator transition.

CI cannot reproduce Gatekeeper assessment itself. That is covered only
by the physical procedure below.

## Physical Mac procedure (owner)

Do not change published releases or tags. Do not claim OTA fixed until
steps 2 to 4 pass on a physical Mac.

Prepare the candidates with the release workflow, which leaves an
unpublished draft. Download its signed OTA assets into a folder:

```sh
gh release download <draft tag> --repo abu-abbas/swanbar \
  --pattern manifest.json --pattern manifest.sig --pattern 'SwanBar-*-ota.zip' --dir ~/swanbar-candidate
```

1. Install v1.2.4 from its DMG over v1.2.3. This step is manual by design:
   the v1.2.3 coordinator would still quarantine the update. Open Anyway
   is expected once. Confirm the VPN connects without re-entering
   credentials.
2. From v1.2.4, Settings → Software Update → Install From Files…, choose
   the folder of a newer candidate, then Install and Relaunch.
   - [ ] No Open Anyway prompt.
   - [ ] `xattr -l /Applications/SwanBar.app` shows no
     `com.apple.quarantine`.
   - [ ] One SwanBar in the menu bar; the VPN reconnects; profiles and
     credentials are intact.
3. Cancel the administrator prompt for a candidate.
   - [ ] Settings says the update was cancelled; no reconnect message,
     Connect stays available.
4. Failure path, when a candidate fails to start (CI forces this with
   broken candidates; a production-signed one cannot be made to fail on
   purpose, so record it whenever it happens):
   - [ ] The previous version is restored.
   - [ ] The menu shows the reconnect message, then clears it without
     quitting SwanBar, and Connect works.
   - [ ] Record the `OTARecovery` log line:
     `log show --last 10m --predicate 'subsystem == "io.github.abu-abbas.SwanBar" AND category == "OTARecovery"'`
5. Optional, with Gatekeeper on: if macOS blocks an OTA launch, approve
   with Open Anyway and open SwanBar from Applications within the window.
   Record whether the update completes or rolls back. Either outcome is
   acceptable as long as one SwanBar remains and Connect works.
