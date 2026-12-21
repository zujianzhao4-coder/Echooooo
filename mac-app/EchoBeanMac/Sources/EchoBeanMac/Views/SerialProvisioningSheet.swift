import SwiftUI

private enum SerialHostRouteMode: String, CaseIterable, Identifiable {
    case auto = "auto"
    case lan = "lan"
    case remote = "remote"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Bonjour 自动发现"
        case .lan: return "局域网 IP"
        case .remote: return "自定义 / Tailscale"
        }
    }
}

struct SerialProvisioningSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject var discovery: HardwareDiscoveryService
    let initialPortPath: String?
    var onDismissPort: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var selectedPortPath: String = ""
    @State private var wifiSSID: String = ""
    @State private var wifiPassword: String = ""
    @State private var backupSSID: String = ""
    @State private var backupPassword: String = ""
    @State private var deviceName: String = "Echooooo 随身豆"
    @State private var customDeviceId: String = ""
    @State private var hostMode: SerialHostRouteMode = .auto
    @State private var manualHost: String = ""
    @State private var showBackupWifi: Bool = false
    @State private var showPairedESP32List: Bool = false
    @State private var showSupportedBoards: Bool = false
    @State private var showWirelessFallback: Bool = false
    @State private var didNotifyDismissPort: Bool = false

    private var activePort: Int {
        appState.health?.port ?? appState.processManager.port
    }

    private var activeLANIP: String {
        let ip = appState.health?.lanIP.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ip.isEmpty ? "127.0.0.1" : ip
    }

    private var effectiveSelectedPort: String? {
        if !selectedPortPath.isEmpty,
           discovery.detectedSerialDevices.contains(where: { $0.devicePath == selectedPortPath }) {
            return selectedPortPath
        }
        return discovery.detectedSerialDevices.first?.devicePath
    }

    private var selectedSerialDevice: DetectedSerialHardware? {
        guard let port = effectiveSelectedPort else { return nil }
        return discovery.detectedSerialDevices.first(where: { $0.devicePath == port })
    }

    /// Already-paired wireless ESP32 / FoloToy devices registered on this Mac
    private var pairedESP32Devices: [HardwareDeviceItem] {
        appState.externalDevices.filter { dev in
            let v = dev.vendor.lowercased()
            let d = dev.deviceId.lowercased()
            let n = dev.displayDeviceName.lowercased()
            return v.contains("folotoy") || v.contains("esp") || d.contains("esp") || d.contains("passport") || n.contains("esp") || n.contains("passport")
        }
    }

    private let supportedBoardSpecs: [(name: String, chip: String, note: String)] = [
        ("FoloToy AI Passport", "ESP32-C3 · 8MB", "官方工牌 · 蓝牙直传 iPhone + 5MB 离线仓"),
        ("ESP32-C3 SuperMini + INMP441", "ESP32-C3 · ¥18", "极客超低成本 DIY 随身豆 · Auto-VAD"),
        ("Seeed XIAO ESP32S3 Sense", "ESP32-S3 · 板载麦", "免焊接小体积穿戴节点"),
        ("ESP32-S3 DevKitC-1 + INMP441", "ESP32-S3 · PSRAM", "桌面高保真连续录音节点"),
        ("M5Stack Atom Echo", "ESP32 · 一体方块", "开箱即用迷你麦+扬声器方块")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DesignTokens.Colors.accent.opacity(0.12))
                        .frame(width: 38, height: 38)
                    Image(systemName: "cable.connector.horizontal")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("ESP32 / AI Passport 多设备无感配对")
                        .font(.headline)
                    Text("支持同时接入多台工牌与 DIY ESP32 · 插线写入一次 Wi-Fi 即可拔线无线回传")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("关闭") {
                    notifyDismissPortIfNeeded()
                    dismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Step 1: Multi-ESP32 USB + Paired Wireless Devices
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            HStack(spacing: 6) {
                                Text("1. USB 已连接硬件")
                                    .font(.subheadline.weight(.semibold))
                                if !discovery.detectedSerialDevices.isEmpty {
                                    StatusPill(
                                        text: "\(discovery.detectedSerialDevices.count) 台已插线",
                                        color: DesignTokens.Colors.accent
                                    )
                                }
                            }
                            Spacer()
                            Button {
                                discovery.scanSerialPorts()
                                discovery.refreshCurrentWiFiSSID()
                            } label: {
                                Label("重新扫描", systemImage: "arrow.clockwise")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if discovery.detectedSerialDevices.isEmpty {
                            HStack(spacing: 12) {
                                ProgressView()
                                    .controlSize(.small)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("等待 USB 数据线接入 FoloToy / ESP32 硬件...")
                                        .font(.callout.weight(.medium))
                                    Text("支持同时插入多台 ESP32 / AI Passport，接入后可在此分别选中并命名配对。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(DesignTokens.Colors.subtleSurface)
                            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous)
                                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
                            )
                        } else {
                            VStack(spacing: 8) {
                                ForEach(discovery.detectedSerialDevices) { device in
                                    let isSelected = effectiveSelectedPort == device.devicePath
                                    Button {
                                        selectedPortPath = device.devicePath
                                        if device.displayName.contains("FoloToy") {
                                            deviceName = "FoloToy AI Passport"
                                        } else {
                                            deviceName = device.displayName
                                        }
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(isSelected ? DesignTokens.Colors.accent : .secondary)
                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 6) {
                                                    Text(device.displayName)
                                                        .font(.subheadline.weight(.semibold))
                                                        .foregroundStyle(.primary)
                                                    StatusPill(text: device.chipHint, color: DesignTokens.Colors.accent)
                                                    if let hwId = device.probedInfo?.deviceId, !hwId.isEmpty {
                                                        StatusPill(text: "ID: \(hwId)", color: .blue)
                                                    } else {
                                                        StatusPill(text: "待探测 ID", color: .gray)
                                                    }
                                                    if device.probedInfo?.hasWifi == true {
                                                        StatusPill(text: "已配 Wi-Fi", color: .green)
                                                    }
                                                }
                                                Text(device.devicePath)
                                                    .font(.caption.monospaced())
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            if let fw = device.probedInfo?.firmware, !fw.isEmpty {
                                                Text("v\(fw)")
                                                    .font(.caption.monospaced())
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .padding(10)
                                        .background(isSelected ? DesignTokens.Colors.accent.opacity(0.08) : DesignTokens.Colors.cardBackground)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(isSelected ? DesignTokens.Colors.accent.opacity(0.45) : DesignTokens.Colors.hairlineBorder, lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        // Expandable: Already-paired Wireless ESP32 / Passport Fleet
                        if !pairedESP32Devices.isEmpty {
                            ExpandableSectionCard(
                                "已配对的无线 ESP32 / 工牌设备（\(pairedESP32Devices.count) 台）",
                                icon: "dot.radiowaves.left.and.right",
                                isExpanded: $showPairedESP32List,
                                isNested: true
                            ) {
                                VStack(spacing: 6) {
                                    ForEach(pairedESP32Devices) { dev in
                                        HStack(spacing: 10) {
                                            Circle()
                                                .fill(dev.online ? Color.green : Color.secondary.opacity(0.5))
                                                .frame(width: 7, height: 7)
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(dev.displayDeviceName)
                                                    .font(.caption.weight(.semibold))
                                                Text("\(dev.vendorDisplayName) · 已同步 \(dev.chunksIngested) 段")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            if let pct = dev.batteryPct {
                                                Text("\(pct)%")
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            StatusPill(
                                                text: dev.online ? "在线" : "离线",
                                                color: dev.online ? .green : .secondary
                                            )
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 6)
                                        .background(DesignTokens.Colors.cardBackground)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    }
                                }
                            }
                        }

                        // Expandable: Supported Multi-ESP32 Maker Hardware Presets
                        ExpandableSectionCard(
                            "支持哪些 ESP32 / 开源硬件型号？（\(supportedBoardSpecs.count) 款开箱预设）",
                            icon: "cpu",
                            isExpanded: $showSupportedBoards,
                            isNested: true
                        ) {
                            VStack(spacing: 6) {
                                ForEach(supportedBoardSpecs, id: \.name) { spec in
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(spec.name)
                                                .font(.caption.weight(.semibold))
                                            Text(spec.note)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Text(spec.chip)
                                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                                            .foregroundStyle(DesignTokens.Colors.accent)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(DesignTokens.Colors.accent.opacity(0.10))
                                            .clipShape(Capsule())
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(DesignTokens.Colors.cardBackground)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                        }
                    }

                    // Step 2: Wi-Fi & Auto-Discovery Setup (+ Backup Hotspot Slot)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("2. 家庭 / 办公 Wi-Fi 与自动发现")
                            .font(.subheadline.weight(.semibold))

                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                            GridRow {
                                Text("Wi-Fi 名称")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 82, alignment: .leading)
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 6) {
                                        TextField("输入 2.4GHz Wi-Fi 名称（SSID）", text: $wifiSSID)
                                            .textFieldStyle(.roundedBorder)
                                        if !discovery.knownWiFiSSIDs.isEmpty {
                                            Menu {
                                                ForEach(discovery.knownWiFiSSIDs, id: \.self) { ssid in
                                                    Button {
                                                        wifiSSID = ssid
                                                    } label: {
                                                        if HardwareDiscoveryService.looksLike5GHzSSID(ssid) {
                                                            Text("\(ssid)（可能为 5G）")
                                                        } else {
                                                            Text(ssid)
                                                        }
                                                    }
                                                }
                                            } label: {
                                                Label("选择 Wi-Fi", systemImage: "wifi")
                                                    .font(.caption)
                                            }
                                            .menuStyle(.borderedButton)
                                            .controlSize(.small)
                                            .fixedSize()
                                        }
                                    }
                                    if HardwareDiscoveryService.looksLike5GHzSSID(wifiSSID)
                                        || (discovery.isCurrentWiFi5GHz && wifiSSID == discovery.currentWiFiSSID) {
                                        Text("提示：当前识别网络为 5GHz，ESP32-C3 仅支持 2.4GHz Wi-Fi，请切换或输入 2.4GHz 名称。")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    } else {
                                        switch discovery.wifiSSIDSource {
                                        case .live:
                                            if !discovery.currentWiFiSSID.isEmpty {
                                                Text("已自动获取当前 Mac 连接的 Wi-Fi：\(discovery.currentWiFiSSID)")
                                                    .font(.caption2)
                                                    .foregroundStyle(.green)
                                            }
                                        case .saved:
                                            Text("已预填上次成功配网的 2.4GHz Wi-Fi；如已更换网络请在右侧下拉选择或手动输入。")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        case .unavailable:
                                            Text("macOS 未返回当前实时 Wi-Fi（未开启定位权限或正用有线网络），请从右侧选择常用 2.4GHz Wi-Fi 或手动输入。")
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                }
                            }
                            GridRow {
                                Text("Wi-Fi 密码")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                SecureField("输入 Wi-Fi 密码（无密码可留空）", text: $wifiPassword)
                                    .textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("设备昵称")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                TextField("例如：书桌 AI Passport / 客厅 ESP32 随身豆", text: $deviceName)
                                    .textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("设备 ID")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                TextField(
                                    "默认保留硬件唯一 ID（\(selectedSerialDevice?.resolvedDeviceId ?? "esp32-auto")）",
                                    text: $customDeviceId
                                )
                                .textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("回传方式")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 6) {
                                    Picker("回传方式", selection: $hostMode) {
                                        ForEach(SerialHostRouteMode.allCases) { mode in
                                            Text(mode.title).tag(mode)
                                        }
                                    }
                                    .pickerStyle(.segmented)
                                    .labelsHidden()

                                    switch hostMode {
                                    case .auto:
                                        Text("设备连上 Wi-Fi 后会通过 Bonjour（_echobean._tcp）自动找到这台 Mac，换 IP 不掉线。")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    case .lan:
                                        HStack(spacing: 6) {
                                            TextField("局域网 IP（如 \(activeLANIP)）", text: $manualHost)
                                                .textFieldStyle(.roundedBorder)
                                            Button("用 \(activeLANIP)") {
                                                manualHost = activeLANIP
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                    case .remote:
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 6) {
                                                TextField("Tailscale IP 或远程域名（如 100.x.y.z / https://...）", text: $manualHost)
                                                    .textFieldStyle(.roundedBorder)
                                                if let tsIP = appState.health?.tailscaleIP, !tsIP.isEmpty {
                                                    Button("用 Tailscale \(tsIP)") {
                                                        manualHost = tsIP
                                                    }
                                                    .buttonStyle(.bordered)
                                                    .controlSize(.small)
                                                }
                                            }
                                            Text("注意：硬件板卡需直连路由器或通过网关访问该地址（端口 \(activePort)）。")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if !appState.localPairingToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        Text("写入时将自动附带当前 Mac 配对令牌。")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .padding(12)
                        .background(DesignTokens.Colors.subtleSurface)
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous))

                        // Optional Backup Wi-Fi (Phone Hotspot / Office) for v1.4+ / v1.5+ multi-WiFi failover
                        ExpandableSectionCard(
                            "备用 Wi-Fi（可选 · 如手机个人热点，外出自动切换）",
                            icon: "personalhotspot",
                            isExpanded: $showBackupWifi,
                            isNested: true
                        ) {
                            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                                GridRow {
                                    Text("备用 SSID")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 72, alignment: .leading)
                                    TextField("例如：我的 iPhone 热点（需开启最大兼容性 2.4GHz）", text: $backupSSID)
                                        .textFieldStyle(.roundedBorder)
                                }
                                GridRow {
                                    Text("备用密码")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    SecureField("备用热点密码", text: $backupPassword)
                                        .textFieldStyle(.roundedBorder)
                                }
                            }
                        }
                    }

                    if let result = discovery.lastProvisionResult {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(result.ok ? .green : .orange)
                                .padding(.top, 1)
                            Text(result.message)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background((result.ok ? Color.green : Color.orange).opacity(0.09))
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous))
                    }

                    // Wireless BLUFI + SoftAP + BLE Outdoor Relay tips
                    ExpandableSectionCard(
                        "不想插线？使用微信蓝牙配网 / 热点 / 外出蓝牙模式",
                        icon: "wifi",
                        isExpanded: $showWirelessFallback,
                        isNested: true
                    ) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("• 微信小程序（推荐）：打开「蓝牙配网-FoloToy AI PASSPORT」连接 BLUFI_FoloPassport 写入 2.4GHz Wi-Fi，自动重启并发现 Mac。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("• 手机热点兜底：在工牌菜单选「手机热点配网」按 OK，连接 Echooooo-Passport 后浏览器打开 http://192.168.4.1。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("• 外出无 Wi-Fi 长时录：待机长按 UP 键切入「蓝牙直连手机」模式，由 iPhone Echooooo App 接收上百小时音频，回家自动同步。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Divider()

            HStack {
                if let port = effectiveSelectedPort {
                    Button {
                        Task {
                            let info = await discovery.probeSerialDevice(portPath: port)
                            if let info, info.ok {
                                appState.showBanner("已识别硬件：\(info.board ?? "ESP32")（固件 v\(info.firmware ?? "1.0")）", isError: false)
                            } else {
                                appState.showBanner("暂未收到硬件自检回执，可直接尝试写入或检查固件版本", isError: false)
                            }
                        }
                    } label: {
                        Label("检测固件", systemImage: "cpu")
                    }
                    .buttonStyle(.bordered)
                    .disabled(discovery.isProvisioningSerial)
                }

                Spacer()

                Button {
                    guard let port = effectiveSelectedPort else { return }
                    Task {
                        let targetHost: String
                        switch hostMode {
                        case .auto:
                            targetHost = "auto"
                        case .lan:
                            let clean = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
                            targetHost = clean.isEmpty ? activeLANIP : clean
                        case .remote:
                            let clean = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !clean.isEmpty {
                                targetHost = clean
                            } else if let tsIP = appState.health?.tailscaleIP, !tsIP.isEmpty {
                                targetHost = tsIP
                            } else {
                                targetHost = activeLANIP
                            }
                        }
                        let res = await discovery.provisionSerialDevice(
                            portPath: port,
                            ssid: wifiSSID,
                            password: wifiPassword,
                            backupSSID: backupSSID,
                            backupPassword: backupPassword,
                            host: targetHost,
                            port: activePort,
                            token: appState.localPairingToken,
                            deviceName: deviceName,
                            deviceId: customDeviceId
                        )
                        appState.showBanner(res.message, isError: !res.ok)
                        if res.ok {
                            Task {
                                try? await Task.sleep(nanoseconds: 4_000_000_000)
                                await appState.refreshHardwareEcosystem()
                                try? await Task.sleep(nanoseconds: 5_000_000_000)
                                await appState.refreshHardwareEcosystem()
                            }
                        }
                    }
                } label: {
                    if discovery.isProvisioningSerial {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("正在写入设备...")
                        }
                    } else {
                        Label("一键写入无线配对", systemImage: "bolt.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
                .disabled(effectiveSelectedPort == nil || wifiSSID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || discovery.isProvisioningSerial)
            }
        }
        .padding(20)
        .frame(width: 560, height: 600)
        .onAppear {
            discovery.lastProvisionResult = nil
            discovery.refreshCurrentWiFiSSID()
            discovery.scanSerialPorts()
            if let initialPortPath, !initialPortPath.isEmpty {
                selectedPortPath = initialPortPath
            } else if let first = discovery.detectedSerialDevices.first {
                selectedPortPath = first.devicePath
            }
            if wifiSSID.isEmpty && !discovery.currentWiFiSSID.isEmpty {
                wifiSSID = discovery.currentWiFiSSID
            }
            if manualHost.isEmpty {
                manualHost = activeLANIP
            }
        }
        .onChange(of: discovery.currentWiFiSSID) { _, newValue in
            if wifiSSID.isEmpty && !newValue.isEmpty {
                wifiSSID = newValue
            }
        }
        .onDisappear {
            notifyDismissPortIfNeeded()
        }
    }

    private func notifyDismissPortIfNeeded() {
        guard !didNotifyDismissPort else { return }
        didNotifyDismissPort = true
        if let port = effectiveSelectedPort ?? initialPortPath {
            onDismissPort?(port)
        }
    }
}
