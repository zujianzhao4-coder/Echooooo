import SwiftUI

struct SetupSettingsView: View {
    @ObservedObject var appState: AppState

    @State private var draftConfig: BackendConfig = .default
    @State private var apiKeyInput: String = ""
    @State private var asrAPIKeyInput: String = ""
    @State private var didSyncDraft = false

    private let asrOptions = ASREngineCatalog.options
    private let cloudASRPresets = ASREngineCatalog.cloudPresets
    private let llmProviders = ["auto", "dsh", "openai_compat", "offline"]
    private let presetLLMModels = ["deepseek-chat", "deepseek-v4.1-flash"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("iPhone 装机与后端配置")
                    .font(.title2.bold())

                iphoneInstallGuideCard
                asrConfigCard
                deepSeekConfigCard
                settingsFormCard
                liveLogDrawerCard
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { syncDraftFromAppState() }
        .onChange(of: appState.config) { _, newVal in
            if !didSyncDraft {
                draftConfig = newVal
                didSyncDraft = true
            }
        }
    }

    // MARK: - iPhone Free Sideload & Shortcuts Guide

    private var iphoneInstallGuideCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("iPhone 无付费开发者账号装机指南", systemImage: "iphone.gen3")
                        .font(.headline)
                    Spacer()
                    StatusPill(text: "无需 ¥688 开发者账号", color: .green, icon: "checkmark.seal.fill")
                }

                VStack(alignment: .leading, spacing: 10) {
                    guideStep(
                        badge: "方式 A",
                        title: "Xcode Personal Team 免费真机直装（30 秒）",
                        detail: "1. 用数据线将 iPhone 连到本机 Mac。\n2. 打开项目中的 ios/EchoBean.xcodeproj，在 Signing & Capabilities 中登录个人 Apple ID（选择 Personal Team）。\n3. 按下 Cmd + R 构建安装；首次在 iPhone「设置 → 通用 → VPN 与设备管理」中信任开发者证书即可运行（每 7 天免费重签）。"
                    )

                    guideStep(
                        badge: "方式 B",
                        title: "SideStore / AltStore Wi-Fi 7 天自动续签（免插线）",
                        detail: "1. 首次通过 Mac 上 AltServer / SideStore 将 EchoBean IPA 装入 iPhone。\n2. 在 iPhone 开启 SideStore 配合 StosVPN / WireGuard 隧道。\n3. 只要连上家庭 Wi-Fi，后台会在到期前自动续签，彻底摆脱 7 天插线烦恼。"
                    )

                    guideStep(
                        badge: "快捷指令",
                        title: "iOS 快捷指令「存入录音豆」Share Sheet 配置",
                        detail: "1. 在 iPhone「快捷指令」App 新建指令，开启「在共享表单中显示」，接收类型为「URL」与「文本」。\n2. 添加操作「URL」：echobean://clip?url=[快捷指令输入]（也可直接调用 POST http://<Mac_LAN_IP>:8765/api/clip）。\n3. 添加「打开 URL」或「获取 URL 内容」；之后在 YouTube / B 站 / 小红书点击「分享 → 存入录音豆」即可秒传 Mac 转录。"
                    )
                }
            }
        }
    }

    private func guideStep(badge: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(badge)
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(EchoTheme.indigoAccent)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - ASR Provider Switching (Local Zero-Cost / Low-Cost Cloud API)

    private var asrConfigCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("语音转录引擎切换（本地 ¥0 / 低价云端 API）", systemImage: "waveform.and.mic")
                        .font(.headline)
                    Spacer()
                    StatusPill(
                        text: draftConfig.asrMode == "cloud" ? "云端零发热模式" : "本地 ¥0 推荐模式",
                        color: draftConfig.asrMode == "cloud" ? EchoTheme.indigoAccent : EchoTheme.tealAccent,
                        icon: draftConfig.asrMode == "cloud" ? "cloud.fill" : "cpu.fill"
                    )
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                    GridRow {
                        Text("运行模式").foregroundStyle(.secondary)
                        Picker("", selection: $draftConfig.asrMode) {
                            Text("本地零成本 ¥0（默认 SenseVoiceSmall）").tag("local")
                            Text("云端低价 API（SiliconFlow / Groq / OpenAI）").tag("cloud")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .onChange(of: draftConfig.asrMode) { _, mode in
                            if mode == "cloud" && draftConfig.asrEngine != "cloud" {
                                draftConfig.asrEngine = "cloud"
                            } else if mode == "local" && draftConfig.asrEngine == "cloud" {
                                draftConfig.asrEngine = "auto"
                            }
                        }
                    }

                    if draftConfig.asrMode == "local" {
                        GridRow {
                            Text("本地引擎").foregroundStyle(.secondary)
                            HStack(spacing: 12) {
                                Picker("", selection: $draftConfig.asrEngine) {
                                    ForEach(asrOptions.filter { $0.id != "cloud" }) { option in
                                        Text(option.title).tag(option.id)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 295)

                                TextField("本地模型名/路径 (留空按优先级自动选择)", text: $draftConfig.asrModel)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                    } else {
                        GridRow {
                            Text("云端预设").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Picker("", selection: $draftConfig.asrCloudPreset) {
                                    ForEach(cloudASRPresets) { preset in
                                        Text(preset.title).tag(preset.id)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 295)
                                .onChange(of: draftConfig.asrCloudPreset) { _, newPreset in
                                    if let matched = cloudASRPresets.first(where: { $0.id == newPreset }), newPreset != "custom" {
                                        draftConfig.asrCloudBaseURL = matched.baseURL
                                        draftConfig.asrCloudModel = matched.model
                                    }
                                }

                                Spacer()
                            }
                        }

                        GridRow {
                            Text("云端 Base URL").foregroundStyle(.secondary)
                            TextField("https://api.siliconflow.cn/v1", text: $draftConfig.asrCloudBaseURL)
                                .textFieldStyle(.roundedBorder)
                        }

                        GridRow {
                            Text("云端 ASR 模型").foregroundStyle(.secondary)
                            TextField("FunAudioLLM/SenseVoiceSmall 或 whisper-large-v3-turbo", text: $draftConfig.asrCloudModel)
                                .textFieldStyle(.roundedBorder)
                        }

                        GridRow {
                            Text("云端 ASR Key").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                SecureField(
                                    draftConfig.asrCloudAPIKey == "***"
                                        ? "已保存云端 ASR Key（留空保持不变，输入可更新）"
                                        : "输入 SiliconFlow / Groq / OpenAI API Key (不硬编码入库)",
                                    text: $asrAPIKeyInput
                                )
                                .textFieldStyle(.roundedBorder)

                                if draftConfig.asrCloudAPIKey == "***" {
                                    StatusPill(text: "已保存", color: .green, icon: "key.fill")
                                }
                            }
                        }
                    }
                }
                .font(.callout)

                HStack(spacing: 12) {
                    Button {
                        Task {
                            await appState.testASRConnection(
                                mode: draftConfig.asrMode,
                                engine: draftConfig.asrMode == "cloud" ? "cloud" : draftConfig.asrEngine,
                                preset: draftConfig.asrCloudPreset,
                                baseURL: draftConfig.asrCloudBaseURL,
                                model: draftConfig.asrCloudModel,
                                apiKey: asrAPIKeyInput
                            )
                        }
                    } label: {
                        if appState.isTestingASR {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("正在测试 ASR...")
                            }
                        } else {
                            Label("测试 ASR 引擎", systemImage: "waveform.badge.magnifyingglass")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                    .disabled(appState.isTestingASR)

                    Button {
                        Task {
                            await appState.saveConfig(draftConfig, newAPIKey: apiKeyInput, newASRAPIKey: asrAPIKeyInput)
                            apiKeyInput = ""
                            asrAPIKeyInput = ""
                        }
                    } label: {
                        Label("保存 ASR 配置", systemImage: "checkmark.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(appState.isSavingConfig)

                    Spacer()
                }

                if let asrTest = appState.lastASRTestResult {
                    HStack(spacing: 10) {
                        StatusPill(
                            text: asrTest.ok ? "ASR 就绪" : "不可用",
                            color: asrTest.ok ? .green : .red,
                            icon: asrTest.ok ? "checkmark.circle.fill" : "xmark.octagon.fill"
                        )
                        Text(asrTest.ok ? asrTest.message : asrTest.error)
                            .font(.caption)
                            .foregroundStyle(asrTest.ok ? Color.primary : Color.red)
                            .textSelection(.enabled)
                        Spacer()
                        if asrTest.latencyMs > 0 {
                            Text("\(asrTest.latencyMs) ms")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .background((asrTest.ok ? Color.green : Color.red).opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    // MARK: - DeepSeek AI Summary Config & Connectivity Test

    private var deepSeekConfigCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("DeepSeek AI 总结配置与连接测试", systemImage: "sparkles")
                        .font(.headline)
                    Spacer()
                    if draftConfig.llmAPIKey == "***" {
                        StatusPill(text: "API Key 已保存", color: .green, icon: "key.fill")
                    } else {
                        StatusPill(text: "未配置 API Key", color: .secondary, icon: "key")
                    }
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                    GridRow {
                        Text("总结引擎模式").foregroundStyle(.secondary)
                        Picker("", selection: $draftConfig.llmProvider) {
                            ForEach(llmProviders, id: \.self) { p in
                                Text(providerLabel(p)).tag(p)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 360, alignment: .leading)
                    }

                    GridRow {
                        Text("模型名称").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("deepseek-chat 或 deepseek-v4.1-flash", text: $draftConfig.llmModel)
                                .textFieldStyle(.roundedBorder)

                            ForEach(presetLLMModels, id: \.self) { preset in
                                Button(preset) {
                                    draftConfig.llmModel = preset
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }

                    GridRow {
                        Text("Base URL").foregroundStyle(.secondary)
                        TextField("https://api.deepseek.com/v1（dsh 模式可留空）", text: $draftConfig.llmBaseURL)
                            .textFieldStyle(.roundedBorder)
                    }

                    GridRow {
                        Text("DeepSeek API Key").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            SecureField(
                                draftConfig.llmAPIKey == "***"
                                    ? "已保存 API Key（留空保持原 Key 不变，输入可更新）"
                                    : "输入 DeepSeek / OpenAI 兼容 API Key (sk-...)",
                                text: $apiKeyInput
                            )
                            .textFieldStyle(.roundedBorder)

                            if draftConfig.llmAPIKey == "***" {
                                StatusPill(text: "已保存", color: .green)
                            }
                        }
                    }
                }
                .font(.callout)

                HStack(spacing: 12) {
                    Button {
                        Task {
                            await appState.testLLMConnection(
                                provider: draftConfig.llmProvider,
                                baseURL: draftConfig.llmBaseURL,
                                model: draftConfig.llmModel,
                                apiKey: apiKeyInput
                            )
                        }
                    } label: {
                        if appState.isTestingLLM {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("正在测试连接...")
                            }
                        } else {
                            Label("测试 DeepSeek 连接", systemImage: "bolt.horizontal.circle.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.tealAccent)
                    .disabled(appState.isTestingLLM)

                    Button {
                        Task {
                            await appState.saveConfig(draftConfig, newAPIKey: apiKeyInput, newASRAPIKey: asrAPIKeyInput)
                            apiKeyInput = ""
                            asrAPIKeyInput = ""
                        }
                    } label: {
                        Label("保存 AI 配置", systemImage: "checkmark.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(appState.isSavingConfig)

                    Spacer()
                }

                if let testResult = appState.lastLLMTestResult {
                    llmTestDiagnosticBox(testResult)
                }
            }
        }
    }

    private func llmTestDiagnosticBox(_ res: LLMTestResponse) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                StatusPill(
                    text: res.ok ? "连接成功" : "连接失败",
                    color: res.ok ? .green : .red,
                    icon: res.ok ? "checkmark.circle.fill" : "xmark.octagon.fill"
                )
                StatusPill(
                    text: "引擎：\(res.llmBackend.isEmpty ? draftConfig.llmProvider : res.llmBackend)",
                    color: EchoTheme.indigoAccent
                )
                if res.latencyMs > 0 {
                    StatusPill(text: "\(res.latencyMs) ms", color: .secondary, icon: "clock")
                }
                Spacer()
            }

            if !res.reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("响应摘要：\(res.reply)")
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }

            if !res.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("错误诊断：\(res.error)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((res.ok ? Color.green : Color.red).opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Config Form

    private var settingsFormCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("引擎与服务基础配置 (/api/config)", systemImage: "slider.horizontal.3")
                        .font(.headline)
                    Spacer()
                    Button("从服务端重新读取") {
                        Task {
                            await appState.refreshAll(loadConfig: true)
                            draftConfig = appState.config
                            apiKeyInput = ""
                            asrAPIKeyInput = ""
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                    GridRow {
                        Text("仓库根目录").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Text(appState.processManager.resolvedRepoPath ?? "未检测到 backend/")
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("选择目录...") {
                                appState.processManager.chooseRepoFolderViaPanel()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    GridRow {
                        Text("配对 Token").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("留空表示局域网免密直连", text: $draftConfig.pairingToken)
                                .textFieldStyle(.roundedBorder)
                            Button("随机生成") {
                                draftConfig.pairingToken = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    GridRow {
                        Text("Obsidian 目录").foregroundStyle(.secondary)
                        TextField("~/Documents/Obsidian Vault/EchoBean", text: $draftConfig.obsidianVaultDir)
                            .textFieldStyle(.roundedBorder)
                    }

                    GridRow {
                        Text("NotebookLM 目录").foregroundStyle(.secondary)
                        TextField("~/Workspace/echo-bean/data/NotebookLM_Sources", text: $draftConfig.notebooklmDir)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                .font(.callout)

                HStack {
                    Spacer()
                    Button {
                        Task {
                            await appState.saveConfig(draftConfig, newAPIKey: apiKeyInput, newASRAPIKey: asrAPIKeyInput)
                            apiKeyInput = ""
                            asrAPIKeyInput = ""
                        }
                    } label: {
                        if appState.isSavingConfig {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("保存配置到后端", systemImage: "checkmark.circle.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                    .disabled(appState.isSavingConfig)
                }
            }
        }
    }

    private func providerLabel(_ raw: String) -> String {
        switch raw {
        case "auto": return "auto · dsh → DeepSeek API → 离线"
        case "dsh": return "dsh · DeepSeek Harness"
        case "openai_compat": return "openai_compat · DeepSeek API"
        case "offline": return "offline · 仅离线结构化"
        default: return raw
        }
    }

    private func syncDraftFromAppState() {
        draftConfig = appState.config
        didSyncDraft = true
    }

    // MARK: - Live Backend Log Drawer

    private var liveLogDrawerCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("后端实时运行日志 (\(appState.processManager.logs.count))", systemImage: "terminal.fill")
                        .font(.headline)
                    Spacer()
                    Button("复制全部") {
                        let text = appState.processManager.logs
                            .map { "[\($0.timestamp)] [\($0.stream)] \($0.message)" }
                            .joined(separator: "\n")
                        appState.copyToClipboard(text, label: "后端日志")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("清空") {
                        appState.processManager.clearLogs()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            if appState.processManager.logs.isEmpty {
                                Text("暂无日志输出。当由应用启动后端时，stdout/stderr 将实时显示于此。")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .padding(8)
                            } else {
                                ForEach(appState.processManager.logs) { entry in
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(entry.timestamp)
                                            .foregroundStyle(.secondary)
                                        Text(entry.stream)
                                            .foregroundStyle(streamColor(entry.stream))
                                            .frame(width: 34, alignment: .leading)
                                        Text(entry.message)
                                            .textSelection(.enabled)
                                    }
                                    .font(.system(size: 11, design: .monospaced))
                                    .id(entry.id)
                                }
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 210)
                    .background(Color.black.opacity(0.84))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .onChange(of: appState.processManager.logs.last?.id) { _, lastId in
                        if let lastId {
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo(lastId, anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
    }

    private func streamColor(_ stream: String) -> Color {
        switch stream {
        case "ERR": return .red
        case "SYS": return .cyan
        default: return .green
        }
    }
}
