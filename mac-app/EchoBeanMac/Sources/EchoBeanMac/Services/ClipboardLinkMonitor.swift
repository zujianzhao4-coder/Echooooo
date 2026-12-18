import AppKit
import EchoBeanCore
import Foundation

struct DetectedClipboardLink: Equatable, Identifiable {
    let url: String
    let sourceApp: String
    let platformLabel: String
    let suggestedNote: String
    let rawText: String

    var id: String { url }
}

/// Passive, zero-friction macOS clipboard monitor for video/audio/podcast links.
/// Observes `NSApplication.didBecomeActiveNotification` and gentle 2.5s `changeCount` polling
/// without ever nagging the same URL twice.
@MainActor
final class ClipboardLinkMonitor: ObservableObject {
    @Published private(set) var detectedClip: DetectedClipboardLink?

    private var lastChangeCount: Int = -1
    private var suppressedURLs: Set<String> = []
    private var suppressedOrder: [String] = []
    private var activeObserver: NSObjectProtocol?
    private var pollTask: Task<Void, Never>?
    private var isStarted: Bool = false

    deinit {
        pollTask?.cancel()
        if let obs = activeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkPasteboard(force: false)
            }
        }

        checkPasteboard(force: true)

        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard let self, !Task.isCancelled else { break }
                self.checkPasteboard(force: false)
            }
        }
    }

    func stop() {
        isStarted = false
        pollTask?.cancel()
        pollTask = nil
        if let obs = activeObserver {
            NotificationCenter.default.removeObserver(obs)
            activeObserver = nil
        }
    }

    /// Dismisses the current proactive suggestion and remembers the URL so it won't nag again.
    func dismiss() {
        if let current = detectedClip {
            rememberSuppressed(current.url)
        }
        detectedClip = nil
    }

    /// Marks a URL as consumed (e.g. after submitting a clip) so it won't reappear as a suggestion.
    func markConsumed(_ url: String? = nil) {
        if let target = url?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            rememberSuppressed(target)
            if detectedClip?.url == target {
                detectedClip = nil
            }
        } else if let current = detectedClip {
            rememberSuppressed(current.url)
            detectedClip = nil
        }
    }

    /// Lazily checks pasteboard changes on demand (e.g., MenuBar popover appear).
    func refreshIfNeeded() {
        checkPasteboard(force: false)
    }

    /// Explicitly inspects the current pasteboard for any valid web/media URL (used by ⌘⇧V and Menu Bar).
    func inspectCurrentClipboardAnyURL() -> DetectedClipboardLink? {
        let pb = NSPasteboard.general
        guard pb.availableType(from: [.string, .URL]) != nil,
              let raw = pb.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.count <= 8000,
              let payload = URLSchemeParser.extractSharePayload(from: raw) else {
            return nil
        }
        return DetectedClipboardLink(
            url: payload.url,
            sourceApp: payload.sourceApp,
            platformLabel: payload.platformLabel,
            suggestedNote: payload.formattedNote,
            rawText: raw
        )
    }

    private func checkPasteboard(force: Bool) {
        let pb = NSPasteboard.general
        let currentCount = pb.changeCount
        guard force || currentCount != lastChangeCount else { return }
        lastChangeCount = currentCount

        // Skip non-text pasteboard payloads (e.g. screenshots/files) to avoid lazy pasteboard stalls.
        guard pb.availableType(from: [.string, .URL]) != nil else {
            return
        }

        guard let raw = pb.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.count <= 4000,
              let payload = URLSchemeParser.extractSharePayload(from: raw),
              payload.isRecognizedMediaSource else {
            return
        }

        guard !suppressedURLs.contains(payload.url) else { return }

        detectedClip = DetectedClipboardLink(
            url: payload.url,
            sourceApp: payload.sourceApp,
            platformLabel: payload.platformLabel,
            suggestedNote: payload.formattedNote,
            rawText: raw
        )
    }

    private func rememberSuppressed(_ url: String) {
        guard !suppressedURLs.contains(url) else { return }
        suppressedURLs.insert(url)
        suppressedOrder.append(url)
        if suppressedOrder.count > 200 {
            let overflow = suppressedOrder.count - 120
            let dropped = suppressedOrder.prefix(overflow)
            suppressedOrder.removeFirst(overflow)
            for item in dropped {
                suppressedURLs.remove(item)
            }
        }
    }
}
