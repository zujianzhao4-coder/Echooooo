import SwiftUI

struct RecordingMicroWaveformBars: View {
    let level: Float
    var color: Color = .white

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let weights: [CGFloat] = [0.54, 0.92, 1.0, 0.78, 0.60]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(weights.enumerated()), id: \.offset) { idx, weight in
                let clamped = CGFloat(min(max(level, 0.10), 1.0))
                let targetHeight = reduceMotion
                    ? 6.5
                    : max(3.5, min(14.5, 3.5 + clamped * 11.0 * weight))
                Capsule(style: .continuous)
                    .fill(color.opacity(0.94))
                    .frame(width: 2.4, height: targetHeight)
                    .animation(
                        reduceMotion ? nil : .easeOut(duration: 0.10).delay(Double(idx) * 0.015),
                        value: level
                    )
            }
        }
        .frame(height: 15)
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
                TimelineView(.animation(minimumInterval: 0.12, paused: !isPlaying)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate * 7.2
                    let h1 = 4.0 + 7.5 * (0.5 + 0.5 * sin(t))
                    let h2 = 4.0 + 8.8 * (0.5 + 0.5 * sin(t + 1.8))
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

/// Smooth 7-bar acoustic waveform tailored for the Mac Top-Center Island and MenuBar live card.
/// Combines real microphone input metering with subtle organic phase modulation while recording,
/// and settles cleanly to calm hairline ticks when paused.
struct IslandAcousticWaveform: View {
    let level: Float
    var isPaused: Bool = false
    var activeColor: Color = DesignTokens.CeramicGlass.coral
    var pausedColor: Color = DesignTokens.CeramicGlass.amber
    var barWidth: CGFloat = 2.4
    var spacing: CGFloat = 2.2
    var maxHeight: CGFloat = 16.5

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let envelope: [CGFloat] = [0.40, 0.70, 0.94, 1.0, 0.90, 0.68, 0.38]

    var body: some View {
        if isPaused || reduceMotion {
            barRow(timePhase: 0, animated: false)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                barRow(timePhase: context.date.timeIntervalSinceReferenceDate * 7.8, animated: true)
            }
        }
    }

    private func barRow(timePhase: Double, animated: Bool) -> some View {
        HStack(alignment: .center, spacing: spacing) {
            ForEach(Array(envelope.enumerated()), id: \.offset) { idx, weight in
                let height = barHeight(for: idx, weight: weight, timePhase: timePhase, animated: animated)
                Capsule(style: .continuous)
                    .fill(
                        isPaused
                            ? pausedColor.opacity(0.55)
                            : activeColor.opacity(0.74 + Double(weight) * 0.26)
                    )
                    .frame(width: barWidth, height: height)
            }
        }
        .frame(height: maxHeight)
        .accessibilityHidden(true)
    }

    private func barHeight(for idx: Int, weight: CGFloat, timePhase: Double, animated: Bool) -> CGFloat {
        if isPaused {
            return 3.5 + weight * 1.5
        }
        if !animated {
            return 4.0 + weight * 6.5
        }
        let clampedLevel = CGFloat(min(max(level, 0.08), 1.0))
        let wave = CGFloat(0.5 + 0.5 * sin(timePhase + Double(idx) * 0.92))
        let energy = clampedLevel * 0.78 + wave * (0.14 + clampedLevel * 0.24)
        let dynamicSpan = max(0, maxHeight - 3.6)
        return max(3.6, min(maxHeight, 3.6 + dynamicSpan * energy * weight))
    }
}

/// Decorative ambient/reactive acoustic sparkline used in the Sidebar Studio Pulse Dock.
struct StudioAcousticCrest: View {
    let isRecording: Bool
    let level: Float
    let activityCount: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let baseProfile: [CGFloat] = [
        0.28, 0.45, 0.68, 0.42, 0.88, 1.00, 0.72, 0.52, 0.90, 0.64, 0.38, 0.56, 0.32
    ]

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(baseProfile.enumerated()), id: \.offset) { idx, weight in
                let dynamicBoost: CGFloat = {
                    if isRecording {
                        let clamped = CGFloat(min(max(level, 0.14), 1.0))
                        return 0.25 + clamped * 0.85 * weight
                    }
                    let factor: CGFloat = activityCount > 0 ? 0.85 : 0.48
                    return max(0.22, weight * factor)
                }()
                let h = max(4, min(20, 4 + dynamicBoost * 16))
                Capsule(style: .continuous)
                    .fill(
                        isRecording
                            ? AnyShapeStyle(EchoTheme.recordActiveGradient)
                            : AnyShapeStyle(
                                LinearGradient(
                                    colors: [
                                        DesignTokens.Colors.indigo.opacity(activityCount > 0 ? 0.85 : 0.38),
                                        DesignTokens.Colors.accent.opacity(activityCount > 0 ? 0.95 : 0.45)
                                    ],
                                    startPoint: .bottom,
                                    endPoint: .top
                                )
                            )
                    )
                    .frame(width: 2.8, height: h)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72).delay(Double(idx) * 0.01),
                        value: isRecording ? Double(level) : Double(activityCount)
                    )
            }
        }
        .frame(height: 22)
        .accessibilityHidden(true)
    }
}
