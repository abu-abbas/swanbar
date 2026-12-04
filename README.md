# SwanBar

A minimal macOS menu bar client for **IPsec VPNs**, built on top of
[strongSwan](https://www.strongswan.org). It was made as a friendlier replacement for
FortiClient when connecting to FortiGate gateways that use the classic
**IKEv1 Aggressive Mode + Pre-Shared Key + XAuth** setup.

SwanBar does not implement IKE itself. It drives the Homebrew-installed strongSwan
(`charon` + `swanctl`) and adds a native, Clash-style menu bar UI on top.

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
  handed to strongSwan through a short-lived config file that is deleted as soon as it
  is loaded.
- **Split DNS**: internal domains are resolved through the DNS servers the gateway pushes,
  while everything else keeps using your local network's DNS.
- **Kernel updates**: check for and install newer strongSwan versions from Settings,
  similar to how Clash clients update their core.
- **Diagnostics**: one click saves SAs, policies, interfaces, and routes to
  `~/Library/Logs/SwanBar/` for troubleshooting, with your username, local ID and gateway
  replaced by placeholders.

## Requirements

- macOS 27 or later
- [Homebrew](https://brew.sh) with strongSwan installed:

  ```sh
  brew install strongswan
  ```

- An administrator account. Starting `charon` requires root, so macOS asks for your
  password the first time you connect after a restart.

## Building

1. Open `SwanBar.xcodeproj` in Xcode.
2. Build and run the `SwanBar` scheme.

To produce a standalone app:

```sh
xcodebuild -project SwanBar.xcodeproj -scheme SwanBar -configuration Release \
  -derivedDataPath /tmp/SwanBarRelease build
ditto /tmp/SwanBarRelease/Build/Products/Release/SwanBar.app /Applications/SwanBar.app
```

The build is ad-hoc signed, so it is meant for the Mac it was built on.

### CI and releases

Every pull request to `main` runs the **CI** workflow (`.github/workflows/ci.yml`), which
runs `swift test` and builds the app. Make its **Build and test** check required on `main`
(Settings → Rules → Rulesets, or branch protection) so a pull request can only be merged
once it passes. CI doesn't run again on `main` after the merge, and the release build
doesn't rerun the tests.

Releases are manual. After merging, open Actions → **Release** → **Run workflow** on
`main` and pick which part of the version to raise (patch by default). The workflow takes
the latest `v*` tag, raises the version (the first release uses `MARKETING_VERSION` from
the Xcode project, so `v1.0.0`), sets the build number to the number of commits on `main`,
builds SwanBar, packages it as a `.dmg`, tags that commit and publishes a GitHub release
(`.github/workflows/release.yml`). The release notes are written automatically from the
pull requests merged since the last release, grouped by label (`.github/release.yml`).
Nothing is committed back to `main`.

The release build is ad-hoc signed and not notarized, so macOS blocks
it on first launch. Allow it under System Settings → Privacy & Security → **Open Anyway**,
or remove the quarantine flag:

```sh
xattr -dr com.apple.quarantine /Applications/SwanBar.app
```

### Tests

The config renderer and the secret file helper have unit tests that run without Xcode's
app target:

```sh
swift test
```

## Usage

1. Click the SwanBar icon in the menu bar, then **Settings**.
2. Select a profile or add a new one with **+**.
3. Fill in the **Connection** section: name, remote gateway, pre-shared key, and XAuth
   username and password.
4. Open **Advanced Settings** if your gateway uses non-default proposals. 3DES, MD5,
   SHA-1 and DH groups 1, 2 and 5 are only offered after you turn on **Allow legacy
   algorithms**. Add your internal domains (for example `intranet.example.com`) under **Internal domains** to
   enable split DNS.
5. Click **Save**, then flip the toggle in the popover to connect.

## How it works

| Piece | What it does |
| --- | --- |
| Profiles | Non-secret settings are stored as JSON in `~/Library/Application Support/SwanBar/`. |
| Secrets | PSK and XAuth password live in the Keychain under the `com.swanbar.vpn` service. |
| strongSwan config | On connect, SwanBar renders `/opt/homebrew/etc/swanctl/conf.d/swanbar.conf` (mode `0600`), loads it with `swanctl`, and deletes it right away. On disconnect, or if connecting fails, it reloads `swanctl` so `charon` drops the connection and its secrets. |
| Privileges | The first connect runs `ipsec start` through a standard macOS administrator prompt, then opens the `charon` control socket and `/etc/resolver` to the `admin` group so later actions don't need a password. |
| Split DNS | For each internal domain, SwanBar writes `/etc/resolver/<domain>` pointing at the VPN's DNS servers and removes it on disconnect. Only files marked `# managed by SwanBar` are ever removed. |

`charon` keeps running after you disconnect so reconnecting doesn't prompt for a password
again. If you quit SwanBar while connected, the tunnel stays up, and SwanBar picks it up
again the next time it launches.

## Security notes

- SwanBar is **not sandboxed**. It has to run `swanctl`, `ipsec`, `brew`, and a few system
  tools, which App Sandbox does not allow.
- After the first connect, members of the `admin` group can talk to `charon` and write to
  `/etc/resolver` without a password prompt. Admin users can already do this with `sudo`,
  but keep it in mind on shared Macs.
- `swanbar.conf` holds the PSK and XAuth password only for the moment `swanctl` takes to
  load it. It is created readable by your user only (`0600`), and the secrets in it are
  Base64-encoded with strongSwan's `0s` prefix so no character in them can break the
  config. Profile fields are validated before the file is written, and a profile with an
  invalid value is refused with a message naming the field.
- While connected, `charon` keeps the secrets in memory, because rekeying, dead peer
  detection restarts and IKEv1 reauthentication need them. They are unloaded when you
  disconnect, and SwanBar checks that the tunnel is really down before it says so. If the
  tunnel drops on its own, they stay loaded until your next connect or disconnect, so a
  DPD restart can still bring it back. If SwanBar quit or crashed while connected and the
  tunnel is gone by the next launch, it unloads them and removes leftover split DNS files
  then.
- Deleting a profile also deletes its PSK and XAuth password from the Keychain.
- New profiles refuse weak algorithms (3DES, MD5, SHA-1, DH groups 1, 2 and 5) unless you
  turn on **Allow legacy algorithms** for that profile. Profiles saved by an older version
  that already use them keep working with the setting on.
- SwanBar only contacts a third-party service (api.ipify.org, to show your public IP) if
  you turn that on under Settings → Privacy.
- Diagnostic logs are saved readable by your user only (`0600`) in a folder only you can
  open (`0700`).
- Every external command SwanBar runs has a time limit, so a stuck `swanctl`, `brew` or
  `ping` can't hang the app.

## Troubleshooting

- **Connected but internal sites don't load**: add the internal domains under Advanced
  Settings → Internal domains. Without split DNS, macOS may resolve internal names through
  your local DNS and get public addresses instead.
- **Something else fails**: click **Diagnostics** in the popover and check the saved log
  for the `swanctl --list-sas` output, interfaces, and routes.

## Limitations

- IKEv1 Aggressive Mode with PSK + XAuth is the only supported setup today.
- Requires strongSwan from Homebrew at `/opt/homebrew`.
