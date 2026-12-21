import SwiftUI
import UniformTypeIdentifiers

private enum MainWindowActiveSheet: Identifiable {
    case onboarding
    case environmentSetup
    case update
    case serialProvision(DetectedSerialHardware)

    var id: String {
        switch self {
        case .onboarding: return "onboarding"
        case .environmentSetup: return "environmentSetup"
        case .update: return "update"
        case .serialProvision(let dev): return "serial-\(dev.devicePath)"
        }
    }
}

/// Isolated leaf view observing 11Hz MacAudioRecorder ticks so MainWindowView never re-renders at 11Hz.
private struct SidebarAcousticPulseCard: View {
    @ObservedObject var appState: AppState
    @ObservedObject var audioRecorder: MacAudioRecorder
    let todaySpeechSec: Double
    let activeASRBadgeLabel: String

    var body: some View {
        let isRecording = audioRecorder.isRecording
        let isPaused = audioRecorder.isPaused
        let activeTint = isPaused ? DesignTokens.Colors.amber : DesignTokens.Colors.coral

        VStack(alignment: .leading, spacing: 8) {
            Button {
                appState.selectedTab = .records
                if !appState.isSelectedDateToday {
                    appState.goToToday()
                }
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center) {
                        Text(isRecording ? (isPaused ? "录音已暂停" : "正在收录声纹") : "今日声纹")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isRecording ? activeTint : .secondary)
                        Spacer()
                        Text(
                            isRecording
                                ? EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds)
                                : EchoTheme.formatDurationMMSS(todaySpeechSec)
                        )
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(isRecording ? activeTint : .primary)
                    }

                    StudioAcousticCrest(
                        isRecording: isRecording && !isPaused,
                        level: isPaused ? 0 : audioRecorder.currentLevel,
                        activityCount: appState.workbenchTasks.count
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("点击回到今日记录")

            Button {
                appState.selectedTab = .settings
            } label: {
                HStack(spacing: 6) {
                    PulsingStatusDot(
                        isOnline: appState.processManager.runState.isRunning || appState.health != nil,
                        onlineColor: DesignTokens.Colors.accent
                    )
                    Text(activeASRBadgeLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if appState.obsidianEnabled {
                        Image(systemName: "book.closed.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(DesignTokens.Colors.indigo.opacity(0.75))
                            .help("Obsidian 自动同步已开启")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("点击切换本地 SenseVoice 或云端 BYOK 模型")
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 6, y: 1.5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isRecording
                        ? activeTint.opacity(0.35)
                        : DesignTokens.Colors.hairlineBorder,
                    lineWidth: 1
                )
        )
    }
}

private struct MainWindowDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let onHandleDrop: ([NSItemProvider]) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        // Only activate global drop overlay for file URLs or web URLs; ignore plain-text selection drags inside inputs!
        info.hasItemsConforming(to: [.fileURL, .url])
    }

    func dropEntered(info: DropInfo) {
        if validateDrop(info: info) {
            isTargeted = true
        }
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        let providers = info.itemProviders(for: [.fileURL, .url])
        guard !providers.isEmpty else { return false }
        return onHandleDrop(providers)
    }
}

struct MainWindowView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var discovery: HardwareDiscoveryService
    @ObservedObject private var updateManager: UpdateManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false
    @State private var hoveredTab: MainTab? = nil
    @State private var pairingTokenInput: String = ""
    @Namespace private var sidebarNavNamespace

    init(appState: AppState) {
        self.appState = appState
        _discovery = ObservedObject(wrappedValue: appState.hardwareDiscovery)
        _updateManager = ObservedObject(wrappedValue: appState.updateManager)
    }

    private var activeSheetBinding: Binding<MainWindowActiveSheet?> {
        Binding(
            get: {
                if appState.showOnboardingSheet { return .onboarding }
                if appState.showEnvironmentSetupSheet { return .environmentSetup }
                if updateManager.isUpdateSheetPresented { return .update }
                if let dev = discovery.autoPromptDevice { return .serialProvision(dev) }
                return nil
            },
            set: { newSheet in
                if newSheet == nil {
                    if appState.showOnboardingSheet {
                        appState.showOnboardingSheet = false
                    } else if appState.showEnvironmentSetupSheet {
                        appState.showEnvironmentSetupSheet = false
                    } else if updateManager.isUpdateSheetPresented {
                        updateManager.isUpdateSheetPresented = false
                    } else if let dev = discovery.autoPromptDevice {
                        discovery.dismissAutoPrompt(for: dev.devicePath)
                    }
                }
            }
        )
    }

    private var shouldShowBackendWarningBar: Bool {
        guard !appState.processManager.runState.isRunning, appState.health == nil else {
            return false
        }
        if case .starting = appState.processManager.runState {
            return false
        }
        return true
    }

    private var activeASRBadgeLabel: String {
        let mode = (appState.health?.asrMode ?? appState.config.asrMode).lowercased()
        if mode == "local" {
            if appState.modelStatus?.sensevoiceReady == false {
                return "SenseVoice 待就绪"
            }
            return "SenseVoice 本地 · ¥0"
        }
        return "云端语音增强"
    }

    private var todayStats: DailyStats {
        appState.daily?.stats ?? .empty
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 214)
                .background(DesignTokens.Colors.sidebarBackground)

            Rectangle()
                .fill(DesignTokens.Colors.hairlineBorder)
                .frame(width: 1)

            ZStack(alignment: .bottomTrailing) {
                VStack(spacing: 0) {
                    if shouldShowBackendWarningBar {
                        backendWarningBar
                    }

                    if appState.pairingAuthRequired {
                        pairingAuthRecoveryBar
                    }

                    if !discovery.detectedSerialDevices.isEmpty {
                        usbHardwareReadyBar(discovery.detectedSerialDevices)
                    }

                    detailContent
                        .id(appState.selectedTab)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 4)))
                        .animation(reduceMotion ? nil : MotionTokens.tabSpring, value: appState.selectedTab)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(DesignTokens.Colors.windowBackground)

                if isDropTargeted {
                    globalAudioDropOverlay
                }

                if appState.isUploadingAudioFile || appState.isUploadingRecording || appState.banner != nil || updateManager.postUpdateReceipt != nil {
                    VStack(alignment: .trailing, spacing: 8) {
                        if let receipt = updateManager.postUpdateReceipt {
                            PostUpdateWhatsNewToast(
                                receipt: receipt,
                                showPopover: $updateManager.showWhatsNewPopover,
                                onDismiss: { updateManager.dismissPostUpdateReceipt() }
                            )
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        }
                        if appState.isUploadingRecording {
                            uploadingToast("正在整理刚才的录音并转为文字...")
                                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        }
                        if appState.isUploadingAudioFile {
                            uploadingToast(appState.uploadingFileProgressText ?? "正在上传并转写音频...")
                                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        }
                        if let banner = appState.banner {
                            bannerToast(banner)
                                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .padding(20)
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.85), value: appState.banner)
            .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.85), value: updateManager.postUpdateReceipt)
            .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.85), value: appState.isUploadingAudioFile)
            .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.85), value: appState.isUploadingRecording)
            .onDrop(
                of: [.fileURL, .url],
                delegate: MainWindowDropDelegate(
                    isTargeted: $isDropTargeted,
                    onHandleDrop: { providers in
                        handleGlobalDrop(providers)
                    }
                )
            )
            .background(
                Button("") {
                    Task { await appState.refreshAll(loadConfig: true) }
                }
                .keyboardShortcut("r", modifiers: .command)
                .labelsHidden()
                .frame(width: 0, height: 0)
                .opacity(0.001)
                .accessibilityHidden(true)
            )
            .alert(
                "无法使用麦克风",
                isPresented: Binding(
                    get: { appState.micAlertMessage != nil },
                    set: { if !$0 { appState.micAlertMessage = nil } }
                )
            ) {
                if appState.micAlertNeedsSystemSettings {
                    Button("打开系统设置") {
                        appState.audioRecorder.openMicrophonePrivacySettings()
                        appState.micAlertMessage = nil
                    }
                }
                Button("好的", role: .cancel) {
                    appState.micAlertMessage = nil
                }
            } message: {
                Text(appState.micAlertMessage ?? "")
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 980, minHeight: 660)
        .onAppear {
            appState.registerMainWindowOpener {
                openWindow(id: "main")
            }
        }
        .sheet(item: activeSheetBinding) { sheet in
            switch sheet {
            case .onboarding:
                OnboardingSheet(appState: appState)
            case .environmentSetup:
                EnvironmentSetupSheet(appState: appState)
            case .update:
                UpdateSheetView(updateManager: updateManager)
            case .serialProvision(let device):
                SerialProvisioningSheet(
                    appState: appState,
                    discovery: discovery,
                    initialPortPath: device.devicePath,
                    onDismissPort: { portPath in
                        discovery.dismissAutoPrompt(for: portPath)
                    }
                )
            }
        }
    }

    // MARK: - Warm Stone Studio Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Brand Header (with comfortable clearance for hidden-titlebar traffic lights)
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(EchoTheme.heroGradient)
                        .frame(width: 34, height: 34)
                        .shadow(color: DesignTokens.Colors.indigo.opacity(0.24), radius: 6, y: 2)
                    Image(systemName: "waveform")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text("Echooooo")
                        .font(.system(size: 16.5, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                    Text(Self.sidebarVersionBadge)
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .tracking(0.4)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(Self.sidebarVersionTooltip)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 38)
            .padding(.bottom, 18)

            // Custom Tactile Navigation Pills
            VStack(spacing: 4) {
                ForEach(MainTab.allCases) { tab in
                    sidebarNavButton(tab)
                }
            }
            .padding(.horizontal, 12)

            Spacer(minLength: 16)

            // Floating Mini Capsule HUD Toggle Pill
            floatingHUDTogglePill
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

            // Live Studio Pulse Dock
            studioPulseDock
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
        }
    }

    private var floatingHUDTogglePill: some View {
        Button {
            appState.toggleFloatingHUD()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: appState.isFloatingHUDVisible ? "pip.exit" : "pip.enter")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(appState.isFloatingHUDVisible ? DesignTokens.Colors.accent : .secondary)

                Text("桌面悬浮胶囊")
                    .font(.system(size: 12, weight: appState.isFloatingHUDVisible ? .semibold : .medium))
                    .foregroundStyle(appState.isFloatingHUDVisible ? .primary : .secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if appState.isFloatingHUDVisible {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(DesignTokens.Colors.accent)
                            .frame(width: 5.5, height: 5.5)
                        Text("已开启")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(DesignTokens.Colors.accent)
                    }
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(DesignTokens.Colors.accent.opacity(0.12))
                    .clipShape(Capsule())
                } else if appState.globalHotkeysEnabled {
                    Text(appState.shortcutLabel(for: .toggleFloatingHUD))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(DesignTokens.Colors.subtleSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground)
                    .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 5, y: 1.5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        appState.isFloatingHUDVisible
                            ? DesignTokens.Colors.accent.opacity(0.32)
                            : DesignTokens.Colors.hairlineBorder,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("切换全局置顶的桌面悬浮小组件 (\(appState.shortcutLabel(for: .toggleFloatingHUD)))")
    }

    private func sidebarNavButton(_ tab: MainTab) -> some View {
        let isSelected = appState.selectedTab == tab
        let isHovered = hoveredTab == tab

        return Button {
            if reduceMotion {
                appState.selectedTab = tab
            } else {
                withAnimation(MotionTokens.tabSpring) {
                    appState.selectedTab = tab
                }
            }
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            isSelected
                                ? DesignTokens.Colors.accent.opacity(0.14)
                                : Color.clear
                        )
                        .frame(width: 26, height: 26)
                    Image(systemName: tab.icon)
                        .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? DesignTokens.Colors.accent : .secondary)
                }

                Text(tab.rawValue)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)

                Spacer(minLength: 4)

                if tab == .records && !appState.workbenchTasks.isEmpty {
                    Text("\(appState.workbenchTasks.count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isSelected ? DesignTokens.Colors.accent : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            isSelected
                                ? DesignTokens.Colors.accent.opacity(0.12)
                                : Color.primary.opacity(0.06)
                        )
                        .clipShape(Capsule())
                } else if tab == .devices {
                    let serialCount = discovery.detectedSerialDevices.count
                    let onlineCount = appState.devicesOnlineCount
                    let usbVolCount = discovery.detectedUSBVolumes.count
                    let watchActive = (appState.watchFolderStatus?.enabled == true && !(appState.watchFolderStatus?.folders.isEmpty ?? true)) ? 1 : 0
                    let totalActive = max(serialCount, onlineCount) + usbVolCount + watchActive
                    if totalActive > 0 {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(DesignTokens.Colors.accent)
                                .frame(width: 5, height: 5)
                            Text("\(totalActive)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(DesignTokens.Colors.accent)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DesignTokens.Colors.accent.opacity(0.12))
                        .clipShape(Capsule())
                    }
                } else if tab == .settings && updateManager.shouldShowChromeBadge {
                    Circle()
                        .fill(DesignTokens.Colors.accent)
                        .frame(width: 7, height: 7)
                        .help(updateManager.chromeBadgeTitle)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DesignTokens.Colors.cardBackground)
                        .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 6, y: 1.5)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
                        )
                        .matchedGeometryEffect(id: "sidebarActiveTab", in: sidebarNavNamespace)
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DesignTokens.Colors.hoverSurface)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredTab = hovering ? tab : (hoveredTab == tab ? nil : hoveredTab)
        }
        .accessibilityIdentifier("sidebar.\(tab.rawValue)")
    }

    private var studioPulseDock: some View {
        VStack(alignment: .leading, spacing: 10) {
            SidebarAcousticPulseCard(
                appState: appState,
                audioRecorder: appState.audioRecorder,
                todaySpeechSec: todayStats.speechSec,
                activeASRBadgeLabel: activeASRBadgeLabel
            )

            // Expandable Multi-Device & Multi-Source Presence Hub
            SidebarDeviceHubCard(appState: appState, discovery: discovery)
        }
    }

    private var pairingAuthRecoveryBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.trianglebadge.exclamationmark.fill")
                .font(.caption)
                .foregroundStyle(DesignTokens.Colors.coral)
            Text("本地服务已开启配对口令保护，当前客户端令牌校验未通过：")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            SecureField("输入服务端配对口令", text: $pairingTokenInput)
                .textFieldStyle(.roundedBorder)
                .frame(width: 170)
                .controlSize(.small)
                .onSubmit {
                    Task { await appState.applyPairingTokenAndReconnect(pairingTokenInput) }
                }
            Button("验证连接") {
                Task { await appState.applyPairingTokenAndReconnect(pairingTokenInput) }
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.accent)
            .controlSize(.small)
            .disabled(pairingTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if !appState.localPairingToken.isEmpty {
                Button("清空本地口令") {
                    pairingTokenInput = ""
                    Task { await appState.applyPairingTokenAndReconnect("") }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(DesignTokens.Colors.coral.opacity(0.11))
        .overlay(alignment: .bottom) {
            Divider()
        }
        .onAppear {
            if pairingTokenInput.isEmpty {
                pairingTokenInput = appState.localPairingToken
            }
        }
    }

    // MARK: - Banners & Overlays

    private func usbHardwareReadyBar(_ devices: [DetectedSerialHardware]) -> some View {
        let primary = devices[0]
        let isMulti = devices.count > 1
        let anyNeedsWifi = devices.contains { $0.probedInfo?.hasWifi == false }

        return HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(DesignTokens.Colors.accent.opacity(0.16))
                    .frame(width: 24, height: 24)
                Image(systemName: "cable.connector.horizontal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.accent)
            }
            Text(
                isMulti
                    ? "已识别 \(devices.count) 台 USB 随身硬件（\(primary.displayName) 等）"
                    : (anyNeedsWifi
                        ? "已识别 \(primary.displayName)（USB 已连 · 等待无感配网）"
                        : "已检测到 \(primary.displayName)（USB 已连）")
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            if !isMulti, let fw = primary.probedInfo?.firmware, !fw.isEmpty {
                Text("v\(fw)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(DesignTokens.Colors.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(DesignTokens.Colors.accent.opacity(0.12))
                    .clipShape(Capsule())
            }
            Spacer()
            if isMulti {
                Menu {
                    ForEach(devices) { dev in
                        Button {
                            discovery.openProvisionSheet(for: dev)
                        } label: {
                            let status = (dev.probedInfo?.hasWifi == false) ? "待配网" : "重新配网"
                            Text("\(dev.displayName) (\(status))")
                        }
                    }
                } label: {
                    Label("选择设备配对", systemImage: "bolt.fill")
                        .font(.caption.weight(.semibold))
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            } else {
                Button {
                    discovery.openProvisionSheet(for: primary)
                } label: {
                    Label(anyNeedsWifi ? "一键配对" : "重新配网", systemImage: "bolt.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .background(DesignTokens.Colors.accent.opacity(0.085))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(DesignTokens.Colors.accent.opacity(0.18))
                .frame(height: 1)
        }
    }

    private var backendWarningBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(DesignTokens.Colors.amber)
            Text("本地工作台环境未就绪或服务未运行（\(appState.processManager.runState.detailLabel)）")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer()
            Button("检测与部署环境") {
                appState.showEnvironmentSetupSheet = true
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.accent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)

            Button("重试启动") {
                Task {
                    await appState.processManager.restartBackend()
                    await appState.refreshAll(loadConfig: true)
                    await appState.refreshEnvironmentPreflight()
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(DesignTokens.Colors.amber.opacity(0.12))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch appState.selectedTab {
        case .records:
            WorkbenchView(appState: appState)
        case .devices:
            HardwareEcosystemView(appState: appState)
        case .sync:
            SyncKnowledgeView(appState: appState)
        case .settings:
            SetupSettingsView(appState: appState)
        }
    }

    private var globalAudioDropOverlay: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)

            VStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(DesignTokens.Colors.accent.opacity(0.14))
                        .frame(width: 68, height: 68)
                    Image(systemName: "waveform.badge.plus")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                }

                Text("松开即可导入音频或解析视频链接")
                    .font(.title3.bold())
                    .foregroundStyle(.primary)

                Text("支持音频文件（m4a / mp3 / wav / opus）或浏览器拖入的 B站 / YouTube / 小宇宙 / 网页链接")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(34)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground.opacity(0.96))
                    .shadow(color: DesignTokens.Elevation.toastShadowColor, radius: 18, y: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .foregroundStyle(DesignTokens.Colors.accent)
            )
            .padding(36)
        }
        .allowsHitTesting(false)
    }

    private static var appShortVersion: String {
        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return v.isEmpty ? "1.6.1" : v
    }

    private static var sidebarVersionBadge: String {
        let info = Bundle.main.infoDictionary
        let commit = (info?["EchoGitCommit"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !commit.isEmpty && commit != "unknown" {
            let short = commit.replacingOccurrences(of: "-dirty", with: "*")
            return "v\(appShortVersion) · \(short)"
        }
        return "MEMORY STUDIO · v\(appShortVersion)"
    }

    private static var sidebarVersionTooltip: String {
        let info = Bundle.main.infoDictionary
        let build = (info?["CFBundleVersion"] as? String) ?? "-"
        let commit = (info?["EchoGitCommit"] as? String) ?? "unknown"
        let buildTime = (info?["EchoBuildTime"] as? String) ?? "-"
        let mode = (info?["EchoBuildMode"] as? String) ?? "dev"
        let path = Bundle.main.bundlePath
        return "版本：v\(appShortVersion) (build \(build))\n提交：\(commit)\n构建时间：\(buildTime) (\(mode))\n安装路径：\(path)"
    }

    private func handleGlobalDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        if !fileProviders.isEmpty {
            Task { @MainActor in
                var fileURLs: [URL] = []
                var webStrings: [String] = []
                for provider in fileProviders {
                    if let url = await Self.extractDroppedFileURL(from: provider) {
                        if url.isFileURL {
                            fileURLs.append(url)
                        } else {
                            webStrings.append(url.absoluteString)
                        }
                    }
                }
                if !fileURLs.isEmpty {
                    await appState.uploadDroppedAudioFiles(fileURLs)
                } else if let firstWeb = webStrings.first {
                    _ = await appState.submitClip(url: firstWeb, note: "")
                }
            }
            return true
        }

        let urlOrTextProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.url.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        }
        guard !urlOrTextProviders.isEmpty else { return false }

        Task { @MainActor in
            for provider in urlOrTextProviders {
                if let droppedText = await Self.extractDroppedWebText(from: provider),
                   ShareTextExtractor.extract(from: droppedText) != nil {
                    _ = await appState.submitClip(url: droppedText, note: "")
                    return
                }
            }
        }
        return true
    }

    private static func extractDroppedFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                if let data,
                   let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let url = URL(string: str) {
                    continuation.resume(returning: url)
                    return
                }
                continuation.resume(returning: nil)
            }
        }
    }

    private static func extractDroppedWebText(from provider: NSItemProvider) async -> String? {
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let urlText: String? = await withCheckedContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.url.identifier) { data, _ in
                    if let data,
                       let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !str.isEmpty {
                        continuation.resume(returning: str)
                        return
                    }
                    continuation.resume(returning: nil)
                }
            }
            if let urlText { return urlText }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            return await withCheckedContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.plainText.identifier) { data, _ in
                    if let data,
                       let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !str.isEmpty {
                        continuation.resume(returning: str)
                        return
                    }
                    continuation.resume(returning: nil)
                }
            }
        }
        return nil
    }

    private func uploadingToast(_ message: String) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            ProgressView()
                .controlSize(.small)
            Text(message)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, 9)
        .background(.regularMaterial)
        .clipShape(Capsule(style: .continuous))
        .shadow(
            color: DesignTokens.Elevation.toastShadowColor,
            radius: DesignTokens.Elevation.toastShadowRadius,
            y: DesignTokens.Elevation.toastShadowY
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(DesignTokens.Colors.accent.opacity(0.28), lineWidth: DesignTokens.Layout.hairline)
        )
    }

    private func bannerToast(_ banner: BannerNotice) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(banner.isError ? DesignTokens.Colors.coral : DesignTokens.Colors.accent)
            Text(banner.message)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Button {
                appState.banner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, 9)
        .background(.regularMaterial)
        .clipShape(Capsule(style: .continuous))
        .shadow(
            color: DesignTokens.Elevation.toastShadowColor,
            radius: DesignTokens.Elevation.toastShadowRadius,
            y: DesignTokens.Elevation.toastShadowY
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    banner.isError ? DesignTokens.Colors.coral.opacity(0.32) : DesignTokens.Colors.accent.opacity(0.28),
                    lineWidth: DesignTokens.Layout.hairline
                )
        )
    }
}
