import AppKit
import EchoBeanCore
import Foundation
import SwiftUI

struct ClipPlatformVisual: Equatable {
    let icon: String
    let shortBadge: String
    let accentColor: Color

    static func forSourceApp(_ sourceApp: String, fallbackLabel: String = "网页") -> ClipPlatformVisual {
        switch sourceApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "bilibili", "b站":
            return ClipPlatformVisual(
                icon: "play.tv.fill",
                shortBadge: "B站",
                accentColor: Color(red: 251.0 / 255.0, green: 114.0 / 255.0, blue: 153.0 / 255.0)
            )
        case "youtube":
            return ClipPlatformVisual(
                icon: "play.rectangle.fill",
                shortBadge: "YouTube",
                accentColor: Color(red: 229.0 / 255.0, green: 57.0 / 255.0, blue: 53.0 / 255.0)
            )
        case "douyin":
            return ClipPlatformVisual(
                icon: "music.note",
                shortBadge: "抖音",
                accentColor: Color(red: 234.0 / 255.0, green: 40.0 / 255.0, blue: 89.0 / 255.0)
            )
        case "xiaohongshu", "xhs":
            return ClipPlatformVisual(
                icon: "bookmark.fill",
                shortBadge: "小红书",
                accentColor: Color(red: 255.0 / 255.0, green: 36.0 / 255.0, blue: 66.0 / 255.0)
            )
        case "x", "twitter":
            return ClipPlatformVisual(
                icon: "bubble.left.and.text.bubble.right.fill",
                shortBadge: "X",
                accentColor: DesignTokens.CeramicGlass.inkPrimary
            )
        case "xiaoyuzhou", "xiaoyuzhoufm":
            return ClipPlatformVisual(
                icon: "headphones",
                shortBadge: "小宇宙",
                accentColor: Color(red: 79.0 / 255.0, green: 70.0 / 255.0, blue: 229.0 / 255.0)
            )
        case "podcast", "apple_podcasts", "rss":
            return ClipPlatformVisual(
                icon: "antenna.radiowaves.left.and.right",
                shortBadge: "播客",
                accentColor: Color(red: 124.0 / 255.0, green: 58.0 / 255.0, blue: 237.0 / 255.0)
            )
        case "plaud":
            return ClipPlatformVisual(
                icon: "creditcard.fill",
                shortBadge: "Plaud",
                accentColor: Color(red: 14.0 / 255.0, green: 138.0 / 255.0, blue: 126.0 / 255.0)
            )
        case "feishu", "lark":
            return ClipPlatformVisual(
                icon: "doc.text.fill",
                shortBadge: "飞书",
                accentColor: Color(red: 36.0 / 255.0, green: 109.0 / 255.0, blue: 245.0 / 255.0)
            )
        case "apple_voicememos", "voicememos":
            return ClipPlatformVisual(
                icon: "waveform",
                shortBadge: "语音备忘录",
                accentColor: Color(red: 231.0 / 255.0, green: 76.0 / 255.0, blue: 60.0 / 255.0)
            )
        case "direct_media", "media", "audio_url":
            return ClipPlatformVisual(
                icon: "waveform.circle.fill",
                shortBadge: "音视频",
                accentColor: DesignTokens.CeramicGlass.emerald
            )
        default:
            return ClipPlatformVisual(
                icon: "globe",
                shortBadge: fallbackLabel.isEmpty ? "网页" : fallbackLabel,
                accentColor: DesignTokens.CeramicGlass.emerald
            )
        }
    }
}

struct DetectedClipboardLink: Equatable, Identifiable {
    let url: String
    let sourceApp: String
    let platformLabel: String
    let suggestedNote: String
    let rawText: String

    var id: String { url }

    var platformVisual: ClipPlatformVisual {
        ClipPlatformVisual.forSourceApp(sourceApp, fallbackLabel: platformLabel)
    }

    /// Clean, human-readable compact summary for the Mac Island & MenuBar card.
    /// Prefers extracted share title/author; falls back to stripped host + short path.
    var concisePreview: String {
        let note = suggestedNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty {
            return note
        }
        return Self.compactDisplayURL(url)
    }

    static func compactDisplayURL(_ rawURL: String) -> String {
        guard let parsed = URL(string: rawURL),
              var host = parsed.host?.lowercased(), !host.isEmpty else {
            return rawURL
        }
        if host.hasPrefix("www.") {
            host = String(host.dropFirst(4))
        } else if host.hasPrefix("m.") {
            host = String(host.dropFirst(2))
        }
        let path = parsed.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.isEmpty {
            return host
        }
        let shortPath = path.count > 26 ? "\(path.prefix(25))…" : path
        return "\(host)/\(shortPath)"
    }
}

/// Passive, zero-friction macOS clipboard monitor for video/audio/podcast links.
/// Observes `NSApplication.didBecomeActiveNotification` and ultra-lightweight 1.2s `changeCount` polling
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
                try? await Task.sleep(nanoseconds: 1_200_000_000)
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

    /// Suppresses the current pasteboard change count (called right after Echooooo copies text itself)
    /// so internal copy actions never self-trigger a proactive clip suggestion.
    func ignoreCurrentClipboardChange() {
        lastChangeCount = NSPasteboard.general.changeCount
    }

    /// Lazily checks pasteboard changes on demand (e.g., MenuBar popover appear).
    func refreshIfNeeded() {
        checkPasteboard(force: false)
    }

    /// Inspects the current pasteboard for proactive MenuBar display while respecting suppressed URLs
    /// and recognized media sources (never resurrects dismissed/submitted URLs or nags on localhost).
    func inspectPopoverClipboardCandidate() -> DetectedClipboardLink? {
        let pb = NSPasteboard.general
        guard pb.availableType(from: [.string, .URL]) != nil,
              let raw = (pb.string(forType: .string) ?? pb.string(forType: .URL))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.count <= 4000,
              let payload = URLSchemeParser.extractSharePayload(from: raw),
              payload.isRecognizedMediaSource,
              !suppressedURLs.contains(payload.url) else {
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

    /// Explicitly inspects the current pasteboard for any valid web/media URL (used by explicit Clip shortcut/button).
    func inspectCurrentClipboardAnyURL() -> DetectedClipboardLink? {
        let pb = NSPasteboard.general
        guard pb.availableType(from: [.string, .URL]) != nil,
              let raw = (pb.string(forType: .string) ?? pb.string(forType: .URL))?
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

        guard let raw = (pb.string(forType: .string) ?? pb.string(forType: .URL))?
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
