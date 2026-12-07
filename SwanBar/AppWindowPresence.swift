//
//  AppWindowPresence.swift
//  SwanBar
//
//  SwanBar lives in the menu bar (LSUIElement), so on its own it never becomes the active
//  app and its windows open behind whatever the person is using. While Settings or
//  Diagnostics is open it acts like a regular app instead: the window comes to the front,
//  and SwanBar shows in the Dock and in Command-Tab. Once the last of those windows closes,
//  it goes back to the menu bar only.
//

import AppKit

enum AppWindowPresence {
    /// Settings and Diagnostics windows that are open now.
    private static var openWindows: Set<ObjectIdentifier> = []

    /// Called when a Settings or Diagnostics window appears or becomes key again.
    static func windowShown(_ window: NSWindow, bringToFront: Bool) {
        openWindows.insert(ObjectIdentifier(window))
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        guard bringToFront else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Called when a Settings or Diagnostics window closes.
    static func windowClosed(_ window: NSWindow) {
        openWindows.remove(ObjectIdentifier(window))
        guard openWindows.isEmpty, NSApp.activationPolicy() != .accessory else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    /// Activates SwanBar after a window is opened from the menu bar, so a window that was
    /// already open behind other apps comes forward too.
    static func activateAfterOpening() {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
