import SwiftUI

/// High-efficiency GPU-backed `Canvas` live acoustic waveform.
/// Renders a fixed-capacity ring of bars with zero per-bar SwiftUI view diffing or spring transaction storms.
struct WaveformView: View {
    let samples: [Float]
    let isRecording: Bool
    let isSpeechActive: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            let count = max(samples.count, 1)
            let midY = size.height * 0.5

            // Crisp 1pt acoustic baseline
            let hairlineColor = colorScheme == .dark
                ? Color.white.opacity(0.09)
                : Color(red: 20.0 / 255.0, green: 28.0 / 255.0, blue: 38.0 / 255.0).opacity(0.08)
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: midY))
            baseline.addLine(to: CGPoint(x: size.width, y: midY))
            context.stroke(baseline, with: .color(hairlineColor), lineWidth: 1)

            let spacing: CGFloat = 3.0
            let totalSpacing = spacing * CGFloat(max(0, count - 1))
            let barWidth = max(2.2, min(4.2, (size.width - totalSpacing) / CGFloat(count)))
            let contentWidth = barWidth * CGFloat(count) + totalSpacing
            let startX = (size.width - contentWidth) * 0.5
            let maxBarHeight = max(24, size.height - 8)

            let tealStart = colorScheme == .dark
                ? Color(red: 45.0 / 255.0, green: 212.0 / 255.0, blue: 191.0 / 255.0)
                : Color(red: 14.0 / 255.0, green: 138.0 / 255.0, blue: 126.0 / 255.0)
            let tealEnd = colorScheme == .dark
                ? Color(red: 94.0 / 255.0, green: 234.0 / 255.0, blue: 212.0 / 255.0)
                : Color(red: 20.0 / 255.0, green: 184.0 / 255.0, blue: 166.0 / 255.0)
            let mutedBase = colorScheme == .dark ? Color.white : Color(red: 20.0 / 255.0, green: 31.0 / 255.0, blue: 61.0 / 255.0)

            for index in 0..<count {
                let rawLevel = samples[index]
                let clamped = CGFloat(rawLevel.isFinite ? max(0.06, min(1.0, rawLevel)) : 0.06)
                let taper = edgeTaper(index: index, count: count)

                let barHeight: CGFloat
                if !isRecording {
                    barHeight = max(4.0, 11.0 * taper)
                } else if reduceMotion {
                    barHeight = max(5.0, maxBarHeight * (0.20 + clamped * 0.55) * taper)
                } else {
                    let shaped = pow(clamped, 0.88)
                    barHeight = max(5.0, maxBarHeight * shaped * taper)
                }

                let x = startX + CGFloat(index) * (barWidth + spacing)
                let y = midY - barHeight * 0.5
                let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
                let path = Path(roundedRect: rect, cornerRadius: barWidth * 0.5)

                if isRecording && isSpeechActive {
                    let gradient = Gradient(colors: [tealStart.opacity(0.86), tealEnd])
                    context.fill(
                        path,
                        with: .linearGradient(
                            gradient,
                            startPoint: CGPoint(x: rect.midX, y: rect.maxY),
                            endPoint: CGPoint(x: rect.midX, y: rect.minY)
                        )
                    )
                } else if isRecording {
                    let opacity = 0.22 + 0.28 * Double(clamped)
                    context.fill(path, with: .color(mutedBase.opacity(opacity)))
                } else {
                    context.fill(path, with: .color(mutedBase.opacity(0.14 * Double(taper))))
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func edgeTaper(index: Int, count: Int) -> CGFloat {
        guard count > 4 else { return 1.0 }
        let half = Double(count - 1) * 0.5
        let normalized = abs(Double(index) - half) / half
        // Smooth cosine bell window for Apple Voice Memos organic silhouette.
        return CGFloat(0.28 + 0.72 * cos(normalized * .pi * 0.5))
    }
}
