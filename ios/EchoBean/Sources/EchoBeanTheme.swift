import EchoBeanCore
import SwiftUI
import UIKit

enum EchoBeanTheme {
    static let teal = Color(red: 0.06, green: 0.62, blue: 0.54)
    static let tealBright = Color(red: 0.08, green: 0.72, blue: 0.65)
    static let amber = Color(red: 0.96, green: 0.62, blue: 0.04)
    static let coral = Color(red: 0.92, green: 0.28, blue: 0.25)

    static let canvasBackground = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.05, green: 0.07, blue: 0.08, alpha: 1.0)
            : UIColor(red: 0.96, green: 0.97, blue: 0.96, alpha: 1.0)
    })

    static let cardBackground = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.09, green: 0.11, blue: 0.13, alpha: 1.0)
            : UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    })

    static let subtleSurface = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.13, green: 0.16, blue: 0.19, alpha: 1.0)
            : UIColor(red: 0.93, green: 0.95, blue: 0.94, alpha: 1.0)
    })

    static let cardBorder = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor(white: 0.0, alpha: 0.06)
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
            return "\(minutes)分\(secs)秒"
        }
        return "\(secs)秒"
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
}
