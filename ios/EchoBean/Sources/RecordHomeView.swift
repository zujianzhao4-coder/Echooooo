import EchoBeanCore
import SwiftUI
import UIKit

/// Tab 1 ("录音"): Apple Voice Memos minimalist one-tap smart recording home screen.
struct RecordHomeView: View {
    @ObservedObject var recorder: AudioRecorderManager
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController
    @ObservedObject var watchRelay: WatchRelayManager
    @ObservedObject var passportBLE: PassportBLERelayManager

    let onSwitchToSettings: () -> Void
    let onOpenManualClipSheet: () -> Void
    let onOpenWearableHub: () -> Void
    let onOpenAskEchoes: () -> Void
    let onShowToast: (String) -> Void

    @AppStorage("echobean.onboarding.dismissed.v1") private var onboardingDismissed = false
    @State private var pulseExpanded = false
    @State private var showHighlightPrompt = false
    @State private var highlightNoteDraft = ""

    private var isRecording: Bool {
        recorder.state == .recording
    }

    private var hasAnyTodayRecord: Bool {
        !syncManager.recentAudioChunks.isEmpty
            || !syncManager.recentClips.isEmpty
            || !syncManager.remoteTasks.isEmpty
    }

    private var shouldShowOnboarding: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITestOnboarding") {
            return !isRecording
        }
        #endif
        return !isRecording && !recorder.hasActiveSession && !hasAnyTodayRecord && !onboardingDismissed
    }

    var body: some View {
        ZStack {
            EchoBeanTheme.canvasBackground.ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, 20)
                    .padding(.top, 10)

                liveHardwareStrip
                    .padding(.horizontal, 20)
                    .padding(.top, 10)

                if shouldShowOnboarding {
                    OnboardingCardView(
                        onDismiss: {
                            withAnimation(.easeOut(duration: 0.2)) {
                                onboardingDismissed = true
                            }
                        }
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                Spacer(minLength: 12)

                centerMeterSection
                    .padding(.horizontal, 20)

                Spacer(minLength: 16)

                bottomThumbZone
                    .padding(.horizontal, 20)
                    .padding(.bottom, 18)
            }
        }
        .alert("添加重点备注", isPresented: $showHighlightPrompt) {
            TextField("可选备注（如：关键结论、待办事项）", text: $highlightNoteDraft)
            Button("标重点") {
                triggerHighlight(note: highlightNoteDraft)
                highlightNoteDraft = ""
            }
            Button("取消", role: .cancel) {
                highlightNoteDraft = ""
            }
        } message: {
            Text("会在当前位置标记重点，方便稍后在「记录」中快速回看。")
        }
        .onChange(of: recorder.state) { _, newState in
            updatePulseState(for: newState)
        }
        .onAppear {
            #if DEBUG
            recorder.applyUITestActiveRecordingIfNeeded()
            #endif
            updatePulseState(for: recorder.state)
        }
    }

    // MARK: - Minimal Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(EchoBeanTheme.studioHeroGradient)
                    .frame(width: 28, height: 28)
                    .overlay(
                        Image(systemName: "waveform")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                    )

                Text("Echooooo")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .tracking(-0.3)
            }

            Spacer()

            Button {
                let generator = UIImpactFeedbackGenerator(style: .light)
                generator.impactOccurred()
                onOpenAskEchoes()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.teal)
                    Text("问过去")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(EchoBeanTheme.cardBackground, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("问问过去的语音记忆")

            Button {
                onSwitchToSettings()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(syncManager.connectionState.isConnected ? Color.green : EchoBeanTheme.amber)
                        .frame(width: 8, height: 8)
                    Text(syncManager.connectionState.isConnected
                         ? "已连电脑"
                         : "离线可录")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(EchoBeanTheme.cardBackground, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看电脑连接状态")
        }
    }

    // MARK: - Live Connected Hardware Strip (AI Passport BLE + Apple Watch)

    private var liveHardwareStrip: some View {
        HStack(spacing: 8) {
            passportHardwarePill

            if watchRelay.isPaired && watchRelay.isWatchAppInstalled {
                Button {
                    onOpenWearableHub()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "applewatch")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(watchRelay.isReachable ? .green : EchoBeanTheme.indigo)
                        Text(watchRelay.isReachable ? "Watch" : "Watch 已连")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if watchRelay.receivedRecordingsCount > 0 {
                            Text("+\(watchRelay.receivedRecordingsCount)")
                                .font(.caption2.weight(.bold))
                                .monospacedDigit()
                                .foregroundStyle(EchoBeanTheme.teal)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(EchoBeanTheme.cardBackground, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Apple Watch 伴侣状态")
            }
        }
    }

    private var passportHardwarePill: some View {
        HStack(spacing: 8) {
            Button {
                onOpenWearableHub()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(passportStatusDotColor)
                        .frame(width: 7, height: 7)

                    Image(systemName: "wave.3.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(passportBLE.isConnected ? EchoBeanTheme.teal : .secondary)

                    Text(passportBLE.isConnected ? passportBLE.deviceName : "AI Passport")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let bat = passportBLE.batteryPercent, passportBLE.isConnected {
                        HStack(spacing: 2) {
                            Image(systemName: batterySymbolName(bat))
                                .font(.caption2)
                            Text("\(bat)%")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(bat <= 20 ? EchoBeanTheme.coral : .secondary)
                    }

                    if passportBLE.isRemoteRecording {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(EchoBeanTheme.coral)
                                .frame(width: 6, height: 6)
                            Text(EchoBeanTheme.formatDuration(passportBLE.activeSessionDurationSec))
                                .font(.caption2.weight(.bold))
                                .monospacedDigit()
                                .foregroundStyle(EchoBeanTheme.coral)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(EchoBeanTheme.coral.opacity(0.12), in: Capsule())
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            if passportBLE.isConnected {
                if passportBLE.isRemoteRecording {
                    Button {
                        let generator = UIImpactFeedbackGenerator(style: .light)
                        generator.impactOccurred()
                        passportBLE.markRemoteHighlight()
                        onShowToast("已向工牌发送标重点指令")
                    } label: {
                        Image(systemName: "star.fill")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(EchoBeanTheme.amber)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(EchoBeanTheme.amber.opacity(0.15), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("AI Passport 远程标重点")

                    Button {
                        let generator = UIImpactFeedbackGenerator(style: .medium)
                        generator.impactOccurred()
                        passportBLE.stopRemoteRecording()
                        onShowToast("已停止工牌蓝牙录音")
                    } label: {
                        Text("停录")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(EchoBeanTheme.coral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        let generator = UIImpactFeedbackGenerator(style: .medium)
                        generator.impactOccurred()
                        passportBLE.startRemoteRecording()
                        onShowToast("已启动工牌蓝牙户外录音")
                    } label: {
                        Text("遥控开录")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(EchoBeanTheme.teal, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else if passportBLE.connectionState.isBusy {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("连接中")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            } else {
                Button {
                    let generator = UIImpactFeedbackGenerator(style: .light)
                    generator.impactOccurred()
                    if passportBLE.isBluetoothPoweredOn {
                        passportBLE.startScanning()
                        onShowToast("正在扫描附近的 AI Passport…")
                    } else {
                        onOpenWearableHub()
                    }
                } label: {
                    Text("连工牌")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(EchoBeanTheme.teal)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(EchoBeanTheme.teal.opacity(0.13), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(EchoBeanTheme.cardBackground, in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                passportBLE.isRemoteRecording ? EchoBeanTheme.coral.opacity(0.35) : EchoBeanTheme.cardBorder,
                lineWidth: 1
            )
        )
    }

    private var passportStatusDotColor: Color {
        if passportBLE.isRemoteRecording { return EchoBeanTheme.coral }
        if passportBLE.isConnected { return .green }
        if passportBLE.connectionState.isBusy { return EchoBeanTheme.amber }
        return .secondary.opacity(0.45)
    }

    private func batterySymbolName(_ pct: Int) -> String {
        switch pct {
        case 85...100: return "battery.100"
        case 60..<85: return "battery.75"
        case 35..<60: return "battery.50"
        case 15..<35: return "battery.25"
        default: return "battery.0"
        }
    }

    // MARK: - Center Visual Area

    private var centerMeterSection: some View {
        VStack(spacing: 16) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)

                Text(recordingStatusTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isRecording && recorder.isSpeechActive ? EchoBeanTheme.teal : .secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(EchoBeanTheme.cardBackground, in: Capsule())
            .overlay(
                Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
            )

            Text(EchoBeanTheme.formatDuration((isRecording || recorder.hasActiveSession) ? recorder.sessionElapsedSeconds : 0))
                .font(.system(size: 56, weight: .light, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .contentTransition(.numericText())

            WaveformView(
                samples: recorder.waveformSamples,
                isRecording: isRecording,
                isSpeechActive: recorder.isSpeechActive
            )
            .frame(height: 68)
            .padding(.horizontal, 8)

            if isRecording && recorder.todaySavedSilenceSeconds >= 1 {
                Text("已自动跳过 \(EchoBeanTheme.formatBlankDuration(recorder.todaySavedSilenceSeconds)) 空白")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if isRecording && recorder.currentChunkHighlighted {
                Label(
                    recorder.currentHighlightNote.isEmpty
                        ? "当前这段已标重点"
                        : "重点：\(recorder.currentHighlightNote)",
                    systemImage: "star.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(EchoBeanTheme.amber)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(EchoBeanTheme.amber.opacity(0.14), in: Capsule())
                .lineLimit(1)
            }

            if let statusNotice = recorder.audioStatusMessage {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption.weight(.semibold))
                    Text(statusNotice)
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(EchoBeanTheme.amber.opacity(0.12), in: Capsule())
            } else if let error = recorder.lastErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(EchoBeanTheme.coral)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            }
        }
    }

    private var statusDotColor: Color {
        if isRecording {
            return recorder.isSpeechActive ? EchoBeanTheme.teal : EchoBeanTheme.amber
        }
        if recorder.isWaitingForAudioResume || recorder.state == .pausedByInterruption {
            return EchoBeanTheme.amber
        }
        return .secondary.opacity(0.5)
    }

    private var recordingStatusTitle: String {
        switch recorder.state {
        case .recording:
            return recorder.isSpeechActive ? "正在听你说…" : "轻声待命中"
        case .pausedByInterruption:
            if recorder.isWaitingForAudioResume {
                return "等待其他应用释放声音…"
            }
            if recorder.lastErrorMessage != nil {
                return "录音暂时中断"
            }
            return "通话中断，点击红钮继续录音"
        case .idle, .pausedByUser:
            return "点击红钮开始录音"
        }
    }

    // MARK: - Bottom Thumb Zone

    private var bottomThumbZone: some View {
        VStack(spacing: 18) {
            HStack(alignment: .center, spacing: 18) {
                if isRecording {
                    floatingHelperButton(
                        title: "先转这段",
                        systemImage: "scissors",
                        tint: EchoBeanTheme.teal
                    ) {
                        handleSplitAndSend()
                    }
                    .transition(.scale.combined(with: .opacity))
                } else {
                    Spacer()
                        .frame(maxWidth: .infinity)
                }

                mainRecordStopButton

                if isRecording {
                    floatingHelperButton(
                        title: "标重点",
                        systemImage: "star.fill",
                        tint: EchoBeanTheme.amber,
                        onLongPress: {
                            showHighlightPrompt = true
                        }
                    ) {
                        triggerHighlight(note: "")
                    }
                    .transition(.scale.combined(with: .opacity))
                } else {
                    Spacer()
                        .frame(maxWidth: .infinity)
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: isRecording)

            if !isRecording {
                idlePasteLinkRow
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
    }

    private var mainRecordStopButton: some View {
        Button {
            let generator = UIImpactFeedbackGenerator(style: .medium)
            generator.impactOccurred()
            if isRecording {
                recorder.stopAndFinishSession()
                onShowToast("已停止录音，正在为你整理文字")
            } else {
                playbackController.stop()
                recorder.startRecording()
            }
        } label: {
            ZStack {
                if isRecording {
                    Circle()
                        .stroke(EchoBeanTheme.recordRed.opacity(pulseExpanded ? 0.14 : 0.36), lineWidth: 3)
                        .frame(width: 92, height: 92)
                        .scaleEffect(pulseExpanded ? 1.14 : 1.0)
                }

                Circle()
                    .strokeBorder(EchoBeanTheme.recordRed.opacity(0.28), lineWidth: 3)
                    .frame(width: 84, height: 84)

                Circle()
                    .fill(EchoBeanTheme.recordActiveGradient)
                    .frame(width: 70, height: 70)
                    .shadow(color: EchoBeanTheme.recordRed.opacity(0.32), radius: 14, y: 6)

                if isRecording {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 94, height: 94)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isRecording ? "停止录音并转文字" : "开始录音")
    }

    private func floatingHelperButton(
        title: String,
        systemImage: String,
        tint: Color,
        onLongPress: (() -> Void)? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            let generator = UIImpactFeedbackGenerator(style: .light)
            generator.impactOccurred()
            action()
        } label: {
            VStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 52, height: 52)
                    .background(tint.opacity(0.14), in: Circle())
                    .overlay(
                        Circle().strokeBorder(tint.opacity(0.32), lineWidth: 1)
                    )
                    .foregroundStyle(tint)

                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                onLongPress?()
            }
        )
    }

    private var idlePasteLinkRow: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    let generator = UIImpactFeedbackGenerator(style: .light)
                    generator.impactOccurred()
                    handleOneTapClipboardPaste()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "doc.on.clipboard")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.teal)
                        Text("粘贴链接收内容（抖音 / 小红书 / YouTube）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .frame(maxWidth: .infinity)
                    .background(EchoBeanTheme.cardBackground, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    onOpenManualClipSheet()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.pencil")
                            .font(.caption.weight(.semibold))
                        Text("手输")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(EchoBeanTheme.teal)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .background(EchoBeanTheme.cardBackground, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("手动输入视频或网页链接")
            }

            Button {
                let generator = UIImpactFeedbackGenerator(style: .light)
                generator.impactOccurred()
                onOpenWearableHub()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "tray.and.arrow.down.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.indigo)
                    Text("导入 Plaud / 语音备忘录 · Apple Watch 与硬件中心")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(EchoBeanTheme.cardBackground, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开穿戴硬件与音频导入中心")
        }
    }

    // MARK: - Actions

    private func handleSplitAndSend() {
        let committed = recorder.splitAndSendCurrentSegment()
        if committed {
            onShowToast("正在整理刚才这段，继续录音中")
        } else {
            onShowToast("当前这段不足 1 秒，继续录音中")
        }
    }

    private func triggerHighlight(note: String) {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        if recorder.state == .recording {
            recorder.markCurrentChunkHighlight(note: note)
        }
        syncManager.enqueueHighlight(note: note)
        onShowToast(note.isEmpty ? "已标重点" : "已标重点：\(note)")
    }

    private func handleOneTapClipboardPaste() {
        guard let pasteText = UIPasteboard.general.string,
              !pasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            onShowToast("剪贴板里还没有链接，可点右侧「手输」")
            return
        }
        if let payload = syncManager.enqueueShareText(pasteText) {
            let sourceName = EchoBeanTheme.sourceDisplayName(payload.sourceApp)
            onShowToast("已收藏\(sourceName)内容，正在整理")
        } else {
            onShowToast("未识别到链接，可点右侧「手输」")
        }
    }

    private func updatePulseState(for state: AudioRecorderManager.RecordingState) {
        if state == .recording {
            pulseExpanded = false
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
                pulseExpanded = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                pulseExpanded = false
            }
        }
    }
}
