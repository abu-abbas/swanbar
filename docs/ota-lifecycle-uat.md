# OTA handover and recovery acceptance

## Evidence

The v1.2.2 owner update installed and was then blocked by macOS. Open
Anyway was followed by two status items, a truncated startup cleanup
error, a helper mismatch, and a missing-credentials message. There is
no process capture proving which executable each item represented.

The old code used LaunchServices with a new instance and constructed
the successor VPN model before confirming startup. That model could
probe and clean up while the predecessor was waiting for the helper
and the root transaction still blocked normal engine operations.
The helper check compares bundled and installed bytes. An old process
observing the replacement can legitimately see different bytes.
The previous Keychain API returned nil for every read failure,
including denied access. These code paths explain plausible failure
mechanisms; attribution of each physical-Mac symptom remains open.

The OTA archive has no xattrs. The privileged extractor explicitly
sets quarantine on the authenticated staged .app before replacement.
The installer retains quarantine on the user-facing app. Only its
validated launch payloads are handled by the existing quarantine
policy. Ad-hoc signing may still require approval for a new build.
If startup is blocked and the transaction rolls back, wait for recovery
and reopen the restored copy in Applications. Confirm its version.
Use an official DMG as the transition path if v1.2.2 OTA cannot finish.
Use macOS Open Anyway only for the expected, verified SwanBar build
when prompted. Never approve an unknown copy.

## Owner checklist

- [ ] Upgrade v1.2.2 to the v1.2.3 candidate. Record the versions, builds,
  helper result, and whether Gatekeeper requested approval.
- [ ] If macOS blocks launch, verify the update is not reported successful
  and either completes with authenticated startup or rolls back.
- [ ] Try opening SwanBar via Finder or Dock while updating. Verify one
  active user-facing process and one menu bar item after startup.
- [ ] Confirm the app was launched from Applications and no VPN engine
  setup is required. If Keychain prompts, allow access for the expected
  build. Check that profiles and both credentials are accessible without
  re-entry.
- [ ] Verify IKEv1 PSK+XAuth, split DNS, office web and database access,
  then disconnect and verify cleanup.
- [ ] On a disposable Mac, interrupt startup, verify the previous version
  resumes, and confirm its helper, profiles and credentials still work.
- [ ] Repeat with a newer build that also supports handover. Compare app,
  helper and charon process counts and memory before and after idle.
  Confirm no recovery process or pending transaction remains.

The older predecessor does not implement the user lease or its UI
gating. The new successor waits for it to exit after acknowledging
health. A successful transition from v1.2.2 does not establish the
behavior of upgrades where both versions implement the handover.


## Legacy source fixture

The legacy CI job builds the v1.2.2 app and helper from the exact published
source commit with fixture build numbers and a temporary signing pin. A
CI-only launch trigger drives the legacy application's verified snapshot,
staging, and installer call. Noninteractive sudo replaces the admin dialog
on the disposable runner. The predecessor exits itself when installation
returns successfully. CI verifies distinct binaries, installed app and
helper bytes, the engine, and one successor holding the GUI lease. Actual
Gatekeeper approval and login Keychain access remain physical Mac checks.
