import AppKit
import SwiftUI

struct HardwareEcosystemView: View {
    @ObservedObject var appState: AppState

    @State private var showPlaudConfig = false
    @State private var showWebhookExample = false
    @State private var showFoloToyGuideSheet = false
    @State private var plaudClientId = ""
    @State private var plaudApiKey = ""
    @State private var plaudApiBase = ""
    @State private var didSyncPlaudDraft = false

    private var activeLANIP: String {
        let ip = appState.health?.lanIP.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ip.isEmpty ? "127.0.0.1" : ip
    }

    private var activePort: Int {
        appState.health?.port ?? appState.processManager.port
    }

    private var httpIngestURL: String {
        "http://\(activeLANIP):\(activePort)/api/ingest/audio"
    }

    private var wsStreamURL: String {
        "ws://\(activeLANIP):\(activePort)/ws/ingest/stream"
    }

    private var webhookURL: String {
        "http://\(activeLANIP):\(activePort)/api/ingest/webhook"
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

    private var plaudConfigured: Bool {
        let cid = (appState.config.plaudClientId ?? appState.health?.plaudClientId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = (appState.config.plaudApiKey ?? appState.health?.plaudApiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !cid.isEmpty && !key.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerBar
                connectedDevicesSection
                pluginGallerySection
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            syncPlaudDraftFromConfig()
            Task { await appState.refreshHardwareEcosystem() }
        }
        .onChange(of: appState.config) { _, _ in
            if !didSyncPlaudDraft {
                syncPlaudDraftFromConfig()
            }
        }
        .sheet(isPresented: $showFoloToyGuideSheet) {
            foloToyGuideSheet
        }
    }

    // MARK: - Top Live Header Bar

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text("硬件与第三方")
                        .font(.title2.bold())

                    HStack(spacing: 6) {
                        Circle()
                            .fill(appState.devicesOnlineCount > 0 ? Color.green : Color.secondary.opacity(0.5))
                            .frame(width: 8, height: 8)
                        Text("\(appState.devicesOnlineCount) 台在线")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(appState.devicesOnlineCount > 0 ? Color.green : Color.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background((appState.devicesOnlineCount > 0 ? Color.green : Color.secondary).opacity(0.11))
                    .clipShape(Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder((appState.devicesOnlineCount > 0 ? Color.green : Color.secondary).opacity(0.22), lineWidth: 1)
                    )
                }

                Text("连接 FoloToy AI Passport / ESP32 / Omi 随身硬件、Plaud 录音卡、本地自动监听文件夹与自动化 Webhook")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button {
                Task { await appState.refreshHardwareEcosystem() }
            } label: {
                if appState.isRefreshingHardware {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("刷新中...")
                            .lineLimit(1)
                    }
                } else {
                    Label("刷新", systemImage: "arrow.clockwise")
                        .lineLimit(1)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(appState.isRefreshingHardware)
        }
    }

    // MARK: - Section 1: Connected Devices & Live Sources

    private var connectedDevicesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("已连接硬件与采集源", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.headline)
                Spacer()
                if !appState.devices.isEmpty {
                    Text("共 \(appState.devices.count) 个已登记采集源")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if appState.devices.isEmpty {
                EchoCard {
                    HStack(alignment: .center, spacing: 16) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.primary.opacity(0.05))
                                .frame(width: 48, height: 48)
                            Image(systemName: "cpu")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("暂未检测到活跃硬件会话")
                                .font(.subheadline.weight(.semibold))
                            Text("下方任意通道配置好并上传第一段音频后，设备在线状态、电量、传输方式与累计段数会自动出现在这里。")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            FlowLayout(spacing: 8) {
                                sourceQuickChip(icon: "waveform.and.mic", title: "FoloToy AI Passport (ESP32-C3)", tint: EchoTheme.indigoAccent)
                                sourceQuickChip(icon: "cpu.fill", title: "ESP32-S3 随身麦", tint: EchoTheme.tealAccent)
                                sourceQuickChip(icon: "creditcard.fill", title: "Plaud 录音卡", tint: .blue)
                                sourceQuickChip(icon: "folder.badge.gearshape", title: "任意录音笔文件夹", tint: .orange)
                            }
                            .padding(.top, 2)
                        }
                        Spacer(minLength: 0)
                    }
                }
            } else {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)],
                    alignment: .leading,
                    spacing: 14
                ) {
                    ForEach(appState.devices) { device in
                        deviceCard(device)
                    }
                }
            }
        }
    }

    private func sourceQuickChip(icon: String, title: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(tint.opacity(0.09))
        .clipShape(Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(tint.opacity(0.20), lineWidth: 1)
        )
    }

    private func deviceCard(_ device: HardwareDeviceItem) -> some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(0.055))
                            .frame(width: 36, height: 36)
                        Image(systemName: device.vendorIcon)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(device.online ? EchoTheme.indigoAccent : .secondary)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(device.deviceName)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            StatusPill(text: device.vendorDisplayName, color: EchoTheme.tealAccent)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        HStack(spacing: 8) {
                            Text(device.deviceId)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if !device.firmwareVersion.isEmpty {
                                Text("v\(device.firmwareVersion)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(device.online ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 8, height: 8)
                        Text(device.online ? "在线" : "离线")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(device.online ? .green : .secondary)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                Divider()

                HStack(spacing: 12) {
                    Label("已收 \(device.chunksIngested) 段", systemImage: "waveform")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    Label("最近同步 \(device.displaySyncTime)", systemImage: "clock")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    Spacer(minLength: 4)

                    if let pct = device.batteryPct {
                        HStack(spacing: 3) {
                            Image(systemName: device.batteryIconName)
                                .foregroundStyle(pct <= 20 ? .orange : .green)
                            Text("\(pct)%")
                                .monospacedDigit()
                        }
                        .font(.caption.weight(.medium))
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    if let mb = device.storageFreeMb, mb > 0 {
                        Text(String(format: "%.0f MB", mb))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Section 2: Featured FoloToy Card + 2-Column Plugin Gallery

    private var pluginGallerySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("接入通道与插件矩阵")
                .font(.headline)

            foloToyPassportCard

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)],
                alignment: .leading,
                spacing: 16
            ) {
                esp32OmiPluginCard
                plaudPluginCard
                watchFolderPluginCard
                webhookPluginCard
            }
        }
    }

    // MARK: - Featured Card: FoloToy AI Passport (ESP32-C3)

    private var foloToyPassportCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(EchoTheme.indigoAccent.opacity(0.14))
                        .frame(width: 38, height: 38)
                    Image(systemName: "waveform.and.mic")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(EchoTheme.indigoAccent)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("FoloToy AI Passport (ESP32-C3)")
                            .font(.headline)
                            .lineLimit(1)
                        StatusPill(text: "首推开源随身硬件", color: EchoTheme.indigoAccent, icon: "sparkles")
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Text("无 PSRAM · ES8311 · 4:1 ADPCM 小帧实时推流（WS /ws/ingest/stream）· CW2017 电量遥测")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                }

                Spacer(minLength: 8)

                StatusPill(
                    text: appState.health != nil ? "WS 实时流就绪" : "等待服务",
                    color: appState.health != nil ? .green : .orange
                )
                .fixedSize(horizontal: true, vertical: false)
            }

            FlowLayout(spacing: 7) {
                foloToySpecPill(icon: "memorychip", text: "无 PSRAM · ESP32-C3", tint: EchoTheme.indigoAccent)
                foloToySpecPill(icon: "waveform", text: "ES8311 · 4:1 ADPCM 小帧实时推流", tint: EchoTheme.tealAccent)
                foloToySpecPill(icon: "battery.100", text: "CW2017 电量遥测", tint: .green)
                foloToySpecPill(icon: "hand.tap.fill", text: "OK 录/停 · UP 标重点 · DOWN 立即转这段", tint: EchoTheme.amberHighlight)
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .bottom, spacing: 12) {
                    endpointCopyBox(title: "FoloToy WebSocket 推流地址", value: wsStreamURL, copyLabel: "FoloToy WS 流地址")
                        .frame(minWidth: 320, maxWidth: .infinity)
                    foloToyActionButtons
                }

                VStack(alignment: .leading, spacing: 10) {
                    endpointCopyBox(title: "FoloToy WebSocket 推流地址", value: wsStreamURL, copyLabel: "FoloToy WS 流地址")
                    foloToyActionButtons
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(EchoTheme.indigoAccent.opacity(0.035))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(EchoTheme.indigoAccent.opacity(0.28), lineWidth: 1)
        )
    }

    private var foloToyActionButtons: some View {
        HStack(spacing: 8) {
            Button {
                appState.copyToClipboard(wsStreamURL, label: "FoloToy WS 流地址")
            } label: {
                Label("复制 WS 流地址", systemImage: "doc.on.doc")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)

            Button {
                openFoloToyGuide()
            } label: {
                Label("查看 FoloToy 接入指南", systemImage: "doc.text")
                    .lineLimit(1)
            }
            .buttonStyle(.borderedProminent)
            .tint(EchoTheme.indigoAccent)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func foloToySpecPill(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(tint.opacity(0.09))
        .clipShape(Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 1)
        )
    }

    // MARK: - Plugin Card 1: ESP32 / Omi

    private var esp32OmiPluginCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "cpu.fill")
                        .font(.headline)
                        .foregroundStyle(EchoTheme.indigoAccent)
                    Text("ESP32 / Omi 开源硬件")
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    StatusPill(
                        text: appState.health != nil ? "局域网就绪" : "等待服务",
                        color: appState.health != nil ? .green : .orange
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }

                Text("支持 ESP32-S3 随身麦、Omi 穿戴设备或自制录音板通过局域网 HTTP / WebSocket 直传音频，自动完成降噪、切分与转写。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)

                VStack(alignment: .leading, spacing: 8) {
                    endpointCopyBox(title: "HTTP 上传地址", value: httpIngestURL, copyLabel: "ESP32 HTTP 上传地址")
                    endpointCopyBox(title: "WebSocket 流地址", value: wsStreamURL, copyLabel: "WebSocket 流地址")
                }

                HStack(spacing: 8) {
                    let hasToken = !appState.localPairingToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Image(systemName: hasToken ? "lock.fill" : "lock.open")
                        .font(.caption2)
                        .foregroundStyle(hasToken ? EchoTheme.indigoAccent : .secondary)
                    Text(hasToken ? "设备口令：已启用（X-Device-Token）" : "设备口令：同 Wi-Fi 免密直连")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if hasToken {
                        Button("复制口令") {
                            appState.copyToClipboard(appState.localPairingToken, label: "设备口令")
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.035))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                Spacer(minLength: 0)

                FlowLayout(spacing: 8) {
                    Button {
                        appState.copyToClipboard(httpIngestURL, label: "HTTP 上传地址")
                    } label: {
                        Label("复制上传地址", systemImage: "doc.on.doc")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)

                    Button {
                        openESP32FirmwareGuide()
                    } label: {
                        Label("查看固件文档", systemImage: "doc.text")
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Plugin Card 2: Plaud Note / NotePin

    private var plaudPluginCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "creditcard.fill")
                        .font(.headline)
                        .foregroundStyle(.blue)
                    Text("Plaud 硬件（Note / NotePin）")
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }

                FlowLayout(spacing: 6) {
                    StatusPill(text: "免资质目录监听", color: EchoTheme.tealAccent, icon: "folder.fill")
                    StatusPill(
                        text: plaudConfigured ? "官方 SDK 已配置" : "官方 SDK（可选）",
                        color: plaudConfigured ? .green : .secondary,
                        icon: "key.fill"
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("双轨接入方案：")
                        .font(.caption.weight(.semibold))
                    Text("• 轨道 B（零门槛推荐）：将 Plaud 导出的录音文件放入下方「自动监听文件夹」，即可自动转写并生成笔记，无需企业开发者资质。\n• 轨道 A（Partner SDK）：若已申请官方合作伙伴凭证，可在下方配置并校验。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                }

                DisclosureGroup("Plaud Partner 开发者配置", isExpanded: $showPlaudConfig) {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Client ID")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            TextField("输入 Plaud Client ID", text: $plaudClientId)
                                .textFieldStyle(.roundedBorder)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("API Key")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            SecureField(
                                appState.config.plaudApiKey == "***"
                                    ? "已保存 API Key（留空保持不变）"
                                    : "输入 Plaud API Key",
                                text: $plaudApiKey
                            )
                            .textFieldStyle(.roundedBorder)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("API Base URL（可选）")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            TextField("留空使用默认官方地址", text: $plaudApiBase)
                                .textFieldStyle(.roundedBorder)
                        }

                        FlowLayout(spacing: 8) {
                            Button {
                                Task {
                                    await appState.savePlaudConfig(
                                        clientId: plaudClientId,
                                        apiKey: plaudApiKey,
                                        apiBase: plaudApiBase
                                    )
                                    plaudApiKey = ""
                                }
                            } label: {
                                Label("保存配置", systemImage: "checkmark.circle")
                                    .lineLimit(1)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            .frame(minHeight: 32)
                            .fixedSize(horizontal: true, vertical: false)
                            .disabled(appState.isSavingConfig)

                            Button {
                                Task {
                                    await appState.testPlaudConnection(
                                        clientId: plaudClientId,
                                        apiKey: plaudApiKey
                                    )
                                }
                            } label: {
                                if appState.isTestingPlaud {
                                    HStack(spacing: 5) {
                                        ProgressView().controlSize(.small)
                                        Text("检测中...")
                                            .lineLimit(1)
                                    }
                                } else {
                                    Label("检测连接", systemImage: "bolt.horizontal.circle")
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.blue)
                            .controlSize(.regular)
                            .frame(minHeight: 32)
                            .fixedSize(horizontal: true, vertical: false)
                            .disabled(appState.isTestingPlaud)
                        }

                        if let testRes = appState.lastPlaudTestResult {
                            plaudTestResultBox(testRes)
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.callout.weight(.medium))

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func plaudTestResultBox(_ res: PlaudTokenTestResponse) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: res.ok ? "checkmark.circle.fill" : "info.circle.fill")
                    .foregroundStyle(res.ok ? .green : .orange)
                Text(res.ok ? "Plaud SDK 校验通过" : (res.configured ? "校验未通过" : "尚未配置完整凭据"))
                    .font(.caption.weight(.semibold))
            }
            if let err = res.error, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if let hint = res.hint, !hint.isEmpty {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let guide = res.setupGuide, !guide.isEmpty {
                Text(guide)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((res.ok ? Color.green : Color.orange).opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Plugin Card 3: Watch Folder

    private var watchFolderPluginCard: some View {
        let status = watchStatus
        let enabledBinding = Binding<Bool>(
            get: { status.enabled },
            set: { newVal in
                Task { await appState.toggleWatchFolder(newVal) }
            }
        )

        return EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "folder.badge.gearshape")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text("自动监听文件夹")
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    StatusPill(
                        text: status.running ? "监听中" : (status.enabled ? "已开启" : "未开启"),
                        color: status.running ? .green : (status.enabled ? EchoTheme.tealAccent : .secondary)
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }

                Text("绑定任意录音笔、Plaud 导出目录或本地音频收件箱，新音频放入后自动入队转写。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                FlowLayout(spacing: 8) {
                    Toggle("开启自动监听", isOn: enabledBinding)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(appState.isUpdatingWatchFolder)

                    Button {
                        Task { await appState.addWatchFolderViaPanel() }
                    } label: {
                        Label("添加目录", systemImage: "folder.badge.plus")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(appState.isUpdatingWatchFolder)

                    Button {
                        Task { await appState.scanWatchFoldersNow() }
                    } label: {
                        if appState.isScanningWatchFolder {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.small)
                                Text("扫描中...")
                                    .lineLimit(1)
                            }
                        } else {
                            Label("立即扫描", systemImage: "magnifyingglass")
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.tealAccent)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(appState.isScanningWatchFolder)
                }

                if status.folders.isEmpty {
                    Text("尚未添加监听文件夹，点击「添加目录」选择电脑文件夹。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.035))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    VStack(spacing: 6) {
                        ForEach(status.folders, id: \.self) { folder in
                            HStack(spacing: 8) {
                                Image(systemName: "folder.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Text(folder)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                Spacer(minLength: 4)
                                Button {
                                    appState.openInFinder(folder)
                                } label: {
                                    Image(systemName: "arrow.up.forward.square")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help("在访达中打开")

                                Button {
                                    Task { await appState.removeWatchFolder(folder) }
                                } label: {
                                    Image(systemName: "minus.circle")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                                .buttonStyle(.borderless)
                                .help("移除此目录")
                                .disabled(appState.isUpdatingWatchFolder)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.035))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }

                HStack(spacing: 6) {
                    let lastScan = EchoDateParser.formatLocalHHmm(from: status.lastScanAt) ?? "尚未扫描"
                    Text("已自动处理 \(status.processedCount) 个音频 · 最近扫描 \(lastScan)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                if !status.lastError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("最近异常：\(status.lastError)")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }

                if !status.recentFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("最近导入记录")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(Array(status.recentFiles.prefix(3))) { item in
                            HStack(spacing: 6) {
                                Image(systemName: "waveform")
                                    .font(.caption2)
                                    .foregroundStyle(EchoTheme.tealAccent)
                                Text(item.filename)
                                    .font(.caption2.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text(item.displayStatusLabel)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                if let timeStr = EchoDateParser.formatLocalHHmm(from: item.ingestedAt) {
                                    Text(timeStr)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                    .padding(9)
                    .background(Color.primary.opacity(0.03))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Plugin Card 4: Webhook & Third-Party Automation

    private var webhookPluginCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "bolt.horizontal.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.purple)
                    Text("Webhook / 第三方自动化")
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    StatusPill(text: "JSON POST", color: .purple)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Text("配合 n8n、Make、Zapier 或 iOS 快捷指令向本地接口推送会议纪要、网页链接或音频地址，实时进入工作台。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)

                endpointCopyBox(title: "Webhook 接收地址", value: webhookURL, copyLabel: "Webhook 地址")

                DisclosureGroup("查看测试请求载荷示例", isExpanded: $showWebhookExample) {
                    Text(buildWebhookTestCurl())
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(.top, 6)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

                Spacer(minLength: 0)

                FlowLayout(spacing: 8) {
                    Button {
                        appState.copyToClipboard(webhookURL, label: "Webhook 地址")
                    } label: {
                        Label("复制地址", systemImage: "link")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)

                    Button {
                        appState.copyToClipboard(buildWebhookTestCurl(), label: "测试 curl 命令")
                    } label: {
                        Label("复制测试 curl", systemImage: "terminal")
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Helpers

    private func endpointCopyBox(title: String, value: String, copyLabel: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(value)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                Button {
                    appState.copyToClipboard(value, label: copyLabel)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("复制\(copyLabel)")
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func buildWebhookTestCurl() -> String {
        let token = appState.localPairingToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = #"{"text": "EchoBean Webhook 测试记录：客户确认下周二演示 ESP32 随身硬件方案。", "title": "Webhook 接入测试", "source_app": "webhook", "device_id": "webhook-demo", "note": "来自第三方自动化推送"}"#
        if token.isEmpty {
            return """
            curl -X POST "\(webhookURL)" \\
              -H "Content-Type: application/json" \\
              -d '\(payload)'
            """
        } else {
            return """
            curl -X POST "\(webhookURL)" \\
              -H "Content-Type: application/json" \\
              -H "X-EchoBean-Token: \(token)" \\
              -d '\(payload)'
            """
        }
    }

    private func resolveDocURL(relativePaths: [String]) -> URL? {
        let fm = FileManager.default
        var roots: [String] = []
        if let repoRoot = appState.processManager.resolvedRepoPath {
            roots.append(repoRoot)
        }
        if let resourcePath = Bundle.main.resourceURL?.path {
            roots.append(resourcePath)
        }
        for root in roots {
            for rel in relativePaths {
                let candidate = (root as NSString).appendingPathComponent(rel)
                if fm.fileExists(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
    }

    private func openFoloToyGuide() {
        if let docURL = resolveDocURL(relativePaths: ["docs/FOLOTOY_AI_PASSPORT.md"]) {
            NSWorkspace.shared.open(docURL)
            return
        }
        showFoloToyGuideSheet = true
    }

    private func openESP32FirmwareGuide() {
        if let docURL = resolveDocURL(relativePaths: [
            "docs/ESP32_HARDWARE.md",
            "docs/ESP32_PROTOCOL.md",
            "docs"
        ]) {
            NSWorkspace.shared.open(docURL)
            return
        }
        appState.showBanner("未定位到固件文档目录，可在仓库 docs/ESP32_HARDWARE.md 查看说明", isError: false)
    }

    private var foloToyGuideSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.and.mic")
                    .font(.title2)
                    .foregroundStyle(EchoTheme.indigoAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("FoloToy AI Passport (ESP32-C3) 接入指南")
                        .font(.headline)
                    Text("文档位置：docs/FOLOTOY_AI_PASSPORT.md")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") {
                    showFoloToyGuideSheet = false
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 32)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                guideBlock(
                    title: "1. 硬件架构特性",
                    body: "专为无 PSRAM 的 ESP32-C3 随身硬件优化，通过 ES8311 采集 16kHz 音频并编码为 4:1 IMA-ADPCM 小帧，通过 WebSocket 实时推流至电脑端，内存占用极低。"
                )
                guideBlock(
                    title: "2. 物理三键交互",
                    body: "• OK 键：开始 / 停止录音推流\n• UP 键：即时打上「高光重点」标记\n• DOWN 键：立即提交并转写当前这一段"
                )
                guideBlock(
                    title: "3. 电量遥测与接入地址",
                    body: "支持 CW2017 电量计实时上报百分比；在固件配置中填入下方局域网 WebSocket 地址即可："
                )
                endpointCopyBox(title: "WebSocket 推流地址", value: wsStreamURL, copyLabel: "FoloToy WS 流地址")
            }

            HStack {
                Spacer()
                Button {
                    appState.copyToClipboard(wsStreamURL, label: "FoloToy WS 流地址")
                } label: {
                    Label("复制 WS 流地址", systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .tint(EchoTheme.indigoAccent)
                .frame(minHeight: 32)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func guideBlock(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            Text(body)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func syncPlaudDraftFromConfig() {
        plaudClientId = appState.config.plaudClientId ?? ""
        plaudApiBase = appState.config.plaudApiBase ?? ""
        didSyncPlaudDraft = true
    }
}
