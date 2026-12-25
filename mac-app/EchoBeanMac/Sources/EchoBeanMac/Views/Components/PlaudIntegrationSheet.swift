import AppKit
import SwiftUI

struct PlaudIntegrationSheet: View {
    enum ModeTab: String, CaseIterable, Identifiable {
        case cloud = "官方账号直连"
        case local = "蓝牙与导出目录"
        case partner = "Partner SDK"

        var id: String { rawValue }
    }

    @ObservedObject var appState: AppState
    @ObservedObject var discovery: HardwareDiscoveryService
    @ObservedObject var passportBLE: PassportBLEMacManager
    let onDismiss: () -> Void

    @State private var activeTab: ModeTab = .cloud
    @State private var preferLocalASR: Bool = false
    @State private var clientIdInput: String = ""
    @State private var apiKeyInput: String = ""
    @State private var apiBaseInput: String = "https://platform.plaud.ai/developer/api"
    @State private var userIdInput: String = "echobean-user"
    @State private var didInitFields = false
    @State private var isHydratingFields = false

    private var bridgeCommand: String {
        let port = appState.health?.port ?? appState.processManager.port
        return "python3 scripts/plaud_bridge.py --mode watch --dir ~/Documents/Plaud --server http://127.0.0.1:\(port)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerRow

            Picker("", selection: $activeTab) {
                ForEach(ModeTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)

            switch activeTab {
            case .cloud:
                officialCloudSection
            case .local:
                localAndBluetoothSection
            case .partner:
                partnerSDKSection
            }
        }
        .padding(20)
        .frame(width: 580)
        .onAppear {
            if !didInitFields {
                isHydratingFields = true
                didInitFields = true
                preferLocalASR = appState.config.plaudPreferLocalAsr ?? false
                clientIdInput = appState.config.plaudClientId ?? ""
                let rawBase = (appState.config.plaudApiBase ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                apiBaseInput = rawBase.isEmpty ? "https://platform.plaud.ai/developer/api" : rawBase
                let rawUid = (appState.config.plaudUserId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                userIdInput = rawUid.isEmpty ? "echobean-user" : rawUid
                Task { @MainActor in
                    isHydratingFields = false
                }
            }
            Task {
                discovery.scanSuggestedExportFolders()
                await appState.refreshPlaudOAuthStatus()
                if appState.plaudOAuthStatus?.connected == true && appState.plaudRecordings.isEmpty {
                    await appState.loadPlaudRecordings()
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 12) {
            ZStack {
                AcousticRippleRings(
                    color: DesignTokens.Colors.accent,
                    isActive: appState.isStartingPlaudOAuth || appState.isSyncingPlaud || passportBLE.isScanningPlaudNearby,
                    baseSize: 42
                )
                EchoAssetImage(.devicePlaudNote, size: 52, cornerRadius: 12)
            }
            .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("Plaud 官方生态与设备同步")
                        .font(.headline)
                    StatusPill(
                        text: appState.plaudOAuthStatus?.connected == true ? "官方已连接" : "支持 1 键直连",
                        color: appState.plaudOAuthStatus?.connected == true ? .green : DesignTokens.Colors.accent
                    )
                }
                Text("通过 Plaud 官方 OAuth 账号直拉录音与云端转写，或搭配 Mac 蓝牙扫描与导出目录自动导入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            Button("关闭", action: onDismiss)
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
        }
    }

    private var officialCloudSection: some View {
        let oauth = appState.plaudOAuthStatus
        let connected = oauth?.connected == true

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(connected ? "已登录 Plaud：\(oauth?.userLabel.isEmpty == false ? oauth!.userLabel : "个人账号")" : "免申请开发者凭证，直接授权你的 Plaud 账号")
                            .font(.subheadline.weight(.semibold))
                        Text(
                            connected
                                ? "可直接从 Plaud 云端拉取新录音、分享链接或转写文稿进入 Echooooo。"
                                : (oauth?.flowStatus == "awaiting_browser" ? "请在已打开的浏览器页面点击同意授权…" : "使用官方 OAuth 2.0 + PKCE 协议本地保存令牌，不经第三方服务器。")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()

                    if connected {
                        Button("断开") {
                            Task { await appState.disconnectPlaudOAuth() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button {
                            Task { await appState.startPlaudOAuthLogin() }
                        } label: {
                            HStack(spacing: 6) {
                                if appState.isStartingPlaudOAuth {
                                    ProgressView().controlSize(.small).scaleEffect(0.75)
                                } else {
                                    Image(systemName: "person.badge.key.fill")
                                }
                                Text(appState.isStartingPlaudOAuth ? "等待授权…" : "一键连接 Plaud")
                            }
                        }
                        .buttonStyle(TactilePressButtonStyle(background: DesignTokens.Colors.accent, cornerRadius: 8))
                        .disabled(appState.isStartingPlaudOAuth)
                    }
                }

                if let flowErr = oauth?.flowError, !flowErr.isEmpty {
                    Text(flowErr)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
            .padding(12)
            .background(DesignTokens.Colors.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack {
                Toggle("同步后仍用本地 SenseVoice 重新转写音频", isOn: $preferLocalASR)
                    .font(.caption)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .onChange(of: preferLocalASR) { _, newValue in
                        guard !isHydratingFields else { return }
                        Task {
                            var patch = ConfigPatchPayload()
                            patch.plaudPreferLocalAsr = newValue
                            if let saved = try? await appState.apiClient.patchConfig(patch, token: appState.localPairingToken) {
                                appState.config = saved
                            }
                        }
                    }

                Spacer()

                if connected {
                    Button {
                        Task { await appState.loadPlaudRecordings() }
                    } label: {
                        Label(appState.isLoadingPlaudRecordings ? "刷新中…" : "刷新列表", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isLoadingPlaudRecordings)

                    Button {
                        Task { await appState.syncPlaudRecordings(limit: 10) }
                    } label: {
                        HStack(spacing: 4) {
                            if appState.isSyncingPlaud {
                                ProgressView().controlSize(.small).scaleEffect(0.7)
                            }
                            Text(appState.isSyncingPlaud ? "同步中…" : "一键导入未同步")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)
                    .controlSize(.small)
                    .disabled(appState.isSyncingPlaud)
                }
            }

            if connected {
                if appState.isLoadingPlaudRecordings && appState.plaudRecordings.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取 Plaud 云端录音列表…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 100)
                } else if appState.plaudRecordings.isEmpty {
                    VStack(spacing: 6) {
                        Text("暂未读取到 Plaud 云端录音")
                            .font(.caption.weight(.medium))
                        Text("请先在手机 Plaud App 内将卡片录音同步至云端，然后点击右上角刷新。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 90)
                    .background(DesignTokens.Colors.subtleSurface.opacity(0.6))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(appState.plaudRecordings) { item in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                        HStack(spacing: 8) {
                                            if item.durationSec > 0 {
                                                Text(EchoTheme.formatSeconds(item.durationSec))
                                            }
                                            if !item.recordedAt.isEmpty {
                                                Text(String(item.recordedAt.prefix(16)).replacingOccurrences(of: "T", with: " "))
                                            }
                                            if item.hasTranscript {
                                                Text("含官方文稿")
                                                    .foregroundStyle(DesignTokens.Colors.accent)
                                            }
                                        }
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    if item.alreadySynced {
                                        StatusPill(text: "已导入", color: .green)
                                    } else {
                                        Button("导入") {
                                            Task { await appState.syncPlaudRecordings(fileIds: [item.fileId]) }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .disabled(appState.isSyncingPlaud)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(DesignTokens.Colors.subtleSurface)
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                        }
                    }
                    .frame(maxHeight: 205)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "link.badge.plus")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.accent)
                Text("快捷技巧：授权后，在工作台剪藏框直接粘贴 `web.plaud.ai/s/...` 分享链接也能直接解析。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var localAndBluetoothSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("附近 Plaud 硬件蓝牙感知（0x504C / 0x1910）", systemImage: "dot.radiowaves.left.and.right")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button {
                        passportBLE.scanNearbyPlaudDevices(durationSec: 6.0)
                    } label: {
                        HStack(spacing: 4) {
                            if passportBLE.isScanningPlaudNearby {
                                ProgressView().controlSize(.small).scaleEffect(0.7)
                            }
                            Text(passportBLE.isScanningPlaudNearby ? "扫描中…" : "扫描附近 Plaud")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(passportBLE.isScanningPlaudNearby)
                }

                if passportBLE.nearbyPlaudDevices.isEmpty {
                    Text("按下 Plaud Note / NotePin 指示灯唤醒蓝牙后点击扫描。现代 Plaud 固件采用加密协议与 App 配对，本机检测到硬件后建议用上方官方账号同步或导出目录零损导入。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(passportBLE.nearbyPlaudDevices) { dev in
                        HStack {
                            Image(systemName: "wave.3.right.circle.fill")
                                .foregroundStyle(DesignTokens.Colors.accent)
                            Text(dev.name)
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text("信号 \(dev.rssi) dBm")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            StatusPill(text: "附近在线", color: .green)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(DesignTokens.Colors.subtleSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .padding(12)
            .background(DesignTokens.Colors.subtleSurface.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 8) {
                Text("本地 / iCloud 导出目录自动监听（零鉴权）")
                    .font(.subheadline.weight(.semibold))

                if !discovery.suggestedExportFolders.isEmpty {
                    ForEach(discovery.suggestedExportFolders) { folder in
                        let bound = (appState.watchFolderStatus?.folders ?? appState.config.watchFolders ?? []).contains(folder.path)
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(folder.label).font(.caption.weight(.semibold))
                                Text(EchoTheme.friendlyPathDisplay(folder.path))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(bound ? "已监听" : "绑定监听") {
                                Task { await appState.addWatchFolder(folder.path, forceEnable: true) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(bound)
                        }
                        .padding(8)
                        .background(DesignTokens.Colors.subtleSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        Task { await appState.addWatchFolderViaPanel() }
                    } label: {
                        Label("选择文件夹…", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)
                    .controlSize(.small)

                    Button("复制开源桥接命令") {
                        appState.copyToClipboard(bridgeCommand, label: "plaud_bridge.py 命令")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var partnerSDKSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("适用于拥有 Plaud Developer Portal 企业/合作应用凭证的团队，严格执行官方 `partner/access-token` -> `users/access-token` 两步交换。")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                TextField("Client ID", text: $clientIdInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)

                SecureField(
                    (appState.config.plaudApiKey ?? "").isEmpty ? "Secret Key" : "已保存（输入新密钥可覆盖）",
                    text: $apiKeyInput
                )
                .textFieldStyle(.roundedBorder)
                .font(.caption)

                HStack(spacing: 8) {
                    TextField("Developer API Base", text: $apiBaseInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    TextField("User ID", text: $userIdInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .frame(width: 140)
                }

                HStack(spacing: 8) {
                    Button("保存凭证") {
                        Task {
                            var updated = appState.config
                            updated.plaudClientId = clientIdInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            updated.plaudApiBase = apiBaseInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            updated.plaudUserId = userIdInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            await appState.saveConfig(
                                updated,
                                newAPIKey: nil,
                                newASRAPIKey: nil,
                                newPlaudAPIKey: apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(appState.isTestingPlaud ? "校验中…" : "测试两步 Partner Token") {
                        Task {
                            var updated = appState.config
                            updated.plaudClientId = clientIdInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            updated.plaudApiBase = apiBaseInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            updated.plaudUserId = userIdInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            await appState.saveConfig(
                                updated,
                                newAPIKey: nil,
                                newASRAPIKey: nil,
                                newPlaudAPIKey: apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                            await appState.testPlaudConnection(clientId: clientIdInput, apiKey: apiKeyInput)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)
                    .controlSize(.small)
                    .disabled(appState.isTestingPlaud)

                    Spacer()
                }

                if let testRes = appState.lastPlaudTestResult {
                    Text(testRes.ok ? "✓ 官方两步 Token 交换验证通过" : (testRes.error ?? testRes.hint ?? "校验未通过"))
                        .font(.caption2)
                        .foregroundStyle(testRes.ok ? .green : .orange)
                }
            }
            .padding(12)
            .background(DesignTokens.Colors.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}
