import SwiftUI

struct SerialProvisioningSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject var discovery: HardwareDiscoveryService
    let initialPortPath: String?
    var onDismissPort: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var selectedPortPath: String = ""
    @State private var wifiSSID: String = ""
    @State private var wifiPassword: String = ""
    @State private var deviceName: String = "Echooooo 随身豆"
    @State private var useAutoDiscovery: Bool = true
    @State private var manualHost: String = ""
    @State private var showWirelessFallback: Bool = false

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

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(EchoTheme.indigoAccent.opacity(0.12))
                        .frame(width: 38, height: 38)
                    Image(systemName: "cable.connector.horizontal")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(EchoTheme.indigoAccent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("随身硬件一键无线配对")
                        .font(.headline)
                    Text("插线写入一次 Wi-Fi，拔掉数据线后回家自动连这台 Mac")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("关闭") {
                    if let port = effectiveSelectedPort ?? initialPortPath {
                        onDismissPort?(port)
                    }
                    dismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Step 1: USB Hardware Detection
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("1. USB 连接状态")
                                .font(.subheadline.weight(.semibold))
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
                                    Text("请使用支持数据传输的 Type-C 线将设备连接到 Mac，接入后会自动识别。")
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
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(isSelected ? EchoTheme.indigoAccent : .secondary)
                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 6) {
                                                    Text(device.displayName)
                                                        .font(.subheadline.weight(.semibold))
                                                        .foregroundStyle(.primary)
                                                    StatusPill(text: device.chipHint, color: EchoTheme.tealAccent)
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
                                        .background(isSelected ? EchoTheme.indigoAccent.opacity(0.07) : DesignTokens.Colors.cardBackground)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(isSelected ? EchoTheme.indigoAccent.opacity(0.45) : DesignTokens.Colors.hairlineBorder, lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    // Step 2: Wi-Fi & Auto-Discovery Setup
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
                                    if HardwareDiscoveryService.looksLike5GHzSSID(wifiSSID) {
                                        Text("提示：该名称含 5G，FoloToy（ESP32-C3）仅支持 2.4GHz Wi-Fi，请确认路由器开启了 2.4GHz。")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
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
                                TextField("例如：书桌随身豆 / FoloToy 录音卡", text: $deviceName)
                                    .textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("回传方式")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 6) {
                                    Toggle(isOn: $useAutoDiscovery) {
                                        Text("局域网自动发现（推荐 · 换 IP 不掉线）")
                                            .font(.callout)
                                    }
                                    .toggleStyle(.checkbox)

                                    if useAutoDiscovery {
                                        Text("设备回家连上 Wi-Fi 后会通过 Bonjour（_echobean._tcp）自动找到这台 Mac，无需手填固定 IP。")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    } else {
                                        TextField("手动指定局域网 IP（例如 \(activeLANIP)）", text: $manualHost)
                                            .textFieldStyle(.roundedBorder)
                                    }
                                }
                            }
                        }
                        .padding(12)
                        .background(DesignTokens.Colors.subtleSurface)
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous))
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
                        let targetHost = useAutoDiscovery ? "auto" : (manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? activeLANIP : manualHost)
                        let res = await discovery.provisionSerialDevice(
                            portPath: port,
                            ssid: wifiSSID,
                            password: wifiPassword,
                            host: targetHost,
                            port: activePort,
                            token: appState.localPairingToken,
                            deviceName: deviceName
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
        .frame(width: 540, height: 540)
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
    }
}
