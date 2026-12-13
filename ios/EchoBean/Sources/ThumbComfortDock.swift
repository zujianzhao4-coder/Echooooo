import EchoBeanCore
import SwiftUI
import UIKit

/// Bottom ~45% ergonomic thumb-zone dock containing the live acoustic meter,
/// breathing waveform, and tactile one-handed controls.
struct ThumbComfortDock: View {
    @ObservedObject var recorder: AudioRecorderManager
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController

    let pulseExpanded: Bool
    let onSplitAndSend: () -> Void
    let onStopSession: () -> Void
    let onQuickHighlight: () -> Void
    let onPromptHighlight: () -> Void
    let onOneTapPasteLink: () -> Void
    let onOpenManualClipSheet: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            acousticMeterStrip

            WaveformView(
                samples: recorder.waveformSamples,
                isRecording: recorder.state == .recording,
                isSpeechActive: recorder.isSpeechActive
            )
            .frame(height: 46)

            if recorder.currentChunkHighlighted {
                HStack(spacing: 5) {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(EchoBeanTheme.amber)
                    Text(recorder.currentHighlightNote.isEmpty ? "当前片段已标重点" : "重点：\(recorder.currentHighlightNote)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.amber)
                        .lineLimit(1)
                }
            }

            if let error = recorder.lastErrorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(EchoBeanTheme.coral)
                    .lineLimit(2)
            } else if let playError = playbackController.errorMessage {
                Text(playError)
                    .font(.caption2)
                    .foregroundStyle(EchoBeanTheme.coral)
                    .lineLimit(2)
            }

            tactileControlsRow
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .background(
            EchoBeanTheme.cardBackground,
            in: RoundedRectangle(cornerRadius: 26, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.06), radius: 14, y: -2)
    }

    // MARK: - Compact Acoustic Meter

    private var acousticMeterStrip: some View {
        HStack(spacing: 8) {
            vadStatusPill

            Spacer(minLength: 4)

            if recorder.state == .recording {
                Text(String(format: "%.0f dBFS", recorder.currentDBFS))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(EchoBeanTheme.subtleSurface, in: Capsule())
                    .foregroundStyle(.secondary)
            }

            let activeDur = recorder.state == .recording
                ? max(recorder.currentChunkDuration, recorder.currentSegmentElapsed)
                : recorder.currentChunkDuration
            if activeDur > 0 || recorder.hasActiveSession {
                Text(EchoBeanTheme.formatDuration(activeDur))
                    .font(.caption.monospacedDigit().weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(EchoBeanTheme.teal.opacity(0.14), in: Capsule())
                    .foregroundStyle(EchoBeanTheme.teal)
            } else {
                Text("人声 \(EchoBeanTheme.formatChineseDuration(displayedSpeechSec))")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var displayedSpeechSec: TimeInterval {
        max(recorder.todaySpeechSeconds, syncManager.remoteDailyStats?.speechSec ?? 0)
    }

    private var vadStatusPill: some View {
        let (title, icon, tint): (String, String, Color) = {
            switch recorder.state {
            case .idle:
                return ("就绪 · \(recorder.currentSessionTag.rawValue)", "mic", .secondary)
            case .pausedByUser:
                return ("已暂停 · \(recorder.currentSessionTag.rawValue)", "pause.circle.fill", EchoBeanTheme.amber)
            case .pausedByInterruption:
                return ("通话中断暂停", "phone.fill", EchoBeanTheme.amber)
            case .recording:
                if recorder.isSpeechActive {
                    return ("检测到人声 · 录制中", "waveform.circle.fill", EchoBeanTheme.teal)
                } else {
                    return ("拾音守候 · 自动过滤静音", "ear.badge.checkmark", .secondary)
                }
            }
        }()

        return HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
            Text(title)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(tint.opacity(0.12), in: Capsule())
        .foregroundStyle(tint)
    }

    // MARK: - Ergonomic 3-Column Thumb Controls

    private var tactileControlsRow: some View {
        HStack(alignment: .center, spacing: 10) {
            leftThumbColumn
                .frame(maxWidth: .infinity)

            centerRecordColumn

            rightThumbColumn
                .frame(maxWidth: .infinity)
        }
    }

    private var leftThumbColumn: some View {
        VStack(spacing: 7) {
            if recorder.state == .recording {
                Button {
                    let generator = UIImpactFeedbackGenerator(style: .medium)
                    generator.impactOccurred()
                    onSplitAndSend()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "scissors")
                            .font(.system(size: 18, weight: .bold))
                        Text("切一片送转")
                            .font(.caption.weight(.bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 62)
                    .background(EchoBeanTheme.teal.opacity(0.14), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(EchoBeanTheme.teal.opacity(0.45), lineWidth: 1)
                    )
                    .foregroundStyle(EchoBeanTheme.teal)
                }
                .buttonStyle(.plain)

                NavigationLink {
                    SyncQueueView(syncManager: syncManager, playbackController: playbackController)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "tray.full")
                            .font(.caption2)
                        Text(syncManager.totalPendingCount > 0 ? "队列 \(syncManager.totalPendingCount)" : "队列")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            } else {
                NavigationLink {
                    SyncQueueView(syncManager: syncManager, playbackController: playbackController)
                } label: {
                    VStack(spacing: 4) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "tray.full.fill")
                                .font(.system(size: 18, weight: .semibold))
                            if syncManager.totalPendingCount > 0 {
                                Text("\(syncManager.totalPendingCount)")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(EchoBeanTheme.amber, in: Capsule())
                                    .offset(x: 10, y: -6)
                            }
                        }
                        Text("同步队列")
                            .font(.caption.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 62)
                    .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                    )
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)

                Text(syncManager.totalPendingCount > 0 ? "待传 \(syncManager.totalPendingCount) 项" : "已全部同步")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var centerRecordColumn: some View {
        VStack(spacing: 6) {
            Button {
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.impactOccurred()
                recorder.toggleRecording()
            } label: {
                ZStack {
                    if recorder.state == .recording {
                        Circle()
                            .stroke(EchoBeanTheme.coral.opacity(pulseExpanded ? 0.12 : 0.36), lineWidth: 3)
                            .frame(width: 78, height: 78)
                            .scaleEffect(pulseExpanded ? 1.16 : 1.0)
                    }

                    Circle()
                        .fill(
                            recorder.state == .recording
                                ? AnyShapeStyle(EchoBeanTheme.coral)
                                : AnyShapeStyle(LinearGradient(
                                    colors: [EchoBeanTheme.teal, EchoBeanTheme.tealBright],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ))
                        )
                        .frame(width: 68, height: 68)
                        .shadow(
                            color: (recorder.state == .recording ? EchoBeanTheme.coral : EchoBeanTheme.teal).opacity(0.30),
                            radius: 12,
                            y: 5
                        )
                        .overlay(
                            Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 1.5)
                        )

                    Image(systemName: recorder.state == .recording ? "pause.fill" : "mic.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 84, height: 78)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recorder.state == .recording ? "暂停录音" : "开始录音")

            if recorder.hasActiveSession || recorder.state != .idle {
                Button {
                    let generator = UINotificationFeedbackGenerator()
                    generator.notificationOccurred(.warning)
                    onStopSession()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text("结束本场")
                            .font(.caption2.weight(.bold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(EchoBeanTheme.coral.opacity(0.14), in: Capsule())
                    .foregroundStyle(EchoBeanTheme.coral)
                }
                .buttonStyle(.plain)
            } else {
                Text("开始录音")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
            }
        }
    }

    private var rightThumbColumn: some View {
        VStack(spacing: 7) {
            HStack(spacing: 6) {
                Button {
                    onQuickHighlight()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 16, weight: .semibold))
                        Text("标重点")
                            .font(.caption2.weight(.bold))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 62)
                    .background(EchoBeanTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(EchoBeanTheme.amber.opacity(0.35), lineWidth: 1)
                    )
                    .foregroundStyle(EchoBeanTheme.amber)
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                        onPromptHighlight()
                    }
                )

                Button {
                    let generator = UIImpactFeedbackGenerator(style: .light)
                    generator.impactOccurred()
                    onOneTapPasteLink()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "doc.on.clipboard.fill")
                            .font(.system(size: 16, weight: .semibold))
                        Text("粘贴链接")
                            .font(.caption2.weight(.bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 62)
                    .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                    )
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                Button("备注重点") {
                    onPromptHighlight()
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)

                Text("·")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                Button {
                    onOpenManualClipSheet()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "link.badge.plus")
                            .font(.caption2)
                        Text("手动输入")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(EchoBeanTheme.teal)
                }
                .buttonStyle(.plain)
            }
        }
    }
}
