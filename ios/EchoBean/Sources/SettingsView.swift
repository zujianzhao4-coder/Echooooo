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

    var body: some View {
        NavigationStack {
            Form {
                connectMacSection
                wearablesAndImportSection
                syncStatusSection
                shortcutShareSection
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .sheet(isPresented: $showQRScanner) {
                QRScannerView { code in
                    onScannedPairingURL(code)
                    syncFromManager()
                }
            }
            .onAppear {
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
                        syncManager.selectDiscoveredService(service)
                        onShowToast("正在连接 \(service.displayName)…")
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "desktopcomputer")
                                .font(.body)
                                .foregroundStyle(EchoBeanTheme.teal)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(service.displayName)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(isConnectedService(service) ? "当前已连接" : "点击连接这台电脑")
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

            DisclosureGroup("高级连接与识别设置", isExpanded: $showAdvancedSettings) {
                advancedSettingsContent
            }
            .font(.subheadline.weight(.medium))
        } header: {
            Text("连接电脑")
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
                guideStepRow(number: "1", text: "在抖音、小红书或 B 站看到想留下的内容，点「分享」→「复制链接」。")
                guideStepRow(number: "2", text: "打开录音豆「录音」页，点底部的「粘贴链接收内容」就能自动整理。")
                guideStepRow(number: "3", text: "也可以在苹果「快捷指令」里设置共享菜单，点分享时直接「存入录音豆」。")
            }
            .padding(.vertical, 4)
        } header: {
            Text("从抖音/小红书一键收藏")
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
            Text("手动连接（局域网 / Tailscale）")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)

            TextField("Mac IP（如 192.168.1.20）", text: $hostInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            TextField("端口（默认 8765）", text: $portInput)
                .keyboardType(.numberPad)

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
        hostInput = syncManager.configuredHost
        portInput = String(syncManager.configuredPort)
        tokenInput = syncManager.configuredToken
        nameInput = syncManager.configuredName
    }

    private func saveAndTestManualConnection() {
        let port = Int(portInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? URLSchemeParser.defaultPort
        syncManager.updateManualEndpoint(
            host: hostInput,
            port: port,
            token: tokenInput,
            name: nameInput
        )
        Task {
            let ok = await syncManager.checkHealthAndSyncIfReady()
            testStatusMessage = ok ? "连接成功，已开始同步。" : "连接失败，请确认电脑端已开启并在同一网络下。"
        }
    }
}
