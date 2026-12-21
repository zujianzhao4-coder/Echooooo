import SwiftUI

enum EchoTheme {
    /// Primary brand accent (Signature Acoustic Teal)
    static let indigoAccent = DesignTokens.Colors.accent
    static let deepIndigo = DesignTokens.Colors.indigo
    static let tealAccent = DesignTokens.Colors.teal
    static let amberHighlight = DesignTokens.Colors.amber
    static let coralRecord = DesignTokens.Colors.coral

    static let supportedAudioExtensions: Set<String> = [
        "m4a", "qta", "mp3", "wav", "opus", "ogg", "aac", "flac"
    ]

    static func sourceColor(for tone: SourceBadgeTone) -> Color {
        switch tone {
        case .indigo: return deepIndigo
        case .teal: return tealAccent
        case .blue: return Color(red: 0.16, green: 0.46, blue: 0.78)
        case .orange: return amberHighlight
        case .purple: return Color(red: 0.48, green: 0.34, blue: 0.78)
        case .pink: return Color(red: 0.88, green: 0.34, blue: 0.52)
        case .red: return coralRecord
        case .gray: return .secondary
        }
    }

    /// Signature Midnight-Indigo → Ocean-Slate → Acoustic-Teal brand gradient
    static let heroGradient = LinearGradient(
        colors: [
            Color(red: 0.08, green: 0.12, blue: 0.25),
            Color(red: 0.09, green: 0.26, blue: 0.38),
            Color(red: 0.06, green: 0.50, blue: 0.46)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    /// Tactile capsule gradient for the studio record button (idle)
    static let recordIdleGradient = LinearGradient(
        colors: [
            Color(red: 0.10, green: 0.18, blue: 0.36),
            Color(red: 0.06, green: 0.48, blue: 0.45)
        ],
        startPoint: .leading,
        endPoint: .trailing
    )

    /// Live recording coral-rose gradient
    static let recordActiveGradient = LinearGradient(
        colors: [
            Color(red: 0.90, green: 0.24, blue: 0.31),
            Color(red: 0.82, green: 0.16, blue: 0.34)
        ],
        startPoint: .leading,
        endPoint: .trailing
    )

    /// Soft editorial header wash for journal cards
    static let editorialWash = LinearGradient(
        colors: [
            DesignTokens.Colors.accent.opacity(0.08),
            DesignTokens.Colors.indigo.opacity(0.04),
            Color.clear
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

    private static let formatterLock = NSLock()

    private static let yyyyMMddFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let mdFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f
    }()

    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "EEE"
        return f
    }()

    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日"
        return f
    }()

    static func todayString() -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        yyyyMMddFormatter.timeZone = .current
        return yyyyMMddFormatter.string(from: Date())
    }

    static func parseYYYYMMDD(_ yyyyMMdd: String) -> Date? {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        yyyyMMddFormatter.timeZone = .current
        return yyyyMMddFormatter.date(from: yyyyMMdd)
    }

    static func formatYYYYMMDD(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        yyyyMMddFormatter.timeZone = .current
        return yyyyMMddFormatter.string(from: date)
    }

    static func friendlyStepperDateTitle(_ yyyyMMdd: String) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let now = Date()
        let cal = Calendar.current
        yyyyMMddFormatter.timeZone = .current
        guard let date = yyyyMMddFormatter.date(from: yyyyMMdd) else { return yyyyMMdd }

        mdFormatter.timeZone = .current
        let md = mdFormatter.string(from: date)

        if yyyyMMdd == yyyyMMddFormatter.string(from: now) {
            return "今天 · \(md)"
        }
        if cal.isDateInYesterday(date) {
            return "昨天 · \(md)"
        }

        let currentYear = cal.component(.year, from: now)
        let targetYear = cal.component(.year, from: date)
        if currentYear == targetYear {
            weekdayFormatter.timeZone = .current
            return "\(md) · \(weekdayFormatter.string(from: date))"
        }
        fullDateFormatter.timeZone = .current
        return fullDateFormatter.string(from: date)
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
    var onlineColor: Color = DesignTokens.Colors.accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            if isOnline && !reduceMotion {
                Circle()
                    .fill(onlineColor.opacity(0.32))
                    .frame(width: 14, height: 14)
                    .scaleEffect(pulse ? 1.4 : 0.72)
                    .opacity(pulse ? 0.0 : 0.85)
                    .animation(.easeOut(duration: 1.8).repeatForever(autoreverses: false), value: pulse)
            }
            Circle()
                .fill(isOnline ? onlineColor : Color.orange)
                .frame(width: 7.5, height: 7.5)
        }
        .frame(width: 14, height: 14)
        .onAppear {
            syncPulseState()
        }
        .onChange(of: isOnline) { _, _ in
            syncPulseState()
        }
        .onChange(of: reduceMotion) { _, _ in
            syncPulseState()
        }
    }

    private func syncPulseState() {
        pulse = false
        guard isOnline && !reduceMotion else { return }
        DispatchQueue.main.async {
            if isOnline && !reduceMotion {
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
                    .shadow(
                        color: DesignTokens.Elevation.cardShadowColor,
                        radius: DesignTokens.Elevation.cardShadowRadius,
                        y: DesignTokens.Elevation.cardShadowY
                    )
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
        HStack(spacing: 4) {
            if isSpinning {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
            } else if let icon {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
            }
            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.11))
        .clipShape(Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(color.opacity(0.20), lineWidth: 0.75)
        )
    }
}
