import AppKit
import SwiftUI

/// Borderless, non-activating floating ceramic liquid-glass island window that never steals keyboard focus,
/// stays visible across all macOS Spaces and full-screen apps, and renders strictly in bright Apple Daylight appearance.
final class FloatingHUDPanel: NSPanel {
    var onDragFinished: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        appearance = NSAppearance(named: .aqua)
        acceptsMouseMovedEvents = true
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        animationBehavior = .none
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

/// Manages lifecycle, notch-hugging top-center docking, symmetric downward spring morphing,
/// magnetic edge snapping, multi-display clamping, and persistence for the Mac Ceramic Liquid Glass Island.
@MainActor
final class FloatingHUDController: NSObject {
    private enum AnchorMode: String {
        case topCenter
        case free
    }

    private static let originXKey = "echobean.floatingHUD.originX"
    private static let originYKey = "echobean.floatingHUD.originY"
    private static let hasSavedOriginKey = "echobean.floatingHUD.hasSavedOrigin"
    private static let anchorModeKey = "echobean.floatingHUD.anchorMode"
    private static let layoutVersionKey = "echobean.floatingHUD.layoutVersion"
    private static let currentLayoutVersion = 2

    private static let edgeInset: CGFloat = 6
    private static let topDockGap: CGFloat = 2
    private static let edgeSnapThreshold: CGFloat = 44
    private static let topCenterSnapHorizontalRadius: CGFloat = 72
    private static let topCenterSnapVerticalRadius: CGFloat = 56

    private weak var appState: AppState?
    private var panel: FloatingHUDPanel?
    private var hostingView: NonActivatingHostingView<FloatingCapsuleHUDView>?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
    private var isShown: Bool = false
    private var anchorMode: AnchorMode = .topCenter
    private var pendingShrinkTask: Task<Void, Never>?

    init(appState: AppState) {
        self.appState = appState
        super.init()
        loadAnchorMode()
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
            snapAndClampToVisibleScreen(animated: false, persist: false, fromUserDrag: false)
        }

        panel.orderFrontRegardless()
        isShown = true
    }

    func hide() {
        pendingShrinkTask?.cancel()
        pendingShrinkTask = nil
        appState?.floatingHUDResetHoverTrigger &+= 1
        guard let panel else { return }
        if isShown {
            persistPosition(panel.frame.origin, mode: anchorMode)
        }
        panel.orderOut(nil)
        isShown = false
    }

    func recenterToTopCenter(animated: Bool) {
        pendingShrinkTask?.cancel()
        pendingShrinkTask = nil
        guard let panel else {
            anchorMode = .topCenter
            persistAnchorModeOnly(.topCenter)
            updateDockStateAsync(isDockedTopCenter: true, alignment: .topCenter)
            return
        }
        anchorMode = .topCenter
        updateDockStateAsync(isDockedTopCenter: true, alignment: .topCenter)
        guard let screen = targetScreen(for: panel.frame) else { return }
        let target = topCenterFrame(size: panel.frame.size, on: screen)
        applyPanelFrame(target, animated: animated && isShown)
        persistPosition(target.origin, mode: .topCenter)
    }

    func close() {
        pendingShrinkTask?.cancel()
        pendingShrinkTask = nil
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        if let panel, isShown {
            persistPosition(panel.frame.origin, mode: anchorMode)
        }
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        hostingView = nil
        isShown = false
    }

    // MARK: - Private Setup & Layout

    private func loadAnchorMode() {
        let defaults = UserDefaults.standard
        let savedVersion = defaults.integer(forKey: Self.layoutVersionKey)
        if savedVersion < Self.currentLayoutVersion {
            anchorMode = .topCenter
            defaults.set(Self.currentLayoutVersion, forKey: Self.layoutVersionKey)
            defaults.set(false, forKey: Self.hasSavedOriginKey)
            defaults.set(AnchorMode.topCenter.rawValue, forKey: Self.anchorModeKey)
        } else if let raw = defaults.string(forKey: Self.anchorModeKey),
                  let mode = AnchorMode(rawValue: raw) {
            anchorMode = mode
        } else {
            anchorMode = .topCenter
        }
        appState?.isFloatingHUDDockedTopCenter = (anchorMode == .topCenter)
    }

    private func ensurePanelCreated() {
        guard panel == nil, let appState else { return }

        let initialRect = NSRect(x: 0, y: 0, width: 260, height: 68)
        let newPanel = FloatingHUDPanel(contentRect: initialRect)
        let rootView = FloatingCapsuleHUDView(
            appState: appState,
            onPreferredSizeChange: { [weak self] size in
                self?.resizePanel(to: size, animated: true)
            },
            onRecenterRequest: { [weak self] in
                self?.recenterToTopCenter(animated: true)
            }
        )
        let hosting = NonActivatingHostingView(rootView: rootView)
        hosting.appearance = NSAppearance(named: .aqua)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor

        newPanel.contentView = hosting
        newPanel.onDragFinished = { [weak self] in
            self?.snapAndClampToVisibleScreen(animated: true, persist: true, fromUserDrag: true)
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
                self.snapAndClampToVisibleScreen(animated: false, persist: true, fromUserDrag: false)
            }
        }
    }

    private func applyInitialOrPersistedOrigin(for panel: FloatingHUDPanel) {
        let defaults = UserDefaults.standard
        if anchorMode == .free, defaults.bool(forKey: Self.hasSavedOriginKey) {
            let x = defaults.double(forKey: Self.originXKey)
            let y = defaults.double(forKey: Self.originYKey)
            if x.isFinite, y.isFinite {
                panel.setFrameOrigin(NSPoint(x: x, y: y))
                return
            }
        }

        // Default flagship placement: Notch-Hugging Top-Center beneath macOS Menu Bar
        anchorMode = .topCenter
        appState?.isFloatingHUDDockedTopCenter = true
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let frame = topCenterFrame(size: panel.frame.size, on: screen)
        panel.setFrame(frame, display: true)
    }

    private func safeTopEdgeY(for screen: NSScreen) -> CGFloat {
        // Respect both macOS visibleFrame (menu bar) AND hardware notch safeAreaInsets.top
        // so auto-hidden menu bars or full-screen Spaces never tuck the capsule behind the camera notch.
        min(screen.visibleFrame.maxY, screen.frame.maxY - screen.safeAreaInsets.top)
    }

    private func topCenterFrame(size: CGSize, on screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        let safeTopY = safeTopEdgeY(for: screen)
        let x = round(visible.midX - size.width / 2.0)
        let y = round(safeTopY - Self.topDockGap - size.height)
        return clampedFrame(
            NSRect(x: x, y: y, width: size.width, height: size.height),
            within: visible,
            safeTopY: safeTopY,
            allowTopDock: true
        )
    }

    private func updateDockStateAsync(isDockedTopCenter: Bool? = nil, alignment: FloatingHUDDockAlignment) {
        let needsAlignmentUpdate = appState?.floatingHUDDockAlignment != alignment
        let needsDockedUpdate = isDockedTopCenter.map { appState?.isFloatingHUDDockedTopCenter != $0 } ?? false
        guard needsAlignmentUpdate || needsDockedUpdate else { return }
        Task { @MainActor [weak self] in
            guard let self, let appState = self.appState else { return }
            if let isDockedTopCenter, appState.isFloatingHUDDockedTopCenter != isDockedTopCenter {
                appState.isFloatingHUDDockedTopCenter = isDockedTopCenter
            }
            if appState.floatingHUDDockAlignment != alignment {
                appState.floatingHUDDockAlignment = alignment
            }
        }
    }

    private func resizePanel(to newSize: CGSize, animated: Bool) {
        guard let panel, newSize.width > 40, newSize.height > 20 else { return }
        let rawW = ceil(newSize.width)
        let evenW = rawW.truncatingRemainder(dividingBy: 2) == 0 ? rawW : rawW + 1
        let roundedSize = CGSize(width: evenW, height: ceil(newSize.height))
        let current = panel.frame
        if abs(current.width - roundedSize.width) < 0.75 && abs(current.height - roundedSize.height) < 0.75 {
            return
        }

        pendingShrinkTask?.cancel()
        pendingShrinkTask = nil

        let screen = targetScreen(for: current) ?? NSScreen.main ?? NSScreen.screens.first
        let targetFrame = computeAnchoredFrame(for: roundedSize, current: current, on: screen)

        guard animated && isShown else {
            panel.setFrame(targetFrame, display: true)
            return
        }

        let growsW = roundedSize.width > current.width + 0.5
        let growsH = roundedSize.height > current.height + 0.5
        let shrinksW = roundedSize.width < current.width - 0.5
        let shrinksH = roundedSize.height < current.height - 0.5

        if growsW || growsH {
            // Expand transparent canvas immediately so SwiftUI's 120Hz spring morph plays
            // inside full unclipped bounds with zero top-edge vertical jitter.
            let immediateSize = CGSize(
                width: max(current.width, roundedSize.width),
                height: max(current.height, roundedSize.height)
            )
            let immediateFrame = computeAnchoredFrame(for: immediateSize, current: current, on: screen)
            panel.setFrame(immediateFrame, display: true)

            if shrinksW || shrinksH {
                scheduleTrim(to: roundedSize)
            }
        } else {
            // Strictly shrinking: hold transparent canvas until SwiftUI collapse spring finishes,
            // then trim invisibly to exact pixel-aligned frame (0.0pt visual shift).
            scheduleTrim(to: roundedSize)
        }
    }

    private func scheduleTrim(to targetSize: CGSize) {
        pendingShrinkTask?.cancel()
        pendingShrinkTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard let self, !Task.isCancelled, let panel = self.panel, self.isShown else { return }
            let screen = self.targetScreen(for: panel.frame) ?? NSScreen.main ?? NSScreen.screens.first
            let trimmedFrame = self.computeAnchoredFrame(for: targetSize, current: panel.frame, on: screen)
            panel.setFrame(trimmedFrame, display: true)
        }
    }

    private func computeAnchoredFrame(for size: CGSize, current: NSRect, on screen: NSScreen?) -> NSRect {
        if anchorMode == .topCenter, let screen {
            updateDockStateAsync(alignment: .topCenter)
            return topCenterFrame(size: size, on: screen)
        }
        if let screen {
            let visible = screen.visibleFrame
            let safeTopY = safeTopEdgeY(for: screen)
            let anchorRight = current.midX >= visible.midX
            let anchorTop = current.midY >= visible.midY
            let newAlignment: FloatingHUDDockAlignment = {
                switch (anchorTop, anchorRight) {
                case (true, false): return .topLeading
                case (true, true): return .topTrailing
                case (false, false): return .bottomLeading
                case (false, true): return .bottomTrailing
                }
            }()
            updateDockStateAsync(alignment: newAlignment)
            let newX = anchorRight ? (current.maxX - size.width) : current.minX
            let newY = anchorTop ? (current.maxY - size.height) : current.minY
            return clampedFrame(
                NSRect(x: round(newX), y: round(newY), width: size.width, height: size.height),
                within: visible,
                safeTopY: safeTopY,
                allowTopDock: false
            )
        }
        let newX = current.midX - size.width / 2.0
        let newY = current.maxY - size.height
        return NSRect(x: round(newX), y: round(newY), width: size.width, height: size.height)
    }

    private func snapAndClampToVisibleScreen(animated: Bool, persist: Bool, fromUserDrag: Bool) {
        guard let panel else { return }
        let current = panel.frame
        guard let screen = targetScreen(for: current) else { return }
        let visible = screen.visibleFrame
        let safeTopY = safeTopEdgeY(for: screen)
        let safeTopBound = min(visible.maxY, safeTopY)
        let safe = NSRect(
            x: visible.minX + Self.edgeInset,
            y: visible.minY + Self.edgeInset,
            width: max(0, visible.width - Self.edgeInset * 2),
            height: max(0, (safeTopBound - visible.minY) - Self.edgeInset * 2)
        )

        var frame: NSRect
        if !fromUserDrag && anchorMode == .topCenter {
            // Preserve top-center docking across display resolution / menu bar / Spaces changes
            // instead of checking stale coordinates and accidentally flipping to `.free`.
            updateDockStateAsync(isDockedTopCenter: true, alignment: .topCenter)
            frame = topCenterFrame(size: current.size, on: screen)
        } else {
            frame = clampedFrame(current, within: visible, safeTopY: safeTopY, allowTopDock: true)

            // Check magnetic Top-Center Notch-Hugging dock first!
            let distCenterX = abs(frame.midX - visible.midX)
            let distTopEdge = abs(frame.maxY - (safeTopY - Self.topDockGap))
            if distCenterX <= Self.topCenterSnapHorizontalRadius && distTopEdge <= Self.topCenterSnapVerticalRadius {
                anchorMode = .topCenter
                updateDockStateAsync(isDockedTopCenter: true, alignment: .topCenter)
                frame = topCenterFrame(size: frame.size, on: screen)
            } else {
                anchorMode = .free
                frame = clampedFrame(frame, within: visible, safeTopY: safeTopY, allowTopDock: false)

                // Magnetic horizontal snapping to left or right edge
                let distLeft = abs(frame.minX - safe.minX)
                let distRight = abs(frame.maxX - safe.maxX)
                if distLeft <= Self.edgeSnapThreshold && distLeft <= distRight {
                    frame.origin.x = safe.minX
                } else if distRight <= Self.edgeSnapThreshold {
                    frame.origin.x = max(safe.minX, safe.maxX - frame.width)
                }

                // Magnetic vertical snapping to top or bottom edge
                let distBottom = abs(frame.minY - safe.minY)
                let distTop = abs(frame.maxY - safe.maxY)
                if distTop <= Self.edgeSnapThreshold && distTop <= distBottom {
                    frame.origin.y = max(safe.minY, safe.maxY - frame.height)
                } else if distBottom <= Self.edgeSnapThreshold {
                    frame.origin.y = safe.minY
                }

                let anchorRight = frame.midX >= visible.midX
                let anchorTop = frame.midY >= visible.midY
                let newAlignment: FloatingHUDDockAlignment = {
                    switch (anchorTop, anchorRight) {
                    case (true, false): return .topLeading
                    case (true, true): return .topTrailing
                    case (false, false): return .bottomLeading
                    case (false, true): return .bottomTrailing
                    }
                }()
                updateDockStateAsync(isDockedTopCenter: false, alignment: newAlignment)
            }
        }

        applyPanelFrame(frame, animated: animated)

        if persist {
            persistPosition(frame.origin, mode: anchorMode)
        }
    }

    private func applyPanelFrame(_ frame: NSRect, animated: Bool) {
        guard let panel else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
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

    private func clampedFrame(_ frame: NSRect, within visibleFrame: NSRect, safeTopY: CGFloat, allowTopDock: Bool) -> NSRect {
        let topMargin: CGFloat = allowTopDock ? Self.topDockGap : Self.edgeInset
        let topLimit = min(visibleFrame.maxY, safeTopY)
        let minX = visibleFrame.minX + Self.edgeInset
        let maxX = max(minX, visibleFrame.maxX - Self.edgeInset - frame.width)
        let minY = visibleFrame.minY + Self.edgeInset
        let maxY = max(minY, topLimit - topMargin - frame.height)

        var adjusted = frame
        adjusted.origin.x = min(max(adjusted.origin.x, minX), maxX)
        adjusted.origin.y = min(max(adjusted.origin.y, minY), maxY)
        return adjusted
    }

    private func persistPosition(_ origin: NSPoint, mode: AnchorMode) {
        let defaults = UserDefaults.standard
        defaults.set(Self.currentLayoutVersion, forKey: Self.layoutVersionKey)
        defaults.set(mode.rawValue, forKey: Self.anchorModeKey)
        defaults.set(Double(origin.x), forKey: Self.originXKey)
        defaults.set(Double(origin.y), forKey: Self.originYKey)
        defaults.set(true, forKey: Self.hasSavedOriginKey)
    }

    private func persistAnchorModeOnly(_ mode: AnchorMode) {
        let defaults = UserDefaults.standard
        defaults.set(Self.currentLayoutVersion, forKey: Self.layoutVersionKey)
        defaults.set(mode.rawValue, forKey: Self.anchorModeKey)
    }
}
