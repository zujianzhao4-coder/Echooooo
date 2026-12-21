import EchoBeanCore
import SwiftUI
import UIKit

/// Tab 1 ("录音"): Apple-flagship Bright Warm Ceramic Liquid Glass recording surface
/// seamlessly paired with iPhone Dynamic Island & Lock Screen Live Activity.
/// High-frequency telemetry is isolated inside `LiveAcousticStageView` so chrome stays 0Hz.
struct RecordHomeView: View {
    @ObservedObject var recorder: AudioRecorderManager
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController
    @ObservedObject var watchRelay: WatchRelayManager
    @ObservedObject var passportBLE: PassportBLERelayManager
    @ObservedObject var liveActivity: EchoLiveActivityManager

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
    @State private var dismissedDiscoveredMacBanner = false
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
            // Bright Warm Ceramic Canvas with subtle daylight emerald zenith wash
            EchoBeanTheme.canvasBackground.ignoresSafeArea()

            RadialGradient(
                colors: [
                    (isRecording ? EchoBeanTheme.coral : EchoBeanTheme.teal).opacity(0.065),
                    Color.clear
                ],
                center: .top,
                startRadius: 12,
                endRadius: 340
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            GeometryReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        headerBar
                            .padding(.horizontal, 18)
                            .padding(.top, 8)

                        if showStatusDrawer {
                            expandableStatusDrawer
                                .padding(.horizontal, 18)
                                .padding(.top, 10)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        if syncManager.needsPairingAuthPrompt && !dismissedTokenPairingBanner && !isSessionActive {
                            tokenPairingPromptBanner
                                .padding(.horizontal, 18)
                                .padding(.top, 10)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        } else if !isSessionActive,
                                  !dismissedDiscoveredMacBanner,
                                  let discoveredMac = syncManager.unpairedDiscoveredService {
                            discoveredMacPromptBanner(discoveredMac)
                                .padding(.horizontal, 18)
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
                            .padding(.horizontal, 18)
                            .padding(.top, 12)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        Spacer(minLength: 14)

                        LiveAcousticStageView(
                            liveMeter: recorder.liveMeter,
                            recordingState: recorder.state,
                            hasActiveSession: recorder.hasActiveSession,
                            currentChunkHighlighted: recorder.currentChunkHighlighted,
                            currentHighlightNote: recorder.currentHighlightNote,
                            sessionHighlightCount: recorder.sessionHighlightCount,
                            isLiveActivityActive: liveActivity.isActivityActive,
                            isMacConnected: syncManager.connectionState.isConnected,
                            asrEngineDisplayName: syncManager.activeASREngineDisplayName,
                            isWaitingForAudioResume: recorder.isWaitingForAudioResume,
                            audioStatusMessage: recorder.audioStatusMessage,
                            lastErrorMessage: recorder.lastErrorMessage
                        )
                        .padding(.horizontal, 18)

                        Spacer(minLength: 16)

                        bottomThumbZone
                            .padding(.horizontal, 18)
                            .padding(.bottom, 16)
                    }
                    .frame(minHeight: proxy.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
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
            Text("会在当前位置标记重点，并实时同步至灵动岛与「记录」列表。")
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
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        onScanPairingQR()
                    }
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
            if ProcessInfo.processInfo.arguments.contains("-UITestExpandDrawer") {
                showStatusDrawer = true
            }
            if ProcessInfo.processInfo.arguments.contains("-UITestActiveRecording")
                || ProcessInfo.processInfo.arguments.contains("-UITestLiveActivity") {
                liveActivity.syncRecordingSession(
                    recorderState: recorder.state,
                    hasActiveSession: recorder.hasActiveSession,
                    sessionId: recorder.currentSessionId,
                    elapsedSeconds: recorder.liveMeter.sessionElapsedSeconds,
                    highlightCount: recorder.sessionHighlightCount,
                    highlightNote: recorder.currentHighlightNote,
                    waveformSamples: recorder.liveMeter.waveformSamples,
                    isSpeechActive: recorder.liveMeter.isSpeechActive,
                    isMacConnected: syncManager.connectionState.isConnected,
                    asrEngineLabel: syncManager.activeASREngineDisplayName
                )
            }
            #endif
            updatePulseState(for: recorder.state)
            checkPasteboardPatternSilently()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            checkPasteboardPatternSilently()
            liveActivity.refreshSystemAvailability()
        }
    }

    // MARK: - Top Header + Dynamic-Island-Aligned Liquid Glass Status Capsule

    private var headerBar: some View {
        VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isRecording ? EchoBeanTheme.coralSoftTint : EchoBeanTheme.emeraldSoftTint)
                            .frame(width: 30, height: 30)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        (isRecording ? EchoBeanTheme.coral : EchoBeanTheme.teal).opacity(0.20),
                                        lineWidth: 0.8
                                    )
                            )
                        EchoHomeAcousticCrest(
                            accent: isRecording ? EchoBeanTheme.coral : EchoBeanTheme.teal
                        )
                    }

                    Text("Echooooo")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .tracking(-0.4)
                        .foregroundStyle(EchoBeanTheme.inkPrimary)
                }

                Spacer(minLength: 6)

                Button {
                    let generator = UIImpactFeedbackGenerator(style: .light)
                    generator.impactOccurred()
                    onOpenAskEchoes()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12, weight: .bold))
                        Text("问记忆")
                            .font(.caption.weight(.bold))
                    }
                    .foregroundStyle(EchoBeanTheme.teal)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(EchoBeanTheme.glassSurface, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                    )
                    .shadow(color: EchoBeanTheme.glassShadow, radius: 8, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("问问过去的语音记忆")
            }

            // Full-width centered Dynamic-Island-aligned Liquid Glass Status Capsule
            Button {
                let generator = UIImpactFeedbackGenerator(style: .light)
                generator.impactOccurred()
                withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                    showStatusDrawer.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    if syncManager.isSyncing {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(EchoBeanTheme.teal)
                    } else {
                        Circle()
                            .fill(unifiedCapsuleDotColor)
                            .frame(width: 7.5, height: 7.5)
                    }

                    Text(unifiedCapsuleLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.inkPrimary)
                        .lineLimit(1)
                        .monospacedDigit()

                    if isRecording && liveActivity.isActivityActive {
                        Image(systemName: "waveform.badge.mic")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(EchoBeanTheme.coral)
                    }

                    Image(systemName: showStatusDrawer ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(EchoBeanTheme.inkSecondary.opacity(0.75))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(EchoBeanTheme.glassSurface, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        unifiedCapsuleBorderColor,
                        lineWidth: 1
                    )
                )
                .shadow(color: EchoBeanTheme.glassShadow, radius: 10, y: 3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("展开电脑联动、灵动岛与设备状态")
        }
    }

    private var unifiedCapsuleDotColor: Color {
        if isRecording || passportBLE.isRemoteRecording { return EchoBeanTheme.coral }
        if isPaused { return EchoBeanTheme.amber }
        if syncManager.connectionState.isConnected { return EchoBeanTheme.teal }
        if syncManager.needsPairingAuthPrompt || syncManager.totalPendingCount > 0 { return EchoBeanTheme.amber }
        return EchoBeanTheme.teal
    }

    private var unifiedCapsuleBorderColor: Color {
        if showStatusDrawer { return EchoBeanTheme.teal.opacity(0.35) }
        if isRecording { return EchoBeanTheme.coral.opacity(0.28) }
        if syncManager.connectionState.isConnected { return EchoBeanTheme.teal.opacity(0.22) }
        return EchoBeanTheme.cardBorder
    }

    private var unifiedCapsuleLabel: String {
        if isRecording {
            if liveActivity.isActivityActive {
                return "录音中 · 灵动岛已开启"
            }
            if syncManager.connectionState.isConnected {
                return "录音中 · 本地 \(syncManager.activeASREngineDisplayName)"
            }
            return "本地录音中 · 静音自动跳过"
        }
        if isPaused && recorder.hasActiveSession {
            return liveActivity.isActivityActive ? "已暂停 · 灵动岛待命" : "已暂停录音"
        }
        if passportBLE.isRemoteRecording {
            return "工牌录音 \(EchoBeanTheme.formatDuration(passportBLE.activeSessionDurationSec))"
        }
        if syncManager.isSyncing {
            return "静默同步转写中…"
        }
        if syncManager.connectionState.isConnected {
            if syncManager.totalPendingCount > 0 {
                return "已连接电脑 · \(syncManager.totalPendingCount) 条待整理"
            }
            return "已连接电脑 · 本地 \(syncManager.activeASREngineDisplayName)"
        }
        if syncManager.needsPairingAuthPrompt {
            return "发现电脑 · 待配对口令"
        }
        if syncManager.totalPendingCount > 0 {
            return "待同步 \(syncManager.totalPendingCount) 条 · 靠近 Mac 自动传"
        }
        return "离线就绪 · 随时联动电脑"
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
                    .foregroundStyle(EchoBeanTheme.inkPrimary)
                    .lineLimit(1)
                Text("扫码或填入口令即可自动同步转写")
                    .font(.caption2)
                    .foregroundStyle(EchoBeanTheme.inkSecondary)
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
            .background(EchoBeanTheme.amberSoftTint, in: Capsule())
            .foregroundStyle(EchoBeanTheme.amber)
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    dismissedTokenPairingBanner = true
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.inkSecondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(EchoBeanTheme.amberSoftTint.opacity(0.62), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(EchoBeanTheme.amber.opacity(0.28), lineWidth: 1)
        )
    }

    private func discoveredMacPromptBanner(_ service: DiscoveredMacService) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "desktopcomputer")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(EchoBeanTheme.teal)

            VStack(alignment: .leading, spacing: 2) {
                Text("发现同一 Wi-Fi 下的「\(service.displayName)」")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(EchoBeanTheme.inkPrimary)
                    .lineLimit(1)
                Text("确认后即建立局域网同步，绝不未经同意连接陌生电脑")
                    .font(.caption2)
                    .foregroundStyle(EchoBeanTheme.inkSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button("配对连接") {
                if service.tokenRequired {
                    tokenPairDraft = syncManager.configuredToken
                    showTokenPairPrompt = true
                } else {
                    syncManager.selectDiscoveredService(service)
                    onShowToast("正在连接 \(service.displayName)…")
                }
            }
            .font(.caption.weight(.bold))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(EchoBeanTheme.teal, in: Capsule())
            .foregroundStyle(.white)
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    dismissedDiscoveredMacBanner = true
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.inkSecondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(EchoBeanTheme.emeraldSoftTint.opacity(0.65), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(EchoBeanTheme.teal.opacity(0.28), lineWidth: 1)
        )
    }

    // MARK: - Expandable Ceramic Status Drawer (Mac + Dynamic Island + Wearables)

    private var expandableStatusDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Row 1: Mac Silent Sync Status
            HStack(spacing: 10) {
                Circle()
                    .fill(syncManager.connectionState.isConnected ? EchoBeanTheme.teal : EchoBeanTheme.amber)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(macDrawerTitle)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(EchoBeanTheme.inkPrimary)
                    Text(macDrawerSubtitle)
                        .font(.caption2)
                        .foregroundStyle(EchoBeanTheme.inkSecondary)
                        .lineLimit(1)
                }

                Spacer()

                if syncManager.totalPendingCount > 0 {
                    Text("\(syncManager.totalPendingCount) 待传")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(EchoBeanTheme.amber)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(EchoBeanTheme.amberSoftTint, in: Capsule())
                }

                Button(
                    syncManager.needsPairingAuthPrompt
                        ? "扫码配对"
                        : (syncManager.workbenchAvailability == .notDetectedOnLAN ? "获取 Mac 端" : "设置")
                ) {
                    showStatusDrawer = false
                    if syncManager.needsPairingAuthPrompt, let onScanPairingQR {
                        onScanPairingQR()
                    } else {
                        onSwitchToSettings()
                    }
                }
                .font(.caption.weight(.bold))
                .foregroundStyle(EchoBeanTheme.teal)
                .buttonStyle(.plain)
            }

            Divider()
                .overlay(EchoBeanTheme.hairline)

            // Row 2: Dynamic Island & Lock Screen Live Activity Status
            HStack(spacing: 10) {
                Image(systemName: "waveform.badge.mic")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(liveActivity.isActivityActive ? EchoBeanTheme.coral : EchoBeanTheme.teal)
                    .frame(width: 22, height: 22)
                    .background(
                        (liveActivity.isActivityActive ? EchoBeanTheme.coralSoftTint : EchoBeanTheme.emeraldSoftTint),
                        in: Circle()
                    )

                VStack(alignment: .leading, spacing: 1.5) {
                    Text("灵动岛与锁屏实时活动")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(EchoBeanTheme.inkPrimary)
                    Text("录音自动上岛 · 锁屏一键标重点与归档")
                        .font(.caption2)
                        .foregroundStyle(EchoBeanTheme.inkSecondary)
                        .lineLimit(1)
                }

                Spacer()

                Text(liveActivityBadgeText)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(liveActivityBadgeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(liveActivityBadgeBg, in: Capsule())
            }

            Divider()
                .overlay(EchoBeanTheme.hairline)

            // Row 3: Wearables (Watch + AI Passport + Audio Import)
            HStack(spacing: 8) {
                if watchRelay.isPaired && watchRelay.isWatchAppInstalled {
                    HStack(spacing: 5) {
                        Image(systemName: "applewatch")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(watchRelay.isReachable ? EchoBeanTheme.teal : EchoBeanTheme.indigo)
                        Text(watchRelay.isReachable ? "Watch 在线" : "Watch 已配对")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.inkPrimary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(EchoBeanTheme.subtleSurface, in: Capsule())
                }

                if passportBLE.isConnected {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(passportBLE.isRemoteRecording ? EchoBeanTheme.coral : EchoBeanTheme.teal)
                            .frame(width: 6, height: 6)
                        Text(passportBLE.deviceName)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                        if let bat = passportBLE.batteryPercent {
                            Text("\(bat)%")
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(EchoBeanTheme.inkSecondary)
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
                            if passportBLE.stopRemoteRecording() {
                                onShowToast("已停止工牌录音")
                            } else {
                                onShowToast(passportBLE.lastErrorMessage ?? "停止工牌录音失败")
                            }
                        } else {
                            if passportBLE.startRemoteRecording() {
                                onShowToast("已启动工牌蓝牙录音")
                            } else {
                                onShowToast(passportBLE.lastErrorMessage ?? "启动工牌录音失败")
                            }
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
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(EchoBeanTheme.teal)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(EchoBeanTheme.glassSurface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: EchoBeanTheme.glassShadow, radius: 12, y: 4)
    }

    private var liveActivityBadgeText: String {
        if liveActivity.isActivityActive { return "已开启" }
        return liveActivity.areActivitiesEnabled ? "自动启动" : "未授权"
    }

    private var liveActivityBadgeColor: Color {
        if liveActivity.isActivityActive { return EchoBeanTheme.coral }
        return liveActivity.areActivitiesEnabled ? EchoBeanTheme.teal : EchoBeanTheme.amber
    }

    private var liveActivityBadgeBg: Color {
        if liveActivity.isActivityActive { return EchoBeanTheme.coralSoftTint }
        return liveActivity.areActivitiesEnabled ? EchoBeanTheme.emeraldSoftTint : EchoBeanTheme.amberSoftTint
    }

    private var macDrawerTitle: String {
        switch syncManager.connectionState {
        case .connected(let macName, _, _):
            return "已连接 \(macName) · 本地 \(syncManager.activeASREngineDisplayName)"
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
            return "长录音每 90 秒自动切片传至 Mac 本地转写"
        }
        return "无需配置 IP，靠近同一 Wi-Fi 自动发现并补传"
    }

    // MARK: - Bottom Thumb Zone

    private var bottomThumbZone: some View {
        VStack(spacing: 15) {
            HStack(alignment: .center, spacing: 18) {
                if isSessionActive {
                    floatingHelperButton(
                        title: isRecording ? "暂停" : "继续",
                        systemImage: isRecording ? "pause.fill" : "play.fill",
                        tint: EchoBeanTheme.teal,
                        softFill: EchoBeanTheme.emeraldSoftTint,
                        badgeCount: 0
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
                        softFill: EchoBeanTheme.amberSoftTint,
                        badgeCount: recorder.sessionHighlightCount,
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
                                .font(.caption2.weight(.bold))
                            Text("先转这段")
                                .font(.caption.weight(.bold))
                        }
                        .foregroundStyle(EchoBeanTheme.teal)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(EchoBeanTheme.glassSurface, in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(EchoBeanTheme.teal.opacity(0.28), lineWidth: 1)
                        )
                        .shadow(color: EchoBeanTheme.glassShadow, radius: 6, y: 2)
                    }
                    .buttonStyle(.plain)

                    compactRecordingClipChip
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if isPaused && recorder.hasActiveSession {
                Text("录音已暂停 · 点红钮结束并归档，或点左侧继续")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(EchoBeanTheme.inkSecondary)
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
                onShowToast("已归档录音，静默整理文字中")
            } else {
                playbackController.stop()
                recorder.startRecording()
            }
        } label: {
            ZStack {
                if isRecording && !reduceMotion {
                    Circle()
                        .stroke(EchoBeanTheme.recordRed.opacity(pulseExpanded ? 0.06 : 0.30), lineWidth: 2.5)
                        .frame(width: 96, height: 96)
                        .scaleEffect(pulseExpanded ? 1.18 : 1.0)
                }

                // Crisp frosted ceramic outer halo ring
                Circle()
                    .fill(EchoBeanTheme.glassSurface)
                    .frame(width: 86, height: 86)
                    .overlay(
                        Circle().strokeBorder(
                            isSessionActive ? EchoBeanTheme.recordRed.opacity(0.32) : EchoBeanTheme.cardBorder,
                            lineWidth: 1.5
                        )
                    )
                    .shadow(color: EchoBeanTheme.glassShadow, radius: 12, y: 5)

                Circle()
                    .fill(EchoBeanTheme.recordActiveGradient)
                    .frame(width: 72, height: 72)
                    .shadow(color: EchoBeanTheme.recordRed.opacity(isRecording ? 0.36 : 0.24), radius: 14, y: 6)

                if isSessionActive {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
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
        .accessibilityLabel(isSessionActive ? "停止录音并归档" : "开始录音")
    }

    private func floatingHelperButton(
        title: String,
        systemImage: String,
        tint: Color,
        softFill: Color,
        badgeCount: Int,
        onLongPress: (() -> Void)? = nil,
        action: @escaping () -> Void
    ) -> some View {
        FloatingHelperButtonView(
            title: title,
            systemImage: systemImage,
            tint: tint,
            softFill: softFill,
            badgeCount: badgeCount,
            onLongPress: onLongPress,
            action: action
        )
    }

    private var compactRecordingClipChip: some View {
        HStack(spacing: 8) {
            Image(systemName: "link.badge.plus")
                .font(.caption.weight(.bold))
                .foregroundStyle(EchoBeanTheme.teal)

            Text("收链接")
                .font(.caption.weight(.semibold))
                .foregroundStyle(EchoBeanTheme.inkSecondary)

            Spacer(minLength: 2)

            PasteButton(payloadType: String.self) { items in
                handlePastedStrings(items)
            }
            .labelStyle(.titleOnly)
            .buttonBorderShape(.capsule)
            .tint(EchoBeanTheme.teal)
            .controlSize(.small)

            Button {
                onOpenManualClipSheet()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.teal)
                    .frame(width: 28, height: 28)
                    .background(EchoBeanTheme.emeraldSoftTint, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("手动输入视频链接")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(EchoBeanTheme.glassSurface, in: Capsule())
        .overlay(
            Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: EchoBeanTheme.glassShadow, radius: 6, y: 2)
    }

    private var idleClipCapsule: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(EchoBeanTheme.emeraldSoftTint)
                    .frame(width: 38, height: 38)
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(EchoBeanTheme.teal)
            }

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text("粘贴链接收内容")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(EchoBeanTheme.inkPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    if hasProbableURLInPasteboard {
                        Text("检测到链接")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(EchoBeanTheme.teal)
                            .lineLimit(1)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(EchoBeanTheme.emeraldSoftTint, in: Capsule())
                    }
                }
                Text("B站 / 抖音 / YouTube / 播客")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(EchoBeanTheme.inkSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            PasteButton(payloadType: String.self) { items in
                handlePastedStrings(items)
            }
            .labelStyle(.titleOnly)
            .buttonBorderShape(.capsule)
            .tint(EchoBeanTheme.teal)
            .controlSize(.small)

            Button {
                onOpenManualClipSheet()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(EchoBeanTheme.teal)
                    .frame(width: 32, height: 32)
                    .background(EchoBeanTheme.emeraldSoftTint, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("手动输入视频或网页链接")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(EchoBeanTheme.glassSurface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    hasProbableURLInPasteboard ? EchoBeanTheme.teal.opacity(0.36) : EchoBeanTheme.cardBorder,
                    lineWidth: 1
                )
        )
        .shadow(color: EchoBeanTheme.glassShadow, radius: 12, y: 4)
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
            recorder.markCurrentChunkHighlight(note: note)
        } else {
            syncManager.enqueueHighlight(note: note)
        }
        onShowToast(note.isEmpty ? "已标重点（已同步灵动岛）" : "已标重点：\(note)")
    }

    private func checkPasteboardPatternSilently() {
        UIPasteboard.general.detectPatterns(for: [.probableWebURL], inItemSet: nil) { result in
            let hasURL: Bool
            if case .success(let itemPatterns) = result {
                hasURL = itemPatterns.contains(where: { $0.contains(.probableWebURL) })
            } else {
                hasURL = false
            }
            Task { @MainActor in
                if hasURL {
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
            if !recorder.hasActiveSession {
                liveActivity.showTransientPulse(
                    phase: .transcribing,
                    sourceLabel: "\(sourceName)收录",
                    engineBadge: syncManager.connectionState.isConnected
                        ? "Mac 联动 · 本地 \(syncManager.activeASREngineDisplayName)"
                        : "已加入本地收录队列",
                    detailLine: payload.formattedNote.isEmpty ? "正在提取音视频并整理要点" : payload.formattedNote,
                    isMacConnected: syncManager.connectionState.isConnected
                )
            }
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

/// Helper button isolating long-press suppression so long-pressing never double-fires the tap action on release.
private struct FloatingHelperButtonView: View {
    let title: String
    let systemImage: String
    let tint: Color
    let softFill: Color
    let badgeCount: Int
    let onLongPress: (() -> Void)?
    let action: () -> Void

    @State private var suppressNextTap = false

    var body: some View {
        let button = Button {
            if suppressNextTap {
                suppressNextTap = false
                return
            }
            let generator = UIImpactFeedbackGenerator(style: .light)
            generator.impactOccurred()
            action()
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: systemImage)
                        .font(.system(size: 18, weight: .bold))
                        .frame(width: 54, height: 54)
                        .background(EchoBeanTheme.glassSurface, in: Circle())
                        .overlay(
                            Circle()
                                .fill(softFill.opacity(0.45))
                                .padding(3)
                        )
                        .overlay(
                            Circle().strokeBorder(tint.opacity(0.28), lineWidth: 1)
                        )
                        .shadow(color: EchoBeanTheme.glassShadow, radius: 8, y: 3)
                        .foregroundStyle(tint)

                    if badgeCount > 0 {
                        Text("\(badgeCount)")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(tint, in: Capsule())
                            .offset(x: 4, y: -2)
                    }
                }

                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.inkPrimary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)

        if let onLongPress {
            button.simultaneousGesture(
                LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                    suppressNextTap = true
                    let generator = UIImpactFeedbackGenerator(style: .medium)
                    generator.impactOccurred()
                    onLongPress()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        suppressNextTap = false
                    }
                }
            )
        } else {
            button
        }
    }
}

/// Crisp 5-bar ceramic acoustic emblem for the header bar.
private struct EchoHomeAcousticCrest: View {
    let accent: Color
    private let ratios: [CGFloat] = [0.42, 0.76, 1.0, 0.72, 0.45]

    var body: some View {
        HStack(spacing: 2.0) {
            ForEach(Array(ratios.enumerated()), id: \.offset) { _, ratio in
                Capsule(style: .continuous)
                    .fill(accent)
                    .frame(width: 2.2, height: max(4, 14 * ratio))
            }
        }
        .frame(height: 14)
        .accessibilityHidden(true)
    }
}

/// Isolated subview that observes ONLY `RecordingLiveMeter` (~20Hz max), preventing full-view SwiftUI diffing.
/// Framed in an airy Bright Warm Ceramic Liquid Glass acoustic stage card.
private struct LiveAcousticStageView: View {
    @ObservedObject var liveMeter: RecordingLiveMeter
    let recordingState: AudioRecorderManager.RecordingState
    let hasActiveSession: Bool
    let currentChunkHighlighted: Bool
    let currentHighlightNote: String
    let sessionHighlightCount: Int
    let isLiveActivityActive: Bool
    let isMacConnected: Bool
    let asrEngineDisplayName: String
    let isWaitingForAudioResume: Bool
    let audioStatusMessage: String?
    let lastErrorMessage: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isRecording: Bool {
        recordingState == .recording
    }

    var body: some View {
        VStack(spacing: 16) {
            // Top Status Row inside Stage Card
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)

                    Text(recordingStatusTitle)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(statusTextColor)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(statusPillFill, in: Capsule())

                if isLiveActivityActive && (isRecording || hasActiveSession) {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("灵动岛同步")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(EchoBeanTheme.teal)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(EchoBeanTheme.emeraldSoftTint, in: Capsule())
                }
            }

            // Crisp Monospaced Rounded Duration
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
            .foregroundStyle(EchoBeanTheme.inkPrimary)

            // Recessed Ceramic Liquid Glass Waveform Tray
            WaveformView(
                samples: liveMeter.waveformSamples,
                isRecording: isRecording,
                isSpeechActive: liveMeter.isSpeechActive,
                isHighlighted: currentChunkHighlighted
            )
            .frame(height: 76)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                EchoBeanTheme.subtleSurface.opacity(0.86),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.80), lineWidth: 0.8)
            )

            // Live Telemetry Badges (Silence Skipped + Highlight Star Count + Local ASR)
            HStack(spacing: 8) {
                if isRecording && liveMeter.todaySavedSilenceWholeSeconds >= 1 {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.teal)
                        Text("跳过 \(EchoBeanTheme.formatBlankDuration(TimeInterval(liveMeter.todaySavedSilenceWholeSeconds))) 空白")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.inkSecondary)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(EchoBeanTheme.subtleSurface, in: Capsule())
                }

                if (isRecording || hasActiveSession) && (currentChunkHighlighted || sessionHighlightCount > 0) {
                    Label(
                        highlightPillLabel,
                        systemImage: "star.fill"
                    )
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(EchoBeanTheme.amber)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(EchoBeanTheme.amberSoftTint, in: Capsule())
                    .lineLimit(1)
                } else if !isRecording && !hasActiveSession {
                    HStack(spacing: 5) {
                        Image(systemName: isMacConnected ? "bolt.shield.fill" : "iphone")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.teal)
                        Text(isMacConnected ? "本地 \(asrEngineDisplayName) 已就绪 · 录音即上岛" : "离线可录 · 自动跳过静音")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(EchoBeanTheme.inkSecondary)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(EchoBeanTheme.subtleSurface, in: Capsule())
                }
            }

            if let statusNotice = audioStatusMessage {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption.weight(.semibold))
                    Text(statusNotice)
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(EchoBeanTheme.inkSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(EchoBeanTheme.amberSoftTint, in: Capsule())
            } else if let error = lastErrorMessage {
                VStack(spacing: 8) {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(EchoBeanTheme.coral)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)

                    if error.contains("系统设置") || error.contains("权限") {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("前往系统设置", systemImage: "gearshape")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(EchoBeanTheme.teal, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity)
        .background(EchoBeanTheme.glassSurface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(
                    isRecording ? EchoBeanTheme.coral.opacity(0.18) : EchoBeanTheme.cardBorder,
                    lineWidth: 1
                )
        )
        .shadow(color: EchoBeanTheme.glassShadow, radius: 18, y: 8)
    }

    private var highlightPillLabel: String {
        if !currentHighlightNote.isEmpty {
            return sessionHighlightCount > 1
                ? "重点(\(sessionHighlightCount))：\(currentHighlightNote)"
                : "重点：\(currentHighlightNote)"
        }
        return sessionHighlightCount > 0 ? "已标 \(sessionHighlightCount) 处重点" : "当前这段已标重点"
    }

    private var statusDotColor: Color {
        if isRecording {
            return liveMeter.isSpeechActive ? EchoBeanTheme.coral : EchoBeanTheme.amber
        }
        if isWaitingForAudioResume || recordingState == .pausedByInterruption || recordingState == .pausedByUser {
            return EchoBeanTheme.amber
        }
        return EchoBeanTheme.teal
    }

    private var statusTextColor: Color {
        if isRecording {
            return liveMeter.isSpeechActive ? EchoBeanTheme.coral : EchoBeanTheme.amber
        }
        if recordingState == .pausedByUser || recordingState == .pausedByInterruption {
            return EchoBeanTheme.amber
        }
        return EchoBeanTheme.inkSecondary
    }

    private var statusPillFill: Color {
        if isRecording {
            return liveMeter.isSpeechActive ? EchoBeanTheme.coralSoftTint : EchoBeanTheme.amberSoftTint
        }
        if recordingState == .pausedByUser || recordingState == .pausedByInterruption {
            return EchoBeanTheme.amberSoftTint
        }
        return EchoBeanTheme.subtleSurface
    }

    private var recordingStatusTitle: String {
        switch recordingState {
        case .recording:
            return liveMeter.isSpeechActive ? "正在拾音 · VAD 降噪" : "轻声待命中"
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
