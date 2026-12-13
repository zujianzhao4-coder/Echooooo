import EchoBeanCore
import SwiftUI

/// Pairing, Bonjour discovery, manual LAN/Tailscale setup, and VAD sensitivity settings.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss

    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var recorder: AudioRecorderManager
    let onScannedPairingURL: (String) -> Void

    @State private var hostInput: String = ""
    @State private var portInput: String = "8765"
    @State private var tokenInput: String = ""
    @State private var nameInput: String = ""
    @State private var showQRScanner = false
    @State private var testStatusMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        showQRScanner = true
                    } label: {
                        Label("扫描 Mac 配对二维码", systemImage: "qrcode.viewfinder")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.teal)
                    }

                    connectionStatusRow
                } header: {
                    Text("Mac 连接状态")
                }

                Section {
                    if syncManager.discoveredServices.isEmpty {
                        HStack {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在搜索局域网内的 _echobean._tcp …")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(syncManager.discoveredServices) { service in
                            Button {
                                syncManager.selectDiscoveredService(service)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(service.displayName)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text(service.resolvedHost ?? service.serviceName)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if service.tokenRequired {
                                        Image(systemName: "lock.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }

                    Button("重新扫描局域网服务") {
                        syncManager.startBonjourBrowsing()
                    }
                    .font(.subheadline)
                } header: {
                    Text("Bonjour 自动发现")
                }

                Section {
                    TextField("Mac 局域网 / Tailscale IP（如 192.168.1.20）", text: $hostInput)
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
                    .fontWeight(.semibold)
                    .foregroundStyle(EchoBeanTheme.teal)

                    if let testStatusMessage {
                        Text(testStatusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("手动配置（LAN / Tailscale）")
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("人声触发阈值")
                            Spacer()
                            Text("\(Int(recorder.vadThresholdDBFS)) dBFS")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $recorder.vadThresholdDBFS, in: -60 ... -20, step: 1)
                            .tint(EchoBeanTheme.teal)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("句末延留保护（Hangover）")
                            Spacer()
                            Text(String(format: "%.1f 秒", recorder.hangoverDuration))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $recorder.hangoverDuration, in: 1.0 ... 4.5, step: 0.5)
                            .tint(EchoBeanTheme.teal)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("单切片最大时长")
                            Spacer()
                            Text("\(Int(recorder.maxChunkDuration)) 秒")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $recorder.maxChunkDuration, in: 60 ... 300, step: 30)
                            .tint(EchoBeanTheme.teal)
                    }
                } header: {
                    Text("VAD 语音检测与音质")
                } footer: {
                    Text("默认 -48 dBFS 适配手持/桌面自然说话（已启用硬件 AGC）；后台自动过滤无效静音，而手动「切一片送转」与「结束本场」会强制保留 ≥0.4s 录音并送转（16kHz · 48kbps AAC）。")
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("URL Scheme 快捷指令接口")
                            .font(.subheadline.weight(.medium))
                        Text("echobean://clip?url=... · echobean://highlight?note=... · echobean://pair?host=...")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("快捷指令与共享表单")
                }
            }
            .navigationTitle("连接与录音设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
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

    private var connectionStatusRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text(statusTitle)
                    .font(.subheadline.weight(.medium))
                if let health = syncManager.serverHealth {
                    let engineName = EchoBeanTheme.asrDisplayName(health.asrEngine)
                    let asr = health.asrReady == true ? "\(engineName) 就绪" : "ASR 未就绪"
                    let ytdlp = health.ytDlpReady == true ? "yt-dlp 就绪" : "yt-dlp 缺失"
                    Text("\(asr) · \(ytdlp)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var statusColor: Color {
        switch syncManager.connectionState {
        case .connected: return .green
        case .discovering, .connecting: return .orange
        case .offline: return .red
        case .unconfigured: return .gray
        }
    }

    private var statusTitle: String {
        switch syncManager.connectionState {
        case .unconfigured:
            return "尚未配对 Mac 服务端"
        case .discovering:
            return "正在搜索局域网 Mac"
        case .connecting:
            return "正在连接 \(syncManager.configuredHost)"
        case .connected(let macName, let host, let port):
            return "已连接：\(macName) (\(host):\(port))"
        case .offline(let macName, _, _, let reason):
            return "离线：\(macName)（\(reason)）"
        }
    }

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
            testStatusMessage = ok ? "连接成功，已触发离线队列同步。" : "连接失败，请确认 Mac 端正在运行且在同一网络 / Tailscale 下。"
        }
    }
}
