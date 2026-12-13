import SwiftUI

struct ConnectPairView: View {
    @ObservedObject var appState: AppState

    private var lanURL: String {
        if let h = appState.health {
            return "http://\(h.lanIP):\(h.port)"
        }
        return "http://127.0.0.1:\(appState.processManager.port)"
    }

    private var stats: DailyStats {
        appState.daily?.stats ?? .empty
    }

    var body: some View {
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
                    Text("EchoBean 录音豆控制台")
                        .font(.title2.bold())
                    StatusPill(
                        text: appState.processManager.runState.label,
                        color: appState.processManager.runState.isRunning ? .green : .orange
                    )
                }
                Text("本地零丢失录音转录 · 跨端视频知识蒸馏 · Obsidian & NotebookLM 自动同步")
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
                title: "今日语音切片",
                value: "\(stats.audioChunks)",
                subtitle: "实录语音 \(EchoTheme.formatSeconds(stats.speechSec))",
                icon: "mic.fill",
                tint: EchoTheme.indigoAccent
            )
            StatMetricCard(
                title: "已省静音时长",
                value: EchoTheme.formatSeconds(stats.savedSilenceSec),
                subtitle: "端侧 VAD 自动跳过空白",
                icon: "waveform.path.ecg",
                tint: EchoTheme.tealAccent
            )
            StatMetricCard(
                title: "视频收录数",
                value: "\(stats.clipsCount)",
                subtitle: "YouTube / B站 / 小红书",
                icon: "play.rectangle.fill",
                tint: .purple
            )
            StatMetricCard(
                title: "高光打标数",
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
                    Label("本地服务与引擎状态", systemImage: "server.rack")
                        .font(.headline)
                    Spacer()
                    controlButtons
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                    GridRow {
                        Text("服务地址 (LAN)").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Text(lanURL)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                            Button {
                                appState.copyToClipboard(lanURL, label: "局域网地址")
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .help("复制局域网服务地址")
                        }
                    }

                    GridRow {
                        Text("Bonjour 发现").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            if appState.bonjourMonitor.isBroadcasting {
                                StatusPill(
                                    text: "广播中 (_echobean._tcp)",
                                    color: .green,
                                    icon: "dot.radiowaves.left.and.right"
                                )
                                if let name = appState.bonjourMonitor.discoveredServiceName {
                                    Text(name)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                StatusPill(
                                    text: appState.health != nil ? "后端在线（等待 mDNS）" : "未检测到广播",
                                    color: appState.health != nil ? .blue : .secondary,
                                    icon: "antenna.radiowaves.left.and.right.slash"
                                )
                            }
                        }
                    }

                    GridRow {
                        Text("ASR 语音引擎").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            let engine = appState.health?.asrEngine ?? appState.config.asrEngine
                            let ready = appState.health?.asrReady ?? false
                            StatusPill(
                                text: ready ? "\(engine) 就绪" : "\(engine) 未就绪",
                                color: ready ? .green : .orange,
                                icon: ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                            )
                            if let model = appState.health?.asrModel, !model.isEmpty {
                                Text(model)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    GridRow {
                        Text("媒体处理工具").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            StatusPill(
                                text: "yt-dlp",
                                color: (appState.health?.ytDlpReady ?? false) ? .green : .orange,
                                icon: (appState.health?.ytDlpReady ?? false) ? "checkmark" : "xmark"
                            )
                            StatusPill(
                                text: "ffmpeg",
                                color: (appState.health?.ffmpegReady ?? false) ? .green : .orange,
                                icon: (appState.health?.ffmpegReady ?? false) ? "checkmark" : "xmark"
                            )
                        }
                    }

                    GridRow {
                        Text("后端仓库目录").foregroundStyle(.secondary)
                        if let repo = appState.processManager.resolvedRepoPath {
                            Text(repo)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            HStack(spacing: 8) {
                                Text("未定位 backend/")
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
        EchoCard {
            VStack(spacing: 12) {
                HStack {
                    Label("iPhone 扫码配对", systemImage: "qrcode.viewfinder")
                        .font(.headline)
                    Spacer()
                }

                let pairingURL = appState.health?.pairingURL ?? ""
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

                    Text("打开 iPhone「录音豆」App 扫描此二维码，自动绑定局域网地址与 Token。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Text(pairingURL)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity)
                        .background(Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 8))

                    Button {
                        appState.copyToClipboard(pairingURL, label: "配对链接")
                    } label: {
                        Label("复制配对链接", systemImage: "link")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "qrcode")
                            .font(.system(size: 56))
                            .foregroundStyle(.tertiary)
                            .frame(width: 192, height: 192)
                            .background(Color.primary.opacity(0.04))
                            .clipShape(RoundedRectangle(cornerRadius: 12))

                        Text(appState.processManager.runState.isRunning ? "正在获取配对二维码..." : "启动后端服务后将自动生成配对二维码")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        if !appState.processManager.runState.isRunning {
                            Button("启动本地后端") {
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
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}
