# SwanBar

A minimal macOS menu bar client for **IPsec VPNs**, built on top of
[strongSwan](https://www.strongswan.org). It was made as a friendlier replacement for
FortiClient when connecting to FortiGate gateways that use the classic
**IKEv1 Aggressive Mode + Pre-Shared Key + XAuth** setup.

SwanBar does not implement IKE itself. It ships its own build of strongSwan (`charon` +
`swanctl`, the "VPN engine") and adds a native, Clash-style menu bar UI on top. Homebrew
isn't needed.

## Features

- **Menu bar popover**: one toggle to connect or disconnect, live upload and download
  traffic graph, and status at a glance. No Dock icon.
- **Connection checklist**: gateway reachability, authentication, and tunnel status
  while connecting.
- **Connection details**: virtual IP, DNS servers pushed by the gateway, and an optional
  internal hostname test that shows whether internal access really works. The public IP
  is shown too if you turn it on under Settings → Privacy.
- **Multiple profiles**: switch the active profile from the popover.
- **FortiClient-style settings**: Connection Name, Remote Gateway, Pre-shared Key, and
  XAuth credentials up front. Advanced settings mirror FortiClient's Phase 1 and Phase 2
  options: encryption and authentication proposal rows, DH groups, key lifetimes, DPD, and
  NAT Traversal.
- **Secrets in the Keychain**: the PSK and XAuth password are stored in the macOS
  Keychain, never in a plain config file in your settings. When you connect they are
  handed to the privileged helper, which loads them into strongSwan through a root-only
  file it deletes as soon as they're loaded.
- **Split DNS**: internal domains are resolved through the DNS servers the gateway pushes,
  while everything else keeps using your local network's DNS.
- **Bundled VPN engine**: strongSwan and OpenSSL built from pinned upstream sources, installed
  root-owned under `/Library/SwanBar` and checked from Settings → VPN Engine.
- **Diagnostics**: one click saves SAs, policies, interfaces, and routes to
  `~/Library/Logs/SwanBar/` for troubleshooting, with your username, local ID and gateway
  replaced by placeholders.

## Requirements

- macOS 27 or later on Apple silicon
- An administrator account, once, to set up the VPN engine. After that, connecting and
  disconnecting don't ask for a password.

## Building

The app, its privileged helper and the VPN engine are built with:

```sh
engine/build.sh build/engine            # strongSwan + OpenSSL from pinned sources
tools/build-app.sh build/engine build/app
```

`engine/build.sh` needs Xcode's command line tools only (no Homebrew). The versions and
checksums it builds are pinned in `engine/versions.env`. Running the `SwanBar` scheme from
Xcode works for UI work, but it has no engine, so it can't connect.

The build is ad-hoc signed, so it is meant for the Mac it was built on.

### The VPN engine

- strongSwan is configured with `--disable-defaults` and only the plugins SwanBar's setup
  needs: `openssl nonce random kernel-pfkey kernel-pfroute osx-attr
  socket-default vici xauth-generic unity`, the same kernel plugins as Homebrew's build, so ESP
  stays in the macOS kernel. IKEv1 is turned on explicitly
  (`--enable-ikev1`; strongSwan 6.1 leaves it off by default) and IKEv2 off. OpenSSL is
  linked statically.
- It's compiled with the hardening flags Apple clang supports (`-fstack-protector-strong`,
  `-D_FORTIFY_SOURCE=2`, `-ftrivial-auto-var-init=zero`), and `engine/check-engine.sh`
  fails the build if any binary, library, plugin, rpath or config refers to Homebrew,
  `/usr/local` or the build machine.
- CI also builds an AddressSanitizer/UndefinedBehaviorSanitizer variant (never shipped)
  and runs real IKEv1 Aggressive + PSK + XAuth negotiations through it against a test
  gateway (`ci/sanitizer-test.sh`).
- Each build writes a CycloneDX SBOM (`sbom.cdx.json`). CI and a daily workflow check it
  against NVD (`tools/cve_scan.py`); the daily scan opens a `security` issue for each new
  CVE. A CVE that doesn't affect SwanBar can be listed with a reason in
  `engine/cve-allowlist`. Setting an `NVD_API_KEY` secret makes the scan faster.
- Licenses: strongSwan is GPL-2.0-or-later and OpenSSL is Apache-2.0. Their license
  texts are in the app (`Contents/Resources/Install/licenses`), and every release has the
  exact source archives attached; `engine/build.sh` at the release tag builds them.

### CI and releases

Every pull request to `main` runs the **CI** workflow (`.github/workflows/ci.yml`), which
runs `swift test`, builds the engine (with the dependency check and CVE scan), runs the
sanitizer negotiation test, builds the app, and installs it on a clean Mac with Homebrew
hidden and over an older Homebrew-based setup. Make its **Build and test** check required on `main`
(Settings → Rules → Rulesets, or branch protection) so a pull request can only be merged
once it passes. CI doesn't run again on `main` after the merge, and the release build
doesn't rerun the tests.

After merging, run the **Release** workflow on `main` and select the version bump.
The workflow builds the exact dispatch commit, signs the OTA manifest, and forwards
the verified DMG, OTA, and engine assets to a separate job that creates a GitHub
draft with generated release notes. The release job first creates a semantic
version tag at the full build SHA and verifies that the draft and signed
artifact URL use that tag. It removes **UNVERIFIED – DO NOT PUBLISH** only
after checking the tag again and comparing every uploaded digest. The final
update supplies the tag and target SHA explicitly, then reads the draft back
by release ID. If final verification fails, the workflow checks or restores
the warning on that draft and reports when it cannot confirm the warning.
Publication remains a manual owner action.

The in-app update notes (Settings → Software Update → What's New) list the pull
requests merged into `main` since the previous release tag, taken from the merge
commits by `tools/ota-release-notes.py`. That plain-text list is signed into the OTA
manifest with the rest of the release, so editing the GitHub release text afterwards
doesn't change what the app shows. The signer refuses notes over 4,000 bytes or with
control or invisible formatting characters, and the app shows them verbatim (no
Markdown, links or HTML), capped at 30 lines.

If a run fails:

1. Use the run log to identify the exact tag, build SHA, and draft ID if one
   was created. Leave the draft unpublished and preserve the logs.
2. If a failed draft exists, an owner may delete only that verified draft ID
   after inspection. Preserve the associated tag when it resolves to the
   correct build SHA.
3. If the tag exists at the current `main` SHA and there is no release or
   draft for it, dispatch the workflow on `main` with that exact `resume_tag`.
   Recovery rebuilds at the same SHA and creates a new draft. It refuses to
   move the ref or overwrite any release or asset.
4. If the tag points elsewhere or `main` has advanced, stop and reconcile
   with the repository owner. The workflow refuses to bump past an orphaned
   tag or silently reuse a mismatched ref.

See [OTA hotfix validation](docs/ota-reliability-uat.md) for the production
download and owner release checks.


The release build is ad-hoc signed and not notarized, so macOS blocks
the DMG install on first launch. Allow it under System Settings → Privacy & Security → **Open Anyway**,
or remove the quarantine flag:

```sh
xattr -dr com.apple.quarantine /Applications/SwanBar.app
```

In-app updates that start from v1.2.4 or later install without quarantine,
because the privileged helper has already verified the Ed25519 signature,
SHA-256, archive and code signature of the new build. They do not ask for
Open Anyway again. Updates that start from v1.2.3 or earlier still use the
older installer: install v1.2.4 from the DMG once. See
[OTA and Gatekeeper](docs/ota-gatekeeper-uat.md).

### Tests

The shared core (config renderer, secret files, process runner, split DNS, install
checks, the Homebrew migration checks) has unit tests that run without Xcode's app target:

```sh
bash ci/ota-test-fixture.sh swift test
```

## Usage

1. Move SwanBar to Applications and open it. Click **Set Up VPN Engine…** in the popover
   and enter your administrator password once.
2. Click the SwanBar icon in the menu bar, then **Settings**.
3. Select a profile or add a new one with **+**.
4. Fill in the **Connection** section: name, remote gateway, pre-shared key, and XAuth
   username and password.
5. Open **Advanced Settings** if your gateway uses non-default proposals. 3DES, MD5,
   SHA-1 and DH groups 1, 2 and 5 are only offered after you turn on **Allow legacy
   algorithms**. Add your internal domains (for example `intranet.example.com`) under **Internal domains** to
   enable split DNS.
6. Click **Save**, then flip the toggle in the popover to connect.

## How it works

| Piece | What it does |
| --- | --- |
| Profiles | Non-secret settings are stored as JSON in `~/Library/Application Support/SwanBar/`. |
| Secrets | PSK and XAuth password live in the Keychain under the `com.swanbar.vpn` service. |
| VPN engine | strongSwan under `/Library/SwanBar/engine/versions/<id>` (with `current` pointing at the one in use), owned by root. `charon` is a LaunchDaemon that only runs while you're connected. |
| Privileged helper | `/Library/PrivilegedHelperTools/io.github.abu-abbas.SwanBar.helper`, started on demand over XPC. It only accepts connections from the SwanBar build it was installed with (bundle ID and code hash), starts `charon` on connect, loads the connection, and on disconnect takes the tunnel down, removes split DNS and stops `charon`. It exits after 30 seconds without a client. |
| strongSwan config | The helper renders the connection into `/Library/SwanBar/state` (root-only), loads it over `charon`'s root-only control socket, and deletes it right away. |
| Split DNS | For each internal domain, SwanBar writes `/etc/resolver/<domain>` pointing at the VPN's DNS servers and removes it on disconnect. Only files marked `# managed by SwanBar` are ever removed. |

If you quit SwanBar while connected, the tunnel stays up, and SwanBar picks it up again the
next time it launches. If the tunnel is gone by then, or drops on its own, the helper
removes split DNS and stops `charon`, which drops the credentials it held.

### Moving from Homebrew's strongSwan

Versions before the bundled engine drove Homebrew's strongSwan. Setting up the engine
migrates from that:

- If a VPN engine is running (a Homebrew `charon` an older SwanBar started, or SwanBar's
  own), SwanBar asks first, because stopping it drops any tunnel that's up. Without a yes
  nothing is stopped. The Homebrew `charon` is stopped with SIGTERM; nothing from Homebrew
  is run as root.
- If Homebrew's strongSwan runs as a `brew services` job, setup stops and asks you to run
  `sudo brew services stop strongswan` first.
- Homebrew's strongSwan is never uninstalled or changed. Settings shows a note if it's
  still installed; remove it with `brew uninstall strongswan` if nothing else needs it.
- `/etc/resolver` is put back to `root:wheel 755` only if it's exactly what older versions
  set (`admin`, `775`), and only resolver files marked `# managed by SwanBar` are removed.
  The `swanbar.conf` older versions left in Homebrew's `swanctl` folder is removed.
- Profiles and Keychain items aren't touched. Because the new build has a different code
  signature, macOS may ask once whether SwanBar may use its Keychain items; choose
  **Always Allow**.
- Setup is transactional: if any step or the final check (engine starts, required plugins
  load, nothing from Homebrew or `/usr/local` is loaded) fails, the previous install is
  put back. Running it again is safe.

To remove SwanBar's privileged parts (not the app, profiles, Keychain items or Homebrew):

```sh
sudo /bin/bash /Applications/SwanBar.app/Contents/Resources/Install/uninstall.sh --allow-disconnect
```

## Security notes

- SwanBar is **not sandboxed**: it talks to its privileged helper and runs a few read-only
  system tools (`ping`, `scutil`, `ifconfig`, `netstat`), which App Sandbox doesn't allow.
  The app has the hardened runtime.
- Everything that runs as root (helper, engine, LaunchDaemons, `/Applications/SwanBar.app`)
  is owned by `root:wheel` and not writable by anyone else; the helper refuses to work if
  that's no longer true. `charon`'s control socket and the connection file are root-only.
- The connection file holds the PSK and XAuth password only for the moment it takes to
  load it, and the secrets in it are Base64-encoded with strongSwan's `0s` prefix so no
  character in them can break the config. Profile fields are validated first, and a
  profile with an invalid value is refused with a message naming the field.
- While connected, `charon` keeps the secrets in memory, because rekeying, dead peer
  detection restarts and IKEv1 reauthentication need them. When you disconnect, or the
  tunnel drops, `charon` is stopped, so nothing holds them and nothing listens on UDP 500
  or 4500. SwanBar checks that the tunnel is really down before it says so.
- Deleting a profile also deletes its PSK and XAuth password from the Keychain.
- New profiles refuse weak algorithms (3DES, MD5, SHA-1, DH groups 1, 2 and 5) unless you
  turn on **Allow legacy algorithms** for that profile. Profiles saved by an older version
  that already use them keep working with the setting on.
- SwanBar only contacts a third-party service (api.ipify.org, to show your public IP) if
  you turn that on under Settings → Privacy.
- Diagnostic logs are saved readable by your user only (`0600`) in a folder only you can
  open (`0700`).
- Every external command SwanBar runs has a time limit and a cap on how much output it
  keeps, so a stuck or chatty command can't hang the app or grow its memory. Only the 20
  newest diagnostic logs are kept.

## Troubleshooting

- **Connected but internal sites don't load**: add the internal domains under Advanced
  Settings → Internal domains. Without split DNS, macOS may resolve internal names through
  your local DNS and get public addresses instead.
- **Set up fails or the engine looks wrong**: Settings → VPN Engine → **Check Engine**
  starts `charon`, checks its plugins and files, and stops it. From Terminal:
  `/Applications/SwanBar.app/Contents/MacOS/SwanBar --engine-status` or
  `--helper-self-test`.
- **Something else fails**: click **Diagnostics** in the popover and check the saved log
  for the `swanctl --list-sas` output, interfaces, and routes.

## Limitations

- IKEv1 Aggressive Mode with PSK + XAuth is the only supported setup today.
- Apple silicon only; the engine is built for arm64.
- The app and engine are ad-hoc signed and not notarized.
