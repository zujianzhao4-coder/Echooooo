import SwiftUI

/// Ultra-ergonomic OLED dark acoustic wrist capture screen for Apple Watch.
/// Features GPU `Canvas` metering, Always-On Display power awareness, Pause/Resume, and 1-tap Highlight.
struct WatchHomeView: View {
    @ObservedObject var recorder: WatchRecorderManager
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseExpanded = false

    // Echooooo Watch OLED Palette
    private let obsidianBg = Color(red: 6.0 / 255.0, green: 9.0 / 255.0, blue: 15.0 / 255.0)
    private let midnightGlow = Color(red: 18.0 / 255.0, green: 29.0 / 255.0, blue: 56.0 / 255.0)
    private let acousticTeal = Color(red: 45.0 / 255.0, green: 212.0 / 255.0, blue: 191.0 / 255.0)
    private let acousticTealDeep = Color(red: 14.0 / 255.0, green: 138.0 / 255.0, blue: 126.0 / 255.0)
    private let studioAmber = Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)
    private let studioCoral = Color(red: 251.0 / 255.0, green: 113.0 / 255.0, blue: 133.0 / 255.0)
    private let studioCoralDeep = Color(red: 229.0 / 255.0, green: 72.0 / 255.0, blue: 77.0 / 255.0)

    var body: some View {
        ZStack {
            if isLuminanceReduced {
                Color.black.ignoresSafeArea()
            } else {
                LinearGradient(
                    colors: [midnightGlow.opacity(0.62), obsidianBg],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            }

            VStack(spacing: 6) {
                topStatusPill

                if recorder.hasActiveSession {
                    liveMeterAndTimer
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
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
        .onChange(of: isLuminanceReduced) { _, reduced in
            recorder.setLuminanceReduced(reduced)
            updatePulse(recording: recorder.isRecording && !reduced)
        }
        .onAppear {
            recorder.setLuminanceReduced(isLuminanceReduced)
            updatePulse(recording: recorder.isRecording && !isLuminanceReduced)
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
                .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.65 : 0.92))
                .lineLimit(1)
                .minimumScaleFactor(0.78)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.white.opacity(isLuminanceReduced ? 0.05 : 0.10), in: Capsule())
    }

    private var statusDotColor: Color {
        if recorder.isRecording {
            return studioCoral
        }
        if recorder.isPaused {
            return studioAmber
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
        if recorder.isPaused {
            return "已暂停"
        }
        if recorder.pendingTransferCount > 0 {
            return "待传 \(recorder.pendingTransferCount) 段"
        }
        if recorder.isCompanionReachable {
            return recorder.isMacConnectedOnPhone ? "Mac 就绪" : "已连 iPhone"
        }
        return "离线可录"
    }

    // MARK: - Low-Power Canvas Waveform + Monospaced Timer

    private var liveMeterAndTimer: some View {
        HStack(spacing: 8) {
            if !isLuminanceReduced {
                Canvas { context, size in
                    let levels = recorder.meterLevels
                    let count = max(levels.count, 1)
                    let spacing: CGFloat = 2.0
                    let barWidth: CGFloat = 2.6
                    let totalW = CGFloat(count) * barWidth + CGFloat(count - 1) * spacing
                    let startX = (size.width - totalW) * 0.5
                    let midY = size.height * 0.5

                    for idx in 0..<count {
                        let lvl = recorder.isPaused ? 0.16 : max(0.14, min(1.0, levels[idx]))
                        let h = max(3.5, size.height * lvl)
                        let x = startX + CGFloat(idx) * (barWidth + spacing)
                        let rect = CGRect(x: x, y: midY - h * 0.5, width: barWidth, height: h)
                        let path = Path(roundedRect: rect, cornerRadius: barWidth * 0.5)
                        let fill: GraphicsContext.Shading = recorder.isPaused
                            ? .color(Color.white.opacity(0.32))
                            : .linearGradient(
                                Gradient(colors: [acousticTeal, studioCoral]),
                                startPoint: CGPoint(x: rect.midX, y: rect.maxY),
                                endPoint: CGPoint(x: rect.midX, y: rect.minY)
                            )
                        context.fill(path, with: fill)
                    }
                }
                .frame(width: 42, height: 18)
                .accessibilityHidden(true)
            }

            Text(WatchRecorderManager.formatDuration(TimeInterval(recorder.elapsedWholeSeconds)))
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)

            if !recorder.currentHighlightOffsets.isEmpty {
                HStack(spacing: 2) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9, weight: .bold))
                    Text("\(recorder.currentHighlightOffsets.count)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(studioAmber)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(studioAmber.opacity(0.18), in: Capsule())
            }
        }
    }

    // MARK: - Giant Tactile Record / Stop Orb

    private var recordStopOrb: some View {
        Button {
            recorder.toggleRecording()
        } label: {
            ZStack {
                if recorder.isRecording && !reduceMotion && !isLuminanceReduced {
                    Circle()
                        .stroke(studioCoral.opacity(pulseExpanded ? 0.10 : 0.42), lineWidth: 3)
                        .frame(width: 82, height: 82)
                        .scaleEffect(pulseExpanded ? 1.15 : 1.0)
                } else {
                    Circle()
                        .stroke(
                            (recorder.hasActiveSession ? studioCoral : acousticTeal).opacity(0.28),
                            lineWidth: 2
                        )
                        .frame(width: 80, height: 80)
                }

                Circle()
                    .fill(
                        recorder.hasActiveSession
                            ? LinearGradient(colors: [studioCoralDeep, studioCoral], startPoint: .topLeading, endPoint: .bottomTrailing)
                            : LinearGradient(colors: [acousticTealDeep, acousticTeal], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .frame(width: 66, height: 66)
                    .shadow(
                        color: (recorder.hasActiveSession ? studioCoralDeep : acousticTeal).opacity(isLuminanceReduced ? 0.0 : 0.34),
                        radius: 10,
                        y: 3
                    )

                if recorder.hasActiveSession {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.white)
                        .frame(width: 22, height: 22)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 25, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 84, height: 84)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(recorder.hasActiveSession ? "停止录音并静默同步" : "开始腕上录音")
    }

    // MARK: - Bottom Ergonomic Controls (Pause/Resume + Highlight)

    @ViewBuilder
    private var bottomActionRow: some View {
        if recorder.hasActiveSession {
            HStack(spacing: 8) {
                Button {
                    recorder.togglePause()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text(recorder.isPaused ? "继续" : "暂停")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(recorder.isPaused ? "继续录音" : "暂停录音")

                Button {
                    recorder.markHighlight()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text("高光")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(obsidianBg)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(studioAmber, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("标记当前时刻为高光")
            }
        } else {
            Text("抬腕轻点 · 静默同步 Echooooo")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private func updatePulse(recording: Bool) {
        guard !reduceMotion && !isLuminanceReduced else {
            pulseExpanded = false
            return
        }
        if recording {
            pulseExpanded = false
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                pulseExpanded = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                pulseExpanded = false
            }
        }
    }
}
