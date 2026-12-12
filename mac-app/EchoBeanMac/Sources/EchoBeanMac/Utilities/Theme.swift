import SwiftUI

enum EchoTheme {
    static let indigoAccent = Color(red: 0.28, green: 0.38, blue: 0.94)
    static let tealAccent = Color(red: 0.06, green: 0.58, blue: 0.56)
    static let amberHighlight = Color(red: 0.90, green: 0.60, blue: 0.12)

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

    static func todayString() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }
}

struct EchoCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}

struct StatusPill: View {
    let text: String
    let color: Color
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let icon {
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
                .strokeBorder(color.opacity(0.22), lineWidth: 0.75)
        )
    }
}
