import AppKit
import SwiftUI

struct SetupSettingsView: View {
    @ObservedObject var appState: AppState

    @State private var draftConfig: BackendConfig = .default
    @State private var apiKeyInput: String = ""
    @State private var asrAPIKeyInput: String = ""
    @State private var didSyncDraft = false

    @State private var showASRSettings = false
    @State private var showLLMSettings = false
    @State private var showAdvancedLogs = false

    private let asrOptions = ASREngineCatalog.options
    private let cloudASRPresets = ASREngineCatalog.cloudPresets
    private let llmProviders = ["auto", "dsh", "openai_compat", "offline"]
    private let presetLLMModels = ["deepseek-chat", "deepseek-v4.1-flash"]

    private var localAddress: String {
        "http://127.0.0.1:\(appState.processManager.port)"
    }

    private var lanAddress: String? {
        appState.health.map { "http://\($0.lanIP):\($0.port)" }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("设置与手机装机")
                    .font(.title2.bold())

                iphoneInstallGuideCard
                basicFoldersAndSecurityCard

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("高级设置")
                            .font(.headline)
                        Text("（语音转文字引擎、AI 大模型配置、服务路径与实时日志）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)

                    asrConfigDisclosureCard
                    deepSeekConfigDisclosureCard
                    advancedServiceAndLogsCard
                }
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            syncDraftFromAppState()
            if appState.processManager.resolvedRepoPath == nil {
                showAdvancedLogs = true
            }
        }
        .onChange(of: appState.config) { _, newVal in
            if !didSyncDraft {
                draftConfig = newVal
                didSyncDraft = true
            }
        }
    }

    // MARK: - Basic Card 1: iPhone Free Install & Shortcuts Guide

    private var iphoneInstallGuideCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("基础装机与配对指引（无需付费开发者账号）", systemImage: "iphone.gen3")
                        .font(.headline)
                    Spacer()
                    StatusPill(text: "个人 Apple ID 即可免费安装", color: .green, icon: "checkmark.seal.fill")
                }

                VStack(alignment: .leading, spacing: 10) {
                    guideStep(
                        badge: "方式 A",
                        title: "用数据线直接安装到 iPhone（约 30 秒）",
                        detail: "1. 用数据线将 iPhone 连到这台 Mac。\n2. 用 Xcode 打开项目里的 ios/EchoBean.xcodeproj，在 Signing & Capabilities 登录你的个人 Apple ID（选择 Personal Team）。\n3. 点击运行按钮（Cmd + R）安装到手机；首次打开前在 iPhone「设置 → 通用 → VPN 与设备管理」中点信任即可。"
                    )

                    guideStep(
                        badge: "方式 B",
                        title: "Wi-Fi 自动续签免插线（推荐长期使用）",
                        detail: "1. 首次通过 Mac 上的 SideStore / AltStore 将安装包导入 iPhone。\n2. 之后只要连上家里或办公室 Wi-Fi，到期前会自动续签，不需要再每周插线。"
                    )

                    guideStep(
                        badge: "快捷指令",
                        title: "在 iPhone「共享」菜单一键收藏视频与文章",
                        detail: "1. 在 iPhone「快捷指令」App 新建指令，打开「在共享表单中显示」，接收类型为「URL」与「文本」。\n2. 添加「URL」操作：echobean://clip?url=[快捷指令输入]，再添加「打开 URL」。\n3. 以后刷抖音、小红书、B 站或 YouTube 时点击「分享 → 存入录音豆」，就能直接传回这台电脑整理。"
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

    // MARK: - Basic Card 2: Common Folders & Pairing Security

    private var basicFoldersAndSecurityCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("笔记保存位置与连接安全", systemImage: "folder.badge.gearshape")
                        .font(.headline)
                    Spacer()
                    Button("从服务重新读取") {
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
                        Text("笔记保存目录").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("~/Documents/Obsidian Vault/EchoBean", text: $draftConfig.obsidianVaultDir)
                                .textFieldStyle(.roundedBorder)
                            Button("选择...") {
                                chooseDirectory(title: "选择笔记保存目录（Obsidian Vault）") { path in
                                    draftConfig.obsidianVaultDir = path
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    GridRow {
                        Text("学习包目录").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("~/Workspace/echo-bean/data/NotebookLM_Sources", text: $draftConfig.notebooklmDir)
                                .textFieldStyle(.roundedBorder)
                            Button("选择...") {
                                chooseDirectory(title: "选择学习包导出目录") { path in
                                    draftConfig.notebooklmDir = path
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    GridRow {
                        Text("配对安全口令").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("留空表示同 Wi-Fi 下免密直连", text: $draftConfig.pairingToken)
                                .textFieldStyle(.roundedBorder)
                            Button("随机生成") {
                                draftConfig.pairingToken = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    GridRow {
                        Text("当前连接地址").foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Text(localAddress)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                            if let lanAddress {
                                Text("· 局域网 \(lanAddress)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                        }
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
                            Label("保存设置", systemImage: "checkmark.circle.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                    .disabled(appState.isSavingConfig)
                }
            }
        }
    }

    // MARK: - Advanced Disclosure 1: ASR Engine Switching

    private var asrConfigDisclosureCard: some View {
        EchoCard {
            DisclosureGroup(isExpanded: $showASRSettings) {
                VStack(alignment: .leading, spacing: 14) {
                    Divider()
                        .padding(.top, 6)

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
                                            : "输入 SiliconFlow / Groq / OpenAI API Key",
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
            } label: {
                HStack {
                    Label("ASR 语音引擎切换", systemImage: "waveform.and.mic")
                        .font(.headline)
                    Spacer()
                    StatusPill(
                        text: draftConfig.asrMode == "cloud" ? "云端模式" : ASREngineCatalog.headerBadgeName(appState.health?.asrEngine ?? draftConfig.asrEngine),
                        color: draftConfig.asrMode == "cloud" ? EchoTheme.indigoAccent : EchoTheme.tealAccent,
                        icon: draftConfig.asrMode == "cloud" ? "cloud.fill" : "cpu.fill"
                    )
                }
            }
        }
    }

    // MARK: - Advanced Disclosure 2: AI Summary LLM Config

    private var deepSeekConfigDisclosureCard: some View {
        EchoCard {
            DisclosureGroup(isExpanded: $showLLMSettings) {
                VStack(alignment: .leading, spacing: 14) {
                    Divider()
                        .padding(.top, 6)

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
            } label: {
                HStack {
                    Label("AI 总结大模型配置（DeepSeek / 自定义 API）", systemImage: "sparkles")
                        .font(.headline)
                    Spacer()
                    if draftConfig.llmAPIKey == "***" {
                        StatusPill(text: "API Key 已保存", color: .green, icon: "key.fill")
                    } else {
                        StatusPill(text: "使用默认 / 本地整理", color: .secondary, icon: "key")
                    }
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

    // MARK: - Advanced Disclosure 3: Service Paths & Live Logs

    private var advancedServiceAndLogsCard: some View {
        EchoCard {
            DisclosureGroup(isExpanded: $showAdvancedLogs) {
                VStack(alignment: .leading, spacing: 14) {
                    Divider()
                        .padding(.top, 6)

                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                        GridRow {
                            Text("后端仓库目录").foregroundStyle(.secondary)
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
                            Text("服务运行状态").foregroundStyle(.secondary)
                            HStack(spacing: 10) {
                                Text("\(appState.processManager.runState.detailLabel) · \(localAddress)")
                                    .font(.caption.monospaced())
                                Spacer()
                                Button("重启服务") {
                                    Task { await appState.processManager.restartBackend() }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    .font(.callout)

                    Divider()

                    HStack {
                        Label("后端实时运行日志 (\(appState.processManager.logs.count))", systemImage: "terminal.fill")
                            .font(.subheadline.weight(.semibold))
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
            } label: {
                HStack {
                    Label("高级服务路径与实时日志", systemImage: "terminal.fill")
                        .font(.headline)
                    Spacer()
                    StatusPill(
                        text: appState.processManager.resolvedRepoPath == nil ? "需选择程序目录" : appState.processManager.runState.detailLabel,
                        color: appState.processManager.resolvedRepoPath == nil ? .red : (appState.processManager.runState.isRunning ? .green : .orange)
                    )
                }
            }
        }
    }

    // MARK: - Helpers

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

    private func chooseDirectory(title: String, onSelect: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            onSelect(url.path)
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
