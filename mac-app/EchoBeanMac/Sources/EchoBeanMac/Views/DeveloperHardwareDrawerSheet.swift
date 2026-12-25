import AppKit
import SwiftUI

private enum DeveloperDrawerTab: String, CaseIterable, Identifiable {
    case discovery = "自动发现与配置"
    case diagnostics = "端到端调试"
    case integrations = "文档与凭据"

    var id: String { rawValue }
}

private enum ExportSnippetFormat: String, CaseIterable, Identifiable {
    case esp32Header = "config.h (ESP32)"
    case envFile = ".env (脚本 / 桥接)"

    var id: String { rawValue }
}

struct DeveloperHardwareDrawerSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: DeveloperDrawerTab = .discovery
    @State private var exportFormat: ExportSnippetFormat = .esp32Header
    @State private var showManualLANEndpoints: Bool = false
    @State private var showWebhookExample: Bool = false
    @State private var simulateTriggerSummary: Bool = false

    @State private var plaudClientId: String = ""
    @State private var plaudApiKey: String = ""
    @State private var plaudApiBase: String = ""
    @State private var didSyncPlaudDraft = false

    private var activeLANIP: String {
        let ip = appState.health?.lanIP.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ip.isEmpty ? "127.0.0.1" : ip
    }

    private var activePort: Int {
        appState.health?.port ?? appState.processManager.port
    }

    private var bonjourServiceName: String {
        appState.health?.bonjourService ?? "_echobean._tcp.local."
    }

    private var mdnsHostname: String {
        let h = appState.health?.mdnsHostname ?? ""
        if !h.isEmpty { return h }
        let fallback = (appState.health?.hostname ?? ProcessInfo.processInfo.hostName)
            .split(separator: ".").first.map(String.init) ?? "mac"
        return "\(fallback).local"
    }

    private var mdnsAddress: String {
        "\(mdnsHostname):\(activePort)"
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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DesignTokens.Colors.accent.opacity(0.11))
                        .frame(width: 36, height: 36)
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("开发者工具与硬件联调")
                        .font(.headline)
                    Text("优先使用 Bonjour 自动发现 · 支持一键导出配置与端到端模拟推流")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("完成") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }

            Picker("开发者分页", selection: $selectedTab) {
                ForEach(DeveloperDrawerTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch selectedTab {
                    case .discovery:
                        discoveryAndExportTab
                    case .diagnostics:
                        diagnosticsAndLogsTab
                    case .integrations:
                        integrationsAndDocsTab
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(20)
        .frame(width: 640, height: 580)
        .onAppear {
            appState.bonjourMonitor.startIfNeeded()
            if !didSyncPlaudDraft {
                plaudClientId = appState.config.plaudClientId ?? ""
                plaudApiBase = appState.config.plaudApiBase ?? ""
                didSyncPlaudDraft = true
            }
            Task { await appState.refreshHardwareEvents() }
        }
    }

    // MARK: - Tab 1: Auto-Discovery & Zero-Copy Config Export

    private var discoveryAndExportTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Primary: Bonjour / mDNS
            EchoCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Bonjour / mDNS 自动发现（推荐）", systemImage: "dot.radiowaves.left.and.right")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        StatusPill(
                            text: appState.bonjourMonitor.isBroadcasting ? "广播中" : "已就绪",
                            color: .green
                        )
                    }

                    Text("固件只需填写 host = \"auto\"，回家连接同一 Wi-Fi 后会自动解析这台 Mac 的实时地址，路由器换 IP 也不会失联。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        endpointCopyTile(title: "Bonjour 服务类型", value: bonjourServiceName, copyLabel: "Bonjour 服务名")
                        endpointCopyTile(title: "mDNS 本机域名", value: mdnsAddress, copyLabel: "mDNS 域名")
                    }

                    let hasToken = !appState.localPairingToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    HStack(spacing: 8) {
                        Image(systemName: hasToken ? "lock.shield.fill" : "lock.open.fill")
                            .font(.caption)
                            .foregroundStyle(hasToken ? EchoTheme.tealAccent : .secondary)
                        Text(hasToken ? "设备校验口令：已开启（配对写入时会自动携带）" : "设备校验口令：未设置（同局域网免密自动接入）")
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
                }
            }

            // One-click firmware config generator
            EchoCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("一键生成固件 / 桥接配置", systemImage: "doc.text.magnifyingglass")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Picker("配置格式", selection: $exportFormat) {
                            ForEach(ExportSnippetFormat.allCases) { fmt in
                                Text(fmt.rawValue).tag(fmt)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 250)
                    }

                    let snippet = generatedConfigSnippet(for: exportFormat)
                    Text(snippet)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DesignTokens.Colors.subtleSurface)
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
                        )

                    HStack {
                        Text("已自动启用自动发现（host = auto），无需硬编码局域网 IP。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            appState.copyToClipboard(snippet, label: exportFormat.rawValue)
                        } label: {
                            Label("一键复制配置", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DesignTokens.Colors.accent)
                        .controlSize(.small)
                    }
                }
            }

            // Manual IP fallback (collapsed by default!)
            ExpandableSectionCard(
                "手动局域网地址（跨网段 / 路由器禁用 mDNS 时兜底）",
                icon: "network",
                isExpanded: $showManualLANEndpoints,
                isNested: false
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    endpointCopyRow(title: "WebSocket 实时流地址", value: wsStreamURL, copyLabel: "WebSocket 流地址")
                    endpointCopyRow(title: "音频上传接口地址", value: httpIngestURL, copyLabel: "音频上传地址")
                    endpointCopyRow(title: "Webhook 自动化推送地址", value: webhookURL, copyLabel: "Webhook 地址")

                    ExpandableSectionCard("Webhook 测试命令 (curl)", icon: "terminal", isExpanded: $showWebhookExample, isNested: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(buildWebhookTestCurl())
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(DesignTokens.Colors.subtleSurface)
                                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.control))

                            Button("复制测试命令") {
                                appState.copyToClipboard(buildWebhookTestCurl(), label: "Webhook 测试命令")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: End-to-End Diagnostics & Live Events

    private var diagnosticsAndLogsTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            // One-click simulate card
            EchoCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("硬件连接测试", systemImage: "waveform.badge.magnifyingglass")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        StatusPill(
                            text: appState.obsidianEnabled ? "联动 Obsidian" : "仅本地入库",
                            color: appState.obsidianEnabled ? .green : .secondary
                        )
                    }

                    Text("无需物理设备或敲终端命令：直接向本地服务发送 1 条模拟随身录音器记录，立即验证「设备上线 → 记录入库 → 自动总结 → Obsidian 同步」完整流程。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        Toggle(isOn: $simulateTriggerSummary) {
                            Text("立即同步触发今日 AI 总结")
                                .font(.caption)
                        }
                        .toggleStyle(.checkbox)

                        Spacer()

                        Button {
                            Task {
                                await appState.simulateHardwareTest(triggerSummary: simulateTriggerSummary)
                            }
                        } label: {
                            if appState.isSimulatingHardware {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("发送测试中...")
                                }
                            } else {
                                Label("发送 1 条模拟硬件录音", systemImage: "paperplane.fill")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(EchoTheme.tealAccent)
                        .controlSize(.regular)
                        .disabled(appState.isSimulatingHardware)
                    }
                }
            }

            // Live hardware event log
            EchoCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("实时接入与同步日志", systemImage: "list.bullet.rectangle.portrait")
                            .font(.subheadline.weight(.semibold))
                        Text("\(appState.hardwareEvents.count) 条")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            Task { await appState.refreshHardwareEvents() }
                        } label: {
                            if appState.isLoadingHardwareEvents {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("刷新", systemImage: "arrow.clockwise")
                                    .font(.caption)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(appState.isLoadingHardwareEvents)
                    }

                    if appState.hardwareEvents.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "tray")
                                .font(.title3)
                                .foregroundStyle(.tertiary)
                            Text("暂无硬件接入记录")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text("点击上方「发送 1 条模拟硬件录音」或插入设备后，这里的实时日志会立刻刷新。")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    } else {
                        VStack(spacing: 6) {
                            ForEach(appState.hardwareEvents.prefix(20)) { event in
                                HStack(alignment: .top, spacing: 10) {
                                    Text(event.displayTime)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 38, alignment: .leading)

                                    StatusPill(
                                        text: event.kindLabel,
                                        color: colorForEventKind(event.kind, status: event.status)
                                    )
                                    .fixedSize(horizontal: true, vertical: false)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(event.summary)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                        if !event.deviceName.isEmpty || !event.deviceId.isEmpty {
                                            Text(event.deviceName.isEmpty ? event.deviceId : "\(event.deviceName) · \(event.deviceId)")
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }

                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(DesignTokens.Colors.subtleSurface)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 3: Plaud Partner Credentials & Hardware Docs

    private var integrationsAndDocsTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            EchoCard {
                VStack(alignment: .leading, spacing: 12) {
                    Label("ESP Web Tools 一键网页刷机", systemImage: "bolt.shield.fill")
                        .font(.subheadline.weight(.semibold))

                    Text("插上 FoloToy AI Passport 或 ESP32 开发板，在 Chrome / Edge 浏览器中即可免命令行一键烧录 Echooooo 固件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        Button {
                            appState.openURL("https://zujianzhao4-coder.github.io/Echooooo/flasher/")
                        } label: {
                            Label("打开 ESP Web Tools 网页刷机", systemImage: "globe")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DesignTokens.Colors.accent)
                        .controlSize(.small)

                        Button {
                            openDoc(relativePaths: ["docs/flasher/index.html"])
                        } label: {
                            Label("打开本地刷机页", systemImage: "doc.richtext")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            EchoCard {
                VStack(alignment: .leading, spacing: 12) {
                    Label("硬件固件与协议文档", systemImage: "book.closed.fill")
                        .font(.subheadline.weight(.semibold))

                    Text("支持基于 ESP32-C3（FoloToy AI Passport）与 ESP32-S3 的开源硬件，已内置 mDNS 自动发现与 USB 串口一键配网协议（ECHOBEAN_PROV）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        Button {
                            openDoc(relativePaths: ["docs/FOLOTOY_AI_PASSPORT.md"])
                        } label: {
                            Label("FoloToy 接入文档", systemImage: "doc.text")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            openDoc(relativePaths: ["docs/ESP32_HARDWARE.md", "docs/ESP32_PROTOCOL.md"])
                        } label: {
                            Label("ESP32 固件与串口协议", systemImage: "cpu")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            openDoc(relativePaths: ["docs/PLAUD_ADAPTER.md"])
                        } label: {
                            Label("Plaud 桥接说明", systemImage: "creditcard")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            EchoCard {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Plaud Partner 开发者凭据（可选）", systemImage: "key.fill")
                        .font(.subheadline.weight(.semibold))

                    Text("个人用户无需填写凭据，在主界面直接绑定 Plaud 导出目录即可零门槛自动导入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        GridRow {
                            Text("Client ID").font(.caption).foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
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
                        .buttonStyle(.borderedProminent)
                        .tint(DesignTokens.Colors.accent)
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

                        if let testRes = appState.lastPlaudTestResult {
                            Text(testRes.ok ? "Plaud 接口校验通过" : (testRes.error ?? testRes.hint ?? "校验未通过"))
                                .font(.caption)
                                .foregroundStyle(testRes.ok ? .green : .orange)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func colorForEventKind(_ kind: String, status: String) -> Color {
        if status.lowercased() == "error" { return .red }
        switch kind.lowercased() {
        case "auto_summary": return .purple
        case "simulate": return EchoTheme.tealAccent
        case "ingest", "watch_folder": return .green
        case "device_register": return DesignTokens.Colors.accent
        default: return .secondary
        }
    }

    private func endpointCopyTile(title: String, value: String, copyLabel: String) -> some View {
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
                Spacer(minLength: 2)
                Button {
                    appState.copyToClipboard(value, label: copyLabel)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
                .help("复制")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(DesignTokens.Colors.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
            .background(DesignTokens.Colors.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func generatedConfigSnippet(for format: ExportSnippetFormat) -> String {
        let token = appState.localPairingToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let ssid = appState.hardwareDiscovery.currentWiFiSSID.isEmpty ? "YOUR_WIFI_SSID" : appState.hardwareDiscovery.currentWiFiSSID
        switch format {
        case .esp32Header:
            return """
            #pragma once
            #define WIFI_SSID             "\(ssid)"
            #define WIFI_PASS             "YOUR_WIFI_PASSWORD"
            #define ECHOBEAN_HOST         "auto"  // Bonjour _echobean._tcp 自动发现
            #define ECHOBEAN_PORT         \(activePort)
            #define ECHOBEAN_DEVICE_TOKEN "\(token)"
            #define ECHOBEAN_DEVICE_NAME  "Echooooo 随身豆"
            """
        case .envFile:
            return """
            ECHOBEAN_BONJOUR_SERVICE=_echobean._tcp.local.
            ECHOBEAN_MDNS_HOST=\(mdnsHostname)
            ECHOBEAN_PORT=\(activePort)
            ECHOBEAN_SERVER_URL=http://\(mdnsAddress)
            ECHOBEAN_PAIRING_TOKEN=\(token)
            """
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

    private func openDoc(relativePaths: [String]) {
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
                    NSWorkspace.shared.open(URL(fileURLWithPath: candidate))
                    return
                }
            }
        }
        appState.showBanner("请在代码仓库的 docs/ 目录查看详细接入文档", isError: false)
    }
}
