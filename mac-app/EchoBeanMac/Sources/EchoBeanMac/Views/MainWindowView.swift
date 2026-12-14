import SwiftUI
import UniformTypeIdentifiers

struct MainWindowView: View {
    @ObservedObject var appState: AppState
    @State private var showConnectionDetails = false
    @State private var isDropTargeted = false

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            ZStack(alignment: .bottomTrailing) {
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isDropTargeted {
                    globalAudioDropOverlay
                }

                if appState.isUploadingAudioFile || appState.banner != nil {
                    VStack(alignment: .trailing, spacing: 8) {
                        if appState.isUploadingAudioFile {
                            uploadingToast(appState.uploadingFileProgressText ?? "正在上传并转写音频...")
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        if let banner = appState.banner {
                            bannerToast(banner)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .padding(20)
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: appState.banner)
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: appState.isUploadingAudioFile)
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
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 960, minHeight: 660)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(EchoTheme.heroGradient)
                        .frame(width: 34, height: 34)
                    Image(systemName: "waveform")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("录音豆 EchoBean")
                        .font(.headline)
                    Text("随身录音与智能笔记")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)

            List(MainTab.allCases, selection: $appState.selectedTab) { tab in
                NavigationLink(value: tab) {
                    HStack(spacing: 10) {
                        Image(systemName: tab.icon)
                            .font(.body)
                            .foregroundStyle(appState.selectedTab == tab ? EchoTheme.indigoAccent : .secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(tab.rawValue)
                                    .font(.body.weight(.medium))
                                if tab == .hardware && appState.devicesOnlineCount > 0 {
                                    Text("\(appState.devicesOnlineCount)")
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.green)
                                        .clipShape(Capsule())
                                }
                            }
                            Text(tab.subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("sidebar.\(tab.rawValue)")
                }
            }
            .listStyle(.sidebar)

            Divider()

            sidebarStatusFooter
                .padding(12)
        }
        .navigationSplitViewColumnWidth(min: 205, ideal: 235, max: 265)
    }

    private var sidebarStatusFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.processManager.runState.isRunning ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(appState.processManager.runState.label)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
                if appState.processManager.runState.isRunning {
                    Button {
                        Task { await appState.processManager.restartBackend() }
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("重启服务")

                    if case .runningManaged = appState.processManager.runState {
                        Button {
                            appState.processManager.stopBackend()
                        } label: {
                            Image(systemName: "stop.circle")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.borderless)
                        .help("停止服务")
                    }
                } else {
                    Button {
                        Task { await appState.processManager.startBackend() }
                    } label: {
                        Label("启动", systemImage: "play.fill")
                            .font(.caption)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .tint(EchoTheme.tealAccent)
                }
            }

            HStack(spacing: 6) {
                Button {
                    showConnectionDetails.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "info.circle")
                            .font(.caption2)
                        Text("连接详情")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("查看本机与局域网连接地址")
                .popover(isPresented: $showConnectionDetails, arrowEdge: .top) {
                    connectionDetailsPopover
                }

                Spacer()
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var connectionDetailsPopover: some View {
        let localAddr = "http://127.0.0.1:\(appState.processManager.port)"
        let lanAddr = appState.health.map { "http://\($0.lanIP):\($0.port)" }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.processManager.runState.isRunning ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(appState.processManager.runState.detailLabel)
                    .font(.subheadline.weight(.semibold))
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("本机连接地址")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack {
                    Text(localAddr)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        appState.copyToClipboard(localAddr, label: "本机地址")
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }

            if let lanAddr {
                VStack(alignment: .leading, spacing: 6) {
                    Text("手机局域网地址")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    HStack {
                        Text(lanAddr)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        Spacer()
                        Button {
                            appState.copyToClipboard(lanAddr, label: "局域网地址")
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            HStack {
                Button("手机扫码配对") {
                    showConnectionDetails = false
                    appState.openSettingsPairing()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(EchoTheme.indigoAccent)

                Spacer()

                Button("硬件与接入") {
                    showConnectionDetails = false
                    appState.selectedTab = .hardware
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch appState.selectedTab {
        case .workbench:
            WorkbenchView(appState: appState)
        case .hardware:
            HardwareEcosystemView(appState: appState)
        case .knowledge:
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
                        .fill(EchoTheme.indigoAccent.opacity(0.14))
                        .frame(width: 64, height: 64)
                    Image(systemName: "waveform.badge.plus")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(EchoTheme.indigoAccent)
                }

                Text("松开即可导入音频并自动转写")
                    .font(.title3.bold())
                    .foregroundStyle(.primary)

                Text("支持 m4a · mp3 · wav · opus · ogg · aac · flac")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(32)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.95))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .foregroundStyle(EchoTheme.indigoAccent)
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
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(message)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(EchoTheme.indigoAccent.opacity(0.35), lineWidth: 1)
        )
    }

    private func bannerToast(_ banner: BannerNotice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(banner.isError ? .red : .green)
            Text(banner.message)
                .font(.callout)
                .foregroundStyle(.primary)
            Button {
                appState.banner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(banner.isError ? Color.red.opacity(0.35) : Color.green.opacity(0.3), lineWidth: 1)
        )
    }
}
