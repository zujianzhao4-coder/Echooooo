import SwiftUI
import UniformTypeIdentifiers

struct MainWindowView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var discovery: HardwareDiscoveryService
    @ObservedObject private var audioRecorder: MacAudioRecorder
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false
    @State private var hoveredTab: MainTab? = nil

    init(appState: AppState) {
        self.appState = appState
        _discovery = ObservedObject(wrappedValue: appState.hardwareDiscovery)
        _audioRecorder = ObservedObject(wrappedValue: appState.audioRecorder)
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

                    if let usbDevice = discovery.detectedSerialDevices.first {
                        usbHardwareReadyBar(usbDevice)
                    }

                    detailContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(DesignTokens.Colors.windowBackground)

                if isDropTargeted {
                    globalAudioDropOverlay
                }

                if appState.isUploadingAudioFile || appState.isUploadingRecording || appState.banner != nil {
                    VStack(alignment: .trailing, spacing: 8) {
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
            .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.85), value: appState.isUploadingAudioFile)
            .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.85), value: appState.isUploadingRecording)
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleGlobalAudioDrop(providers)
            }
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
        .sheet(isPresented: $appState.showOnboardingSheet) {
            OnboardingSheet(appState: appState)
        }
        .sheet(item: $discovery.autoPromptDevice) { device in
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
                    Text("LOCAL MEMORY STUDIO")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .tracking(0.6)
                        .foregroundStyle(.secondary)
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

            // Live Studio Pulse Dock
            studioPulseDock
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
        }
    }

    private func sidebarNavButton(_ tab: MainTab) -> some View {
        let isSelected = appState.selectedTab == tab
        let isHovered = hoveredTab == tab

        return Button {
            if reduceMotion {
                appState.selectedTab = tab
            } else {
                withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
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
                    let usbCount = discovery.detectedSerialDevices.count
                    let onlineCount = appState.devicesOnlineCount
                    if usbCount > 0 || onlineCount > 0 {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(DesignTokens.Colors.accent)
                                .frame(width: 5, height: 5)
                            Text("\(max(usbCount, onlineCount))")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(DesignTokens.Colors.accent)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DesignTokens.Colors.accent.opacity(0.12))
                        .clipShape(Capsule())
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        isSelected
                            ? DesignTokens.Colors.cardBackground
                            : (isHovered ? DesignTokens.Colors.hoverSurface : Color.clear)
                    )
                    .shadow(
                        color: isSelected ? DesignTokens.Elevation.cardShadowColor : Color.clear,
                        radius: isSelected ? 6 : 0,
                        y: isSelected ? 1.5 : 0
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? DesignTokens.Colors.hairlineBorder : Color.clear,
                        lineWidth: 1
                    )
            )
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
            // Today's Acoustic Rhythm Mini-Card
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    Text(audioRecorder.isRecording ? "正在收录声纹" : "今日声纹")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(audioRecorder.isRecording ? DesignTokens.Colors.coral : .secondary)
                    Spacer()
                    Text(
                        audioRecorder.isRecording
                            ? EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds)
                            : EchoTheme.formatDurationMMSS(todayStats.speechSec)
                    )
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(audioRecorder.isRecording ? DesignTokens.Colors.coral : .primary)
                }

                StudioAcousticCrest(
                    isRecording: audioRecorder.isRecording,
                    level: audioRecorder.currentLevel,
                    activityCount: appState.workbenchTasks.count
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)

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
                }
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
                        audioRecorder.isRecording
                            ? DesignTokens.Colors.coral.opacity(0.35)
                            : DesignTokens.Colors.hairlineBorder,
                        lineWidth: 1
                    )
            )

            // Quick Hardware Presence Chip
            if let usb = discovery.detectedSerialDevices.first {
                Button {
                    discovery.openProvisionSheet(for: usb)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "bolt.horizontal.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(DesignTokens.Colors.accent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(usb.displayName)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(usb.probedInfo?.hasWifi == false ? "点击一键配对 Wi-Fi" : "USB 已连接")
                                .font(.system(size: 10))
                                .foregroundStyle(DesignTokens.Colors.accent)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(DesignTokens.Colors.accent.opacity(0.09))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(DesignTokens.Colors.accent.opacity(0.24), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    appState.selectedTab = .devices
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Text(appState.devicesOnlineCount > 0 ? "\(appState.devicesOnlineCount) 台随身硬件在线" : "连接随身硬件 / Plaud")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Banners & Overlays

    private func usbHardwareReadyBar(_ device: DetectedSerialHardware) -> some View {
        let needsWifi = (device.probedInfo?.hasWifi == false)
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
                needsWifi
                    ? "已识别 \(device.displayName)（USB 已连 · 等待无感配网）"
                    : "已检测到 \(device.displayName)（USB 已连）"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            if let fw = device.probedInfo?.firmware, !fw.isEmpty {
                Text("v\(fw)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(DesignTokens.Colors.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(DesignTokens.Colors.accent.opacity(0.12))
                    .clipShape(Capsule())
            }
            Spacer()
            Button {
                discovery.openProvisionSheet(for: device)
            } label: {
                Label(needsWifi ? "一键配对" : "重新配网", systemImage: "bolt.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.accent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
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
            Text("本地转录服务暂未运行，请点击右侧按钮尝试恢复")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
            Spacer()
            Button("修复") {
                Task {
                    await appState.processManager.restartBackend()
                    await appState.refreshAll(loadConfig: true)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.amber)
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

                Text("松开即可导入音频并自动转写")
                    .font(.title3.bold())
                    .foregroundStyle(.primary)

                Text("支持 m4a · mp3 · wav · opus · ogg · aac · flac")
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

    private func handleGlobalAudioDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !fileProviders.isEmpty else { return false }

        Task { @MainActor in
            var urls: [URL] = []
            for provider in fileProviders {
                if let url = await Self.extractDroppedFileURL(from: provider) {
                    urls.append(url)
                }
            }
            guard !urls.isEmpty else { return }
            await appState.uploadDroppedAudioFiles(urls)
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
