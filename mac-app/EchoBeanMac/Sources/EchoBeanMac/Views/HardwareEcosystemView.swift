import AppKit
import SwiftUI

private enum AddDeviceChoice: String, Identifiable {
    case folotoy
    case plaud
    case folder

    var id: String { rawValue }
}

struct HardwareEcosystemView: View {
    @ObservedObject var appState: AppState

    @State private var showAddDeviceSheet = false
    @State private var selectedWizardChoice: AddDeviceChoice? = nil
    @State private var showDeveloperAccess = false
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
        "http://" + "\(activeLANIP):\(activePort)/api/ingest/audio"
    }

    private var wsStreamURL: String {
        "ws://" + "\(activeLANIP):\(activePort)/ws/ingest/stream"
    }

    private var webhookURL: String {
        "http://" + "\(activeLANIP):\(activePort)/api/ingest/webhook"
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if hasAnyConnectedItem {
                    connectedHeaderBar
                    connectedDevicesListSection
                } else {
                    emptyCenteredStateCard
                        .frame(maxWidth: .infinity)
                        .padding(.top, 36)
                }

                developerAccessDisclosure
                    .padding(.top, 12)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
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
        .sheet(isPresented: $showAddDeviceSheet) {
            addDeviceSheet
        }
        .sheet(isPresented: $showFoloToyGuideSheet) {
            foloToyGuideSheet
        }
    }

    // MARK: - Empty State (Single Clean Card + 1 Primary CTA)

    private var emptyCenteredStateCard: some View {
        EchoCard {
            VStack(spacing: 16) {
                ZStack {
                    Circle()
                        .fill(EchoTheme.indigoAccent.opacity(0.11))
                        .frame(width: 64, height: 64)
                    Image(systemName: "headphones")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(EchoTheme.indigoAccent)
                }

                VStack(spacing: 6) {
                    Text("已连接的设备")
                        .font(.title3.bold())
                    Text("还没有连接任何录音设备。支持随身录音器、Plaud 录音卡或本地录音文件夹自动同步。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }

                Button {
                    selectedWizardChoice = nil
                    showAddDeviceSheet = true
                } label: {
                    Label("+ 添加录音设备", systemImage: "plus")
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(EchoTheme.indigoAccent)
                .controlSize(.large)
                .frame(minHeight: 36)
            }
            .padding(.vertical, 28)
            .padding(.horizontal, 20)
            .frame(maxWidth: 520)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: - Connected Devices List

    private var connectedHeaderBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("已连接的设备")
                    .font(.title2.bold())
                Text("设备连接后录制的音频会自动同步到「记录」并转为文字")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                Task { await appState.refreshHardwareEcosystem() }
            } label: {
                if appState.isRefreshingHardware {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .frame(minWidth: 32, minHeight: 32)
            .disabled(appState.isRefreshingHardware)
            .help("刷新设备状态")

            Button {
                selectedWizardChoice = nil
                showAddDeviceSheet = true
            } label: {
                Label("+ 添加录音设备", systemImage: "plus")
                    .lineLimit(1)
            }
            .buttonStyle(.borderedProminent)
            .tint(EchoTheme.indigoAccent)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var connectedDevicesListSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !externalDevices.isEmpty {
                ForEach(externalDevices) { device in
                    deviceRowCard(device)
                }
            }

            ForEach(watchStatus.folders, id: \.self) { folder in
                watchFolderRowCard(folder)
            }
        }
    }

    private func deviceRowCard(_ device: HardwareDeviceItem) -> some View {
        EchoCard {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(EchoTheme.indigoAccent.opacity(0.10))
                        .frame(width: 42, height: 42)
                    Image(systemName: device.vendorIcon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(device.online ? EchoTheme.indigoAccent : .secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(device.displayDeviceName)
                            .font(.headline)
                        Text(device.vendorDisplayName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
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
                    text: device.online ? "已连接" : "离线",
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

                    Text("放入该文件夹的录音文件会自动导入并转为文字")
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

    // MARK: - + 添加录音设备 3-Choice Sheet & Setup Wizard

    private var addDeviceSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if selectedWizardChoice != nil {
                    Button {
                        selectedWizardChoice = nil
                    } label: {
                        Label("返回", systemImage: "chevron.left")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Text(sheetTitle)
                    .font(.headline)

                Spacer()

                Button("关闭") {
                    showAddDeviceSheet = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            if let choice = selectedWizardChoice {
                wizardContent(for: choice)
            } else {
                VStack(spacing: 10) {
                    deviceChoiceRow(
                        choice: .folotoy,
                        icon: "waveform.and.mic",
                        tint: EchoTheme.indigoAccent,
                        title: "随身录音器（FoloToy）",
                        subtitle: "通过 Wi-Fi 自动把随身录制的语音传回电脑"
                    )
                    deviceChoiceRow(
                        choice: .plaud,
                        icon: "creditcard.fill",
                        tint: .blue,
                        title: "Plaud 录音卡",
                        subtitle: "选择 Plaud 导出目录，新录音自动转为文字笔记"
                    )
                    deviceChoiceRow(
                        choice: .folder,
                        icon: "folder.badge.plus",
                        tint: .orange,
                        title: "其他录音笔 / 音频文件夹",
                        subtitle: "绑定电脑上的任意文件夹，放入录音文件即自动转写"
                    )
                }
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private var sheetTitle: String {
        switch selectedWizardChoice {
        case .none: return "添加录音设备"
        case .folotoy: return "连接随身录音器（FoloToy）"
        case .plaud: return "连接 Plaud 录音卡"
        case .folder: return "添加录音笔 / 音频文件夹"
        }
    }

    private func deviceChoiceRow(
        choice: AddDeviceChoice,
        icon: String,
        tint: Color,
        title: String,
        subtitle: String
    ) -> some View {
        Button {
            selectedWizardChoice = choice
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tint.opacity(0.12))
                        .frame(width: 40, height: 40)
                    Image(systemName: icon)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(tint)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func wizardContent(for choice: AddDeviceChoice) -> some View {
        switch choice {
        case .folotoy:
            VStack(alignment: .leading, spacing: 12) {
                wizardStep(number: "1", title: "连接同一 Wi-Fi", detail: "请确保随身录音器与这台 Mac 连在同一个 Wi-Fi 网络下。")
                wizardStep(number: "2", title: "填入电脑接收地址", detail: "点击下方按钮复制接收地址，并填入随身录音器的设备设置中。")
                wizardStep(number: "3", title: "按下按键开始录音", detail: "录制完成后语音会自动传回本软件，稍等片刻即可在「记录」中查看文字。")

                HStack {
                    Spacer()
                    Button {
                        appState.copyToClipboard(wsStreamURL, label: "设备连接地址")
                    } label: {
                        Label("复制接收地址", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                }
                .padding(.top, 4)
            }

        case .plaud:
            VStack(alignment: .leading, spacing: 12) {
                wizardStep(number: "1", title: "准备导出文件夹", detail: "在电脑上新建或选择一个用于存放 Plaud 导出音频的文件夹。")
                wizardStep(number: "2", title: "绑定文件夹", detail: "点击下方按钮选择该文件夹，Echooooo 会立刻开始自动监测。")
                wizardStep(number: "3", title: "放入即自动转文字", detail: "以后把 Plaud 导出的音频放到该文件夹，就会自动出现在「记录」里。")

                HStack {
                    Spacer()
                    Button {
                        Task {
                            if await appState.enableAndPickWatchFolder() != nil {
                                showAddDeviceSheet = false
                            }
                        }
                    } label: {
                        Label("选择 Plaud 导出文件夹", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                }
                .padding(.top, 4)
            }

        case .folder:
            VStack(alignment: .leading, spacing: 12) {
                wizardStep(number: "1", title: "同步录音文件到电脑", detail: "通过数据线或网盘，将录音笔的音频存到电脑上的某个文件夹。")
                wizardStep(number: "2", title: "选择需要监测的文件夹", detail: "点击下方按钮选中该文件夹，立即开启自动导入。")
                wizardStep(number: "3", title: "自动识别为文字笔记", detail: "支持 m4a、mp3、wav 等常见格式，放入新文件会自动转写。")

                HStack {
                    Spacer()
                    Button {
                        Task {
                            if await appState.enableAndPickWatchFolder() != nil {
                                showAddDeviceSheet = false
                            }
                        }
                    } label: {
                        Label("选择音频文件夹", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                }
                .padding(.top, 4)
            }
        }
    }

    private func wizardStep(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(EchoTheme.indigoAccent)
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Bottom Collapsed Developer & Open-Source Hardware Disclosure

    private var developerAccessDisclosure: some View {
        EchoCard {
            DisclosureGroup("开发者与开源硬件接入", isExpanded: $showDeveloperAccess) {
                VStack(alignment: .leading, spacing: 16) {
                    Divider()
                        .padding(.top, 6)

                    // FoloToy / ESP32 / Omi Endpoints
                    VStack(alignment: .leading, spacing: 10) {
                        Text("开源硬件与穿戴设备接入（FoloToy / ESP32 / Omi）")
                            .font(.subheadline.weight(.semibold))

                        endpointCopyRow(title: "WebSocket 实时流地址", value: wsStreamURL, copyLabel: "WebSocket 流地址")
                        endpointCopyRow(title: "音频上传接口地址", value: httpIngestURL, copyLabel: "音频上传地址")

                        let hasToken = !appState.localPairingToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        HStack(spacing: 8) {
                            Text(hasToken ? "设备校验口令：已设置" : "设备校验口令：未设置（同局域网免密）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if hasToken {
                                Button("复制口令") {
                                    appState.copyToClipboard(appState.localPairingToken, label: "设备口令")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }

                        HStack(spacing: 8) {
                            Button("查看 FoloToy 接入文档") {
                                openFoloToyGuide()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("查看硬件固件文档") {
                                openESP32FirmwareGuide()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    Divider()

                    // Webhook
                    VStack(alignment: .leading, spacing: 10) {
                        Text("自动化推送接口（Webhook）")
                            .font(.subheadline.weight(.semibold))

                        endpointCopyRow(title: "推送接收地址", value: webhookURL, copyLabel: "Webhook 地址")

                        DisclosureGroup("测试命令示例", isExpanded: $showWebhookExample) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(buildWebhookTestCurl())
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.primary.opacity(0.04))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))

                                Button("复制测试命令") {
                                    appState.copyToClipboard(buildWebhookTestCurl(), label: "测试命令")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.top, 6)
                        }
                        .font(.caption.weight(.medium))
                    }

                    Divider()

                    // Plaud Developer Credentials
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Plaud 开发者凭据（可选）")
                            .font(.subheadline.weight(.semibold))

                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                            GridRow {
                                Text("Client ID").font(.caption).foregroundStyle(.secondary)
                                TextField("输入 Client ID", text: $plaudClientId)
                                    .textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("API Key").font(.caption).foregroundStyle(.secondary)
                                SecureField(
                                    appState.config.plaudApiKey == "***" ? "已保存密钥（留空保持不变）" : "输入 API Key",
                                    text: $plaudApiKey
                                )
                                .textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("API Base").font(.caption).foregroundStyle(.secondary)
                                TextField("留空使用默认官方地址", text: $plaudApiBase)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }

                        HStack(spacing: 8) {
                            Button("保存凭据") {
                                Task {
                                    await appState.savePlaudConfig(
                                        clientId: plaudClientId,
                                        apiKey: plaudApiKey,
                                        apiBase: plaudApiBase
                                    )
                                    plaudApiKey = ""
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(appState.isSavingConfig)

                            Button("测试连接") {
                                Task {
                                    await appState.testPlaudConnection(
                                        clientId: plaudClientId,
                                        apiKey: plaudApiKey
                                    )
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(appState.isTestingPlaud)
                        }

                        if let testRes = appState.lastPlaudTestResult {
                            Text(testRes.ok ? "Plaud 接口校验通过" : (testRes.error ?? testRes.hint ?? "校验未通过"))
                                .font(.caption)
                                .foregroundStyle(testRes.ok ? .green : .orange)
                        }
                    }
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
        }
    }

    private func endpointCopyRow(title: String, value: String, copyLabel: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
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
                .help("复制")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func buildWebhookTestCurl() -> String {
        let token = appState.localPairingToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = #"{"text": "Echooooo Webhook 测试记录：下周二产品演示准备。", "title": "Webhook 测试", "source_app": "webhook", "device_id": "webhook-demo"}"#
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
        appState.showBanner("请在代码仓库的文档目录查看硬件接入说明", isError: false)
    }

    private var foloToyGuideSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("FoloToy 随身录音器接入说明")
                    .font(.headline)
                Spacer()
                Button("关闭") {
                    showFoloToyGuideSheet = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            Text("在设备固件或配置中填写下方的局域网推流地址，连接同一 Wi-Fi 后即可自动将音频回传至 Echooooo。")
                .font(.caption)
                .foregroundStyle(.secondary)

            endpointCopyRow(title: "推流地址", value: wsStreamURL, copyLabel: "推流地址")
        }
        .padding(20)
        .frame(width: 460)
    }

    private func syncPlaudDraftFromConfig() {
        plaudClientId = appState.config.plaudClientId ?? ""
        plaudApiBase = appState.config.plaudApiBase ?? ""
        didSyncPlaudDraft = true
    }
}
