import SwiftUI
import UniformTypeIdentifiers

struct MainWindowView: View {
    @ObservedObject var appState: AppState
    @State private var isDropTargeted = false

    private var shouldShowBackendWarningBar: Bool {
        guard !appState.processManager.runState.isRunning, appState.health == nil else {
            return false
        }
        if case .starting = appState.processManager.runState {
            return false
        }
        return true
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            ZStack(alignment: .bottomTrailing) {
                VStack(spacing: 0) {
                    if shouldShowBackendWarningBar {
                        backendWarningBar
                    }

                    detailContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if isDropTargeted {
                    globalAudioDropOverlay
                }

                if appState.isUploadingAudioFile || appState.isUploadingRecording || appState.banner != nil {
                    VStack(alignment: .trailing, spacing: 8) {
                        if appState.isUploadingRecording {
                            uploadingToast("正在整理刚才的录音并转为文字...")
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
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
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: appState.isUploadingRecording)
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
            .alert(
                "无法使用麦克风",
                isPresented: Binding(
                    get: { appState.micAlertMessage != nil },
                    set: { if !$0 { appState.micAlertMessage = nil } }
                )
            ) {
                if appState.micAlertNeedsSystemSettings {
                    Button("打开系统设置") {
                        appState.audioRecorder.openMicrophonePrivacySettings()
                        appState.micAlertMessage = nil
                    }
                }
                Button("好的", role: .cancel) {
                    appState.micAlertMessage = nil
                }
            } message: {
                Text(appState.micAlertMessage ?? "")
            }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 960, minHeight: 660)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(EchoTheme.heroGradient)
                        .frame(width: 30, height: 30)
                    Image(systemName: "waveform")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Text("Echooooo")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 10)

            List(MainTab.allCases, selection: $appState.selectedTab) { tab in
                NavigationLink(value: tab) {
                    HStack(spacing: 10) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(appState.selectedTab == tab ? EchoTheme.indigoAccent : .secondary)
                            .frame(width: 20)

                        Text(tab.rawValue)
                            .font(.system(size: 14, weight: .medium))

                        Spacer(minLength: 4)

                        if tab == .devices && appState.devicesOnlineCount > 0 {
                            Text("\(appState.devicesOnlineCount)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.green)
                                .clipShape(Capsule())
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("sidebar.\(tab.rawValue)")
                }
            }
            .listStyle(.sidebar)
        }
        .navigationSplitViewColumnWidth(min: 180, ideal: 205, max: 235)
    }

    private var backendWarningBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text("本地转录服务暂未运行，请点击右侧按钮尝试恢复")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
            Spacer()
            Button("修复") {
                Task {
                    await appState.processManager.restartBackend()
                    await appState.refreshAll(loadConfig: true)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color.yellow.opacity(0.16))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch appState.selectedTab {
        case .records:
            WorkbenchView(appState: appState)
        case .devices:
            HardwareEcosystemView(appState: appState)
        case .sync:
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
