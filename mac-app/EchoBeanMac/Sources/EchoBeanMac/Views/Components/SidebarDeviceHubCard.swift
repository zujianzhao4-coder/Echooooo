import SwiftUI

/// Unified representation of any connected or active audio source shown in the sidebar hub.
struct SidebarSourceEntry: Identifiable, Equatable {
    enum Kind: Equatable {
        case usbSerial(portPath: String, needsWifi: Bool, firmware: String?)
        case wirelessDevice(online: Bool, batteryPct: Int?, chunksIngested: Int)
        case usbVolume(volumePath: String, audioCount: Int)
        case watchFolders(count: Int, enabled: Bool)
        case navigateToDevices
    }

    let id: String
    let title: String
    let subtitle: String
    let icon: String
    let tint: Color
    let isActive: Bool
    let badgeText: String?
    let kind: Kind
}

/// Expandable multi-device & multi-source presence dock pinned to the bottom of the Studio sidebar.
/// Gracefully adapts across 0-device (Mac-only), 1-device, and multi-device (Passport + ESP32 + iPhone/Watch + Plaud/USB) setups.
struct SidebarDeviceHubCard: View {
    @ObservedObject var appState: AppState
    @ObservedObject var discovery: HardwareDiscoveryService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isExpanded: Bool = false
    @State private var hoveredEntryId: String? = nil
    @State private var isHeaderHovered: Bool = false

    private var entries: [SidebarSourceEntry] {
        var list: [SidebarSourceEntry] = []

        // 1. Plugged-in USB Serial Hardware (AI Passport, DIY ESP32-C3/S3, Atom Echo...)
        for serial in discovery.detectedSerialDevices {
            let needsWifi = (serial.probedInfo?.hasWifi == false)
            let fw = serial.probedInfo?.firmware
            let subtitle: String = {
                if needsWifi { return "点击一键配对 Wi-Fi" }
                if let fw, !fw.isEmpty { return "USB 已连 · v\(fw)" }
                return "USB 串口已连接"
            }()
            list.append(
                SidebarSourceEntry(
                    id: "serial:\(serial.devicePath)",
                    title: serial.displayName,
                    subtitle: subtitle,
                    icon: "bolt.horizontal.circle.fill",
                    tint: DesignTokens.Colors.accent,
                    isActive: true,
                    badgeText: needsWifi ? "配网" : "USB",
                    kind: .usbSerial(portPath: serial.devicePath, needsWifi: needsWifi, firmware: fw)
                )
            )
        }

        // 1b. Direct Mac CoreBluetooth AI Passport (works even outside home Wi-Fi or isolated LAN)
        if appState.passportBLE.isPassportConnected {
            let batPct = appState.passportBLE.telemetry?.batteryPercent
            let offlineCount = appState.passportBLE.telemetry?.offlinePendingCount ?? 0
            let bleSubtitle: String = {
                if appState.passportBLE.isReceivingOfflineSlot { return "蓝牙正在接收离线录音…" }
                if appState.passportBLE.isDeviceRecording { return "蓝牙实时录音中…" }
                if offlineCount > 0 { return "蓝牙已连 · 待传 \(offlineCount) 段" }
                if let batPct { return "蓝牙直连 · 电量 \(batPct)%" }
                return "蓝牙已连 · 可同步离线录音"
            }()
            list.append(
                SidebarSourceEntry(
                    id: "mac-ble:\(appState.passportBLE.resolvedDeviceId)",
                    title: appState.passportBLE.peripheralName.isEmpty ? "Echooooo-Passport" : appState.passportBLE.peripheralName,
                    subtitle: bleSubtitle,
                    icon: "wave.3.right.circle.fill",
                    tint: DesignTokens.Colors.indigo,
                    isActive: true,
                    badgeText: batPct.map { "\($0)%" } ?? "蓝牙",
                    kind: .wirelessDevice(online: true, batteryPct: batPct, chunksIngested: appState.passportBLE.offlineSyncedCount)
                )
            )
        }

        // 2. Registered Wireless / Companion Devices (Wi-Fi Passport, iPhone, Watch, ESP32, Plaud API...)
        let serialBoardIds = Set(discovery.detectedSerialDevices.compactMap { $0.probedInfo?.deviceId })
        let activeBLEDeviceId = appState.passportBLE.isPassportConnected ? appState.passportBLE.resolvedDeviceId : nil
        let sortedExternal = appState.externalDevices.sorted { lhs, rhs in
            if lhs.online != rhs.online { return lhs.online && !rhs.online }
            return lhs.chunksIngested > rhs.chunksIngested
        }
        for device in sortedExternal {
            if serialBoardIds.contains(device.deviceId) && !device.online {
                continue
            }
            if let activeBLEDeviceId, device.deviceId == activeBLEDeviceId {
                continue
            }
            let batText = device.batteryPct.map { "\($0)%" }
            let sub: String = {
                if device.online {
                    if let batText { return "在线 · 电量 \(batText)" }
                    return "同局域网在线"
                }
                return "离线 · 回家自动重连"
            }()
            list.append(
                SidebarSourceEntry(
                    id: "device:\(device.deviceId)",
                    title: device.displayDeviceName,
                    subtitle: sub,
                    icon: device.vendorIcon,
                    tint: device.online ? DesignTokens.Colors.accent : .secondary,
                    isActive: device.online,
                    badgeText: batText ?? (device.online ? "在线" : nil),
                    kind: .wirelessDevice(online: device.online, batteryPct: device.batteryPct, chunksIngested: device.chunksIngested)
                )
            )
        }

        // 3. Mounted USB Mass-Storage Recorders (Sony, iFlytek, Philips, Plaud USB...)
        for volume in discovery.detectedUSBVolumes {
            list.append(
                SidebarSourceEntry(
                    id: "usbvol:\(volume.volumePath)",
                    title: volume.volumeName,
                    subtitle: volume.audioCount > 0 ? "\(volume.audioCount) 段音频待导入" : "USB 录音笔已挂载",
                    icon: "externaldrive.fill",
                    tint: DesignTokens.Colors.indigo,
                    isActive: true,
                    badgeText: volume.audioCount > 0 ? "\(volume.audioCount)" : "U盘",
                    kind: .usbVolume(volumePath: volume.volumePath, audioCount: volume.audioCount)
                )
            )
        }

        // 4. Plaud Official Cloud OAuth
        if appState.plaudOAuthStatus?.connected == true {
            list.append(
                SidebarSourceEntry(
                    id: "plaud:oauth",
                    title: "Plaud 云端同步",
                    subtitle: appState.plaudOAuthStatus?.userLabel.isEmpty == false ? (appState.plaudOAuthStatus?.userLabel ?? "已连接") : "官方账号已连接",
                    icon: "creditcard.fill",
                    tint: DesignTokens.Colors.accent,
                    isActive: true,
                    badgeText: "官方",
                    kind: .navigateToDevices
                )
            )
        }

        // 5. Apple Voice Memos (iPhone / Watch Zero-App-Store Sync)
        if appState.voiceMemosStatus?.enabled == true {
            let count = appState.voiceMemosStatus?.audioCount ?? 0
            list.append(
                SidebarSourceEntry(
                    id: "apple:voicememos",
                    title: "Apple 语音备忘录",
                    subtitle: count > 0 ? "iCloud 监听中 · \(count) 条" : "iPhone / Watch 增量监听",
                    icon: "waveform",
                    tint: DesignTokens.Colors.coral,
                    isActive: appState.voiceMemosStatus?.running == true,
                    badgeText: "免上架",
                    kind: .navigateToDevices
                )
            )
        }

        // 6. Active Watch Folders (Plaud export, OpenPlod BLE dump, iCloud, Voice Memos...)
        let folders = appState.watchFolderStatus?.folders ?? appState.config.watchFolders ?? []
        let watchEnabled = appState.watchFolderStatus?.enabled ?? appState.config.watchFolderEnabled ?? false
        if !folders.isEmpty {
            list.append(
                SidebarSourceEntry(
                    id: "watch:folders",
                    title: folders.count == 1 ? EchoTheme.friendlyPathDisplay(folders[0]) : "Plaud / 自动监听目录",
                    subtitle: watchEnabled ? "监听中 · \(folders.count) 个目录" : "已暂停监听",
                    icon: "folder.badge.gearshape",
                    tint: DesignTokens.Colors.amber,
                    isActive: watchEnabled,
                    badgeText: watchEnabled ? "自动" : "暂停",
                    kind: .watchFolders(count: folders.count, enabled: watchEnabled)
                )
            )
        }

        return list
    }

    private var activeCount: Int {
        entries.filter { $0.isActive }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow

            if isExpanded {
                Rectangle()
                    .fill(DesignTokens.Colors.hairlineBorder)
                    .frame(height: 1)
                    .padding(.horizontal, 10)

                expandedContent
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    entries.isEmpty
                        ? DesignTokens.Colors.cardBackground.opacity(0.75)
                        : (activeCount > 0 ? DesignTokens.Colors.accent.opacity(0.08) : DesignTokens.Colors.cardBackground)
                )
                .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 5, y: 1.5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    activeCount > 0
                        ? DesignTokens.Colors.accent.opacity(isHeaderHovered ? 0.36 : 0.24)
                        : DesignTokens.Colors.hairlineBorder,
                    lineWidth: 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: isExpanded)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: entries.count)
    }

    // MARK: - Collapsed / Header Summary

    @ViewBuilder
    private var headerRow: some View {
        if entries.isEmpty {
            // 0-device persona: sleek expandable discovery entry
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(DesignTokens.Colors.accent.opacity(0.11))
                            .frame(width: 24, height: 24)
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DesignTokens.Colors.accent)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text("接入更多声音源")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("工牌 · 手表 · Plaud · 录音笔")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHeaderHovered = $0 }
        } else if entries.count == 1, let single = entries.first {
            // Single device: tap body for primary action, tap chevron to expand & add more devices
            HStack(spacing: 6) {
                Button {
                    triggerAction(for: single)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: single.icon)
                            .font(.system(size: 13.5))
                            .foregroundStyle(single.tint)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(single.title)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(single.subtitle)
                                .font(.system(size: 10))
                                .foregroundStyle(single.isActive ? single.tint : .secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    isExpanded.toggle()
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "plus.circle")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(isHeaderHovered ? 0.07 : 0.0))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help(isExpanded ? "收起设备列表" : "展开查看或添加更多设备")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8.5)
            .onHover { isHeaderHovered = $0 }
        } else {
            // Multi-device mode (2+ devices/channels): crisp stacked summary that expands cleanly!
            Button {
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(MotionTokens.cardSpring) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    stackedDeviceIcons
                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 5) {
                            Text("\(entries.count) 声音源")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .layoutPriority(1)
                            if activeCount > 0 {
                                Text("\(activeCount) 活跃")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(DesignTokens.Colors.accent.opacity(0.14))
                                    .clipShape(Capsule())
                                    .fixedSize()
                            }
                        }
                        Text(entries.prefix(2).map(\.title).joined(separator: " · "))
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHeaderHovered = $0 }
            .help(isExpanded ? "收起多设备面板" : "展开管理全部 \(entries.count) 个设备与通道")
        }
    }

    private var stackedDeviceIcons: some View {
        HStack(spacing: -6) {
            ForEach(Array(entries.prefix(3).enumerated()), id: \.element.id) { idx, item in
                ZStack {
                    Circle()
                        .fill(DesignTokens.Colors.cardBackground)
                        .frame(width: 21, height: 21)
                    Circle()
                        .fill(item.tint.opacity(0.15))
                        .frame(width: 19, height: 19)
                    Image(systemName: item.icon)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(item.tint)
                }
                .zIndex(Double(3 - idx))
            }
        }
    }

    // MARK: - Expanded Multi-Device & Persona Quick Drawer

    @ViewBuilder
    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            if entries.count >= 2 {
                // Multi-device mode: scrollable live list of ALL connected devices & watch channels
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(entries) { entry in
                            expandedDeviceRow(entry)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.top, 6)
                    .padding(.bottom, 4)
                }
                .frame(maxHeight: min(CGFloat(entries.count) * 44 + 12, 168))
            } else if entries.count == 1 {
                // Single-device mode expanded: invite adding complementary ecosystems without duplicating row 1
                VStack(alignment: .leading, spacing: 4) {
                    Text("继续扩展声音源")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 7)
                        .padding(.top, 4)

                    personaQuickRow(
                        icon: "applewatch.radiowaves.left.and.right",
                        tint: DesignTokens.Colors.indigo,
                        title: "iPhone + Apple Watch",
                        hint: "外出蓝牙接工牌 · 抬腕录"
                    ) {
                        appState.selectedTab = .devices
                    }
                    personaQuickRow(
                        icon: "creditcard.fill",
                        tint: DesignTokens.Colors.amber,
                        title: "Plaud / 索尼录音笔",
                        hint: "自动监听目录 · U盘直导"
                    ) {
                        appState.selectedTab = .devices
                    }
                    personaQuickRow(
                        icon: "cpu",
                        tint: DesignTokens.Colors.accent,
                        title: "再接一台 ESP32 节点",
                        hint: "支持多设备并行回传"
                    ) {
                        appState.selectedTab = .devices
                    }
                }
                .padding(.horizontal, 7)
                .padding(.bottom, 6)
            } else {
                // 0-device Mac user persona quick-pick guide
                VStack(spacing: 4) {
                    personaQuickRow(
                        icon: "cpu",
                        tint: DesignTokens.Colors.accent,
                        title: "AI Passport / DIY ESP32",
                        hint: "插线一键配对 · 离线盲录"
                    ) {
                        appState.selectedTab = .devices
                    }
                    personaQuickRow(
                        icon: "applewatch.radiowaves.left.and.right",
                        tint: DesignTokens.Colors.indigo,
                        title: "iPhone + Apple Watch",
                        hint: "抬腕开录 · 蓝牙中继"
                    ) {
                        appState.selectedTab = .devices
                    }
                    personaQuickRow(
                        icon: "creditcard.fill",
                        tint: DesignTokens.Colors.amber,
                        title: "Plaud / 索尼录音笔",
                        hint: "自动监听 · U盘直导"
                    ) {
                        appState.selectedTab = .devices
                    }
                    personaQuickRow(
                        icon: "waveform.badge.plus",
                        tint: .secondary,
                        title: "仅用 Mac 导入音频",
                        hint: "拖入播客/会议录音"
                    ) {
                        Task { await appState.pickAndUploadAudioFiles() }
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 6)
            }

            // Footer bar inside expanded drawer
            HStack(spacing: 6) {
                Button {
                    appState.selectedTab = .devices
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: entries.isEmpty ? "plus.circle" : "slider.horizontal.3")
                            .font(.system(size: 10, weight: .semibold))
                        Text(entries.isEmpty ? "打开设备中心" : "管理 / 添加设备")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(DesignTokens.Colors.accent)
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    Task { await appState.refreshHardwareEcosystem() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("刷新设备状态")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(DesignTokens.Colors.subtleSurface.opacity(0.75))
        }
    }

    private func expandedDeviceRow(_ entry: SidebarSourceEntry) -> some View {
        let hovered = hoveredEntryId == entry.id
        return Button {
            triggerAction(for: entry)
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(entry.isActive ? entry.tint : Color.secondary.opacity(0.45))
                    .frame(width: 6, height: 6)

                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(entry.subtitle)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let badge = entry.badgeText {
                    Text(badge)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(entry.isActive ? entry.tint : .secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background((entry.isActive ? entry.tint : Color.secondary).opacity(0.12))
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5.5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovered ? DesignTokens.Colors.cardBackground : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredEntryId = hovering ? entry.id : (hoveredEntryId == entry.id ? nil : hoveredEntryId)
        }
    }

    private func personaQuickRow(
        icon: String,
        tint: Color,
        title: String,
        hint: String,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredEntryId == title
        return Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 0.5) {
                    Text(title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(hint)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovered ? DesignTokens.Colors.cardBackground : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredEntryId = hovering ? title : (hoveredEntryId == title ? nil : hoveredEntryId)
        }
    }

    private func triggerAction(for entry: SidebarSourceEntry) {
        switch entry.kind {
        case .usbSerial(let portPath, _, _):
            if let device = discovery.detectedSerialDevices.first(where: { $0.devicePath == portPath }) {
                discovery.openProvisionSheet(for: device)
            } else {
                appState.selectedTab = .devices
            }
        case .wirelessDevice:
            appState.selectedTab = .devices
        case .usbVolume:
            appState.selectedTab = .devices
        case .watchFolders(_, let enabled):
            if enabled {
                Task { await appState.scanWatchFoldersNow() }
            } else {
                appState.selectedTab = .devices
            }
        case .navigateToDevices:
            appState.selectedTab = .devices
        }
    }
}
