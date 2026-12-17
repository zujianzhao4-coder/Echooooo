import SwiftUI

/// Friendly 3-step onboarding card shown to first-time users on Tab 1 (when today is empty & idle)
/// and on Tab 2 (when there are no records yet).
struct OnboardingCardView: View {
    var onDismiss: (() -> Void)? = nil
    var onStartRecordingCTA: (() -> Void)? = nil
    var onPairMacCTA: (() -> Void)? = nil
    var needsTokenAuth: Bool = false

    private let steps: [(number: String, text: String, icon: String, accent: Color)] = [
        ("1", "点红钮随时录，停下就出文字与要点", "mic.fill", EchoBeanTheme.recordRed),
        ("2", "粘链接收抖音 / 小红书 / YouTube 内容", "link", EchoBeanTheme.teal),
        ("3", "自动整理待办，同步到你的电脑知识库", "sparkles", EchoBeanTheme.amber)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Label("3 步轻松上手", systemImage: "hand.wave.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)

                Spacer()

                if let onDismiss {
                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(EchoBeanTheme.subtleSurface, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭引导")
                }
            }

            VStack(alignment: .leading, spacing: 9) {
                ForEach(steps, id: \.number) { step in
                    HStack(spacing: 10) {
                        Text(step.number)
                            .font(.caption.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(step.accent, in: Circle())

                        Text(step.text)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let onStartRecordingCTA {
                Button {
                    onStartRecordingCTA()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.fill")
                        Text("去录音")
                            .fontWeight(.semibold)
                    }
                    .font(.subheadline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(EchoBeanTheme.recordRed, in: Capsule())
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }

            if let onPairMacCTA {
                Button {
                    onPairMacCTA()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: needsTokenAuth ? "lock.shield.fill" : "qrcode.viewfinder")
                        Text(needsTokenAuth ? "发现需口令验证的电脑 · 扫码配对" : "扫码配对电脑（支持局域网 / Tailscale）")
                            .fontWeight(.semibold)
                    }
                    .font(.caption)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        (needsTokenAuth ? EchoBeanTheme.amber : EchoBeanTheme.teal).opacity(0.14),
                        in: Capsule()
                    )
                    .foregroundStyle(needsTokenAuth ? EchoBeanTheme.amber : EchoBeanTheme.teal)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.04), radius: 10, y: 3)
    }
}
