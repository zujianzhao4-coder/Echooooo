import EchoBeanCore
import SwiftUI
import UIKit

enum EchoBeanTheme {
    // MARK: - Echooooo Studio Palette (Synced with macOS DesignTokens)

    /// Deep Midnight Indigo brand anchor (#141F3D)
    static let midnightIndigo = Color(red: 20.0 / 255.0, green: 31.0 / 255.0, blue: 61.0 / 255.0)

    /// Adaptive Midnight Indigo accent (#141F3D light / #818CF8 dark)
    static let indigo = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 129.0 / 255.0, green: 140.0 / 255.0, blue: 248.0 / 255.0, alpha: 1.0)
            : UIColor(red: 20.0 / 255.0, green: 31.0 / 255.0, blue: 61.0 / 255.0, alpha: 1.0)
    })

    /// Signature Echooooo Acoustic Teal (#0E8A7E light / #2DD4BF dark)
    static let teal = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 45.0 / 255.0, green: 212.0 / 255.0, blue: 191.0 / 255.0, alpha: 1.0)
            : UIColor(red: 14.0 / 255.0, green: 138.0 / 255.0, blue: 126.0 / 255.0, alpha: 1.0)
    })

    /// Luminous Acoustic Teal for live waveforms (#14B8A6 light / #5EEAD4 dark)
    static let tealBright = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 94.0 / 255.0, green: 234.0 / 255.0, blue: 212.0 / 255.0, alpha: 1.0)
            : UIColor(red: 20.0 / 255.0, green: 184.0 / 255.0, blue: 166.0 / 255.0, alpha: 1.0)
    })

    /// Warm Studio Amber for highlights & stars (#D97706 light / #FBBF24 dark)
    static let amber = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
            : UIColor(red: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0, alpha: 1.0)
    })

    /// Tactile Studio Coral for active recording & alerts (#E5484D light / #FB7185 dark)
    static let coral = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 251.0 / 255.0, green: 113.0 / 255.0, blue: 133.0 / 255.0, alpha: 1.0)
            : UIColor(red: 229.0 / 255.0, green: 72.0 / 255.0, blue: 77.0 / 255.0, alpha: 1.0)
    })

    static let recordRed = coral

    /// Studio Hero Gradient (Midnight Indigo -> Signature Acoustic Teal)
    static let studioHeroGradient = LinearGradient(
        colors: [
            Color(red: 20.0 / 255.0, green: 31.0 / 255.0, blue: 61.0 / 255.0),
            Color(red: 14.0 / 255.0, green: 116.0 / 255.0, blue: 112.0 / 255.0)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    /// Active Recording Orb Gradient
    static let recordActiveGradient = LinearGradient(
        colors: [
            Color(red: 229.0 / 255.0, green: 72.0 / 255.0, blue: 77.0 / 255.0),
            Color(red: 244.0 / 255.0, green: 98.0 / 255.0, blue: 112.0 / 255.0)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    /// Warm Alabaster Paper (light) / Deep Obsidian Ink (dark)
    static let canvasBackground = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 14.0 / 255.0, green: 18.0 / 255.0, blue: 27.0 / 255.0, alpha: 1.0)
            : UIColor(red: 246.0 / 255.0, green: 245.0 / 255.0, blue: 241.0 / 255.0, alpha: 1.0)
    })

    /// Pure Paper White Card (light) / Elevated Midnight Slate (dark)
    static let cardBackground = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 23.0 / 255.0, green: 30.0 / 255.0, blue: 46.0 / 255.0, alpha: 1.0)
            : UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    })

    /// Recessed Warm Mist (light) / Deep Well (dark)
    static let subtleSurface = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 17.0 / 255.0, green: 23.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
            : UIColor(red: 242.0 / 255.0, green: 240.0 / 255.0, blue: 235.0 / 255.0, alpha: 1.0)
    })

    static let cardBorder = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.085)
            : UIColor(red: 20.0 / 255.0, green: 28.0 / 255.0, blue: 38.0 / 255.0, alpha: 0.08)
    })

    static let hairline = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor(red: 20.0 / 255.0, green: 28.0 / 255.0, blue: 38.0 / 255.0, alpha: 0.07)
    })

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func formatChineseDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return "\(hours)小时\(minutes)分"
        }
        if minutes > 0 {
            return secs > 0 ? "\(minutes)分\(secs)秒" : "\(minutes)分"
        }
        return "\(secs)秒"
    }

    static func formatBlankDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours) 小时 \(minutes) 分" : "\(hours) 小时"
        }
        if minutes > 0 {
            return "\(minutes) 分"
        }
        return "\(secs) 秒"
    }

    private static let formatterLock = NSLock()
    private static let hhmmFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    private static let hhmmssFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
    private static let cnMonthDayTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()
    private static let isoFractionalParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoStandardParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func formatLocalHHMM(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        hhmmFormatter.timeZone = TimeZone.current
        return hhmmFormatter.string(from: date)
    }

    static func formatLocalHHMMSS(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        hhmmssFormatter.timeZone = TimeZone.current
        return hhmmssFormatter.string(from: date)
    }

    static func formatMonthDayTime(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        cnMonthDayTimeFormatter.timeZone = TimeZone.current
        return cnMonthDayTimeFormatter.string(from: date)
    }

    static func parseISODate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        formatterLock.lock()
        defer { formatterLock.unlock() }
        if let date = isoFractionalParser.date(from: raw) {
            return date
        }
        return isoStandardParser.date(from: raw)
    }

    static func asrDisplayName(_ engine: String?) -> String {
        guard let engine = engine?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !engine.isEmpty else {
            return "本地识别"
        }
        switch engine {
        case "sensevoice":
            return "SenseVoice"
        case "mlx-whisper":
            return "MLX Whisper"
        case "whisper-cli":
            return "Whisper"
        case "faster-whisper":
            return "Faster-Whisper"
        default:
            return engine
        }
    }

    static func sourceDisplayName(_ sourceApp: String) -> String {
        let label = URLSchemeParser.platformDisplayName(for: sourceApp)
        return label == "网页" ? "网页链接" : label
    }

    static func sourceSymbolName(_ sourceApp: String) -> String {
        switch sourceApp.lowercased() {
        case "douyin": return "music.note"
        case "youtube": return "play.rectangle.fill"
        case "bilibili": return "tv.fill"
        case "xiaohongshu": return "bookmark.fill"
        case "xiaoyuzhou", "podcast", "rss": return "headphones"
        case "direct_media": return "waveform.circle.fill"
        case "x", "twitter": return "bubble.left.fill"
        default: return "link"
        }
    }

    static func remoteLocalTime(_ item: RemoteSegmentItem) -> String {
        if let hhmm = item.localHHMM, !hhmm.isEmpty {
            return hhmm
        }
        if let date = parseISODate(item.createdAt) {
            return formatLocalHHMM(date)
        }
        return "--:--"
    }

    static func humanTitle(for item: RemoteSegmentItem) -> String {
        let timeText = remoteLocalTime(item)
        let rawTitle = (item.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        switch item.kind.lowercased() {
        case "clip":
            if !rawTitle.isEmpty && !rawTitle.contains("切片") {
                return rawTitle
            }
            let platformName = sourceDisplayName(item.platform ?? "web")
            return "\(platformName)收藏 · \(timeText)"

        case "highlight":
            let note = (item.highlightNote ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty {
                return note
            }
            return "重点标记 · \(timeText)"

        default:
            if !rawTitle.isEmpty && !rawTitle.contains("切片") {
                return rawTitle
            }
            if item.isHighlight == true {
                return "重点录音 · \(timeText)"
            }
            return "录音 · \(timeText)"
        }
    }

    static func plainRemoteStatus(_ status: String) -> (label: String, color: Color) {
        switch status.lowercased() {
        case "done":
            return ("已转文字", .green)
        case "processing", "queued":
            return ("转写中", teal)
        case "error", "failed":
            return ("需重试", coral)
        default:
            return ("待同步", amber)
        }
    }

    static func plainLocalStatus(_ status: SyncItemStatus) -> (label: String, color: Color) {
        switch status {
        case .pending, .uploading:
            return ("待同步", amber)
        case .uploaded:
            return ("已转文字", .green)
        case .failed:
            return ("需重试", coral)
        }
    }

    static func audioMimeType(forFileName fileName: String) -> String {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "m4a", "mp4":
            return "audio/mp4"
        case "mp3":
            return "audio/mpeg"
        case "wav":
            return "audio/wav"
        case "opus":
            return "audio/opus"
        case "ogg":
            return "audio/ogg"
        case "flac":
            return "audio/flac"
        default:
            return "application/octet-stream"
        }
    }

    static func deviceDisplayBadge(_ deviceName: String, deviceType: String? = nil) -> (label: String, symbol: String)? {
        let lowerType = (deviceType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lower = deviceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerType == "folotoy-ble"
            || lower.contains("folotoy-ble")
            || (lower.contains("passport") && (lower.contains("ble") || lower.contains("蓝牙"))) {
            return ("AI Passport · 蓝牙", "wave.3.right")
        }
        if lower.contains("watch") {
            return ("Apple Watch", "applewatch")
        }
        if lower.contains("plaud") {
            return ("Plaud", "waveform.badge.mic")
        }
        if lower.contains("导入") || lower.contains("import") {
            return ("导入音频", "tray.and.arrow.down.fill")
        }
        if lower.contains("passport") || lower.contains("esp32") || lowerType == "esp32" {
            return ("AI Passport", "cpu")
        }
        return nil
    }
}
