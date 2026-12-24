import AppKit
import EchoBeanCore
import SwiftUI
import WebKit

enum ClipVerifyOutcome: Equatable {
    case verified(WebExtractPayload)
    case cancelled
}

private struct ClipVerifyHeaderView: View {
    let platformLabel: String
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
            Text("完成一次确认后会自动继续，窗口将自动关闭")
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Text(platformLabel)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06))
                .clipShape(Capsule())
                .fixedSize()
            Button("取消", action: onCancel)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Lightweight window that shows the real page once, using the same persistent web session as the silent engine.
@MainActor
final class ClipVerifyWindowController: NSObject, NSWindowDelegate {
    static let maxWaitSeconds: TimeInterval = WebViewExtractRequest.defaultNeedsHumanTimeoutSec

    let request: WebViewExtractRequest
    private let probe: WebPageProbe
    private let window: NSWindow
    private var pollTask: Task<Void, Never>?
    private var finished = false
    private var onFinish: ((ClipVerifyOutcome) -> Void)?

    init(request: WebViewExtractRequest, onFinish: @escaping (ClipVerifyOutcome) -> Void) {
        self.request = request
        self.onFinish = onFinish

        let contentWidth: CGFloat = 430
        let webHeight: CGFloat = 720
        probe = WebPageProbe(
            store: WebExtractor.sharedDataStore,
            userAgent: WebExtractionLogic.userAgent(for: request.ua),
            frame: NSRect(x: 0, y: 0, width: contentWidth, height: webHeight)
        )
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: contentWidth, height: webHeight + 52),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init()

        window.title = "完成确认"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 360, height: 520)
        window.delegate = self

        let platformLabel = URLSchemeParser.platformDisplayName(for: request.platform)
        let header = NSHostingView(rootView: ClipVerifyHeaderView(platformLabel: platformLabel) { [weak self] in
            self?.cancelFromUser()
        })
        header.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        probe.webView.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: webHeight + 52))
        container.addSubview(header)
        container.addSubview(separator)
        container.addSubview(probe.webView)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor),
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            separator.topAnchor.constraint(equalTo: header.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            probe.webView.topAnchor.constraint(equalTo: separator.bottomAnchor),
            probe.webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            probe.webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            probe.webView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        window.contentView = container
        window.center()
    }

    var isVisible: Bool { window.isVisible }

    /// - Parameter activate: bring Echooooo to the front (only for an explicit user action).
    func show(activate: Bool) {
        guard !finished else { return }
        if pollTask == nil {
            if !probe.load(request.url) {
                finish(.cancelled)
                return
            }
            startPolling()
        }
        if activate {
            NSApp.activate(ignoringOtherApps: true)
        }
        window.makeKeyAndOrderFront(nil)
    }

    func closeProgrammatically() {
        finish(.cancelled)
    }

    /// 关闭窗口但不触发回调（后端已结束/超时或出现新请求时静默清理）。
    func closeSilently() {
        guard !finished else { return }
        finished = true
        pollTask?.cancel()
        pollTask = nil
        onFinish = nil
        teardownWindow()
    }

    private func cancelFromUser() {
        finish(.cancelled)
    }

    private func startPolling() {
        let kind = WebPageKind.resolve(platform: request.platform, url: request.url)
        let deadline = Date().addingTimeInterval(request.effectiveNeedsHumanTimeout)
        pollTask = Task { @MainActor [weak self] in
            while let self, !self.finished, !Task.isCancelled {
                if Date() > deadline {
                    self.finish(.cancelled)
                    return
                }
                try? await Task.sleep(for: .milliseconds(350))
                guard !self.finished, !Task.isCancelled else { return }
                guard let snapshot = await self.probe.snapshot() else { continue }
                let readiness = WebExtractionLogic.assess(kind: kind, snapshot: snapshot)
                if readiness != .waiting {
                    let payload = await self.probe.capture(kind: kind, readiness: readiness, snapshot: snapshot)
                    self.finish(.verified(payload))
                    return
                }
            }
        }
    }

    private func finish(_ outcome: ClipVerifyOutcome) {
        guard !finished else { return }
        finished = true
        pollTask?.cancel()
        pollTask = nil
        let callback = onFinish
        onFinish = nil
        let keepAlive = self
        defer { withExtendedLifetime(keepAlive) {} }

        teardownWindow()

        callback?(outcome)
    }

    private func teardownWindow() {
        probe.teardown()
        window.delegate = nil
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        // Closing with the title-bar button counts as cancelling.
        if !finished { finish(.cancelled) }
    }
}
