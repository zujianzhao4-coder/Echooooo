import AppKit
import SwiftUI

/// Borderless, non-activating floating studio capsule window that never steals keyboard focus
/// and stays visible across all macOS Spaces and full-screen apps.
final class FloatingHUDPanel: NSPanel {
    var onDragFinished: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        animationBehavior = .utilityWindow
    }

    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            let originBefore = frame.origin
            super.sendEvent(event)
            if frame.origin != originBefore {
                onDragFinished?()
            }
            return
        }
        super.sendEvent(event)
    }
}

/// Ensures SwiftUI controls inside a non-activating floating panel respond on the very first click
/// even while another macOS app holds focus.
private final class NonActivatingHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

/// Manages lifecycle, dynamic expansion sizing, magnetic edge snapping, multi-display clamping,
/// and origin persistence for the Floating Mini Capsule HUD.
@MainActor
final class FloatingHUDController: NSObject {
    private static let originXKey = "echobean.floatingHUD.originX"
    private static let originYKey = "echobean.floatingHUD.originY"
    private static let hasSavedOriginKey = "echobean.floatingHUD.hasSavedOrigin"
    private static let edgeInset: CGFloat = 4
    private static let snapThreshold: CGFloat = 44

    private weak var appState: AppState?
    private var panel: FloatingHUDPanel?
    private var hostingView: NonActivatingHostingView<FloatingCapsuleHUDView>?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
    private var isShown: Bool = false

    init(appState: AppState) {
        self.appState = appState
        super.init()
    }

    deinit {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func show() {
        ensurePanelCreated()
        guard let panel else { return }

        if !isShown {
            if let hostingView {
                let targetSize = hostingView.fittingSize
                if targetSize.width > 40, targetSize.height > 20 {
                    panel.setContentSize(targetSize)
                }
            }
            applyInitialOrPersistedOrigin(for: panel)
            snapAndClampToVisibleScreen(animated: false, persist: false)
        }

        panel.orderFrontRegardless()
        isShown = true
    }

    func hide() {
        guard let panel else { return }
        if isShown {
            persistOrigin(panel.frame.origin)
        }
        panel.orderOut(nil)
        isShown = false
    }

    func close() {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        if let panel, isShown {
            persistOrigin(panel.frame.origin)
        }
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        hostingView = nil
        isShown = false
    }

    // MARK: - Private Setup & Layout

    private func ensurePanelCreated() {
        guard panel == nil, let appState else { return }

        let initialRect = NSRect(x: 0, y: 0, width: 280, height: 68)
        let newPanel = FloatingHUDPanel(contentRect: initialRect)
        let rootView = FloatingCapsuleHUDView(
            appState: appState,
            onPreferredSizeChange: { [weak self] size in
                self?.resizePanel(to: size, animated: true)
            }
        )
        let hosting = NonActivatingHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor

        newPanel.contentView = hosting
        newPanel.onDragFinished = { [weak self] in
            self?.snapAndClampToVisibleScreen(animated: true, persist: true)
        }

        let fitting = hosting.fittingSize
        if fitting.width > 40, fitting.height > 20 {
            newPanel.setContentSize(fitting)
        }

        self.panel = newPanel
        self.hostingView = hosting

        installScreenObserver()
    }

    private func installScreenObserver() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isShown else { return }
                self.snapAndClampToVisibleScreen(animated: false, persist: true)
            }
        }
    }

    private func applyInitialOrPersistedOrigin(for panel: FloatingHUDPanel) {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: Self.hasSavedOriginKey) {
            let x = defaults.double(forKey: Self.originXKey)
            let y = defaults.double(forKey: Self.originYKey)
            if x.isFinite, y.isFinite {
                panel.setFrameOrigin(NSPoint(x: x, y: y))
                return
            }
        }
        // Default first-time placement: top-right of main screen's visible frame
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let safe = visible.insetBy(dx: Self.edgeInset, dy: Self.edgeInset)
        let origin = NSPoint(
            x: max(safe.minX, safe.maxX - panel.frame.width),
            y: max(safe.minY, safe.maxY - panel.frame.height)
        )
        panel.setFrameOrigin(origin)
    }

    private func resizePanel(to newSize: CGSize, animated: Bool) {
        guard let panel, newSize.width > 40, newSize.height > 20 else { return }
        let current = panel.frame
        if abs(current.width - newSize.width) < 0.75 && abs(current.height - newSize.height) < 0.75 {
            return
        }

        let screen = targetScreen(for: current)
        let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let anchorRight: Bool = {
            guard let visible else { return true }
            return current.midX >= visible.midX
        }()

        let newX = anchorRight ? (current.maxX - newSize.width) : current.minX
        let newY = current.midY - newSize.height / 2.0
        var targetFrame = NSRect(x: newX, y: newY, width: newSize.width, height: newSize.height)

        if let visible {
            targetFrame = clampedFrame(targetFrame, within: visible)
        }

        if animated && isShown {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private func snapAndClampToVisibleScreen(animated: Bool, persist: Bool) {
        guard let panel else { return }
        let current = panel.frame
        guard let screen = targetScreen(for: current) else { return }
        let safe = screen.visibleFrame.insetBy(dx: Self.edgeInset, dy: Self.edgeInset)

        var frame = clampedFrame(current, within: screen.visibleFrame)

        // Magnetic horizontal snapping to left or right edge
        let distLeft = abs(frame.minX - safe.minX)
        let distRight = abs(frame.maxX - safe.maxX)
        if distLeft <= Self.snapThreshold && distLeft <= distRight {
            frame.origin.x = safe.minX
        } else if distRight <= Self.snapThreshold {
            frame.origin.x = max(safe.minX, safe.maxX - frame.width)
        }

        // Magnetic vertical snapping to top or bottom edge
        let distBottom = abs(frame.minY - safe.minY)
        let distTop = abs(frame.maxY - safe.maxY)
        if distTop <= Self.snapThreshold && distTop <= distBottom {
            frame.origin.y = max(safe.minY, safe.maxY - frame.height)
        } else if distBottom <= Self.snapThreshold {
            frame.origin.y = safe.minY
        }

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }

        if persist {
            persistOrigin(frame.origin)
        }
    }

    private func targetScreen(for frame: NSRect) -> NSScreen? {
        let screens = NSScreen.screens
        let center = NSPoint(x: frame.midX, y: frame.midY)
        if let containing = screens.first(where: { $0.frame.contains(center) }) {
            return containing
        }
        if let intersecting = screens.first(where: { $0.frame.intersects(frame) }) {
            return intersecting
        }
        if let panelScreen = panel?.screen, screens.contains(panelScreen) {
            return panelScreen
        }
        return NSScreen.main ?? screens.first
    }

    private func clampedFrame(_ frame: NSRect, within visibleFrame: NSRect) -> NSRect {
        let safe = visibleFrame.insetBy(dx: Self.edgeInset, dy: Self.edgeInset)
        var adjusted = frame
        let maxX = max(safe.minX, safe.maxX - adjusted.width)
        let maxY = max(safe.minY, safe.maxY - adjusted.height)
        adjusted.origin.x = min(max(adjusted.origin.x, safe.minX), maxX)
        adjusted.origin.y = min(max(adjusted.origin.y, safe.minY), maxY)
        return adjusted
    }

    private func persistOrigin(_ origin: NSPoint) {
        let defaults = UserDefaults.standard
        defaults.set(Double(origin.x), forKey: Self.originXKey)
        defaults.set(Double(origin.y), forKey: Self.originYKey)
        defaults.set(true, forKey: Self.hasSavedOriginKey)
    }
}
