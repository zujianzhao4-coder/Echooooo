import SwiftUI

struct FeishuSyncCard: View {
    @ObservedObject var appState: AppState

    @State private var feishuEnabled: Bool = false
    @State private var webhookURL: String = ""
    @State private var webhookSecret: String = ""
    @State private var autoPushDaily: Bool = false
    @State private var appId: String = ""
    @State private var appSecret: String = ""
    @State private var feishuDomain: String = "feishu"
    @State private var docFolderToken: String = ""
    @State private var bitableAppToken: String = ""
    @State private var bitableTableId: String = ""
    @State private var useLarkCli: Bool = true
    @State private var genericWebhookURL: String = ""
    @State private var minuteLinkInput: String = ""
    @State private var showOpenAPIDrawer: Bool = false
    @State private var didSyncDraft = false
    @State private var isHydratingDraft = false

    private var statusBadge: (String, Color) {
        if let st = appState.feishuStatus {
            if st.webhookConfigured || st.openapiConfigured {
                return ("已配置", .green)
            }
            if st.larkCli?.authenticated == true {
                return ("本机 CLI 已登录", .green)
            }
        }
        if !webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ("已填写", DesignTokens.Colors.accent)
        }
        return ("未配置", .secondary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("团队协同与飞书生态")
                .font(.headline)

            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 12) {
                        EchoAssetImage(.ecosystemFeishu, size: 38, cornerRadius: 9)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("飞书 / Lark 双向打通")
                                    .font(.subheadline.weight(.semibold))
                                StatusPill(text: statusBadge.0, color: statusBadge.1)
                            }
                            Text("最简接入只需粘贴「飞书群自定义机器人 Webhook」，每日总结自动推群；也支持导入飞书妙记 / 云文档。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $feishuEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .onChange(of: feishuEnabled) { _, newValue in
                                guard !isHydratingDraft else { return }
                                Task { await saveFeishuPatch(enabledOverride: newValue) }
                            }
                    }

                    // 1-Step Custom Bot Webhook Row
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("https://open.feishu.cn/open-apis/bot/v2/hook/...", text: $webhookURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)

                            SecureField(
                                (appState.config.feishuWebhookSecret ?? "").isEmpty ? "签名密钥（可选）" : "密钥已保存（***）",
                                text: $webhookSecret
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .frame(width: 150)
                        }

                        HStack(spacing: 8) {
                            Toggle("每日总结生成后自动推送至飞书群", isOn: $autoPushDaily)
                                .font(.caption)
                                .toggleStyle(.switch)
                                .controlSize(.small)

                            Spacer()

                            Button("保存") {
                                Task { await saveFeishuPatch() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button(appState.isTestingFeishu ? "发送中…" : "测试连通") {
                                Task {
                                    await saveFeishuPatch()
                                    await appState.testFeishuWebhookConnection(webhookURL: webhookURL, secret: webhookSecret)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(appState.isTestingFeishu || webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            Button(appState.isPushingFeishu ? "推送中…" : "推送今日简报") {
                                Task {
                                    await saveFeishuPatch()
                                    await appState.pushDailySummaryToFeishu()
                                }
                            }
                            .buttonStyle(TactilePressButtonStyle(background: DesignTokens.Colors.accent, cornerRadius: 8))
                            .disabled(appState.isPushingFeishu || (webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && genericWebhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                        }
                    }

                    Divider()

                    // Feishu Minutes / Docx / Wiki quick import
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .foregroundStyle(DesignTokens.Colors.accent)
                        TextField("粘贴飞书妙记 / 云文档 / 知识库链接一键导入工作台", text: $minuteLinkInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .onSubmit {
                                let link = minuteLinkInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !link.isEmpty else { return }
                                Task {
                                    await appState.syncFeishuMinute(urlOrToken: link)
                                    minuteLinkInput = ""
                                }
                            }

                        Button(appState.isSyncingFeishuMinute ? "拉取中…" : "导入妙记/文档") {
                            let link = minuteLinkInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !link.isEmpty else { return }
                            Task {
                                await appState.syncFeishuMinute(urlOrToken: link)
                                minuteLinkInput = ""
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(appState.isSyncingFeishuMinute || minuteLinkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let msg = appState.lastFeishuActionMessage, !msg.isEmpty {
                        Text(msg)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    DisclosureGroup(isExpanded: $showOpenAPIDrawer) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                TextField("自建应用 App ID（cli_xxx）", text: $appId)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                                SecureField(
                                    (appState.config.feishuAppSecret ?? "").isEmpty ? "App Secret" : "App Secret（已保存）",
                                    text: $appSecret
                                )
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                                Picker("", selection: $feishuDomain) {
                                    Text("飞书 (CN)").tag("feishu")
                                    Text("Lark (Intl)").tag("lark")
                                }
                                .frame(width: 115)
                            }

                            HStack(spacing: 8) {
                                TextField("多维表格 App Token（可选）", text: $bitableAppToken)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                                TextField("Table ID（可选）", text: $bitableTableId)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                                    .frame(width: 150)
                            }

                            TextField("飞书云文档目标文件夹 Folder Token（可选，留空保存到根目录）", text: $docFolderToken)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)

                            HStack(spacing: 8) {
                                TextField("通用 Webhook（Notion / n8n / 钉钉 / 企微 JSON 推送，可选）", text: $genericWebhookURL)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                                Toggle("复用本机 lark-cli", isOn: $useLarkCli)
                                    .font(.caption)
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                            }

                            HStack(spacing: 8) {
                                Button("保存高级凭证") {
                                    Task { await saveFeishuPatch() }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(DesignTokens.Colors.accent)
                                .controlSize(.small)

                                Button(appState.isExportingFeishuDoc ? "生成中…" : "生成今日飞书云文档") {
                                    Task {
                                        await saveFeishuPatch()
                                        await appState.exportDailyToFeishuDoc()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(appState.isExportingFeishuDoc || appId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                Button(appState.isExportingFeishuBitable ? "写入中…" : "写入多维表格") {
                                    Task {
                                        await saveFeishuPatch()
                                        await appState.exportDailyToFeishuBitable()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(appState.isExportingFeishuBitable || bitableAppToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                if appState.feishuStatus?.larkCli?.installed == true {
                                    Button("加载最近飞书妙记") {
                                        Task { await appState.loadFeishuMinutes() }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }

                            if !appState.feishuMinutes.isEmpty {
                                VStack(spacing: 5) {
                                    ForEach(appState.feishuMinutes.prefix(6)) { minute in
                                        HStack {
                                            Text(minute.title)
                                                .font(.caption2.weight(.medium))
                                                .lineLimit(1)
                                            Spacer()
                                            if minute.alreadySynced {
                                                StatusPill(text: "已导入", color: .green)
                                            } else {
                                                Button("导入") {
                                                    Task { await appState.syncFeishuMinute(urlOrToken: minute.url) }
                                                }
                                                .buttonStyle(.bordered)
                                                .controlSize(.mini)
                                            }
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(DesignTokens.Colors.subtleSurface)
                                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    }
                                }
                            }
                        }
                        .padding(.top, 8)
                    } label: {
                        HStack(spacing: 6) {
                            Text("企业自建应用 / 多维表格 / 飞书妙记高级配置")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            if appState.feishuStatus?.larkCli?.authenticated == true {
                                StatusPill(text: "lark-cli 已就绪", color: .green)
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
            )
        }
        .onAppear {
            syncDraftFromConfig()
            Task { await appState.refreshFeishuStatus(verifyLarkCLI: true) }
        }
        .onChange(of: appState.config) { _, _ in
            if !didSyncDraft { syncDraftFromConfig() }
        }
    }

    private func syncDraftFromConfig() {
        isHydratingDraft = true
        defer { isHydratingDraft = false }
        let cfg = appState.config
        feishuEnabled = cfg.feishuEnabled ?? false
        webhookURL = cfg.feishuWebhookUrl ?? ""
        autoPushDaily = cfg.feishuAutoPushDaily ?? false
        appId = cfg.feishuAppId ?? ""
        let rawDomain = (cfg.feishuDomain ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        feishuDomain = rawDomain.contains("lark") ? "lark" : "feishu"
        docFolderToken = cfg.feishuDocFolderToken ?? ""
        bitableAppToken = cfg.feishuBitableAppToken ?? ""
        bitableTableId = cfg.feishuBitableTableId ?? ""
        useLarkCli = cfg.feishuUseLarkCli ?? true
        genericWebhookURL = cfg.genericWebhookUrl ?? ""
        if appState.hasLoadedInitialConfig {
            didSyncDraft = true
        }
    }

    private func saveFeishuPatch(enabledOverride: Bool? = nil) async {
        var patch = ConfigPatchPayload()
        let effEnabled = enabledOverride ?? (feishuEnabled || !webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !appId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        feishuEnabled = effEnabled
        patch.feishuEnabled = effEnabled
        patch.feishuWebhookUrl = webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanWhSecret = webhookSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanWhSecret.isEmpty && cleanWhSecret != "***" {
            patch.feishuWebhookSecret = cleanWhSecret
        }
        patch.feishuAutoPushDaily = autoPushDaily
        patch.feishuAppId = appId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAppSecret = appSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanAppSecret.isEmpty && cleanAppSecret != "***" {
            patch.feishuAppSecret = cleanAppSecret
        }
        patch.feishuDomain = feishuDomain
        patch.feishuDocFolderToken = docFolderToken.trimmingCharacters(in: .whitespacesAndNewlines)
        patch.feishuBitableAppToken = bitableAppToken.trimmingCharacters(in: .whitespacesAndNewlines)
        patch.feishuBitableTableId = bitableTableId.trimmingCharacters(in: .whitespacesAndNewlines)
        patch.feishuUseLarkCli = useLarkCli
        patch.genericWebhookUrl = genericWebhookURL.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            let saved = try await appState.apiClient.patchConfig(patch, token: appState.localPairingToken)
            appState.config = saved
            webhookSecret = ""
            appSecret = ""
            await appState.refreshFeishuStatus(verifyLarkCLI: false)
            appState.showBanner("飞书与 Webhook 配置已保存", isError: false)
        } catch {
            appState.showBanner("保存飞书配置失败：\(error.localizedDescription)", isError: true)
        }
    }
}
