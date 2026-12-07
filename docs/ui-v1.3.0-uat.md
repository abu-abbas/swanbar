# v1.3.0 UI/UX layout UAT (issue #17)

CI builds and unit-tests this change but cannot show how it looks or how the windows
behave under a real window server. Run these on a physical Mac before review.

## Window sizing (P0)

For **Settings** (480 pt wide, initial 630 pt, minimum 400 pt) and **VPN Diagnostics**
(760 pt wide, initial 580 pt, minimum 460 pt):

1. Drag the left, right and each corner edge. Only the height changes; the width stays put.
2. The green zoom button is disabled. Window > Zoom and double-clicking the title bar do not widen the window.
3. Full screen is unavailable (no Enter Full Screen, no green-button tiling menu, no split view).
4. Drag the window to a screen edge and try Window > Move & Resize tiling. Note whether the width changes.
5. Shrink to the minimum height: content scrolls vertically, nothing is clipped, the Diagnostics sidebar, header (Run Tests) and footer (Copy Redacted Report) stay pinned.
6. Make the window tall, quit SwanBar, reopen it: the height is restored and the width is still fixed.
7. Move the window to a smaller display (or lower the resolution): the window fits the visible screen.

## Menu bar popover (P1)

- Popover is 340 pt wide, fits its content, cannot be resized and keeps the native translucent menu bar background in Light and Dark.
- Profile selector shows the profile name above the VPN username on two lines, with a trailing chevron and no shield icon. Try a very long name and username: each line truncates on its own and the selector height stays the same. A profile without a username shows "No username set".
- The whole selector opens the profile menu while disconnected and is locked while connecting, connected or disconnecting.
- Disconnected: no traffic graph. Connected: separate down/up readings; the graph (download in the accent colour, upload in orange) appears once real samples arrive.
- A long connection error or recovery message wraps in full and can be selected and copied.
- Connect/Disconnect is a full-width rounded rectangle, not a pill. Diagnostics, Settings and Quit keep their icons.

## Settings and Diagnostics (P1)

- Settings groups: Profiles, Privacy & Appearance, Software Update, VPN Engine (status on the left with Check Engine and Reinstall… on the right, then Engine and Version rows; the check or setup output appears below them only after one runs).
- Appearance: System, Light and Dark each apply at once and persist after relaunch.
- Add/Edit Profile: fields, order, validation and actions unchanged (it now uses the 480 pt Settings width).
- Diagnostics pages: Overview, Connectivity, Throughput, History, Export. Metrics that were not measured read "Not measured", never 0. Throughput still needs the endpoint and confirmation and never runs by itself.
- Run a test on one profile, switch to another: Overview, Connectivity and Throughput show only the active profile's reports, with their test time and VPN state at test time. Copy Redacted Report copies the report the page shows (the footer names it); History and Export copy the report picked in History.

## Window focus and Dock icon (P1)

- With Finder or another app in front, open Settings from the popover (footer, Manage Profiles… and the update arrow) and Diagnostics: the window opens in front of the other app and is focused.
- Leave Settings open, switch to another app, then click Settings in the popover again: the existing window comes forward.
- While Settings or Diagnostics is open, SwanBar shows in the Dock and in Command-Tab; clicking the Dock icon brings its window forward.
- Open both windows, close one: the Dock icon stays. Close the other: the Dock icon and the app menu disappear and SwanBar stays in the menu bar.
- Minimize Settings to the Dock and restore it: the Dock icon stays while it is minimized and the window comes back at the same size.
- Close the last window, then open it again from the popover: it comes to the front and the Dock icon returns. Repeat a few times; no Dock icon is left behind with no window open.
- With a verified update available, the popover's update arrow opens Settings in front at Software Update.
- The windows sit at the normal level: another app clicked afterwards goes on top of them (not always on top).
- While connected, opening and closing these windows does not drop or reconnect the VPN, and the OTA check/install flow behaves as before.

## Evidence for the PR

- Screenshots in Light and Dark of the popover, Settings and each Diagnostics page.
- Settings and Diagnostics at minimum, default and tall heights.
- Activity Monitor memory for SwanBar idle and connected, before (v1.2.x) and after.
- Regression pass: connect/disconnect, session recovery, credentials, diagnostics, OTA check/download/install, local signed update.
