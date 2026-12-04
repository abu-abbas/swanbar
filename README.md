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
- **Connection details**: virtual IP, public IP, DNS servers pushed by the gateway, and an
  optional internal hostname test that shows whether internal access really works.
- **Multiple profiles**: switch the active profile from the popover.
- **FortiClient-style settings**: Connection Name, Remote Gateway, Pre-shared Key, and
  XAuth credentials up front. Advanced settings mirror FortiClient's Phase 1 and Phase 2
  options: encryption and authentication proposal rows, DH groups, key lifetimes, DPD, and
  NAT Traversal.
- **Secrets in the Keychain**: the PSK and XAuth password are stored in the macOS
  Keychain, never in a plain config file in your settings. They are only written into
  strongSwan's runtime config when you connect.
- **Split DNS**: internal domains are resolved through the DNS servers the gateway pushes,
  while everything else keeps using your local network's DNS.
- **Kernel updates**: check for and install newer strongSwan versions from Settings,
  similar to how Clash clients update their core.
- **Diagnostics**: one click saves SAs, policies, interfaces, and routes to
  `~/Library/Logs/SwanBar/` for troubleshooting.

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

## Usage

1. Click the SwanBar icon in the menu bar, then **Settings**.
2. Select a profile or add a new one with **+**.
3. Fill in the **Connection** section: name, remote gateway, pre-shared key, and XAuth
   username and password.
4. Open **Advanced Settings** if your gateway uses non-default proposals, and add your
   internal domains (for example `intranet.example.com`) under **Internal domains** to
   enable split DNS.
5. Click **Save**, then flip the toggle in the popover to connect.

## How it works

| Piece | What it does |
| --- | --- |
| Profiles | Non-secret settings are stored as JSON in `~/Library/Application Support/SwanBar/`. |
| Secrets | PSK and XAuth password live in the Keychain under the `com.swanbar.vpn` service. |
| strongSwan config | On connect, SwanBar renders `/opt/homebrew/etc/swanctl/conf.d/swanbar.conf` and loads it with `swanctl`. |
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
- While connected, `swanbar.conf` contains the PSK and XAuth password so strongSwan can
  read them.

## Troubleshooting

- **Connected but internal sites don't load**: add the internal domains under Advanced
  Settings → Internal domains. Without split DNS, macOS may resolve internal names through
  your local DNS and get public addresses instead.
- **Something else fails**: click **Diagnostics** in the popover and check the saved log
  for the `swanctl --list-sas` output, interfaces, and routes.

## Limitations

- IKEv1 Aggressive Mode with PSK + XAuth is the only supported setup today.
- Requires strongSwan from Homebrew at `/opt/homebrew`.
