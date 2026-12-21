import SwiftUI
import WatchKit

/// Ultra-ergonomic OLED dark acoustic wrist capture screen crafted for Apple Watch Ultra 2.
/// Features GPU `Canvas` metering, Always-On Display awareness, explicit iPhone/Mac sync status,
/// Digital Crown haptic highlight trigger while recording, and Action Button readiness.
struct WatchHomeView: View {
    @ObservedObject var recorder: WatchRecorderManager
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseExpanded = false
    @State private var crownDetent: Double = 50.0
    @State private var lastCrownHighlightStep: Int = 50
    @State private var lastCrownHighlightUptime: TimeInterval = 0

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
                    colors: [midnightGlow.opacity(0.68), obsidianBg],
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
        .focusable(true)
        .digitalCrownRotation(
            $crownDetent,
            from: 0,
            through: 100,
            by: 1,
            sensitivity: .low,
            isContinuous: true,
            isHapticFeedbackEnabled: true
        )
        .onChange(of: crownDetent) { _, newValue in
            guard recorder.isRecording else { return }
            let step = Int(newValue.rounded())
            let now = ProcessInfo.processInfo.systemUptime
            let delta = abs(step - lastCrownHighlightStep)
            if delta >= 2 && (now - lastCrownHighlightUptime) >= 1.2 {
                lastCrownHighlightUptime = now
                crownDetent = 50.0
                lastCrownHighlightStep = 50
                recorder.markHighlight()
                WKInterfaceDevice.current().play(.click)
            }
        }
        .onChange(of: recorder.isRecording) { _, recording in
            if recording {
                crownDetent = 50.0
                lastCrownHighlightStep = 50
            }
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

    // MARK: - Top Sync Queue & Connection Pill

    private var topStatusPill: some View {
        Button {
            if recorder.pendingTransferCount > 0 {
                recorder.flushPendingLocalFilesAsync()
                WKInterfaceDevice.current().play(.click)
            }
        } label: {
            HStack(spacing: 5) {
                if recorder.isTransferringToPhone {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(acousticTeal)
                } else {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)
                }

                Text(statusPillLabel)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.65 : 0.94))
                    .lineLimit(1)
                    .minimumScaleFactor(0.76)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.white.opacity(isLuminanceReduced ? 0.05 : 0.11), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var statusDotColor: Color {
        if recorder.isRecording {
            return studioCoral
        }
        if recorder.isPaused || recorder.pendingTransferCount > 0 {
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
        if recorder.isFinalizing {
            return "正在封存音频…"
        }
        if recorder.isPaused {
            return "已暂停"
        }
        if recorder.isTransferringToPhone && recorder.pendingTransferCount > 0 {
            return "回传 iPhone (\(recorder.pendingTransferCount))"
        }
        if recorder.pendingTransferCount > 0 {
            return "待传 \(recorder.pendingTransferCount) 段 · 点重试"
        }
        if recorder.isCompanionReachable {
            return recorder.isMacConnectedOnPhone ? "Mac 联动就绪" : "iPhone 已连接"
        }
        return "离线可录"
    }

    // MARK: - Low-Power Canvas Waveform + Monospaced Timer

    private var liveMeterAndTimer: some View {
        HStack(spacing: 8) {
            if !isLuminanceReduced {
                Canvas { context, size in
                    let levels = recorder.meterLevels
                    guard !levels.isEmpty else { return }
                    let count = levels.count
                    let spacing: CGFloat = 2.0
                    let barWidth: CGFloat = 2.8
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
                .frame(width: 44, height: 18)
                .accessibilityHidden(true)
            }

            Text(WatchRecorderManager.formatDuration(TimeInterval(recorder.elapsedWholeSeconds)))
                .font(.system(size: 18, weight: .semibold, design: .rounded))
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
                        .stroke(studioCoral.opacity(pulseExpanded ? 0.10 : 0.45), lineWidth: 3)
                        .frame(width: 86, height: 86)
                        .scaleEffect(pulseExpanded ? 1.14 : 1.0)
                } else {
                    Circle()
                        .stroke(
                            (recorder.hasActiveSession ? studioCoral : acousticTeal).opacity(0.30),
                            lineWidth: 2
                        )
                        .frame(width: 84, height: 84)
                }

                Circle()
                    .fill(
                        recorder.hasActiveSession
                            ? LinearGradient(colors: [studioCoralDeep, studioCoral], startPoint: .topLeading, endPoint: .bottomTrailing)
                            : LinearGradient(colors: [acousticTealDeep, acousticTeal], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .frame(width: 70, height: 70)
                    .shadow(
                        color: (recorder.hasActiveSession ? studioCoralDeep : acousticTeal).opacity(isLuminanceReduced ? 0.0 : 0.36),
                        radius: 12,
                        y: 3
                    )

                if recorder.hasActiveSession {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.white)
                        .frame(width: 23, height: 23)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 88, height: 88)
        }
        .buttonStyle(.plain)
        .disabled(recorder.isFinalizing)
        .accessibilityLabel(recorder.hasActiveSession ? "停止录音并静默同步" : "开始腕上录音")
    }

    // MARK: - Bottom Ergonomic Controls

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
                    .padding(.horizontal, 13)
                    .padding(.vertical, 7)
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
                    .padding(.horizontal, 13)
                    .padding(.vertical, 7)
                    .background(studioAmber, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("标记当前时刻为高光")
            }
        } else {
            HStack(spacing: 8) {
                Button {
                    recorder.markHighlight()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("速标高光")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                    }
                    .foregroundStyle(studioAmber)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(studioAmber.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("快速标记此刻高光")
            }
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
