import SwiftUI

struct InlineAudioPlayerBar: View {
    let task: TaskItem
    @ObservedObject var audioPlayer: AudioPlayerManager
    let onTogglePlay: () -> Void
    let onSeek: (TimeInterval) -> Void
    var onPlayAndSeek: ((Double) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringTrack = false
    @State private var hoverFraction: Double? = nil
    @State private var dragProgress: Double?

    private let barCount = 34

    private var isCurrent: Bool {
        audioPlayer.playingSegmentId == task.id
    }

    private var isActivelyPlaying: Bool {
        isCurrent && audioPlayer.isPlaying
    }

    private var isLoadingThis: Bool {
        audioPlayer.isLoading && audioPlayer.loadingSegmentId == task.id
    }

    private var effectiveDuration: TimeInterval {
        if isCurrent && audioPlayer.duration > 0 {
            return audioPlayer.duration
        }
        return max(task.durationSec ?? 0, 0)
    }

    private var effectiveCurrentTime: TimeInterval {
        if let dragProgress, effectiveDuration > 0 {
            return dragProgress * effectiveDuration
        }
        return isCurrent ? audioPlayer.currentTime : 0
    }

    private var progressFraction: Double {
        if let dragProgress {
            return min(max(dragProgress, 0), 1)
        }
        guard isCurrent, effectiveDuration > 0 else { return 0 }
        return min(max(audioPlayer.currentTime / effectiveDuration, 0), 1)
    }

    /// Deterministic organic speech-like waveform silhouette seeded by task.id
    private var waveformHeights: [CGFloat] {
        var hash: UInt64 = 1469598103934665603
        for byte in task.id.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }

        return (0..<barCount).map { idx in
            let x = Double(idx) / Double(max(barCount - 1, 1))
            // Natural speech envelope (softer edges, richer middle cadence)
            let edgeEnvelope = sin(.pi * x) * 0.65 + 0.35
            hash = hash &* 6364136223846793005 &+ 1442695040888963407
            let rand = Double((hash >> 33) & 0x7FFF) / 32767.0
            let cadence = 0.5 + 0.5 * sin(x * .pi * 5.2 + Double(idx % 3))
            let combined = (0.24 + 0.52 * rand + 0.24 * cadence) * edgeEnvelope
            return CGFloat(min(max(combined, 0.18), 1.0))
        }
    }

    var body: some View {
        HStack(spacing: 11) {
            // Tactile Play / Pause Orb
            Button(action: onTogglePlay) {
                ZStack {
                    Circle()
                        .fill(
                            isActivelyPlaying
                                ? AnyShapeStyle(EchoTheme.recordIdleGradient)
                                : AnyShapeStyle(DesignTokens.Colors.cardBackground)
                        )
                        .frame(width: 30, height: 30)
                        .shadow(
                            color: isActivelyPlaying
                                ? DesignTokens.Colors.accent.opacity(0.28)
                                : Color.black.opacity(0.08),
                            radius: isActivelyPlaying ? 6 : 3,
                            y: 1.5
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    isActivelyPlaying
                                        ? Color.white.opacity(0.18)
                                        : DesignTokens.Colors.accent.opacity(0.28),
                                    lineWidth: 1
                                )
                        )

                    if isLoadingThis {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.72)
                    } else {
                        Image(systemName: isActivelyPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(isActivelyPlaying ? .white : DesignTokens.Colors.accent)
                            .offset(x: isActivelyPlaying ? 0 : 1.0)
                    }
                }
            }
            .buttonStyle(.plain)
            .help(isActivelyPlaying ? "暂停播放" : "播放原声录音")

            // Sculpted Interactive Waveform Scrubber
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let heights = waveformHeights

                TimelineView(.animation(minimumInterval: 0.09, paused: !isActivelyPlaying || reduceMotion)) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate * 6.5

                    HStack(alignment: .center, spacing: 2.4) {
                        ForEach(0..<barCount, id: \.self) { idx in
                            let barPos = Double(idx) / Double(max(barCount - 1, 1))
                            let isPlayed = barPos <= progressFraction && (isCurrent || dragProgress != nil)
                            let isHoverPreview = !isPlayed && (hoverFraction.map { barPos <= $0 } ?? false)
                            let nearPlayhead = isActivelyPlaying && abs(barPos - progressFraction) < 0.08

                            let baseH = heights[idx]
                            let liveMod: CGFloat = nearPlayhead && !reduceMotion
                                ? CGFloat(0.84 + 0.24 * sin(phase + Double(idx) * 0.9))
                                : 1.0
                            let pixelHeight = max(4.0, min(22.0, baseH * liveMod * 22.0))

                            Capsule(style: .continuous)
                                .fill(
                                    isPlayed
                                        ? AnyShapeStyle(
                                            LinearGradient(
                                                colors: [DesignTokens.Colors.indigo, DesignTokens.Colors.accent],
                                                startPoint: .bottom,
                                                endPoint: .top
                                            )
                                        )
                                        : AnyShapeStyle(
                                            isHoverPreview
                                                ? DesignTokens.Colors.accent.opacity(0.36)
                                                : Color.primary.opacity(isHoveringTrack ? 0.17 : 0.12)
                                        )
                                )
                                .frame(maxWidth: .infinity)
                                .frame(height: pixelHeight)
                        }
                    }
                    .frame(height: 24)
                }
                .contentShape(Rectangle())
                .onHover { hovering in
                    isHoveringTrack = hovering
                    if !hovering {
                        hoverFraction = nil
                    }
                }
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        hoverFraction = min(max(loc.x / width, 0), 1)
                    case .ended:
                        hoverFraction = nil
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard effectiveDuration > 0 else { return }
                            let pct = min(max(value.location.x / width, 0), 1)
                            dragProgress = pct
                        }
                        .onEnded { value in
                            let pct = min(max(value.location.x / width, 0), 1)
                            dragProgress = nil
                            if isCurrent && effectiveDuration > 0 {
                                onSeek(pct * effectiveDuration)
                            } else if let onPlayAndSeek, effectiveDuration > 0 {
                                onPlayAndSeek(pct)
                            } else {
                                onTogglePlay()
                            }
                        }
                )
            }
            .frame(height: 24)
            .overlay(alignment: .topLeading) {
                if let frac = hoverFraction, effectiveDuration > 0 {
                    Text(EchoTheme.formatPlaybackTime(frac * effectiveDuration))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DesignTokens.Colors.accent)
                        .clipShape(Capsule())
                        .offset(y: -22)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }

            // Crisp Time Readout
            Text("\(EchoTheme.formatPlaybackTime(effectiveCurrentTime)) / \(EchoTheme.formatPlaybackTime(effectiveDuration))")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(isCurrent ? DesignTokens.Colors.accent : .secondary)
                .fixedSize()
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous)
                .fill(isCurrent ? DesignTokens.Colors.accent.opacity(0.065) : DesignTokens.Colors.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous)
                .strokeBorder(
                    isCurrent ? DesignTokens.Colors.accent.opacity(0.28) : DesignTokens.Colors.nestedBorder,
                    lineWidth: DesignTokens.Layout.hairline
                )
        )
    }
}
