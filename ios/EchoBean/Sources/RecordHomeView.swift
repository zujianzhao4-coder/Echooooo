import EchoBeanCore
import SwiftUI
import UIKit

/// Tab 1 ("录音"): Zero-friction, Apple Design Award-grade minimalist recording home screen.
/// Live telemetry is isolated in `LiveAcousticStageView` so chrome and tabs experience 0Hz redraws.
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
    var onScanPairingQR: (() -> Void)? = nil
    let onShowToast: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("echobean.onboarding.dismissed.v1") private var onboardingDismissed = false
    @State private var pulseExpanded = false
    @State private var showStatusDrawer = false
    @State private var showHighlightPrompt = false
    @State private var highlightNoteDraft = ""
    @State private var hasProbableURLInPasteboard = false
    @State private var dismissedTokenPairingBanner = false
    @State private var showTokenPairPrompt = false
    @State private var tokenPairDraft = ""

    private var isRecording: Bool {
        recorder.state == .recording
    }

    private var isPaused: Bool {
        recorder.state == .pausedByUser || recorder.state == .pausedByInterruption
    }

    private var isSessionActive: Bool {
        isRecording || (isPaused && recorder.hasActiveSession)
    }

    private var hasAnyTodayRecord: Bool {
        !syncManager.recentAudioChunks.isEmpty
            || !syncManager.recentClips.isEmpty
            || !syncManager.remoteTasks.isEmpty
    }

    private var shouldShowOnboarding: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITestOnboarding") {
            return !isSessionActive
        }
        #endif
        return !isSessionActive && !hasAnyTodayRecord && !onboardingDismissed && !showStatusDrawer
    }

    var body: some View {
        ZStack {
            EchoBeanTheme.canvasBackground.ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, 20)
                    .padding(.top, 10)

                if showStatusDrawer {
                    expandableStatusDrawer
                        .padding(.horizontal, 20)
                        .padding(.top, 10)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if syncManager.needsPairingAuthPrompt && !dismissedTokenPairingBanner && !isSessionActive {
                    tokenPairingPromptBanner
                        .padding(.horizontal, 20)
                        .padding(.top, 10)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if shouldShowOnboarding {
                    OnboardingCardView(
                        onDismiss: {
                            withAnimation(.easeOut(duration: 0.2)) {
                                onboardingDismissed = true
                            }
                        },
                        onPairMacCTA: syncManager.connectionState.isConnected ? nil : {
                            if let onScanPairingQR {
                                onScanPairingQR()
                            } else {
                                onSwitchToSettings()
                            }
                        },
                        needsTokenAuth: syncManager.needsPairingAuthPrompt
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                Spacer(minLength: 16)

                LiveAcousticStageView(
                    liveMeter: recorder.liveMeter,
                    recordingState: recorder.state,
                    hasActiveSession: recorder.hasActiveSession,
                    currentChunkHighlighted: recorder.currentChunkHighlighted,
                    currentHighlightNote: recorder.currentHighlightNote,
                    isWaitingForAudioResume: recorder.isWaitingForAudioResume,
                    audioStatusMessage: recorder.audioStatusMessage,
                    lastErrorMessage: recorder.lastErrorMessage
                )
                .padding(.horizontal, 20)

                Spacer(minLength: 18)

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
        .alert("输入电脑配对口令", isPresented: $showTokenPairPrompt) {
            TextField("粘贴或输入 Mac 配对口令", text: $tokenPairDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("连接电脑") {
                let cleanToken = tokenPairDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                tokenPairDraft = ""
                guard !cleanToken.isEmpty else { return }
                if let svc = syncManager.pendingTokenProtectedService {
                    syncManager.pairDiscoveredService(svc, token: cleanToken)
                } else {
                    syncManager.updateManualEndpoint(
                        host: syncManager.configuredHost,
                        port: syncManager.configuredPort,
                        token: cleanToken,
                        name: syncManager.configuredName,
                        explicitPort: syncManager.configuredExplicitPort
                    )
                }
                onShowToast("正在验证口令并连接电脑…")
            }
            Button("扫码配对") {
                tokenPairDraft = ""
                if let onScanPairingQR {
                    onScanPairingQR()
                } else {
                    onSwitchToSettings()
                }
            }
            Button("取消", role: .cancel) {
                tokenPairDraft = ""
            }
        } message: {
            Text("你的 Mac 已开启配对口令保护。可直接扫描 Mac 上的二维码，或粘贴配对口令完成连接。")
        }
        .onChange(of: recorder.state) { _, newState in
            updatePulseState(for: newState)
            if newState == .recording && showStatusDrawer {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    showStatusDrawer = false
                }
            }
        }
        .onAppear {
            #if DEBUG
            recorder.applyUITestActiveRecordingIfNeeded()
            #endif
            updatePulseState(for: recorder.state)
            checkPasteboardPatternSilently()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            checkPasteboardPatternSilently()
        }
    }

    // MARK: - Minimal Header + Unified Dynamic Status Capsule

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(EchoBeanTheme.studioHeroGradient)
                    .frame(width: 28, height: 28)
                    .overlay(
                        Image(systemName: "waveform")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                    )

                Text("Echooooo")
                    .font(.system(size: 21, weight: .bold, design: .rounded))
                    .tracking(-0.4)
            }

            Spacer(minLength: 6)

            // Unified silent status capsule (AirPods / Dynamic Island inspired): calm by default, tap to inspect.
            Button {
                let generator = UIImpactFeedbackGenerator(style: .light)
                generator.impactOccurred()
                withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                    showStatusDrawer.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    if syncManager.isSyncing {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(EchoBeanTheme.teal)
                    } else {
                        Circle()
                            .fill(unifiedCapsuleDotColor)
                            .frame(width: 7, height: 7)
                    }

                    Text(unifiedCapsuleLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .monospacedDigit()

                    Image(systemName: showStatusDrawer ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(EchoBeanTheme.cardBackground, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        showStatusDrawer ? EchoBeanTheme.teal.opacity(0.35) : EchoBeanTheme.cardBorder,
                        lineWidth: 1
                    )
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("展开设备与同步状态")

            Button {
                let generator = UIImpactFeedbackGenerator(style: .light)
                generator.impactOccurred()
                onOpenAskEchoes()
            } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(EchoBeanTheme.teal)
                    .frame(width: 32, height: 32)
                    .background(EchoBeanTheme.cardBackground, in: Circle())
                    .overlay(
                        Circle().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("问问过去的语音记忆")
        }
    }

    private var unifiedCapsuleDotColor: Color {
        if passportBLE.isRemoteRecording { return EchoBeanTheme.coral }
        if syncManager.connectionState.isConnected { return .green }
        if syncManager.needsPairingAuthPrompt || syncManager.totalPendingCount > 0 { return EchoBeanTheme.amber }
        return EchoBeanTheme.teal.opacity(0.75)
    }

    private var unifiedCapsuleLabel: String {
        if passportBLE.isRemoteRecording {
            return "工牌 \(EchoBeanTheme.formatDuration(passportBLE.activeSessionDurationSec))"
        }
        if syncManager.isSyncing {
            return "静默同步中"
        }
        if syncManager.connectionState.isConnected {
            if syncManager.totalPendingCount > 0 {
                return "已连 Mac · \(syncManager.totalPendingCount)"
            }
            return "已连 Mac"
        }
        if syncManager.needsPairingAuthPrompt {
            return "待配对"
        }
        if syncManager.totalPendingCount > 0 {
            return "待同步 \(syncManager.totalPendingCount)"
        }
        return "离线就绪"
    }

    private var tokenPairingPromptBanner: some View {
        let targetName = syncManager.pendingTokenProtectedService?.displayName
            ?? (syncManager.configuredName.isEmpty ? "你的 Mac" : syncManager.configuredName)
        return HStack(spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(EchoBeanTheme.amber)

            VStack(alignment: .leading, spacing: 2) {
                Text("发现「\(targetName)」· 需配对口令")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("扫码或填入口令即可自动同步转写")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button("扫码") {
                if let onScanPairingQR {
                    onScanPairingQR()
                } else {
                    onSwitchToSettings()
                }
            }
            .font(.caption.weight(.bold))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(EchoBeanTheme.teal, in: Capsule())
            .foregroundStyle(.white)
            .buttonStyle(.plain)

            Button("输口令") {
                tokenPairDraft = syncManager.configuredToken
                showTokenPairPrompt = true
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(EchoBeanTheme.amber.opacity(0.16), in: Capsule())
            .foregroundStyle(EchoBeanTheme.amber)
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    dismissedTokenPairingBanner = true
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(EchoBeanTheme.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(EchoBeanTheme.amber.opacity(0.28), lineWidth: 1)
        )
    }

    // MARK: - Expandable Silent Status Drawer (Only Shown on User Tap)

    private var expandableStatusDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Row 1: Mac Silent Sync Status
            HStack(spacing: 10) {
                Circle()
                    .fill(syncManager.connectionState.isConnected ? Color.green : EchoBeanTheme.amber)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1) {
                    Text(macDrawerTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(macDrawerSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if syncManager.totalPendingCount > 0 {
                    Text("\(syncManager.totalPendingCount) 待传")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(EchoBeanTheme.amber)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(EchoBeanTheme.amber.opacity(0.14), in: Capsule())
                }

                Button(syncManager.needsPairingAuthPrompt ? "扫码配对" : "设置") {
                    showStatusDrawer = false
                    if syncManager.needsPairingAuthPrompt, let onScanPairingQR {
                        onScanPairingQR()
                    } else {
                        onSwitchToSettings()
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(EchoBeanTheme.teal)
                .buttonStyle(.plain)
            }

            Divider()
                .overlay(EchoBeanTheme.hairline)

            // Row 2: Wearables (Watch + AI Passport + Audio Import)
            HStack(spacing: 8) {
                if watchRelay.isPaired && watchRelay.isWatchAppInstalled {
                    HStack(spacing: 5) {
                        Image(systemName: "applewatch")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(watchRelay.isReachable ? .green : EchoBeanTheme.indigo)
                        Text(watchRelay.isReachable ? "Watch 在线" : "Watch 已配对")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(EchoBeanTheme.subtleSurface, in: Capsule())
                }

                if passportBLE.isConnected {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(passportBLE.isRemoteRecording ? EchoBeanTheme.coral : .green)
                            .frame(width: 6, height: 6)
                        Text(passportBLE.deviceName)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                        if let bat = passportBLE.batteryPercent {
                            Text("\(bat)%")
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(EchoBeanTheme.subtleSurface, in: Capsule())
                }

                Spacer()

                if passportBLE.isConnected {
                    Button {
                        let generator = UIImpactFeedbackGenerator(style: .medium)
                        generator.impactOccurred()
                        if passportBLE.isRemoteRecording {
                            passportBLE.stopRemoteRecording()
                            onShowToast("已停止工牌录音")
                        } else {
                            passportBLE.startRemoteRecording()
                            onShowToast("已启动工牌蓝牙录音")
                        }
                    } label: {
                        Text(passportBLE.isRemoteRecording ? "停工牌" : "工牌开录")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(passportBLE.isRemoteRecording ? EchoBeanTheme.coral : EchoBeanTheme.teal, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    showStatusDrawer = false
                    onOpenWearableHub()
                } label: {
                    HStack(spacing: 3) {
                        Text("设备与导入")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.indigo)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.05), radius: 10, y: 4)
    }

    private var macDrawerTitle: String {
        switch syncManager.connectionState {
        case .connected(let macName, _, _):
            return "已静默连接 \(macName)"
        case .connecting:
            return "正在自动连接电脑…"
        case .discovering:
            return "后台寻找同一 Wi-Fi 下的电脑"
        case .offline(let macName, _, _, _):
            return "\(macName) 暂离线 · 本地安全缓存"
        case .unconfigured:
            return "离线独立可用 · 随时自动发现 Mac"
        }
    }

    private var macDrawerSubtitle: String {
        if syncManager.connectionState.isConnected {
            return "长录音每 90 秒自动切片静默传至 Mac 转写"
        }
        return "无需配置 IP，靠近同一 Wi-Fi 自动发现并补传"
    }

    // MARK: - Bottom Thumb Zone

    private var bottomThumbZone: some View {
        VStack(spacing: 16) {
            HStack(alignment: .center, spacing: 18) {
                if isSessionActive {
                    floatingHelperButton(
                        title: isRecording ? "暂停" : "继续",
                        systemImage: isRecording ? "pause.fill" : "play.fill",
                        tint: EchoBeanTheme.teal
                    ) {
                        if isRecording {
                            recorder.pauseRecording(byUser: true)
                            onShowToast("已暂停录音，前段已安全保存")
                        } else {
                            playbackController.stop()
                            recorder.resumeRecording()
                        }
                    }
                    .transition(.scale.combined(with: .opacity))
                } else {
                    Spacer()
                        .frame(maxWidth: .infinity)
                }

                mainRecordStopButton

                if isSessionActive {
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
            .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85), value: isSessionActive)

            if isRecording {
                HStack(spacing: 10) {
                    Button {
                        let generator = UIImpactFeedbackGenerator(style: .light)
                        generator.impactOccurred()
                        handleSplitAndSend()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "scissors")
                                .font(.caption2.weight(.semibold))
                            Text("先转这段")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(EchoBeanTheme.teal)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(EchoBeanTheme.cardBackground, in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(EchoBeanTheme.teal.opacity(0.26), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)

                    compactRecordingClipChip
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if isPaused && recorder.hasActiveSession {
                Text("录音已暂停 · 点红钮结束并保存，或点左侧继续")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            } else {
                idleClipCapsule
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
    }

    private var mainRecordStopButton: some View {
        Button {
            let generator = UIImpactFeedbackGenerator(style: .medium)
            generator.impactOccurred()
            if isSessionActive {
                recorder.stopAndFinishSession()
                onShowToast("已保存录音，静默整理文字中")
            } else {
                playbackController.stop()
                recorder.startRecording()
            }
        } label: {
            ZStack {
                if isRecording && !reduceMotion {
                    Circle()
                        .stroke(EchoBeanTheme.recordRed.opacity(pulseExpanded ? 0.08 : 0.34), lineWidth: 2.5)
                        .frame(width: 96, height: 96)
                        .scaleEffect(pulseExpanded ? 1.18 : 1.0)
                }

                Circle()
                    .strokeBorder(
                        isSessionActive ? EchoBeanTheme.recordRed.opacity(0.32) : EchoBeanTheme.recordRed.opacity(0.22),
                        lineWidth: 2.5
                    )
                    .frame(width: 86, height: 86)

                Circle()
                    .fill(EchoBeanTheme.recordActiveGradient)
                    .frame(width: 72, height: 72)
                    .shadow(color: EchoBeanTheme.recordRed.opacity(isRecording ? 0.34 : 0.24), radius: 14, y: 6)

                if isSessionActive {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 96, height: 96)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isSessionActive ? "停止录音并保存" : "开始录音")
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
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 52, height: 52)
                    .background(tint.opacity(0.13), in: Circle())
                    .overlay(
                        Circle().strokeBorder(tint.opacity(0.28), lineWidth: 1)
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
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.impactOccurred()
                onLongPress?()
            }
        )
    }

    private var compactRecordingClipChip: some View {
        HStack(spacing: 8) {
            Image(systemName: "link.badge.plus")
                .font(.caption.weight(.semibold))
                .foregroundStyle(EchoBeanTheme.indigo)

            Spacer(minLength: 2)

            PasteButton(payloadType: String.self) { items in
                handlePastedStrings(items)
            }
            .labelStyle(.titleOnly)
            .buttonBorderShape(.capsule)
            .tint(EchoBeanTheme.indigo)
            .controlSize(.small)

            Button {
                onOpenManualClipSheet()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.teal)
                    .frame(width: 28, height: 28)
                    .background(EchoBeanTheme.teal.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("手动输入视频链接")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(EchoBeanTheme.cardBackground, in: Capsule())
        .overlay(
            Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private var idleClipCapsule: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(EchoBeanTheme.indigo.opacity(0.12))
                    .frame(width: 36, height: 36)
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(EchoBeanTheme.indigo)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("粘贴链接收录")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    if hasProbableURLInPasteboard {
                        Text("检测到链接")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(EchoBeanTheme.indigo)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(EchoBeanTheme.indigo.opacity(0.12), in: Capsule())
                    }
                }
                Text("B站 · 抖音 · YouTube · 小红书 · 播客")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            PasteButton(payloadType: String.self) { items in
                handlePastedStrings(items)
            }
            .labelStyle(.titleOnly)
            .buttonBorderShape(.capsule)
            .tint(EchoBeanTheme.indigo)
            .controlSize(.small)

            Button {
                onOpenManualClipSheet()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.teal)
                    .frame(width: 32, height: 32)
                    .background(EchoBeanTheme.teal.opacity(0.11), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("手动输入视频或网页链接")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    hasProbableURLInPasteboard ? EchoBeanTheme.indigo.opacity(0.32) : EchoBeanTheme.cardBorder,
                    lineWidth: 1
                )
        )
    }

    // MARK: - Actions

    private func handleSplitAndSend() {
        let committed = recorder.splitAndSendCurrentSegment()
        if committed {
            onShowToast("已切段静默送去转写，继续录音中")
        } else {
            onShowToast("当前这段不足 1 秒，继续录音中")
        }
    }

    private func triggerHighlight(note: String) {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        if recorder.state == .recording || recorder.hasActiveSession {
            // Mark the active recording chunk ONLY (never double-enqueue a separate standalone highlight).
            recorder.markCurrentChunkHighlight(note: note)
        } else {
            syncManager.enqueueHighlight(note: note)
        }
        onShowToast(note.isEmpty ? "已标重点" : "已标重点：\(note)")
    }

    private func checkPasteboardPatternSilently() {
        UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { result in
            DispatchQueue.main.async {
                if case .success(let patterns) = result, patterns.contains(.probableWebURL) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        hasProbableURLInPasteboard = true
                    }
                } else {
                    hasProbableURLInPasteboard = false
                }
            }
        }
    }

    private func handlePastedStrings(_ items: [String]) {
        guard let pasteText = items.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pasteText.isEmpty else {
            onShowToast("剪贴板里还没有链接，可点右侧手输")
            return
        }
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
        if let payload = syncManager.enqueueShareText(pasteText) {
            let sourceName = EchoBeanTheme.sourceDisplayName(payload.sourceApp)
            hasProbableURLInPasteboard = false
            onShowToast("已收录\(sourceName)内容，静默整理中")
        } else {
            onShowToast("未识别到有效链接，可点右侧手动输入")
        }
    }

    private func updatePulseState(for state: AudioRecorderManager.RecordingState) {
        guard !reduceMotion else {
            pulseExpanded = false
            return
        }
        if state == .recording {
            pulseExpanded = false
            withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                pulseExpanded = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                pulseExpanded = false
            }
        }
    }
}

/// Isolated subview that observes ONLY `RecordingLiveMeter` (~20Hz max), preventing full-view SwiftUI diffing.
private struct LiveAcousticStageView: View {
    @ObservedObject var liveMeter: RecordingLiveMeter
    let recordingState: AudioRecorderManager.RecordingState
    let hasActiveSession: Bool
    let currentChunkHighlighted: Bool
    let currentHighlightNote: String
    let isWaitingForAudioResume: Bool
    let audioStatusMessage: String?
    let lastErrorMessage: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isRecording: Bool {
        recordingState == .recording
    }

    var body: some View {
        VStack(spacing: 18) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)

                Text(recordingStatusTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isRecording && liveMeter.isSpeechActive ? EchoBeanTheme.teal : .secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(EchoBeanTheme.cardBackground, in: Capsule())
            .overlay(
                Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
            )

            Group {
                let displaySeconds = (isRecording || hasActiveSession) ? TimeInterval(liveMeter.elapsedWholeSeconds) : 0
                if reduceMotion {
                    Text(EchoBeanTheme.formatDuration(displaySeconds))
                } else {
                    Text(EchoBeanTheme.formatDuration(displaySeconds))
                        .contentTransition(.numericText())
                        .animation(.easeOut(duration: 0.16), value: liveMeter.elapsedWholeSeconds)
                }
            }
            .font(.system(size: 58, weight: .light, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.primary)

            WaveformView(
                samples: liveMeter.waveformSamples,
                isRecording: isRecording,
                isSpeechActive: liveMeter.isSpeechActive
            )
            .frame(height: 76)
            .padding(.horizontal, 4)

            if isRecording && liveMeter.todaySavedSilenceWholeSeconds >= 1 {
                Text("已静默跳过 \(EchoBeanTheme.formatBlankDuration(TimeInterval(liveMeter.todaySavedSilenceWholeSeconds))) 空白")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if (isRecording || hasActiveSession) && currentChunkHighlighted {
                Label(
                    currentHighlightNote.isEmpty
                        ? "当前这段已标重点"
                        : "重点：\(currentHighlightNote)",
                    systemImage: "star.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(EchoBeanTheme.amber)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(EchoBeanTheme.amber.opacity(0.14), in: Capsule())
                .lineLimit(1)
            }

            if let statusNotice = audioStatusMessage {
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
            } else if let error = lastErrorMessage {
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
            return liveMeter.isSpeechActive ? EchoBeanTheme.teal : EchoBeanTheme.amber
        }
        if isWaitingForAudioResume || recordingState == .pausedByInterruption || recordingState == .pausedByUser {
            return EchoBeanTheme.amber
        }
        return .secondary.opacity(0.45)
    }

    private var recordingStatusTitle: String {
        switch recordingState {
        case .recording:
            return liveMeter.isSpeechActive ? "正在听你说…" : "轻声待命中"
        case .pausedByUser:
            return "已暂停录音"
        case .pausedByInterruption:
            if isWaitingForAudioResume {
                return "等待其他应用释放声音…"
            }
            if lastErrorMessage != nil {
                return "录音暂时中断"
            }
            return "通话中断，点继续即可续录"
        case .idle:
            return "轻点红钮，随时开录"
        }
    }
}
