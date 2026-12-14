import SwiftUI

enum EchoTheme {
    static let indigoAccent = DesignTokens.Colors.accent
    static let tealAccent = DesignTokens.Colors.teal
    static let amberHighlight = DesignTokens.Colors.amber

    static let supportedAudioExtensions: Set<String> = [
        "m4a", "mp3", "wav", "opus", "ogg", "aac", "flac"
    ]

    static func sourceColor(for tone: SourceBadgeTone) -> Color {
        switch tone {
        case .indigo: return indigoAccent
        case .teal: return tealAccent
        case .blue: return .blue
        case .orange: return .orange
        case .purple: return .purple
        case .pink: return Color(red: 0.95, green: 0.36, blue: 0.55)
        case .red: return .red
        case .gray: return .secondary
        }
    }

    static let heroGradient = LinearGradient(
        colors: [
            Color(red: 0.08, green: 0.11, blue: 0.24),
            Color(red: 0.10, green: 0.23, blue: 0.36),
            Color(red: 0.06, green: 0.45, blue: 0.43)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static func formatSeconds(_ seconds: Double?) -> String {
        guard let seconds, seconds > 0 else { return "0秒" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d小时%02d分", h, m)
        } else if m > 0 {
            return String(format: "%d分%02d秒", m, s)
        } else {
            return "\(s)秒"
        }
    }

    static func formatDurationMMSS(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func formatCompactDuration(_ seconds: Double?) -> String {
        formatDurationMMSS(seconds)
    }

    static func formatPlaybackTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func todayString() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    static func friendlyStepperDateTitle(_ yyyyMMdd: String) -> String {
        let parser = DateFormatter()
        parser.dateFormat = "yyyy-MM-dd"
        guard let date = parser.date(from: yyyyMMdd) else { return yyyyMMdd }

        let mdFormatter = DateFormatter()
        mdFormatter.locale = Locale(identifier: "zh_CN")
        mdFormatter.dateFormat = "M月d日"
        let md = mdFormatter.string(from: date)

        if yyyyMMdd == todayString() {
            return "今天 · \(md)"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "昨天 · \(md)"
        }

        let currentYear = Calendar.current.component(.year, from: Date())
        let targetYear = Calendar.current.component(.year, from: date)
        if currentYear == targetYear {
            let weekdayFormatter = DateFormatter()
            weekdayFormatter.locale = Locale(identifier: "zh_CN")
            weekdayFormatter.dateFormat = "EEE"
            return "\(md) · \(weekdayFormatter.string(from: date))"
        }
        let fullFormatter = DateFormatter()
        fullFormatter.locale = Locale(identifier: "zh_CN")
        fullFormatter.dateFormat = "yyyy年M月d日"
        return fullFormatter.string(from: date)
    }

    static func friendlyDateTitle(_ yyyyMMdd: String) -> String {
        friendlyStepperDateTitle(yyyyMMdd)
    }

    /// Masks local username directories and personal emails, keeping at most the last 2 friendly path components.
    static func friendlyPathDisplay(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "未设置位置" }

        var parts = trimmed.split(separator: "/").map(String.init)
        if parts.first == "~" {
            parts.removeFirst()
        } else if parts.count >= 2 && parts[0] == "Users" {
            parts.removeFirst(2)
        }

        if parts.isEmpty {
            return "主目录"
        }

        let mapped: [String] = parts.map { segment in
            let lower = segment.lowercased()
            if lower.hasPrefix("googledrive-") {
                return "Google 云端硬盘"
            }
            if segment == "com~apple~CloudDocs" {
                return "iCloud 云盘"
            }
            if segment.contains("@") {
                return "个人网盘"
            }
            return segment
        }

        let tail = mapped.suffix(2)
        return tail.joined(separator: " / ")
    }
}

struct PulsingStatusDot: View {
    let isOnline: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            if isOnline && !reduceMotion {
                Circle()
                    .fill(Color.green.opacity(0.32))
                    .frame(width: 14, height: 14)
                    .scaleEffect(pulse ? 1.35 : 0.75)
                    .opacity(pulse ? 0.0 : 0.85)
                    .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false), value: pulse)
            }
            Circle()
                .fill(isOnline ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
        }
        .frame(width: 14, height: 14)
        .onAppear {
            if !reduceMotion {
                pulse = true
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 400
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: currentX, y: currentY), proposal: ProposedViewSize(size))
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

struct EchoCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(DesignTokens.Layout.cardPadding)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
            )
    }
}

struct StatusPill: View {
    let text: String
    let color: Color
    var icon: String? = nil
    var isSpinning: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if isSpinning {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .tint(color)
            } else if let icon {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
            }
            Text(text)
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(color.opacity(0.12))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(color.opacity(0.24), lineWidth: DesignTokens.Layout.hairline)
        )
    }
}
