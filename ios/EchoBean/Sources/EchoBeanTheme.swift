import EchoBeanCore
import SwiftUI
import UIKit

enum EchoBeanTheme {
    static let teal = Color(red: 0.05, green: 0.58, blue: 0.50)
    static let tealBright = Color(red: 0.08, green: 0.72, blue: 0.63)
    static let amber = Color(red: 0.94, green: 0.58, blue: 0.04)
    static let coral = Color(red: 0.91, green: 0.24, blue: 0.22)
    static let recordRed = Color(red: 0.92, green: 0.23, blue: 0.21)

    static let canvasBackground = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.04, green: 0.045, blue: 0.055, alpha: 1.0)
            : UIColor(red: 0.965, green: 0.965, blue: 0.955, alpha: 1.0)
    })

    static let cardBackground = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.09, green: 0.098, blue: 0.115, alpha: 1.0)
            : UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    })

    static let subtleSurface = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.14, green: 0.15, blue: 0.175, alpha: 1.0)
            : UIColor(red: 0.935, green: 0.94, blue: 0.935, alpha: 1.0)
    })

    static let cardBorder = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.09)
            : UIColor(white: 0.0, alpha: 0.065)
    })

    static let hairline = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor(white: 0.0, alpha: 0.07)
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

    static func formatLocalHHMM(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    static func formatLocalHHMMSS(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    static func parseISODate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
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
        switch sourceApp.lowercased() {
        case "douyin": return "抖音"
        case "youtube": return "YouTube"
        case "bilibili": return "B站"
        case "xiaohongshu": return "小红书"
        default: return "网页链接"
        }
    }

    static func sourceSymbolName(_ sourceApp: String) -> String {
        switch sourceApp.lowercased() {
        case "douyin": return "music.note"
        case "youtube": return "play.rectangle.fill"
        case "bilibili": return "tv.fill"
        case "xiaohongshu": return "bookmark.fill"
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
}
