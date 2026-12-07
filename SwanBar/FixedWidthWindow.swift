//
//  FixedWidthWindow.swift
//  SwanBar
//
//  Enforces issue #17's fixed-width, height-only rule on the hosting NSWindow itself,
//  not only on an inner SwiftUI frame: no horizontal or corner resize, no full screen,
//  no tiling, a disabled zoom button, and restored frames corrected back to the width.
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
}

final class FixedWidthWindowView: NSView {
    private let policy: WindowSizePolicy
    private weak var configuredWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var adjusting = false

    init(policy: WindowSizePolicy) {
        self.policy = policy
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window !== configuredWindow else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        configuredWindow = window
        guard let window else { return }
        configure(window)
        // SwiftUI may apply its default or restored size after the view attaches,
        // so the saved height and width correction run once it has settled.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            self.restore(window)
        }
    }

    private func configure(_ window: NSWindow) {
        window.styleMask.insert(.resizable)
        window.collectionBehavior.remove([.fullScreenPrimary, .fullScreenAuxiliary])
        window.collectionBehavior.insert([.fullScreenNone, .fullScreenDisallowsTiling])
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        applyLimits(window)

        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                     NSWindow.didChangeScreenNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let window = note.object as? NSWindow else { return }
                    self.windowChanged(window, endedLiveResize: note.name == NSWindow.didEndLiveResizeNotification)
                }
            })
        }
    }

    private func applyLimits(_ window: NSWindow) {
        let minimum = availableContentHeight(window).map { min(policy.minHeight, $0) } ?? policy.minHeight
        window.contentMinSize = NSSize(width: policy.width, height: minimum)
        window.contentMaxSize = NSSize(width: policy.width, height: CGFloat.greatestFiniteMagnitude)
    }

    private func restore(_ window: NSWindow) {
        let saved = UserDefaults.standard.object(forKey: policy.heightKey) as? Double
        setContentHeight(saved.map { CGFloat($0) }, in: window)
    }

    private func windowChanged(_ window: NSWindow, endedLiveResize: Bool) {
        guard !adjusting else { return }
        applyLimits(window)
        let content = window.contentRect(forFrameRect: window.frame)
        if abs(content.width - policy.width) > 0.5 || content.height > (availableContentHeight(window) ?? .infinity) + 0.5 {
            setContentHeight(content.height, in: window)
        }
        if endedLiveResize || !window.inLiveResize {
            UserDefaults.standard.set(Double(window.contentRect(forFrameRect: window.frame).height),
                                      forKey: policy.heightKey)
        }
    }

    /// Sets the content to the fixed width and a clamped height, keeping the top-left
    /// corner in place and the whole window on the visible screen.
    private func setContentHeight(_ proposed: CGFloat?, in window: NSWindow) {
        let height = policy.height(proposed, available: availableContentHeight(window))
        let frameSize = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: policy.width, height: height)).size
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let target = WindowSizePolicy.place(frameSize, top: window.frame.maxY, left: window.frame.minX, within: visible)
        guard target != window.frame else { return }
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
