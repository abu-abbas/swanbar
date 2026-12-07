//
//  AppAppearance.swift
//  SwanBar
//

import AppKit

extension AppearancePreference {
    private var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    /// Applies the choice to every SwanBar window. The menu bar icon keeps following
    /// the menu bar itself.
    func apply() {
        NSApplication.shared.appearance = appearance
    }

    /// Applies the saved choice at launch.
    static func applyStored() {
        AppearancePreference(stored: UserDefaults.standard.string(forKey: storageKey)).apply()
    }
}
