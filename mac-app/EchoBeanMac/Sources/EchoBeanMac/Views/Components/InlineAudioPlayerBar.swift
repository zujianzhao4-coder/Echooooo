import SwiftUI

struct InlineAudioPlayerBar: View {
    let task: TaskItem
    @ObservedObject var audioPlayer: AudioPlayerManager
    let onTogglePlay: () -> Void
    let onSeek: (TimeInterval) -> Void

    @State private var isHoveringTrack = false
    @State private var dragProgress: Double?

    private var isCurrent: Bool {
        audioPlayer.playingSegmentId == task.id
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

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onTogglePlay) {
                ZStack {
                    Circle()
                        .fill(isCurrent && audioPlayer.isPlaying ? EchoTheme.indigoAccent : EchoTheme.indigoAccent.opacity(0.14))
                        .frame(width: 28, height: 28)

                    if isLoadingThis {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: (isCurrent && audioPlayer.isPlaying) ? "pause.fill" : "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(isCurrent && audioPlayer.isPlaying ? .white : EchoTheme.indigoAccent)
                            .offset(x: (isCurrent && audioPlayer.isPlaying) ? 0 : 0.8)
                    }
                }
            }
            .buttonStyle(.plain)
            .help((isCurrent && audioPlayer.isPlaying) ? "暂停播放" : "播放原声录音")

            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.10))
                        .frame(height: 5)

                    Capsule(style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [EchoTheme.indigoAccent, EchoTheme.tealAccent],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(width * progressFraction, progressFraction > 0 ? 6 : 0), height: 5)

                    if isCurrent || isHoveringTrack {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 11, height: 11)
                            .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                            .overlay(
                                Circle()
                                    .strokeBorder(EchoTheme.indigoAccent, lineWidth: 2)
                            )
                            .offset(x: min(max(width * progressFraction - 5.5, 0), max(width - 11, 0)))
                    }
                }
                .frame(height: 18)
                .contentShape(Rectangle())
                .onHover { hovering in
                    isHoveringTrack = hovering
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard isCurrent, effectiveDuration > 0 else { return }
                            let pct = min(max(value.location.x / width, 0), 1)
                            dragProgress = pct
                        }
                        .onEnded { value in
                            let pct = min(max(value.location.x / width, 0), 1)
                            dragProgress = nil
                            if isCurrent && effectiveDuration > 0 {
                                onSeek(pct * effectiveDuration)
                            } else {
                                onTogglePlay()
                            }
                        }
                )
            }
            .frame(height: 18)

            Text("\(EchoTheme.formatPlaybackTime(effectiveCurrentTime)) / \(EchoTheme.formatPlaybackTime(effectiveDuration))")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(isCurrent ? .primary : .secondary)
                .fixedSize()

            if isCurrent && audioPlayer.isPlaying {
                PlaybackPulseBars(isPlaying: true, color: DesignTokens.Colors.accent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous)
                .fill(isCurrent ? EchoTheme.indigoAccent.opacity(0.06) : DesignTokens.Colors.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous)
                .strokeBorder(isCurrent ? EchoTheme.indigoAccent.opacity(0.25) : DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
        )
    }
}
