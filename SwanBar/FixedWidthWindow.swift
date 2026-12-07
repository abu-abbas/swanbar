//
//  FixedWidthWindow.swift
//  SwanBar
//
//  Enforces issue #17's fixed-width, height-only rule on the hosting NSWindow itself,
//  not only on an inner SwiftUI frame: native min and max content sizes share the fixed
//  width, the maximum height follows the visible screen, full screen and tiling are off,
//  zoom is disabled, and restored or moved frames are brought back to the width and onto
//  the screen once no drag is in progress.
//

import AppKit
import SwiftUI

extension View {
    /// Keeps the hosting window at `policy.width` and lets only its height change.
    func fixedWidthWindow(_ policy: WindowSizePolicy) -> some View {
        frame(width: policy.width)
            .frame(minHeight: policy.minHeight, maxHeight: .infinity)
            .background(FixedWidthWindowAccessor(policy: policy))
    }
}

private struct FixedWidthWindowAccessor: NSViewRepresentable {
    let policy: WindowSizePolicy

    func makeNSView(context: Context) -> FixedWidthWindowView { FixedWidthWindowView(policy: policy) }
    func updateNSView(_ view: FixedWidthWindowView, context: Context) {}

    static func dismantleNSView(_ view: FixedWidthWindowView, coordinator: Void) {
        view.tearDown()
    }
}

final class FixedWidthWindowView: NSView {
    private let policy: WindowSizePolicy
    private weak var configuredWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var adjusting = false
    /// False once the configured window has closed, until it is shown again.
    private var windowIsOpen = false

    init(policy: WindowSizePolicy) {
        self.policy = policy
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window !== configuredWindow else { return }
        tearDown()
        guard let window else { return }
        configuredWindow = window
        windowIsOpen = true
        configure(window)
        // SwiftUI may apply its default or restored size after the view attaches,
        // so the saved height and width correction run once it has settled. By then the
        // window may have closed or been replaced; only a current, open window is
        // restored, registered and brought forward.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.configuredWindow === window, self.windowIsOpen else { return }
            self.restore(window)
            AppWindowPresence.windowShown(window, bringToFront: true)
        }
    }

    /// Stops observing the configured window and removes it from the Dock bookkeeping.
    /// Runs when the view moves to another window or none, and when SwiftUI dismantles it.
    func tearDown() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        if let previous = configuredWindow { AppWindowPresence.windowClosed(previous) }
        configuredWindow = nil
        windowIsOpen = false
    }

    private func configure(_ window: NSWindow) {
        window.styleMask.insert(.resizable)
        window.collectionBehavior.remove([.fullScreenPrimary, .fullScreenAuxiliary])
        window.collectionBehavior.insert([.fullScreenNone, .fullScreenDisallowsTiling])
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        applyLimits(window)

        let center = NotificationCenter.default
        let windowEvents = [NSWindow.didEndLiveResizeNotification, NSWindow.didResizeNotification,
                            NSWindow.didChangeScreenNotification]
        for name in windowEvents {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.windowChanged(note.name) }
            })
        }
        // The Dock icon stays while a Settings or Diagnostics window is open (see AppWindowPresence).
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                self?.windowIsOpen = false
                if let window { AppWindowPresence.windowClosed(window) }
            }
        })
        observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                self?.windowIsOpen = true
                if let window { AppWindowPresence.windowShown(window, bringToFront: false) }
            }
        })
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowChanged(NSApplication.didChangeScreenParametersNotification) }
        })
    }

    /// Native limits do the enforcement during a drag: the content width is both the minimum
    /// and the maximum, and the height may range from the minimum up to what the screen
    /// can show. SwiftUI's `.contentMinSize` resizability supplies the same minimum.
    private func applyLimits(_ window: NSWindow) {
        let available = availableContentHeight(window)
        let minimum = available.map { min(policy.minHeight, $0) } ?? policy.minHeight
        let maximum = available.map { max($0, minimum) } ?? CGFloat.greatestFiniteMagnitude
        if window.contentMinSize != NSSize(width: policy.width, height: minimum) {
            window.contentMinSize = NSSize(width: policy.width, height: minimum)
        }
        if window.contentMaxSize != NSSize(width: policy.width, height: maximum) {
            window.contentMaxSize = NSSize(width: policy.width, height: maximum)
        }
    }

    private func restore(_ window: NSWindow) {
        let saved = UserDefaults.standard.object(forKey: policy.heightKey) as? Double
        setContentHeight(saved.map { CGFloat($0) }, in: window)
    }

    /// Nothing is corrected while the person drags: the native limits already hold the width.
    /// Programmatic, restored and screen changes are brought back to the fixed width and onto
    /// the visible screen once they happen.
    private func windowChanged(_ event: Notification.Name) {
        guard !adjusting, let window = configuredWindow else { return }
        applyLimits(window)
        if event == NSWindow.didEndLiveResizeNotification {
            UserDefaults.standard.set(Double(window.contentRect(forFrameRect: window.frame).height),
                                      forKey: policy.heightKey)
        }
        guard !window.inLiveResize else { return }
        setContentHeight(window.contentRect(forFrameRect: window.frame).height, in: window)
    }

    /// Sets the content to the fixed width and a clamped height, keeping the top-left
    /// corner in place and the whole window on the visible screen.
    private func setContentHeight(_ proposed: CGFloat?, in window: NSWindow) {
        let height = policy.height(proposed, available: availableContentHeight(window))
        let frameSize = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: policy.width, height: height)).size
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let target = WindowSizePolicy.place(frameSize, top: window.frame.maxY, left: window.frame.minX, within: visible)
        guard abs(target.minX - window.frame.minX) > 0.5 || abs(target.minY - window.frame.minY) > 0.5
                || abs(target.width - window.frame.width) > 0.5 || abs(target.height - window.frame.height) > 0.5 else { return }
        adjusting = true
        window.setFrame(target, display: true, animate: false)
        adjusting = false
    }

    /// The tallest content area the window's screen can show below the menu bar and above the Dock.
    private func availableContentHeight(_ window: NSWindow) -> CGFloat? {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame, !visible.isEmpty else { return nil }
        let chrome = window.frame.height - window.contentRect(forFrameRect: window.frame).height
        return visible.height - chrome
    }
}
