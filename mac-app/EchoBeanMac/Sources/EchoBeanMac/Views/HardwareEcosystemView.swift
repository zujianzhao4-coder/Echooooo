import AppKit
import SwiftUI

private enum QuickConnectModal: String, Identifiable {
    case iphone
    case appleWatch
    case appleVoiceMemos
    case usbRecorder
    case folderOrPlaud

    var id: String { rawValue }
}

struct HardwareEcosystemView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var discovery: HardwareDiscoveryService
    @ObservedObject private var bonjour: BonjourMonitor
    @ObservedObject private var passportBLE: PassportBLEMacManager

    @State private var showDeveloperDrawer = false
    @State private var showSerialProvisionSheet = false
    @State private var showBLEWirelessConfigSheet = false
    @State private var selectedSerialPortForSheet: String? = nil
    @State private var activeQuickModal: QuickConnectModal? = nil
    @State private var plaudClientIdInput: String = ""
    @State private var plaudAPIKeyInput: String = ""
    @State private var plaudAPIBaseInput: String = "https://platform.plaud.cn/api"
    @State private var showPlaudSDKConfig: Bool = false
    @State private var showPlaudCLIBridge: Bool = false
    @State private var expandConnectedDevices: Bool = true
    @AppStorage("echobean.pairingRouteMode") private var pairingRouteModeRaw: String = PairingQRRouteMode.lan.rawValue
    @AppStorage("echobean.customRemoteHost") private var customRemoteHost: String = ""

    private var pairingRouteModeBinding: Binding<PairingQRRouteMode> {
        Binding(
            get: { PairingQRRouteMode(rawValue: pairingRouteModeRaw) ?? .lan },
            set: { pairingRouteModeRaw = $0.rawValue }
        )
    }

    private var activePairingRouteMode: PairingQRRouteMode {
        PairingQRRouteMode(rawValue: pairingRouteModeRaw) ?? .lan
    }

    init(appState: AppState) {
        self.appState = appState
        _discovery = ObservedObject(wrappedValue: appState.hardwareDiscovery)
        _bonjour = ObservedObject(wrappedValue: appState.bonjourMonitor)
        _passportBLE = ObservedObject(wrappedValue: appState.passportBLE)
    }

    private var externalDevices: [HardwareDeviceItem] {
        appState.externalDevices
    }

    private var watchStatus: WatchFolderStatus {
        if let status = appState.watchFolderStatus {
            return status
        }
        return WatchFolderStatus(
            ok: true,
            enabled: appState.config.watchFolderEnabled ?? appState.health?.watchFolderEnabled ?? false,
            running: false,
            folders: appState.config.watchFolders ?? appState.health?.watchFolders ?? [],
            pollSec: appState.config.watchFolderPollSec ?? appState.health?.watchFolderPollSec ?? 10,
            processedCount: 0,
            lastScanAt: nil,
            lastError: "",
            recentFiles: []
        )
    }

    private var hasAnyConnectedItem: Bool {
        !externalDevices.isEmpty || !watchStatus.folders.isEmpty
    }

    private var hasPluggedInHardware: Bool {
        !discovery.detectedSerialDevices.isEmpty || !discovery.detectedUSBVolumes.isEmpty || passportBLE.isPassportConnected
    }

    private var obsidianFolderDisplay: String {
        let raw = appState.health?.obsidianDir.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let path = raw.isEmpty ? appState.config.obsidianVaultDir : raw
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? "Obsidian" : last
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerBar
                autoSyncPipelineStrip

                if hasPluggedInHardware {
                    livePlugAndPlaySection
                }

                if hasAnyConnectedItem {
                    connectedDevicesListSection
                }

                quickConnectGridSection
                dragDropFooterHint
            }
            .padding(24)
            .frame(maxWidth: 920, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Colors.windowBackground)
        .onAppear {
            Task { await appState.refreshHardwareEcosystem() }
        }
        .sheet(isPresented: $showDeveloperDrawer) {
            DeveloperHardwareDrawerSheet(appState: appState)
        }
        .sheet(isPresented: $showSerialProvisionSheet) {
            SerialProvisioningSheet(
                appState: appState,
                discovery: discovery,
                initialPortPath: selectedSerialPortForSheet
            )
        }
        .sheet(isPresented: $showBLEWirelessConfigSheet) {
            PassportBLEWirelessConfigSheet(
                appState: appState,
                discovery: discovery,
                passportBLE: passportBLE
            )
        }
        .sheet(item: $activeQuickModal) { modal in
            switch modal {
            case .iphone:
                iphonePairingSheet
            case .appleWatch:
                appleWatchCompanionSheet
            case .appleVoiceMemos:
                AppleVoiceMemosSheet(appState: appState) {
                    activeQuickModal = nil
                }
            case .usbRecorder:
                usbRecorderQuickSheet
            case .folderOrPlaud:
                PlaudIntegrationSheet(
                    appState: appState,
                    discovery: discovery,
                    passportBLE: passportBLE
                ) {
                    activeQuickModal = nil
                }
            }
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text("录音设备")
                        .font(.title2.bold())
                    if appState.devicesOnlineCount > 0 {
                        StatusPill(
                            text: "\(appState.devicesOnlineCount) 台在线",
                            color: .green,
                            icon: "dot.radiowaves.left.and.right"
                        )
                    }
                }
                Text("首次配对后无需连线 · 回家连接同一 Wi-Fi 自动回传转写、总结并同步到 Obsidian")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            Button {
                Task { await appState.refreshHardwareEcosystem() }
            } label: {
                if appState.isRefreshingHardware || discovery.isScanningUSB {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .frame(minWidth: 32, minHeight: 32)
            .disabled(appState.isRefreshingHardware)
            .help("刷新设备与插线状态")

            Button {
                showDeveloperDrawer = true
            } label: {
                Label("开发者工具", systemImage: "wrench.and.screwdriver")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
            .help("Bonjour 自动发现、固件配置导出、全链路自检与实时日志")

            Button {
                if let firstSerial = discovery.detectedSerialDevices.first {
                    selectedSerialPortForSheet = firstSerial.devicePath
                    showSerialProvisionSheet = true
                } else if !discovery.detectedUSBVolumes.isEmpty {
                    activeQuickModal = .usbRecorder
                } else {
                    activeQuickModal = .iphone
                }
            } label: {
                Label("配对新设备", systemImage: "plus")
                    .lineLimit(1)
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.accent)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    // MARK: - Section 1: Auto-Sync Pipeline Strip

    private var autoSyncPipelineStrip: some View {
        let lanReady = bonjour.isBroadcasting || appState.health != nil
        let asrReady = appState.health?.asrReady ?? false
        let summaryRunning = appState.health?.autoSummarizeStatus?.running ?? false
        let pendingCount = appState.health?.autoSummarizeStatus?.pendingDates.count ?? 0

        return EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                    Text("无感归家同步链路")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("设备回到同一 Wi-Fi 后自动按序执行")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                HStack(spacing: 8) {
                    pipelineStageTile(
                        icon: "wifi",
                        title: "局域网自动发现",
                        subtitle: lanReady ? "Bonjour 监听中" : "等待服务就绪",
                        tint: lanReady ? .green : .orange,
                        isActive: lanReady,
                        action: { activeQuickModal = .iphone }
                    )

                    pipelineArrow

                    pipelineStageTile(
                        icon: "waveform",
                        title: "自动转文字",
                        subtitle: asrReady ? "引擎已就绪" : "点击检查引擎",
                        tint: asrReady ? .green : .orange,
                        isActive: asrReady,
                        action: {
                            if !asrReady {
                                appState.selectedTab = .settings
                            }
                        }
                    )

                    pipelineArrow

                    pipelineAutoSummaryTile(
                        isEnabled: appState.autoSummarizeEnabled,
                        isRunning: summaryRunning,
                        pendingCount: pendingCount,
                        debounceSec: appState.autoSummarizeDebounceSec
                    )

                    pipelineArrow

                    pipelineStageTile(
                        icon: "books.vertical.fill",
                        title: "Obsidian 同步",
                        subtitle: appState.obsidianEnabled ? obsidianFolderDisplay : "未开启同步",
                        tint: appState.obsidianEnabled ? DesignTokens.Colors.accent : .secondary,
                        isActive: appState.obsidianEnabled,
                        action: { appState.selectedTab = .sync }
                    )
                }
            }
        }
    }

    private var pipelineArrow: some View {
        PipelineFlowPulseConnector(
            isActive: bonjour.isBroadcasting || (appState.health?.asrReady == true),
            color: DesignTokens.Colors.accent
        )
    }

    private func pipelineStageTile(
        icon: String,
        title: String,
        subtitle: String,
        tint: Color,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.13))
                        .frame(width: 30, height: 30)
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tint)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Circle()
                            .fill(isActive ? tint : Color.secondary.opacity(0.4))
                            .frame(width: 6, height: 6)
                    }
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.Colors.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
            )
        }
        .buttonStyle(.plain)
    }

    private func pipelineAutoSummaryTile(
        isEnabled: Bool,
        isRunning: Bool,
        pendingCount: Int,
        debounceSec: Int
    ) -> some View {
        let tint: Color = isRunning ? .purple : (isEnabled ? EchoTheme.tealAccent : .secondary)
        let subtitle: String = {
            if isRunning { return "正在总结写入..." }
            if pendingCount > 0 { return "即将自动总结..." }
            return isEnabled ? "静默 \(debounceSec)s 自动总结" : "点击开启自动总结"
        }()

        return Button {
            Task { await appState.toggleAutoSummarize(!isEnabled) }
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.14))
                        .frame(width: 30, height: 30)
                    if isRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(tint)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text("自动 AI 总结")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Circle()
                            .fill(isEnabled ? tint : Color.secondary.opacity(0.4))
                            .frame(width: 6, height: 6)
                    }
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isEnabled ? tint.opacity(0.06) : DesignTokens.Colors.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isEnabled ? tint.opacity(0.28) : DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
            )
        }
        .buttonStyle(.plain)
        .help("点击开关：开启后，设备同步完录音会自动生成 AI 总结并同步到 Obsidian")
    }

    // MARK: - Section 2: Live Plug-and-Play Detected Hardware

    private var livePlugAndPlaySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "cable.connector")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EchoTheme.tealAccent)
                Text("已检测到连线设备（插线即认）")
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }

            ForEach(discovery.detectedSerialDevices) { serial in
                detectedSerialCard(serial)
            }

            if passportBLE.isPassportConnected {
                detectedBLEPassportCard
            }

            ForEach(discovery.detectedUSBVolumes) { volume in
                detectedUSBVolumeCard(volume)
            }
        }
    }

    private var detectedBLEPassportCard: some View {
        let batPct = passportBLE.telemetry?.batteryPercent
        let offlinePending = passportBLE.telemetry?.offlinePendingCount ?? 0
        return HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(DesignTokens.Colors.indigo.opacity(0.14))
                    .frame(width: 44, height: 44)
                Image(systemName: "wave.3.right.circle.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.indigo)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(passportBLE.peripheralName.isEmpty ? "Echooooo-Passport" : passportBLE.peripheralName)
                        .font(.headline)
                    StatusPill(text: "Mac 蓝牙直连", color: DesignTokens.Colors.indigo)
                    if let batPct {
                        StatusPill(text: "电量 \(batPct)%", color: batPct <= 20 ? .orange : .green)
                    }
                    if offlinePending > 0 {
                        StatusPill(text: "待传 \(offlinePending) 段", color: DesignTokens.Colors.amber)
                    }
                }

                Text(passportBLE.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if offlinePending > 0 {
                    Button {
                        passportBLE.triggerOfflineDrain()
                    } label: {
                        Label("拉取离线", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.indigo)
                }

                Button {
                    if passportBLE.isDeviceRecording {
                        passportBLE.stopRecording()
                    } else {
                        passportBLE.startRecording()
                    }
                } label: {
                    Label(passportBLE.isDeviceRecording ? "停止" : "蓝牙录音", systemImage: passportBLE.isDeviceRecording ? "stop.fill" : "mic.fill")
                }
                .buttonStyle(.bordered)

                Button {
                    showBLEWirelessConfigSheet = true
                } label: {
                    Label("蓝牙配网 / 切 Wi-Fi", systemImage: "wifi")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(14)
        .background(DesignTokens.Colors.indigo.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.indigo.opacity(0.28), lineWidth: 1)
        )
    }

    private func detectedSerialCard(_ serial: DetectedSerialHardware) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(DesignTokens.Colors.accent.opacity(0.14))
                    .frame(width: 44, height: 44)
                Image(systemName: "cpu.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.accent)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(serial.displayName)
                        .font(.headline)
                    StatusPill(text: serial.chipHint, color: EchoTheme.tealAccent)
                    StatusPill(text: "USB 已接入", color: .green)
                }

                Text("一键写入当前 Wi-Fi 与自动发现配置，完成后拔掉数据线即可永久无线回传（\(serial.portName)）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                selectedSerialPortForSheet = serial.devicePath
                showSerialProvisionSheet = true
            } label: {
                Label("一键无线配对", systemImage: "bolt.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.accent)
            .controlSize(.regular)
        }
        .padding(14)
        .background(DesignTokens.Colors.accent.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.accent.opacity(0.28), lineWidth: 1)
        )
    }

    private func detectedUSBVolumeCard(_ volume: DetectedUSBRecorderVolume) -> some View {
        let isBound = watchStatus.folders.contains(volume.volumePath)

        return HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(EchoTheme.tealAccent.opacity(0.14))
                    .frame(width: 44, height: 44)
                Image(systemName: "externaldrive.fill.badge.checkmark")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(EchoTheme.tealAccent)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(volume.volumeName)
                        .font(.headline)
                    StatusPill(
                        text: volume.audioCount > 0 ? "发现 \(volume.audioCount) 条录音" : "USB 录音设备",
                        color: volume.audioCount > 0 ? .green : EchoTheme.tealAccent
                    )
                    if isBound {
                        StatusPill(text: "已设为插线自动同步", color: DesignTokens.Colors.accent)
                    }
                }

                Text(
                    volume.audioCount > 0
                        ? "共 \(volume.formattedSize) · 导入时自动去重并转写同步到 Obsidian"
                        : "已识别外接存储路径 \(volume.volumePath)，可绑定为插线自动同步目录"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if volume.audioCount > 0 {
                    Button {
                        Task { await appState.importUSBVolume(volume) }
                    } label: {
                        Label("一键导入", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.tealAccent)
                    .controlSize(.regular)
                    .disabled(appState.isUploadingAudioFile)
                }

                if !isBound {
                    Button("设为自动同步") {
                        Task { await appState.bindUSBVolumeForAutoSync(volume) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(appState.isUpdatingWatchFolder)
                }

                Button {
                    appState.ejectUSBVolume(volume)
                } label: {
                    Image(systemName: "eject.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("安全弹出设备")
            }
        }
        .padding(14)
        .background(EchoTheme.tealAccent.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(EchoTheme.tealAccent.opacity(0.28), lineWidth: 1)
        )
    }

    // MARK: - Section 3: Connected Devices & Synced Folders

    private var connectedDevicesListSection: some View {
        let totalCount = externalDevices.count + watchStatus.folders.count
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                    expandConnectedDevices.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text("已配对设备与自动同步目录（\(totalCount)）")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Label(expandConnectedDevices ? "收起" : "展开全部", systemImage: expandConnectedDevices ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expandConnectedDevices {
                VStack(spacing: 10) {
                    ForEach(externalDevices) { device in
                        deviceRowCard(device)
                    }
                    ForEach(watchStatus.folders, id: \.self) { folder in
                        watchFolderRowCard(folder)
                    }
                }
            }
        }
    }

    private func deviceRowCard(_ device: HardwareDeviceItem) -> some View {
        EchoCard {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill((device.online ? DesignTokens.Colors.accent : Color.secondary).opacity(0.11))
                        .frame(width: 42, height: 42)
                    Image(systemName: device.vendorIcon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(device.online ? DesignTokens.Colors.accent : .secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(device.displayDeviceName)
                            .font(.headline)
                        Text(device.vendorDisplayName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        if !device.transport.isEmpty {
                            StatusPill(
                                text: friendlyTransportLabel(device.transport),
                                color: .secondary
                            )
                        }
                    }

                    HStack(spacing: 12) {
                        Text("已导入 \(device.chunksIngested) 段")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("最近同步 \(device.displaySyncTime)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if let pct = device.batteryPct {
                    HStack(spacing: 4) {
                        Image(systemName: device.batteryIconName)
                            .foregroundStyle(pct <= 20 ? .orange : .green)
                        Text("\(pct)%")
                            .font(.caption.weight(.medium).monospacedDigit())
                    }
                }

                StatusPill(
                    text: device.online ? "同局域网在线" : "离线（回家自动重连）",
                    color: device.online ? .green : .secondary
                )
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func watchFolderRowCard(_ folder: String) -> some View {
        EchoCard {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.orange.opacity(0.11))
                        .frame(width: 42, height: 42)
                    Image(systemName: "folder.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.orange)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(EchoTheme.friendlyPathDisplay(folder))
                            .font(.headline)
                            .lineLimit(1)
                        StatusPill(
                            text: watchStatus.enabled ? "自动导入中" : "已暂停",
                            color: watchStatus.enabled ? .green : .secondary
                        )
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    Text("新放入或同步到该目录的音频将自动转文字、总结并写入 Obsidian")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 8) {
                    Button {
                        Task { await appState.scanWatchFoldersNow() }
                    } label: {
                        if appState.isScanningWatchFolder {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("立即扫描")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isScanningWatchFolder)

                    Button {
                        appState.openInFinder(folder)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("在访达中打开")

                    Button(role: .destructive) {
                        Task { await appState.removeWatchFolder(folder) }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("移除此文件夹")
                }
            }
        }
    }

    // MARK: - Section 4: Ergonomic 2x2 Quick-Connect Grid

    private var quickConnectGridSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(hasAnyConnectedItem ? "添加更多接入方式" : "选择你的录音设备（一次配对，回家自动同步）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 14),
                    GridItem(.flexible(), spacing: 14)
                ],
                spacing: 14
            ) {
                QuickConnectDeviceCard(
                    icon: "iphone.gen3",
                    asset: .deviceAppleWatchIphone,
                    tint: DesignTokens.Colors.accent,
                    badge: bonjour.isBroadcasting ? "同 Wi-Fi 自动发现" : "扫码即配对",
                    title: "iPhone 随身录 & 蓝牙中继",
                    subtitle: "扫码配对 1 次，出门独立录音或通过蓝牙直收 AI Passport 长时音频，回家自动写入 Obsidian。"
                ) {
                    activeQuickModal = .iphone
                }

                QuickConnectDeviceCard(
                    icon: "waveform",
                    asset: .deviceAppleVoiceMemos,
                    tint: DesignTokens.Colors.coral,
                    badge: appState.voiceMemosStatus?.enabled == true ? "iCloud 自动增量中" : "免上架直连",
                    title: "Apple 语音备忘录（iPhone / Watch）",
                    subtitle: "手机和手表不用上架 App Store，直接用系统「语音备忘录」录音即可无损汇总进 Echooooo。"
                ) {
                    activeQuickModal = .appleVoiceMemos
                }

                QuickConnectDeviceCard(
                    icon: "applewatch.radiowaves.left.and.right",
                    asset: nil,
                    tint: DesignTokens.Colors.indigo,
                    badge: "watchOS 10+ 原生端",
                    title: "Apple Watch 抬腕录",
                    subtitle: "不掏手机抬腕按大圆钮即录、震动标重点（★），也可搭配上方系统语音备忘录免上架同步。"
                ) {
                    activeQuickModal = .appleWatch
                }

                QuickConnectDeviceCard(
                    icon: "waveform.and.mic",
                    asset: .deviceAiPassport,
                    tint: Color(red: 0.48, green: 0.34, blue: 0.78),
                    badge: discovery.detectedSerialDevices.isEmpty ? "支持多台 ESP32" : "USB 已连 \(discovery.detectedSerialDevices.count) 台",
                    title: "AI Passport / 多台 ESP32",
                    subtitle: "支持同时接入多台工牌与 ¥18 DIY ESP32；支持主/备双 Wi-Fi、5MB 离线仓与外出蓝牙直传 iPhone。"
                ) {
                    selectedSerialPortForSheet = discovery.detectedSerialDevices.first?.devicePath
                    showSerialProvisionSheet = true
                }

                QuickConnectDeviceCard(
                    icon: "creditcard.fill",
                    asset: .devicePlaudNote,
                    tint: DesignTokens.Colors.amber,
                    badge: appState.plaudOAuthStatus?.connected == true
                        ? "Plaud 官方已连"
                        : (watchStatus.folders.isEmpty ? "支持官方账号直连" : "已监听 \(watchStatus.folders.count) 个目录"),
                    title: "Plaud 录音卡 / 官方直连",
                    subtitle: "一键登录 Plaud 官方账号同步录音与文稿，或启用蓝牙扫描与导出目录零门槛导入。"
                ) {
                    discovery.scanSuggestedExportFolders()
                    activeQuickModal = .folderOrPlaud
                }

                QuickConnectDeviceCard(
                    icon: "cable.connector",
                    asset: .deviceUsbRecorder,
                    tint: EchoTheme.tealAccent,
                    badge: discovery.detectedUSBVolumes.isEmpty ? "插线自动识别" : "已发现 \(discovery.detectedUSBVolumes.count) 台",
                    title: "USB 录音笔 / SD 卡",
                    subtitle: "直插索尼、讯飞、飞利浦等录音笔或存储卡，自动识别新音频、去重导入并支持安全弹出。"
                ) {
                    Task { await discovery.scanMountedUSBVolumes() }
                    activeQuickModal = .usbRecorder
                }

                QuickConnectDeviceCard(
                    icon: "bolt.shield.fill",
                    asset: nil,
                    tint: .secondary,
                    badge: "Chrome 一键刷机",
                    title: "固件刷机 & 开发者 SDK",
                    subtitle: "打开 ESP Web Tools 网页刷机、查看 Bonjour/WebSocket 协议、导出固件配置与实时硬件日志。"
                ) {
                    showDeveloperDrawer = true
                }
            }
        }
    }

    private var dragDropFooterHint: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("也可以随时将任意录音文件（m4a / mp3 / wav / opus）直接拖入窗口，立即转文字并写入 Obsidian。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("选择本地音频...") {
                Task { await appState.pickAndUploadAudioFiles() }
            }
            .buttonStyle(.link)
            .font(.caption)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(DesignTokens.Colors.subtleSurface)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous))
    }

    // MARK: - Quick Modal 1: iPhone QR Pairing Sheet

    private var iphonePairingSheet: some View {
        let qrPayload = PairingQRHelper.resolve(
            mode: activePairingRouteMode,
            health: appState.health,
            fallbackPort: appState.processManager.port,
            token: appState.localPairingToken,
            customRemoteHost: customRemoteHost
        )
        let pairingURL = qrPayload.pairingURL

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("配对 iPhone 随身录", systemImage: "iphone.gen3")
                    .font(.headline)
                Spacer()
                Button("完成") {
                    activeQuickModal = nil
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
                .controlSize(.small)
            }

            Picker("连接网络模式", selection: pairingRouteModeBinding) {
                ForEach(PairingQRRouteMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Divider()

            HStack(alignment: .top, spacing: 20) {
                VStack(spacing: 10) {
                    if !pairingURL.isEmpty, let qrImage = QRCodeRenderer.render(string: pairingURL, size: 176) {
                        Image(nsImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 176, height: 176)
                            .padding(10)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
                            )
                    } else {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(DesignTokens.Colors.subtleSurface)
                            .frame(width: 196, height: 196)
                            .overlay {
                                VStack(spacing: 8) {
                                    if activePairingRouteMode == .remote {
                                        Image(systemName: "globe")
                                            .font(.title2)
                                            .foregroundStyle(.secondary)
                                        Text("暂无 Tailscale / 远程地址")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .multilineTextAlignment(.center)
                                            .padding(.horizontal, 12)
                                    } else {
                                        ProgressView()
                                        Text("正在准备配对码...")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                    }

                    if activePairingRouteMode == .remote {
                        StatusPill(
                            text: qrPayload.isDetectedTailscale
                                ? (qrPayload.isHTTPS ? "Tailscale HTTPS 就绪" : "Tailscale IP 已就绪")
                                : (qrPayload.isCustomRemote ? "已使用自定义远程地址" : "需开启 Tailscale 或填隧道"),
                            color: qrPayload.isDetectedTailscale || qrPayload.isCustomRemote ? .green : .orange,
                            icon: "network"
                        )
                    } else {
                        StatusPill(
                            text: bonjour.isBroadcasting ? "同 Wi-Fi 自动发现已开启" : "扫码即可建立连接",
                            color: bonjour.isBroadcasting ? .green : .blue,
                            icon: "dot.radiowaves.left.and.right"
                        )
                    }

                    if !pairingURL.isEmpty {
                        Button {
                            appState.copyToClipboard(pairingURL, label: activePairingRouteMode == .remote ? "异地配对链接" : "配对链接")
                        } label: {
                            Label("复制配对链接", systemImage: "link")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    if activePairingRouteMode == .remote {
                        quickStepRow(
                            number: "1",
                            title: "开启 Tailscale 或 HTTPS 隧道",
                            detail: qrPayload.isDetectedTailscale
                                ? "已检测到 \(qrPayload.displayEndpoint)，iPhone 与 Mac 同在 Tailscale 网内即可直连。"
                                : "在 Mac 安装并登录 Tailscale（可选运行 tailscale serve --bg \(appState.health?.port ?? appState.processManager.port) 启用 HTTPS）。"
                        )
                        quickStepRow(number: "2", title: "扫描左侧异地配对码", detail: "Echooooo iOS 会自动识别 HTTPS / Tailscale 地址与配对密钥，无需手动拼接端口。")
                        quickStepRow(number: "3", title: "在外也能随时同步回 Mac", detail: "咖啡馆或出差途中录完即传，后台转写并自动写入 Obsidian 每日笔记。")

                        VStack(alignment: .leading, spacing: 4) {
                            Text("可选：自定义远程隧道地址")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                TextField("https://your-mac.ts.net 或 100.x.y.z", text: $customRemoteHost)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                                if !customRemoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Button("清除") { customRemoteHost = "" }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                }
                            }
                        }
                    } else {
                        quickStepRow(number: "1", title: "确保在同一 Wi-Fi 下", detail: "将 iPhone 与这台 Mac 连入同一个无线网络。")
                        quickStepRow(number: "2", title: "扫码配对 1 次即可", detail: "打开 Echooooo iOS 扫描左侧二维码（或直接从「附近设备」点击发现的 Mac）。")
                        quickStepRow(number: "3", title: "出门录，回家自动出笔记", detail: "以后外出离线录音无需连线，回到家同一局域网自动回传、转写、总结并写入 Obsidian。")
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    // MARK: - Quick Modal 1B: Apple Watch Companion Setup Sheet

    private var appleWatchCompanionSheet: some View {
        let watchDevices = externalDevices.filter {
            $0.vendor.lowercased().contains("watch")
                || $0.deviceId.lowercased().contains("watch")
                || $0.displayDeviceName.lowercased().contains("watch")
        }
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(DesignTokens.Colors.indigo.opacity(0.12))
                            .frame(width: 36, height: 36)
                        Image(systemName: "applewatch.radiowaves.left.and.right")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(DesignTokens.Colors.indigo)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple Watch 抬腕随身录")
                            .font(.headline)
                        Text("原生 watchOS 10+ 伴侣端 · 内嵌于 Echooooo iOS 安装包中")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("完成") {
                    activeQuickModal = nil
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
                .controlSize(.small)
            }

            Divider()

            if !watchDevices.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("已检测到 \(watchDevices.count) 台 Apple Watch 同步记录，抬腕录音后将经 iPhone 自动回传。")
                        .font(.caption.weight(.medium))
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 12) {
                quickStepRow(
                    number: "1",
                    title: "安装含手表端的 Echooooo iPhone App（v\(Self.appShortVersion)）",
                    detail: "通过 TestFlight 安装，或使用免费 Apple ID 通过 Xcode 运行一次 iPhone 工程，系统会自动将 EchoBeanWatch 同步安装到已配对的 Apple Watch（注：第三方侧载未签名 IPA 暂不支持自动安装 Watch 伴侣端）。"
                )
                quickStepRow(
                    number: "2",
                    title: "将 iPhone 与这台 Mac 配对一次",
                    detail: "点击下方「打开 iPhone 配对码」，扫码或同 Wi-Fi 自动发现这台 Mac（只需配对一次）。"
                )
                quickStepRow(
                    number: "3",
                    title: "脱离手机抬腕开录 & 震动标重点",
                    detail: "在手表上轻点中央大圆钮开始/停止录音，点击 ★ 标重点带震动反馈；靠近 iPhone 时自动回传，回家后零操作转写进 Obsidian。"
                )
            }
            .padding(14)
            .background(DesignTokens.Colors.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack(spacing: 10) {
                Button {
                    activeQuickModal = .iphone
                } label: {
                    Label("打开 iPhone 配对码", systemImage: "qrcode")
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)

                Button {
                    appState.openURL("https://github.com/zujianzhao4-coder/Echooooo/releases/latest")
                } label: {
                    Label("下载最新版 IPA（含 Watch）", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.bordered)

                Button("改用 Apple 语音备忘录免上架同步") {
                    activeQuickModal = .appleVoiceMemos
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)

                Spacer()
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    // MARK: - Quick Modal 2: USB Recorder Plug-and-Play Sheet

    private var usbRecorderQuickSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("USB 录音笔 / SD 卡即插即导", systemImage: "cable.connector")
                    .font(.headline)
                Spacer()
                Button {
                    Task { await discovery.scanMountedUSBVolumes() }
                } label: {
                    Label("重新检测", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("关闭") {
                    activeQuickModal = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            if discovery.detectedUSBVolumes.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.plus")
                        .font(.system(size: 30))
                        .foregroundStyle(EchoTheme.tealAccent)
                    Text("请直接用数据线插入录音笔或 SD 卡")
                        .font(.headline)
                    Text("插入后 Echooooo 会自动检测盘符中的新录音文件并弹窗提示一键导入（自动跳过已导入文件）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .background(DesignTokens.Colors.subtleSurface)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                VStack(spacing: 10) {
                    ForEach(discovery.detectedUSBVolumes) { volume in
                        detectedUSBVolumeCard(volume)
                    }
                }
            }

            HStack {
                Text("如果录音笔已被挂载到自定义位置，也可以手动指定文件夹：")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task {
                        if await appState.enableAndPickWatchFolder() != nil {
                            activeQuickModal = nil
                        }
                    }
                } label: {
                    Label("手动选择录音目录", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    // MARK: - Quick Modal 3: Plaud SDK, Bridge & Audio Folder Quick-Bind Sheet

    private var folderAndPlaudSheet: some View {
        let bridgeCmd = "python3 scripts/plaud_bridge.py --mode watch --dir ~/Documents/Plaud --server http://127.0.0.1:\(appState.health?.port ?? appState.processManager.port)"
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Plaud 录音卡 / 官方 SDK / 开源桥接", systemImage: "creditcard.fill")
                    .font(.headline)
                Spacer()
                Button("关闭") {
                    activeQuickModal = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("3 种零月费接入路径：日常个人推荐「目录自动监听」，开发者/极客可直连「Plaud 官方 SDK Token」或运行开源 CLI 桥接（兼容 OpenPlod / Omi / 索尼）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    // Path 1: Zero-code Watch Folder
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("方式 1 · 零门槛目录自动监听（推荐个人）")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Button {
                                Task {
                                    if await appState.enableAndPickWatchFolder() != nil {
                                        activeQuickModal = nil
                                    }
                                }
                            } label: {
                                Label("选择自定义目录...", systemImage: "folder.badge.plus")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(DesignTokens.Colors.accent)
                            .controlSize(.small)
                        }

                        if !discovery.suggestedExportFolders.isEmpty {
                            ForEach(discovery.suggestedExportFolders) { item in
                                let alreadyAdded = watchStatus.folders.contains(item.path)
                                HStack(spacing: 10) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(DesignTokens.Colors.amber)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.label)
                                            .font(.subheadline.weight(.medium))
                                        Text(EchoTheme.friendlyPathDisplay(item.path))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if alreadyAdded {
                                        StatusPill(text: "已绑定", color: .green)
                                    } else {
                                        Button("一键绑定") {
                                            Task {
                                                await appState.addWatchFolder(item.path, forceEnable: true)
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                                .padding(10)
                                .background(DesignTokens.Colors.subtleSurface)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        } else {
                            Text("将 Plaud Web/App 或 OpenPlod 本地蓝牙导出的音频放进任意目录并点击右上角「选择自定义目录」，落盘即自动转写并同步 Obsidian。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(DesignTokens.Colors.subtleSurface)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }

                    // Path 2: Official Plaud SDK / Partner API Token
                    ExpandableSectionCard(
                        "方式 2 · Plaud 官方 SDK / Partner API 接入与校验",
                        icon: "key.horizontal.fill",
                        isExpanded: $showPlaudSDKConfig,
                        isNested: true
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("已内置后端 `/api/integrations/plaud/token` OAuth 交换与 iOS 端 `Plaud-AI/plaud-sdk-public`（`PlaudBleSDK`）桥接协议。")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                                GridRow {
                                    Text("Client ID")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 72, alignment: .leading)
                                    TextField("Plaud Partner Client ID", text: $plaudClientIdInput)
                                        .textFieldStyle(.roundedBorder)
                                }
                                GridRow {
                                    Text("API Key")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    SecureField("Plaud Partner API Key / Secret", text: $plaudAPIKeyInput)
                                        .textFieldStyle(.roundedBorder)
                                }
                                GridRow {
                                    Text("API Base")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    TextField("https://platform.plaud.cn/api", text: $plaudAPIBaseInput)
                                        .textFieldStyle(.roundedBorder)
                                }
                            }

                            HStack(spacing: 8) {
                                Button("保存凭证") {
                                    Task {
                                        await appState.savePlaudConfig(
                                            clientId: plaudClientIdInput,
                                            apiKey: plaudAPIKeyInput,
                                            apiBase: plaudAPIBaseInput
                                        )
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button {
                                    Task {
                                        await appState.testPlaudConnection(
                                            clientId: plaudClientIdInput,
                                            apiKey: plaudAPIKeyInput
                                        )
                                    }
                                } label: {
                                    if appState.isTestingPlaud {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("测试 SDK 连通", systemImage: "checkmark.shield")
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(DesignTokens.Colors.accent)
                                .controlSize(.small)
                                .disabled(appState.isTestingPlaud)

                                Spacer()
                            }

                            if let res = appState.lastPlaudTestResult {
                                Text(res.ok ? "✓ Plaud SDK Token 校验通过" : (res.error ?? res.hint ?? "尚未配置凭证"))
                                    .font(.caption2)
                                    .foregroundStyle(res.ok ? .green : .orange)
                            }
                        }
                    }

                    // Path 3: Open-source Bridge CLI (Plaud Cloud / OpenPlod / Omi Webhook)
                    ExpandableSectionCard(
                        "方式 3 · 开源 CLI 桥接（Plaud Cloud / OpenPlod / Omi 硬件）",
                        icon: "terminal.fill",
                        isExpanded: $showPlaudCLIBridge,
                        isNested: true
                    ) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("仓库内置 scripts/plaud_bridge.py，支持目录监听、Plaud Token 拉取（--mode plaud-api）以及 Omi/OpenGlass Webhook 中继（--mode webhook-relay）。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Text(bridgeCmd)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    appState.copyToClipboard(bridgeCmd, label: "Plaud 桥接命令")
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("复制命令")
                            }
                            .padding(8)
                            .background(DesignTokens.Colors.cardBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 580, height: 540)
    }

    // MARK: - Helpers

    private func quickStepRow(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.caption2.bold())
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(DesignTokens.Colors.accent)
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static var appShortVersion: String {
        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return v.isEmpty ? "1.6.0" : v
    }

    private func friendlyTransportLabel(_ transport: String) -> String {
        switch transport.lowercased() {
        case "wifi", "ws", "websocket": return "Wi-Fi 无线"
        case "ble", "ble_relay": return "蓝牙直连/中继"
        case "usb", "serial": return "USB 连线"
        case "usb_serial": return "USB 串口"
        case "offline_flash": return "离线闪存"
        case "watch_folder": return "目录同步"
        case "http", "lan": return "局域网"
        default: return transport
        }
    }
}

private struct PassportBLEWirelessConfigSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject var discovery: HardwareDiscoveryService
    @ObservedObject var passportBLE: PassportBLEMacManager
    @Environment(\.dismiss) private var dismiss

    @State private var wifiSSID: String = ""
    @State private var wifiPassword: String = ""
    @State private var useAutoDiscovery: Bool = true
    @State private var customHost: String = ""
    @State private var rebootToWiFi: Bool = true
    @State private var feedbackText: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "wave.3.right.circle.fill")
                    .font(.title2)
                    .foregroundStyle(DesignTokens.Colors.indigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text("蓝牙无线配置 AI 工牌 Wi-Fi 与 Mac 地址")
                        .font(.headline)
                    Text("无需插线，通过蓝牙直接推送当前 Wi-Fi 与本机接收端口（设备 ID：\(passportBLE.resolvedDeviceId)）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("2.4GHz Wi-Fi 名称 (SSID)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("输入或选择 2.4GHz Wi-Fi", text: $wifiSSID)
                        .textFieldStyle(.roundedBorder)
                    if !discovery.knownWiFiSSIDs.isEmpty {
                        Menu("选择网络") {
                            ForEach(discovery.knownWiFiSSIDs, id: \.self) { ssid in
                                Button(HardwareDiscoveryService.looksLike5GHzSSID(ssid) ? "\(ssid)（可能为 5G）" : ssid) {
                                    wifiSSID = ssid
                                }
                            }
                        }
                    }
                }
                if HardwareDiscoveryService.looksLike5GHzSSID(wifiSSID)
                    || (discovery.isCurrentWiFi5GHz && wifiSSID == discovery.currentWiFiSSID) {
                    Text("提示：ESP32-C3 仅支持 2.4GHz Wi-Fi，请确认不是 5GHz 专属频段。")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else if discovery.wifiSSIDSource == .unavailable && wifiSSID.isEmpty {
                    Text("macOS 未开放实时 Wi-Fi 名称，请点击「选择网络」或手动输入 2.4GHz Wi-Fi。")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                Text("Wi-Fi 密码（若不改当前 Wi-Fi 可留空）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                SecureField("Wi-Fi 密码", text: $wifiPassword)
                    .textFieldStyle(.roundedBorder)

                Toggle("使用局域网 Bonjour/mDNS 自动发现 Mac", isOn: $useAutoDiscovery)
                    .toggleStyle(.switch)

                if !useAutoDiscovery {
                    Text("Mac 局域网 / 远程地址（当前端口 \(appState.processManager.port)）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("例如 \(appState.health?.lanIP ?? "10.0.0.2")", text: $customHost)
                            .textFieldStyle(.roundedBorder)
                        if let tsIP = appState.health?.tailscaleIP, !tsIP.isEmpty {
                            Button("用 Tailscale") { customHost = tsIP }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                }

                Toggle("写入后立即让工牌切回 Wi-Fi 模式尝试局域网同步", isOn: $rebootToWiFi)
                    .toggleStyle(.switch)
            }

            if let feedbackText {
                Text(feedbackText)
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.accent)
            } else if let pushMsg = passportBLE.lastConfigPushMessage {
                Text(pushMsg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("仅切回 Wi-Fi 模式") {
                    passportBLE.switchToWiFiMode()
                    feedbackText = "已指令 AI 工牌切回 Wi-Fi 模式…"
                }
                .buttonStyle(.bordered)
                .disabled(!passportBLE.isPassportConnected)

                Spacer()

                Button("通过蓝牙推送配置") {
                    let targetHost = useAutoDiscovery
                        ? "auto"
                        : customHost.trimmingCharacters(in: .whitespacesAndNewlines)
                    let ok = passportBLE.pushWirelessConfig(
                        ssid: wifiSSID.isEmpty ? nil : wifiSSID,
                        password: wifiSSID.isEmpty ? nil : wifiPassword,
                        host: targetHost.isEmpty ? "auto" : targetHost,
                        port: UInt16(appState.processManager.port),
                        token: appState.localPairingToken.isEmpty ? nil : appState.localPairingToken,
                        rebootWiFi: rebootToWiFi
                    )
                    if ok {
                        feedbackText = rebootToWiFi
                            ? "已蓝牙写入配置并指令工牌切回 Wi-Fi，约 5 秒内完成重连"
                            : "已通过蓝牙保存无线配置"
                    } else {
                        feedbackText = passportBLE.lastError ?? "推送失败"
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.indigo)
                .disabled(!passportBLE.isPassportConnected)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            discovery.refreshCurrentWiFiSSID()
            if wifiSSID.isEmpty {
                wifiSSID = discovery.currentWiFiSSID
            }
            if customHost.isEmpty {
                customHost = appState.health?.lanIP ?? ""
            }
        }
    }
}

// MARK: - Tactile Hover Card for Quick-Connect Grid

private struct QuickConnectDeviceCard: View {
    let icon: String
    var asset: EchoAsset? = nil
    let tint: Color
    let badge: String
    let title: String
    let subtitle: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center) {
                    if let asset {
                        EchoAssetImage(asset, size: 42, cornerRadius: 11)
                    } else {
                        ZStack {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(tint.opacity(0.12))
                                .frame(width: 40, height: 40)
                            Image(systemName: icon)
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(tint)
                        }
                    }

                    Spacer()

                    StatusPill(text: badge, color: tint)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isHovered ? tint : .secondary)
                    }

                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                            .fill(isHovered ? tint.opacity(0.035) : .clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(
                        isHovered ? tint.opacity(0.35) : DesignTokens.Colors.hairlineBorder,
                        lineWidth: isHovered ? 1.2 : DesignTokens.Layout.hairline
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
    }
}
