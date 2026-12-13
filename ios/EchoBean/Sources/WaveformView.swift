import SwiftUI

/// Live vertical acoustic bar waveform driven by normalized dBFS levels.
struct WaveformView: View {
    let samples: [Float]
    let isRecording: Bool
    let isSpeechActive: Bool

    var body: some View {
        GeometryReader { proxy in
            let count = max(samples.count, 1)
            let spacing: CGFloat = 4
            let totalSpacing = spacing * CGFloat(count - 1)
            let barWidth = max(2.5, (proxy.size.width - totalSpacing) / CGFloat(count))
            let maxBarHeight = max(24, proxy.size.height)

            HStack(alignment: .center, spacing: spacing) {
                ForEach(Array(samples.enumerated()), id: \.offset) { index, level in
                    let clamped = CGFloat(max(0.06, min(1.0, level)))
                    let taper = edgeTaper(index: index, count: count)
                    let height = max(5, maxBarHeight * clamped * taper)

                    Capsule(style: .continuous)
                        .fill(barFill(for: clamped))
                        .frame(width: barWidth, height: height)
                        .animation(.easeOut(duration: 0.12), value: clamped)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func edgeTaper(index: Int, count: Int) -> CGFloat {
        guard count > 4 else { return 1.0 }
        let normalized = abs(Double(index) - Double(count - 1) / 2.0) / (Double(count - 1) / 2.0)
        return CGFloat(1.0 - 0.25 * normalized * normalized)
    }

    private func barFill(for level: CGFloat) -> AnyShapeStyle {
        if !isRecording {
            return AnyShapeStyle(Color.secondary.opacity(0.25))
        }
        if isSpeechActive {
            return AnyShapeStyle(
                LinearGradient(
                    colors: [EchoBeanTheme.teal, EchoBeanTheme.tealBright],
                    startPoint: .bottom,
                    endPoint: .top
                )
            )
        }
        return AnyShapeStyle(EchoBeanTheme.teal.opacity(0.28 + 0.18 * Double(level)))
    }
}
