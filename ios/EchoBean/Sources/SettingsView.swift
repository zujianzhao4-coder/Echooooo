import EchoBeanCore
import SwiftUI

/// Tab 3 ("设置"): Consumer-friendly Mac pairing, sync status, Shortcuts guide,
/// and collapsed "高级连接与识别设置" DisclosureGroup hiding all engineering parameters.
struct SettingsView: View {
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var recorder: AudioRecorderManager
    @ObservedObject var playbackController: AudioPlaybackController
    @ObservedObject var watchRelay: WatchRelayManager
    @ObservedObject var passportBLE: PassportBLERelayManager
    let onOpenWearableHub: () -> Void
    let onScannedPairingURL: (String) -> Void
    let onShowToast: (String) -> Void

    @State private var hostInput: String = ""
    @State private var portInput: String = "8765"
    @State private var tokenInput: String = ""
    @State private var nameInput: String = ""
    @State private var showQRScanner = false
    @State private var showAdvancedSettings = false
    @State private var testStatusMessage: String?
    @State private var tokenPromptService: DiscoveredMacService?
    @State private var showTokenPromptAlert = false
    @State private var tokenPromptDraft = ""
    @State private var didUserEditPort = false
    @State private var isSyncingFieldsFromManager = false
    @State private var isDeploying = false

    var body: some View {
        NavigationStack {
            Form {
                connectMacSection
                wearablesAndImportSection
                syncStatusSection
                shortcutShareSection
                aboutSection
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .sheet(isPresented: $showQRScanner) {
                QRScannerView { code in
                    onScannedPairingURL(code)
                    syncFromManager()
                }
            }
            .alert("输入电脑配对口令", isPresented: $showTokenPromptAlert) {
                TextField("输入或粘贴 Mac 配对口令", text: $tokenPromptDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("立即配对连接") {
                    submitTokenPrompt()
                }
                Button("改用扫码配对") {
                    tokenPromptDraft = ""
                    tokenPromptService = nil
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        showQRScanner = true
                    }
                }
                Button("取消", role: .cancel) {
                    tokenPromptDraft = ""
                    tokenPromptService = nil
                }
            } message: {
                let targetName = tokenPromptService?.displayName
                    ?? (syncManager.configuredName.isEmpty ? "你的 Mac" : syncManager.configuredName)
                Text("「\(targetName)」已开启安全配对口令保护。请输入电脑端的配对口令，或直接扫码自动填入。")
            }
            .onAppear {
                syncFromManager()
            }
            .onChange(of: syncManager.configuredHost) { _, _ in
                syncFromManager()
            }
            .onChange(of: syncManager.configuredPort) { _, _ in
                syncFromManager()
            }
            .onChange(of: syncManager.configuredToken) { _, _ in
                syncFromManager()
            }
        }
    }

    // MARK: - 1. 连接电脑

    private var connectMacSection: some View {
        Section {
            connectionStatusRow

            Button {
                showQRScanner = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.body.weight(.semibold))
                    Text("扫码配对电脑")
                        .font(.body.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(EchoBeanTheme.teal, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

            if syncManager.needsPairingAuthPrompt {
                tokenPairingRequiredCard
            }

            if !syncManager.connectionState.isConnected {
                HStack(spacing: 10) {
                    Text("电脑不在身边？可复制 Mac 端配对链接后点击粘贴")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    PasteButton(payloadType: String.self) { items in
                        handlePastedPairingOrToken(items)
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.capsule)
                    .tint(EchoBeanTheme.teal)
                    .controlSize(.small)
                }
            }

            if syncManager.discoveredServices.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在寻找同一 Wi-Fi 下的电脑…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("刷新") {
                        syncManager.startBonjourBrowsing()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.teal)
                }
            } else {
                ForEach(syncManager.discoveredServices) { service in
                    Button {
                        handleServiceTap(service)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: service.tokenRequired && syncManager.configuredToken.isEmpty ? "lock.desktopcomputer" : "desktopcomputer")
                                .font(.body)
                                .foregroundStyle(service.tokenRequired && syncManager.configuredToken.isEmpty ? EchoBeanTheme.amber : EchoBeanTheme.teal)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(service.displayName)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    if service.tokenRequired {
                                        Text("需口令")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(EchoBeanTheme.amber.opacity(0.16), in: Capsule())
                                            .foregroundStyle(EchoBeanTheme.amber)
                                    }
                                }
                                Text(serviceSubtitle(for: service))
                                    .font(.caption)
                                    .foregroundStyle(isConnectedService(service) ? .green : .secondary)
                            }

                            Spacer()

                            if isConnectedService(service) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }

                Button("重新搜索附近的电脑") {
                    syncManager.startBonjourBrowsing()
                }
                .font(.subheadline)
                .foregroundStyle(EchoBeanTheme.teal)
            }

            workbenchEnvironmentOrInstallCard

            DisclosureGroup("高级连接与识别设置", isExpanded: $showAdvancedSettings) {
                advancedSettingsContent
            }
            .font(.subheadline.weight(.medium))
        } header: {
            Text("连接电脑")
        }
    }

    private var tokenPairingRequiredCard: some View {
        let targetName = syncManager.pendingTokenProtectedService?.displayName
            ?? (syncManager.configuredName.isEmpty ? "Mac 电脑" : syncManager.configuredName)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(EchoBeanTheme.amber)
                Text("已发现「\(targetName)」，需要配对口令")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
            }
            Text("该电脑开启了安全访问保护，无法跳过口令自动连接。请扫码或输入电脑端配对口令。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button {
                    showQRScanner = true
                } label: {
                    Label("扫码配对", systemImage: "qrcode.viewfinder")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(EchoBeanTheme.teal, in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button {
                    tokenPromptService = syncManager.pendingTokenProtectedService
                    tokenPromptDraft = syncManager.configuredToken
                    showTokenPromptAlert = true
                } label: {
                    Label("输入口令", systemImage: "key.fill")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(EchoBeanTheme.amber.opacity(0.18), in: Capsule())
                        .foregroundStyle(EchoBeanTheme.amber)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    private func serviceSubtitle(for service: DiscoveredMacService) -> String {
        if isConnectedService(service) {
            return "当前已连接 · \(syncManager.resolvedEndpointLabel)"
        }
        if service.tokenRequired && syncManager.configuredToken.isEmpty {
            return "点击扫码或输入配对口令连接"
        }
        return "点击连接这台电脑"
    }

    private func handleServiceTap(_ service: DiscoveredMacService) {
        if service.tokenRequired && syncManager.configuredToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tokenPromptService = service
            tokenPromptDraft = ""
            showTokenPromptAlert = true
            return
        }
        syncManager.selectDiscoveredService(service)
        onShowToast("正在连接 \(service.displayName)…")
    }

    private func submitTokenPrompt() {
        let cleanToken = tokenPromptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetService = tokenPromptService ?? syncManager.pendingTokenProtectedService
        tokenPromptDraft = ""
        tokenPromptService = nil
        guard !cleanToken.isEmpty else { return }

        if let targetService {
            syncManager.pairDiscoveredService(targetService, token: cleanToken)
            onShowToast("正在验证口令并连接 \(targetService.displayName)…")
        } else {
            syncManager.updateManualEndpoint(
                host: hostInput.isEmpty ? syncManager.configuredHost : hostInput,
                port: Int(portInput.trimmingCharacters(in: .whitespacesAndNewlines)),
                token: cleanToken,
                name: nameInput.isEmpty ? syncManager.configuredName : nameInput,
                explicitPort: syncManager.configuredExplicitPort
            )
            onShowToast("正在验证口令并连接电脑…")
        }
        syncFromManager()
    }

    private static func looksLikeEndpointHostOrURL(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("ws://") || lower.hasPrefix("wss://") {
            return true
        }
        if raw.contains(" ") || raw.contains("\n") || raw.contains("_") || raw.contains("+") || raw.contains("=") {
            return false
        }
        if lower == "localhost" || lower.hasPrefix("localhost:") {
            return true
        }
        // IPv6 literal (e.g. ::1, [fd7a::1]:8765)
        if raw.contains("::") || (raw.hasPrefix("[") && raw.contains("]")) {
            return true
        }
        // Strip optional :port (must be valid numeric port)
        let hostPart: String
        if let colonIdx = raw.lastIndex(of: ":") {
            let portStr = String(raw[raw.index(after: colonIdx)...])
            guard let portNum = Int(portStr), (1...65_535).contains(portNum) else {
                return false
            }
            hostPart = String(raw[..<colonIdx])
        } else {
            hostPart = raw
        }
        guard !hostPart.isEmpty else { return false }

        // Valid IPv4
        let ipv4Parts = hostPart.split(separator: ".", omittingEmptySubsequences: false)
        if ipv4Parts.count == 4,
           ipv4Parts.allSatisfy({ part in
               guard let n = Int(part), (0...255).contains(n) else { return false }
               return part.allSatisfy(\.isNumber)
           }) {
            return true
        }

        // Valid domain name (e.g., my-mac.ts.net, my-mac.local, echo.example.com)
        let labels = hostPart.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, hostPart.count <= 253 else { return false }
        let tld = labels.last ?? ""
        guard (2...12).contains(tld.count), tld.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return false
        }
        // Reject JWT-like or base64 dotted tokens (long segments or mixed-case random tokens)
        if raw.hasPrefix("eyJ") { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    private func handlePastedPairingOrToken(_ items: [String]) {
        guard let raw = items.first?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return
        }
        if raw.lowercased().hasPrefix("echobean://") {
            onScannedPairingURL(raw)
            syncFromManager()
            return
        }
        let isHostOrURL = Self.looksLikeEndpointHostOrURL(raw)
        if !isHostOrURL, let svc = syncManager.pendingTokenProtectedService {
            syncManager.pairDiscoveredService(svc, token: raw)
            syncFromManager()
            onShowToast("已使用粘贴口令尝试配对 \(svc.displayName)…")
        } else if !isHostOrURL, syncManager.needsPairingAuthPrompt, !syncManager.configuredHost.isEmpty {
            tokenPromptDraft = raw
            submitTokenPrompt()
        } else if isHostOrURL, let resolved = EndpointURLResolver.resolve(host: raw, port: nil, explicitPort: false) {
            isSyncingFieldsFromManager = true
            hostInput = resolved.scheme == "https" ? "\(resolved.scheme)://\(resolved.host)\(resolved.basePath)" : resolved.host
            portInput = resolved.port.map(String.init) ?? ""
            didUserEditPort = resolved.hasExplicitPort
            DispatchQueue.main.async {
                isSyncingFieldsFromManager = false
            }
            saveAndTestManualConnection()
        } else if let svc = syncManager.pendingTokenProtectedService {
            syncManager.pairDiscoveredService(svc, token: raw)
            syncFromManager()
            onShowToast("已使用粘贴口令尝试配对 \(svc.displayName)…")
        } else {
            onShowToast("未识别到有效的配对链接或主机地址")
        }
    }

    private var connectionStatusRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text(plainStatusTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)

                Text(plainStatusSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var statusColor: Color {
        switch syncManager.connectionState {
        case .connected: return .green
        case .discovering, .connecting, .offline: return EchoBeanTheme.amber
        case .unconfigured: return .gray
        }
    }

    private var plainStatusTitle: String {
        switch syncManager.connectionState {
        case .connected(let macName, _, _):
            return "已连接电脑：\(macName)"
        case .connecting:
            return "正在连接电脑…"
        case .discovering:
            return "正在寻找同一 Wi-Fi 下的电脑…"
        case .offline(let macName, _, _, _):
            return "暂未连上：\(macName)"
        case .unconfigured:
            return "尚未配对电脑"
        }
    }

    private var plainStatusSubtitle: String {
        switch syncManager.connectionState {
        case .connected:
            return "录音和收藏会自动同步到电脑并转为文字"
        case .connecting, .discovering:
            return "请确认手机和电脑连着同一个 Wi-Fi"
        case .offline, .unconfigured:
            return "离线录制的语音会安全保存在手机里，连上后自动传"
        }
    }

    @ViewBuilder
    private var workbenchEnvironmentOrInstallCard: some View {
        switch syncManager.workbenchAvailability {
        case .connectedHealthy, .connectedNeedsSetup:
            if let env = syncManager.workbenchEnvironmentSnapshot {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: env.missingRequiredComponents.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(env.missingRequiredComponents.isEmpty ? .green : EchoBeanTheme.amber)
                        Text("Mac 本地工作台环境（\(env.runtimeMode == "bundled" ? "独立包" : "源码") · v\(env.version.isEmpty ? "1.6.1" : env.version)）")
                            .font(.caption.weight(.semibold))
                    }
                    HStack(spacing: 8) {
                        envPill("ASR 模型", ready: env.asrReady)
                        envPill("FFmpeg", ready: env.ffmpegReady)
                        envPill("yt-dlp", ready: env.ytDlpReady)
                    }
                    if let firstMissing = env.missingRequiredComponents.first {
                        Button(isDeploying ? "正在向 Mac 下发部署任务…" : "在 Mac 端一键下载并部署缺失环境") {
                            guard !isDeploying else { return }
                            isDeploying = true
                            Task {
                                defer { isDeploying = false }
                                let res = await syncManager.triggerRemoteEnvironmentDeploy(target: firstMissing)
                                onShowToast(res.message)
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isDeploying ? .secondary : EchoBeanTheme.teal)
                        .disabled(isDeploying)
                    }
                }
                .padding(.vertical, 4)
            }
        case .notDetectedOnLAN:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "desktopcomputer.trianglebadge.exclamationmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.amber)
                    Text("尚未在局域网检测到 Mac 本地工作台")
                        .font(.caption.weight(.bold))
                }
                Text("iPhone 录音与标星可离线使用；如需免费离线转写、视频解析和写入 Obsidian，请先在 Mac 安装并打开 Echooooo 工作台：")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button {
                        UIApplication.shared.open(WorkbenchDeploymentSpec.macDmgDownloadURL)
                    } label: {
                        Label("下载 Mac 版 DMG", systemImage: "arrow.down.circle.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoBeanTheme.teal)
                    .controlSize(.small)

                    Button {
                        UIPasteboard.general.string = WorkbenchDeploymentSpec.homebrewInstallCommand
                        onShowToast("已复制下载安装命令")
                    } label: {
                        Label("复制终端命令", systemImage: "terminal")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.vertical, 4)
        case .needsPairing:
            EmptyView()
        }
    }

    private func envPill(_ label: String, ready: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(ready ? Color.green : EchoBeanTheme.amber)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.caption2)
                .foregroundStyle(ready ? .primary : .secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.12), in: Capsule())
    }

    private func isConnectedService(_ service: DiscoveredMacService) -> Bool {
        guard case .connected(let macName, let host, _) = syncManager.connectionState else {
            return false
        }
        if let resolvedHost = service.resolvedHost, resolvedHost == host {
            return true
        }
        return service.displayName.caseInsensitiveCompare(macName) == .orderedSame
    }

    // MARK: - 1.5 穿戴硬件与音频导入

    private var wearablesAndImportSection: some View {
        Section {
            Button {
                onOpenWearableHub()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "wave.3.right")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(passportBLE.isConnected ? EchoBeanTheme.teal : EchoBeanTheme.indigo)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(passportBLE.statusHeadline)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            if passportBLE.isRemoteRecording {
                                Text("录音中")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(EchoBeanTheme.coral.opacity(0.16), in: Capsule())
                                    .foregroundStyle(EchoBeanTheme.coral)
                            }
                        }
                        Text(passportBLE.statusSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer()

                    if passportBLE.receivedSegmentsCount > 0 {
                        Text("+\(passportBLE.receivedSegmentsCount)")
                            .font(.caption2.weight(.bold))
                            .monospacedDigit()
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(EchoBeanTheme.teal.opacity(0.14), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.teal)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 2)

            HStack(spacing: 10) {
                Image(systemName: "applewatch.radiowaves.left.and.right")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(watchRelay.isPaired && watchRelay.isWatchAppInstalled ? EchoBeanTheme.teal : EchoBeanTheme.indigo)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(watchRelay.statusHeadline)
                        .font(.subheadline.weight(.semibold))
                    Text(watchRelay.statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer()

                if watchRelay.receivedRecordingsCount > 0 {
                    Text("+\(watchRelay.receivedRecordingsCount)")
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(EchoBeanTheme.teal.opacity(0.14), in: Capsule())
                        .foregroundStyle(EchoBeanTheme.teal)
                }
            }
            .padding(.vertical, 2)

            Button {
                onOpenWearableHub()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "tray.and.arrow.down.fill")
                        .font(.body)
                        .foregroundStyle(EchoBeanTheme.teal)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Plaud / 语音备忘录导入与硬件中心")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text("支持 .m4a/.mp3/.wav/.opus/.ogg/.flac，零订阅离线可用")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        } header: {
            Text("穿戴硬件与录音导入")
        } footer: {
            Text("未连接 Mac 时，录音、本地回放、重点标记及音频导入均可完全独立运行。")
        }
    }

    // MARK: - 2. 同步状态

    private var syncStatusSection: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(syncManager.totalPendingCount > 0
                         ? "待同步 \(syncManager.totalPendingCount) 项"
                         : "全部内容已同步")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()

                    Text(syncManager.totalPendingCount > 0
                         ? "连上电脑后会自动上传并转为文字"
                         : "手机里的录音和收藏都已传到电脑")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    Task {
                        let ok = await syncManager.checkHealthAndSyncIfReady()
                        onShowToast(ok ? "已完成同步" : "暂未连上电脑，内容仍安全保存在手机")
                    }
                } label: {
                    HStack(spacing: 5) {
                        if syncManager.isSyncing {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.caption.weight(.semibold))
                        }
                        Text(syncManager.isSyncing ? "同步中" : "立即全部同步")
                            .font(.caption.weight(.bold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(EchoBeanTheme.teal, in: Capsule())
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(syncManager.isSyncing)
            }
            .padding(.vertical, 2)

            NavigationLink {
                SyncQueueView(syncManager: syncManager, playbackController: playbackController)
            } label: {
                HStack {
                    Text("查看待同步列表")
                        .font(.subheadline)
                    Spacer()
                    if syncManager.totalPendingCount > 0 {
                        Text("\(syncManager.totalPendingCount)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("同步状态")
        }
    }

    // MARK: - 3. 从抖音/小红书一键收藏

    private var shortcutShareSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                guideStepRow(number: "1", text: "仓库内置可直接导入的快捷指令文件：shortcuts/Echooooo_Clip.shortcut（共享菜单一键收藏）与 Echooooo_Highlight.shortcut（快速标重点）。")
                guideStepRow(number: "2", text: "在 Mac 上对 .shortcut 执行个人签名或打开导入快捷指令（详见 EchoBean_Share_Guide.md），隔空投送至 iPhone 即可一步添加；若发布者提供了 iCloud 快捷指令链接也可直接安装。")
                guideStepRow(number: "3", text: "在抖音、小红书、B站、YouTube 或小宇宙点「分享 → 存入 Echooooo」，或复制链接后在「录音 / 记录」页轻点「粘贴」即可自动提炼。")
            }
            .padding(.vertical, 4)
        } header: {
            Text("一键收录视频、播客与网页")
        }
    }

    // MARK: - 4. 关于 Echooooo

    private var appVersionDisplay: String {
        let short = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "1.6.1"
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return build.isEmpty ? "v\(short)" : "v\(short) (\(build))"
    }

    private var aboutSection: some View {
        Section {
            HStack {
                Text("当前版本")
                Spacer()
                Text(appVersionDisplay)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if let privacyURL = URL(string: "https://github.com/zujianzhao4-coder/Echooooo/blob/main/SECURITY.md") {
                Link(destination: privacyURL) {
                    HStack {
                        Label("隐私与本地存储说明", systemImage: "lock.shield")
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            if let supportURL = URL(string: "https://github.com/zujianzhao4-coder/Echooooo/issues") {
                Link(destination: supportURL) {
                    HStack {
                        Label("帮助与问题反馈", systemImage: "questionmark.circle")
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        } header: {
            Text("关于 Echooooo")
        } footer: {
            Text("Echooooo 默认将录音与知识保存在您的设备本地，绝不未经允许上传云端。")
        }
    }

    private func guideStepRow(number: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.caption2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(EchoBeanTheme.teal, in: Circle())

            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Collapsed Advanced Settings (Technical Parameters Safely Hidden Here)

    @ViewBuilder
    private var advancedSettingsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("手动连接（局域网 / Tailscale / HTTPS）")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)

            TextField("Mac 地址（如 192.168.1.20 或 https://mac.ts.net）", text: $hostInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .onChange(of: hostInput) { _, newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if (trimmed.hasPrefix("https://") || trimmed.hasPrefix("wss://")),
                       !didUserEditPort,
                       portInput == "8765" {
                        isSyncingFieldsFromManager = true
                        portInput = ""
                        DispatchQueue.main.async {
                            isSyncingFieldsFromManager = false
                        }
                    }
                }

            TextField("端口（HTTPS 可留空，局域网默认 8765）", text: $portInput)
                .keyboardType(.numberPad)
                .onChange(of: portInput) { _, _ in
                    if !isSyncingFieldsFromManager {
                        didUserEditPort = true
                    }
                }

            Text("异地组网支持直接填入 Tailscale HTTPS（https://节点.ts.net）或 MagicDNS（节点.ts.net）；若使用 Tailscale Funnel / Serve，端口留空即可。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            SecureField("配对 Token（未设置可留空）", text: $tokenInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            TextField("Mac 显示名称（可选）", text: $nameInput)

            Button("保存并测试连接") {
                saveAndTestManualConnection()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(EchoBeanTheme.teal)

            if let testStatusMessage {
                Text(testStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let health = syncManager.serverHealth {
                let engineName = EchoBeanTheme.asrDisplayName(health.asrEngine)
                let asr = health.asrReady == true ? "\(engineName) 就绪" : "识别引擎未就绪"
                let ytdlp = health.ytDlpReady == true ? "视频解析就绪" : "视频解析缺失"
                Text("服务端状态：\(asr) · \(ytdlp)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            Text("VAD 语音检测与音质（16kHz · 48kbps AAC · Bonjour _echobean._tcp）")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("人声触发阈值")
                        .font(.caption)
                    Spacer()
                    Text("\(Int(recorder.vadThresholdDBFS)) dBFS")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $recorder.vadThresholdDBFS, in: -60 ... -20, step: 1)
                    .tint(EchoBeanTheme.teal)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("句末延留保护（Hangover）")
                        .font(.caption)
                    Spacer()
                    Text(String(format: "%.1f 秒", recorder.hangoverDuration))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $recorder.hangoverDuration, in: 1.0 ... 4.5, step: 0.5)
                    .tint(EchoBeanTheme.teal)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("单段最大时长")
                        .font(.caption)
                    Spacer()
                    Text("\(Int(recorder.maxChunkDuration)) 秒")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $recorder.maxChunkDuration, in: 60 ... 300, step: 30)
                    .tint(EchoBeanTheme.teal)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("快捷指令 URL Scheme")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                Text("echobean://clip?url=... · echobean://highlight?note=...")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: - Helpers

    private func syncFromManager() {
        isSyncingFieldsFromManager = true
        hostInput = syncManager.configuredHost
        let lowerHost = syncManager.configuredHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if (lowerHost.hasPrefix("https://") || lowerHost.hasPrefix("wss://")) && !syncManager.configuredExplicitPort {
            portInput = ""
        } else {
            portInput = String(syncManager.configuredPort)
        }
        didUserEditPort = syncManager.configuredExplicitPort
        tokenInput = syncManager.configuredToken
        nameInput = syncManager.configuredName
        DispatchQueue.main.async {
            isSyncingFieldsFromManager = false
        }
    }

    private func saveAndTestManualConnection() {
        let trimmedHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerHost = trimmedHost.lowercased()
        let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let isHTTPSHost = lowerHost.hasPrefix("https://") || lowerHost.hasPrefix("wss://")

        let resolvedPort: Int?
        let explicitPort: Bool
        if trimmedPort.isEmpty {
            resolvedPort = nil
            explicitPort = false
        } else if let parsed = Int(trimmedPort), (1...65_535).contains(parsed) {
            if isHTTPSHost && parsed == URLSchemeParser.defaultPort && !didUserEditPort {
                resolvedPort = nil
                explicitPort = false
            } else {
                resolvedPort = parsed
                explicitPort = true
            }
        } else {
            resolvedPort = isHTTPSHost ? nil : URLSchemeParser.defaultPort
            explicitPort = false
        }

        syncManager.updateManualEndpoint(
            host: trimmedHost,
            port: resolvedPort,
            token: tokenInput,
            name: nameInput,
            explicitPort: explicitPort
        )
        syncFromManager()
        Task {
            let ok = await syncManager.checkHealthAndSyncIfReady()
            if ok {
                testStatusMessage = "连接成功，已开始同步。"
            } else if case .offline(_, _, _, let reason) = syncManager.connectionState, !reason.isEmpty {
                testStatusMessage = "连接失败：\(reason)"
            } else {
                testStatusMessage = "连接失败，请确认电脑端已开启并在同一网络或 Tailscale 下。"
            }
        }
    }
}
