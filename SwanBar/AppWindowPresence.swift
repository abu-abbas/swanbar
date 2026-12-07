//
//  AppWindowPresence.swift
//  SwanBar
//
//  SwanBar lives in the menu bar (LSUIElement), so on its own it never becomes the active
//  app and its windows open behind whatever the person is using. While Settings or
//  Diagnostics is open it acts like a regular app instead: the window comes to the front
//  at its normal level, and SwanBar shows in the Dock and in Command-Tab. Once the last of
//  those windows closes, it goes back to the menu bar only. The VPN session is not touched.
//

import AppKit

enum AppWindowPresence {
    private static var ledger = WindowPresenceLedger<ObjectIdentifier>()
    /// Weak, so a window released without a close notification drops out by itself.
    private static let windows = NSHashTable<NSWindow>.weakObjects()

    /// Called when a Settings or Diagnostics window appears or becomes key again.
    static func windowShown(_ window: NSWindow, bringToFront: Bool) {
        windows.add(window)
        ledger.shown(ObjectIdentifier(window))
        updateActivationPolicy()
        guard bringToFront else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Called when a Settings or Diagnostics window closes or its content is torn down.
    static func windowClosed(_ window: NSWindow) {
        windows.remove(window)
        ledger.closed(ObjectIdentifier(window))
        updateActivationPolicy()
    }

    /// Activates SwanBar after a window is opened from the menu bar, so a window that was
    /// already open behind other apps comes forward too.
    static func activateAfterOpening() {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private static func updateActivationPolicy() {
        let alive = Set(windows.allObjects.map { ObjectIdentifier($0) })
        ledger.keep { alive.contains($0) }
        let wanted: NSApplication.ActivationPolicy = ledger.showsInDock ? .regular : .accessory
        if NSApp.activationPolicy() != wanted {
            NSApp.setActivationPolicy(wanted)
        }
    }
}
