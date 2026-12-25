import SwiftUI

struct ConnectPairView: View {
    @ObservedObject var appState: AppState
    var embedded: Bool = false
    @State private var showConnectionDetails = false
    @State private var pairingTokenDraft = ""
    @AppStorage("echobean.pairingRouteMode") private var pairingRouteModeRaw: String = PairingQRRouteMode.lan.rawValue
    @AppStorage("echobean.customRemoteHost") private var customRemoteHost: String = ""

    private var routeModeBinding: Binding<PairingQRRouteMode> {
        Binding(
            get: { PairingQRRouteMode(rawValue: pairingRouteModeRaw) ?? .lan },
            set: { pairingRouteModeRaw = $0.rawValue }
        )
    }

    private var activeRouteMode: PairingQRRouteMode {
        PairingQRRouteMode(rawValue: pairingRouteModeRaw) ?? .lan
    }

    private var localURL: String {
        "http://127.0.0.1:\(appState.processManager.port)"
    }

    private var lanURL: String {
        if let h = appState.health {
            return "http://\(h.lanIP):\(h.port)"
        }
        return localURL
    }

    private var stats: DailyStats {
        appState.daily?.stats ?? .empty
    }

    var body: some View {
        Group {
            if embedded {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 16) {
                        serverStatusCard
                            .frame(maxWidth: .infinity)
                        pairingQRCard
                            .frame(width: 310)
                    }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        heroHeader
                        statsRow
                        HStack(alignment: .top, spacing: 16) {
                            serverStatusCard
                                .frame(maxWidth: .infinity)
                            pairingQRCard
                                .frame(width: 340)
                        }
                    }
                    .padding(24)
                }
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .onAppear {
            appState.bonjourMonitor.startIfNeeded()
            pairingTokenDraft = appState.localPairingToken
        }
        .onChange(of: appState.localPairingToken) { _, newToken in
            if pairingTokenDraft != newToken {
                pairingTokenDraft = newToken
            }
        }
    }

    private var heroHeader: some View {
        HStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(EchoTheme.heroGradient)
                    .frame(width: 56, height: 56)
                Image(systemName: "waveform")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text("手机扫码配对")
                        .font(.title2.bold())
                    StatusPill(
                        text: appState.processManager.runState.label,
                        color: appState.processManager.runState.isRunning ? .green : .orange
                    )
                }
                Text("手机录音自动传回电脑 · 链接快速收藏 · 自动整理每日笔记")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await appState.refreshAll(loadConfig: true) }
            } label: {
                Label("刷新状态", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(appState.isLoadingRefresh)
        }
    }

    private var statsRow: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
            StatMetricCard(
                title: "今日录音",
                value: "\(stats.audioChunks)",
                subtitle: "有效说话 \(EchoTheme.formatSeconds(stats.speechSec))",
                icon: "mic.fill",
                tint: EchoTheme.indigoAccent
            )
            StatMetricCard(
                title: "录音时长",
                value: EchoTheme.formatDurationMMSS(stats.speechSec),
                subtitle: "今日有效录音累计时长",
                icon: "waveform.path.ecg",
                tint: EchoTheme.tealAccent
            )
            StatMetricCard(
                title: "视频与文章",
                value: "\(stats.clipsCount)",
                subtitle: "YouTube / B站 / 小红书 / 抖音",
                icon: "play.rectangle.fill",
                tint: .purple
            )
            StatMetricCard(
                title: "重点标记",
                value: "\(stats.highlightsCount)",
                subtitle: "关键灵感重点标记",
                icon: "star.fill",
                tint: EchoTheme.amberHighlight
            )
        }
    }

    private var serverStatusCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("连接状态与就绪检查", systemImage: "checkmark.shield")
                        .font(.headline)
                    Spacer()
                    controlButtons
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                    GridRow {
                        Text("自动发现附近手机").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            if appState.bonjourMonitor.isBroadcasting {
                                StatusPill(
                                    text: "已开启，手机可自动发现",
                                    color: .green,
                                    icon: "dot.radiowaves.left.and.right"
                                )
                            } else {
                                StatusPill(
                                    text: appState.health != nil ? "已开启本地连接（也可直接扫码）" : "等待服务启动",
                                    color: appState.health != nil ? .blue : .secondary,
                                    icon: "dot.radiowaves.left.and.right"
                                )
                            }
                        }
                    }

                    GridRow {
                        Text("自动转文字").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            let ready = appState.health?.asrReady ?? false
                            StatusPill(
                                text: ready ? "已就绪 · 自动转文字" : "暂未就绪 · 请在设置检查",
                                color: ready ? .green : .orange,
                                icon: ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                            )
                            if !ready {
                                Button("检查引擎") {
                                    appState.selectedTab = .settings
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                        }
                    }

                    GridRow {
                        Text("视频与音频处理").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            StatusPill(
                                text: "视频链接解析",
                                color: (appState.health?.ytDlpReady ?? false) ? .green : .orange,
                                icon: (appState.health?.ytDlpReady ?? false) ? "checkmark" : "xmark"
                            )
                            StatusPill(
                                text: "音频格式处理",
                                color: (appState.health?.ffmpegReady ?? false) ? .green : .orange,
                                icon: (appState.health?.ffmpegReady ?? false) ? "checkmark" : "xmark"
                            )
                        }
                    }

                    GridRow {
                        Text("无线连接提示").foregroundStyle(.secondary)
                        Text("请确保 iPhone 与这台 Mac 连在同一个 Wi-Fi 下；连上后手机录完音会自动传回。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    GridRow {
                        Text("配对安全口令").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            SecureField(
                                appState.pairingAuthRequired ? "请输入服务端配对口令以恢复连接" : "可选：本地服务端配对口令",
                                text: $pairingTokenDraft
                            )
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(maxWidth: 210)
                            .onSubmit {
                                Task { await appState.applyPairingTokenAndReconnect(pairingTokenDraft) }
                            }
                            Button("应用") {
                                Task { await appState.applyPairingTokenAndReconnect(pairingTokenDraft) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            if !appState.localPairingToken.isEmpty {
                                Button("清空") {
                                    pairingTokenDraft = ""
                                    Task { await appState.applyPairingTokenAndReconnect("") }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }

                    if !appState.processManager.isBundledRuntimeAvailable && appState.processManager.resolvedRepoPath == nil {
                        GridRow {
                            Text("程序目录").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Text("未定位到程序目录")
                                    .foregroundStyle(.red)
                                Button("选择目录...") {
                                    appState.processManager.chooseRepoFolderViaPanel()
                                }
                                .buttonStyle(.link)
                            }
                        }
                    }
                }
                .font(.callout)
            }
        }
    }

    private var controlButtons: some View {
        HStack(spacing: 8) {
            if !appState.processManager.runState.isRunning {
                Button {
                    Task { await appState.processManager.startBackend() }
                } label: {
                    Label("启动服务", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(EchoTheme.tealAccent)
            } else {
                Button {
                    Task { await appState.processManager.restartBackend() }
                } label: {
                    Label("重启", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.bordered)

                if case .runningManaged = appState.processManager.runState {
                    Button(role: .destructive) {
                        appState.processManager.stopBackend()
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private var pairingQRCard: some View {
        let qrPayload = PairingQRHelper.resolve(
            mode: activeRouteMode,
            health: appState.health,
            fallbackPort: appState.processManager.port,
            token: appState.localPairingToken,
            customRemoteHost: customRemoteHost
        )
        let pairingURL = qrPayload.pairingURL

        return EchoCard {
            VStack(spacing: 12) {
                HStack {
                    Label("iPhone 扫码配对", systemImage: "qrcode.viewfinder")
                        .font(.headline)
                    Spacer()
                    if activeRouteMode == .remote, qrPayload.isDetectedTailscale {
                        Text(qrPayload.isHTTPS ? "HTTPS 已就绪" : "Tailscale 已就绪")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background((qrPayload.isHTTPS ? Color.green : Color.blue).opacity(0.14))
                            .foregroundStyle(qrPayload.isHTTPS ? .green : .blue)
                            .clipShape(Capsule())
                    }
                }

                Picker("连接网络模式", selection: routeModeBinding) {
                    ForEach(PairingQRRouteMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if activeRouteMode == .remote {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("可选：自定义远程域名/IP（如 https://mac.example.com）", text: $customRemoteHost)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                            if !customRemoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button("恢复默认") {
                                    customRemoteHost = ""
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }

                        if appState.health?.hasTailscale == true, customRemoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let labelPrefix = (appState.health?.tailscaleHTTPSURL != nil) ? "Tailscale HTTPS：" : "Tailscale IP："
                            Text("\(labelPrefix)\(qrPayload.displayEndpoint)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        } else if customRemoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("在 Mac 开启 Tailscale（或运行 tailscale serve --bg \(appState.health?.port ?? appState.processManager.port)），或在上方输入隧道地址（https://...）即可生成异地配对码。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !pairingURL.isEmpty, let qrImage = QRCodeRenderer.render(string: pairingURL, size: 200) {
                    Image(nsImage: qrImage)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                        .frame(width: 192, height: 192)
                        .padding(12)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)

                    Text(
                        activeRouteMode == .remote
                            ? "出门在外或异地网络下，打开 iPhone「Echooooo」扫一扫，即可直连这台 Mac。"
                            : "打开 iPhone「Echooooo」App 扫一扫，即可自动连上这台电脑，无需手动输入。"
                    )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Button {
                        appState.copyToClipboard(pairingURL, label: activeRouteMode == .remote ? "异地配对链接" : "配对链接")
                    } label: {
                        Label(activeRouteMode == .remote ? "复制异地配对链接" : "复制配对链接", systemImage: "link")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                    .controlSize(.regular)
                    .frame(minHeight: 32)

                    ExpandableSectionCard("连接地址与配对详情", icon: "link", isExpanded: $showConnectionDetails, isNested: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("局域网地址")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(lanURL)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                                Button {
                                    appState.copyToClipboard(lanURL, label: "局域网地址")
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.caption2)
                                }
                                .buttonStyle(.borderless)
                            }

                            if let tsDisplay = appState.health?.tailscaleHTTPSURL ?? appState.health?.tailscaleIP.map({ "http://\($0):\(appState.health?.port ?? appState.processManager.port)" }) {
                                HStack {
                                    Text("Tailscale 地址")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(tsDisplay)
                                        .font(.caption2.monospaced())
                                        .textSelection(.enabled)
                                    Button {
                                        appState.copyToClipboard(tsDisplay, label: "Tailscale 地址")
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }

                            HStack {
                                Text("本机地址")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(localURL)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                                Button {
                                    appState.copyToClipboard(localURL, label: "本机地址")
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.caption2)
                                }
                                .buttonStyle(.borderless)
                            }

                            Text(pairingURL)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .padding(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.primary.opacity(0.04))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: activeRouteMode == .remote ? "globe.badge.chevron.backward" : "qrcode")
                            .font(.system(size: 56))
                            .foregroundStyle(.tertiary)
                            .frame(width: 192, height: 192)
                            .background(Color.primary.opacity(0.04))
                            .clipShape(RoundedRectangle(cornerRadius: 12))

                        Text(
                            activeRouteMode == .remote
                                ? "暂未检测到 Tailscale，请在上方填入 HTTPS 隧道 / Tailscale 地址，或先在 Mac 登录 Tailscale。"
                                : (appState.processManager.runState.isRunning ? "正在生成配对二维码..." : "启动服务后将自动生成配对二维码")
                        )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        if activeRouteMode == .lan, !appState.processManager.runState.isRunning {
                            Button("启动服务") {
                                Task { await appState.processManager.startBackend() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
        }
    }
}

private struct StatMetricCard: View {
    let title: String
    let value: String
    let subtitle: String
    let icon: String
    let tint: Color

    var body: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: icon)
                        .font(.subheadline)
                        .foregroundStyle(tint)
                }
                Text(value)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}
