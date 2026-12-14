import SwiftUI

struct RecordingMicroWaveformBars: View {
    let level: Float
    var color: Color = .white

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let weights: [CGFloat] = [0.62, 1.0, 0.82, 0.56]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(weights.enumerated()), id: \.offset) { idx, weight in
                let clamped = CGFloat(min(max(level, 0.08), 1.0))
                let targetHeight = reduceMotion
                    ? 6.0
                    : max(3.5, min(13.0, 3.5 + clamped * 9.5 * weight))
                Capsule(style: .continuous)
                    .fill(color.opacity(0.92))
                    .frame(width: 2.5, height: targetHeight)
                    .animation(
                        reduceMotion ? nil : .easeOut(duration: 0.11).delay(Double(idx) * 0.015),
                        value: level
                    )
            }
        }
        .frame(height: 14)
        .accessibilityHidden(true)
    }
}

struct PlaybackPulseBars: View {
    let isPlaying: Bool
    var color: Color = DesignTokens.Colors.accent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isPlaying {
            if reduceMotion {
                barRow(heights: [6, 10, 7])
            } else {
                TimelineView(.animation(minimumInterval: 0.14, paused: !isPlaying)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate * 7.5
                    let h1 = 4.0 + 7.5 * (0.5 + 0.5 * sin(t))
                    let h2 = 4.0 + 8.5 * (0.5 + 0.5 * sin(t + 1.8))
                    let h3 = 4.0 + 7.0 * (0.5 + 0.5 * sin(t + 3.4))
                    barRow(heights: [h1, h2, h3])
                }
            }
        }
    }

    private func barRow(heights: [Double]) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(heights.enumerated()), id: \.offset) { _, h in
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: 2.5, height: max(3.5, min(13, h)))
            }
        }
        .frame(height: 14)
        .accessibilityHidden(true)
    }
}
