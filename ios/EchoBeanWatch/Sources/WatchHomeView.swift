import SwiftUI

/// Ultra-ergonomic dark obsidian + acoustic teal wrist capture screen for Apple Watch.
struct WatchHomeView: View {
    @ObservedObject var recorder: WatchRecorderManager
    @State private var pulseExpanded = false

    // Echooooo Watch OLED Palette
    private let obsidianBg = Color(red: 9.0 / 255.0, green: 13.0 / 255.0, blue: 22.0 / 255.0)
    private let midnightGlow = Color(red: 20.0 / 255.0, green: 31.0 / 255.0, blue: 61.0 / 255.0)
    private let acousticTeal = Color(red: 45.0 / 255.0, green: 212.0 / 255.0, blue: 191.0 / 255.0)
    private let studioAmber = Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)
    private let studioCoral = Color(red: 251.0 / 255.0, green: 113.0 / 255.0, blue: 133.0 / 255.0)
    private let studioCoralDeep = Color(red: 229.0 / 255.0, green: 72.0 / 255.0, blue: 77.0 / 255.0)

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [midnightGlow.opacity(0.65), obsidianBg],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 7) {
                topStatusPill

                if recorder.isRecording {
                    liveMeterAndTimer
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }

                Spacer(minLength: 2)

                recordStopOrb

                Spacer(minLength: 2)

                bottomActionRow
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .onChange(of: recorder.isRecording) { _, recording in
            updatePulse(recording: recording)
        }
        .onAppear {
            updatePulse(recording: recorder.isRecording)
        }
    }

    // MARK: - Top Sync Status Pill

    private var topStatusPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 6, height: 6)

            Text(statusPillLabel)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.10), in: Capsule())
    }

    private var statusDotColor: Color {
        if recorder.isRecording {
            return studioCoral
        }
        if recorder.pendingTransferCount > 0 {
            return studioAmber
        }
        return recorder.isCompanionReachable ? acousticTeal : .gray
    }

    private var statusPillLabel: String {
        if let banner = recorder.statusBanner {
            return banner
        }
        if let err = recorder.errorMessage {
            return err
        }
        if recorder.pendingTransferCount > 0 {
            return "待同步 \(recorder.pendingTransferCount) 段"
        }
        if recorder.isCompanionReachable {
            return recorder.isMacConnectedOnPhone ? "已连 iPhone · Mac 就绪" : "已连 iPhone"
        }
        return "离线可录 · 自动传"
    }

    // MARK: - Live 5-Bar Acoustic Waveform + Monospaced Timer

    private var liveMeterAndTimer: some View {
        HStack(spacing: 8) {
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(Array(recorder.meterLevels.enumerated()), id: \.offset) { _, level in
                    Capsule(style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [acousticTeal, studioCoral],
                                startPoint: .bottom,
                                endPoint: .top
                            )
                        )
                        .frame(width: 3, height: max(4, 18 * level))
                        .animation(.easeOut(duration: 0.08), value: level)
                }
            }
            .frame(height: 18)

            Text(WatchRecorderManager.formatDuration(recorder.elapsedSeconds))
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
    }

    // MARK: - Giant Tactile Record / Stop Orb

    private var recordStopOrb: some View {
        Button {
            recorder.toggleRecording()
        } label: {
            ZStack {
                if recorder.isRecording {
                    Circle()
                        .stroke(studioCoral.opacity(pulseExpanded ? 0.12 : 0.45), lineWidth: 3)
                        .frame(width: 82, height: 82)
                        .scaleEffect(pulseExpanded ? 1.15 : 1.0)
                } else {
                    Circle()
                        .stroke(acousticTeal.opacity(0.28), lineWidth: 2)
                        .frame(width: 80, height: 80)
                }

                Circle()
                    .fill(
                        recorder.isRecording
                            ? LinearGradient(colors: [studioCoralDeep, studioCoral], startPoint: .topLeading, endPoint: .bottomTrailing)
                            : LinearGradient(colors: [Color(red: 14.0 / 255.0, green: 138.0 / 255.0, blue: 126.0 / 255.0), acousticTeal], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .frame(width: 68, height: 68)
                    .shadow(
                        color: (recorder.isRecording ? studioCoralDeep : acousticTeal).opacity(0.35),
                        radius: 10,
                        y: 3
                    )

                if recorder.isRecording {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.white)
                        .frame(width: 22, height: 22)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 86, height: 86)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(recorder.isRecording ? "停止录音并同步" : "开始腕上录音")
    }

    // MARK: - Bottom Highlight / Prompt Row

    @ViewBuilder
    private var bottomActionRow: some View {
        if recorder.isRecording {
            Button {
                recorder.markHighlight()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 11, weight: .bold))
                    Text(recorder.currentHighlightOffsets.isEmpty
                         ? "标重点"
                         : "标重点 (\(recorder.currentHighlightOffsets.count))")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(obsidianBg)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(studioAmber, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("标记当前时刻为重点")
        } else {
            Text("轻点开始 · 自动同步 Obsidian")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private func updatePulse(recording: Bool) {
        if recording {
            pulseExpanded = false
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                pulseExpanded = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                pulseExpanded = false
            }
        }
    }
}
