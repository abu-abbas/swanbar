# SwanBar icon migration

Use a physical Mac with the previous release installed and SwanBar pinned to the Dock.
Record the macOS version and the appearance settings available on that Mac. macOS
controls which appearance variants it displays on each surface.

For each scenario, verify the icon in Finder, Applications, Dock, Spotlight, and
Launchpad where available. Check Light and Dark appearances and confirm the
existing Dock shortcut continues to launch the app.

- [ ] Fresh installation from the DMG.
- [ ] Manual upgrade from the previous release at the same application path.
- [ ] Secure OTA upgrade from the previous release.
- [ ] OTA rollback to the preceding app and its icon resources.
- [ ] Quit and relaunch after both upgrade paths.
- [ ] Change system appearance while the app is running.
- [ ] Check that the menu bar glyph changes with disconnected, connecting, and connected states.
- [ ] After each upgrade and rollback, confirm existing profiles and Keychain credentials still work.

If an icon is temporarily stale, record the surface and whether reopening that
surface or relaunching SwanBar refreshed it. Verify the installed bundle path and
signature before attributing the symptom to the OS. Keep the bundle intact and
leave macOS system caches and processes alone.
