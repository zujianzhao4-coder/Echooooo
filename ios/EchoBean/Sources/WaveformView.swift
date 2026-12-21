import SwiftUI

/// High-efficiency GPU-backed `Canvas` live acoustic waveform crafted for Echooooo's
/// Bright Warm Ceramic Liquid Glass aesthetic. Renders a fixed-capacity ring of organic bars
/// with zero per-bar SwiftUI view diffing.
struct WaveformView: View {
    let samples: [Float]
    let isRecording: Bool
    let isSpeechActive: Bool
    var isHighlighted: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            guard !samples.isEmpty else { return }
            let count = samples.count
            let midY = size.height * 0.5

            // Subtle 1pt acoustic baseline
            let hairlineColor = colorScheme == .dark
                ? Color.white.opacity(0.09)
                : Color(red: 17.0 / 255.0, green: 24.0 / 255.0, blue: 39.0 / 255.0).opacity(0.07)
            var baseline = Path()
            baseline.move(to: CGPoint(x: 4, y: midY))
            baseline.addLine(to: CGPoint(x: size.width - 4, y: midY))
            context.stroke(baseline, with: .color(hairlineColor), lineWidth: 1)

            let spacing: CGFloat = 3.0
            let totalSpacing = spacing * CGFloat(max(0, count - 1))
            let barWidth = max(2.4, min(4.2, (size.width - totalSpacing) / CGFloat(count)))
            let contentWidth = barWidth * CGFloat(count) + totalSpacing
            let startX = (size.width - contentWidth) * 0.5
            let maxBarHeight = max(26, size.height - 10)

            let emeraldBase = colorScheme == .dark
                ? Color(red: 45.0 / 255.0, green: 212.0 / 255.0, blue: 191.0 / 255.0)
                : Color(red: 13.0 / 255.0, green: 148.0 / 255.0, blue: 136.0 / 255.0)
            let emeraldBright = colorScheme == .dark
                ? Color(red: 94.0 / 255.0, green: 234.0 / 255.0, blue: 212.0 / 255.0)
                : Color(red: 20.0 / 255.0, green: 184.0 / 255.0, blue: 166.0 / 255.0)
            let coralPeak = colorScheme == .dark
                ? Color(red: 251.0 / 255.0, green: 113.0 / 255.0, blue: 133.0 / 255.0)
                : Color(red: 229.0 / 255.0, green: 72.0 / 255.0, blue: 77.0 / 255.0)
            let amberPeak = colorScheme == .dark
                ? Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)
                : Color(red: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0)
            let mutedInk = colorScheme == .dark
                ? Color.white
                : Color(red: 17.0 / 255.0, green: 24.0 / 255.0, blue: 39.0 / 255.0)

            for index in 0..<count {
                let rawLevel = samples[index]
                let clamped = CGFloat(rawLevel.isFinite ? max(0.06, min(1.0, rawLevel)) : 0.06)
                let taper = edgeTaper(index: index, count: count)

                let barHeight: CGFloat
                if !isRecording {
                    let harmonic = 0.55 + 0.45 * abs(sin(Double(index) * 0.42))
                    barHeight = max(4.5, 16.0 * taper * CGFloat(harmonic))
                } else if reduceMotion {
                    barHeight = max(5.0, maxBarHeight * (0.22 + clamped * 0.56) * taper)
                } else {
                    let shaped = pow(clamped, 0.84)
                    barHeight = max(5.5, maxBarHeight * shaped * taper)
                }

                let x = startX + CGFloat(index) * (barWidth + spacing)
                let y = midY - barHeight * 0.5
                let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
                let path = Path(roundedRect: rect, cornerRadius: barWidth * 0.5)

                if isRecording && isSpeechActive {
                    let topAccent: Color
                    if isHighlighted && clamped > 0.64 {
                        topAccent = amberPeak
                    } else if clamped > 0.78 {
                        topAccent = coralPeak
                    } else {
                        topAccent = emeraldBright
                    }
                    let gradient = Gradient(colors: [emeraldBase.opacity(0.90), topAccent])
                    context.fill(
                        path,
                        with: .linearGradient(
                            gradient,
                            startPoint: CGPoint(x: rect.midX, y: rect.maxY),
                            endPoint: CGPoint(x: rect.midX, y: rect.minY)
                        )
                    )
                } else if isRecording {
                    let opacity = 0.18 + 0.24 * Double(clamped)
                    context.fill(path, with: .color(emeraldBase.opacity(opacity)))
                } else {
                    let idleTint = emeraldBase.opacity(0.20 * Double(taper))
                    let neutralTint = mutedInk.opacity(0.11 * Double(taper))
                    context.fill(path, with: .color(index % 3 == 0 ? idleTint : neutralTint))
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
