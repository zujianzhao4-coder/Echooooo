import AppKit
import SwiftUI

private enum LLMSummaryPreset: String, CaseIterable, Identifiable {
    case deepseek = "deepseek"
    case openai = "openai"
    case custom = "custom"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .openai: return "OpenAI"
        case .custom: return "自定义"
        }
    }
}

struct SetupSettingsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var audioRecorder: MacAudioRecorder

    @State private var draftConfig: BackendConfig = .default
    @State private var llmPreset: LLMSummaryPreset = .deepseek
    @State private var llmAPIKeyInput: String = ""
    @State private var asrAPIKeyInput: String = ""
    @State private var didSyncDraft = false

    @State private var showSavedToastBadge = false
    @State private var savedLLMKeyRecently = false
    @State private var savedASRKeyRecently = false
    @State private var savedBadgeTask: Task<Void, Never>?
    @State private var llmKeyDebounceTask: Task<Void, Never>?
    @State private var asrKeyDebounceTask: Task<Void, Never>?

    @State private var showAdvancedSettings = false
    @State private var showIOSGuide = false
    @State private var showServiceDiagnostics = false

    private let cloudASRPresets = ASREngineCatalog.cloudPresets

    private let recognitionLanguages: [(id: String, title: String)] = [
        ("zh-en", "中英混合"),
        ("zh", "中文"),
        ("en", "英文")
    ]

    init(appState: AppState) {
        self.appState = appState
        self.audioRecorder = appState.audioRecorder
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                headerBar
                generalAndRecordingSection
                transcriptionAndSummarySection
                storageAndPrivacySection
                advancedSettingsDisclosure
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            audioRecorder.refreshInputDevices()
            syncDraftFromAppState()
            if appState.expandPairingInSettings {
                showAdvancedSettings = true
            }
        }
        .onChange(of: appState.config) { _, newVal in
            if !didSyncDraft {
                draftConfig = newVal
                llmPreset = inferLLMPreset(from: newVal)
                didSyncDraft = true
            }
        }
        .onChange(of: appState.expandPairingInSettings) { _, expand in
            if expand {
                showAdvancedSettings = true
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("设置")
                    .font(.title2.bold())
                Text("更改后自动保存并立即生效")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if showSavedToastBadge {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                    Text("已保存")
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.green)
                .transition(.opacity)
            }
        }
    }

    // MARK: - Group 1: 通用与录音

    private var generalAndRecordingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("通用与录音")
                .font(.headline)

            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 16) {
                    Text("输入麦克风")
                        .font(.subheadline)
                        .frame(width: DesignTokens.Layout.settingsLabelWidth, alignment: .leading)

                    Spacer(minLength: DesignTokens.Spacing.sm)

                    Picker("", selection: Binding(
                        get: { appState.selectedMicrophoneId },
                        set: { newVal in
                            appState.selectedMicrophoneId = newVal
                            flashSavedBadge()
                        }
                    )) {
                        Text("系统默认").tag(MacAudioRecorder.systemDefaultID)
                        ForEach(audioRecorder.availableDevices) { dev in
                            Text(dev.isDefault ? "\(dev.name)（当前默认）" : dev.name)
                                .tag(dev.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: DesignTokens.Layout.settingsPickerWidth)
                }
                .padding(16)

                Divider()
                    .padding(.horizontal, 16)

                HStack(alignment: .center, spacing: 16) {
                    Text("识别语言")
                        .font(.subheadline)
                        .frame(width: DesignTokens.Layout.settingsLabelWidth, alignment: .leading)

                    Spacer(minLength: DesignTokens.Spacing.sm)

                    Picker("", selection: Binding(
                        get: { appState.recognitionLanguage },
                        set: { newVal in
                            appState.recognitionLanguage = newVal
                            flashSavedBadge()
                        }
                    )) {
                        ForEach(recognitionLanguages, id: \.id) { lang in
                            Text(lang.title).tag(lang.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: DesignTokens.Layout.settingsPickerWidth)
                }
                .padding(16)
            }
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
            )
        }
    }

    // MARK: - Group 2: 转写与总结

    private var transcriptionAndSummarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("转写与总结")
                .font(.headline)

            VStack(spacing: 0) {
                // 语音转文字
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center, spacing: 16) {
                        Text("语音转文字")
                            .font(.subheadline.weight(.medium))
                            .frame(width: 110, alignment: .leading)

                        Picker("", selection: Binding(
                            get: { draftConfig.asrMode },
                            set: { mode in
                                draftConfig.asrMode = mode
                                if mode == "cloud" && draftConfig.asrEngine != "cloud" {
                                    draftConfig.asrEngine = "cloud"
                                } else if mode == "local" && draftConfig.asrEngine == "cloud" {
                                    draftConfig.asrEngine = "auto"
                                }
                                autoSaveConfig()
                            }
                        )) {
                            Text("本机离线（免费、保护隐私）").tag("local")
                            Text("云端增强").tag("cloud")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }

                    if draftConfig.asrMode == "local" {
                        localModelReadinessRow
                    } else {
                        cloudASROptionsRows
                    }
                }
                .padding(16)

                Divider()
                    .padding(.horizontal, 16)

                // AI 总结
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center, spacing: 16) {
                        Text("AI 总结")
                            .font(.subheadline.weight(.medium))
                            .frame(width: DesignTokens.Layout.settingsLabelWidth, alignment: .leading)

                        Spacer(minLength: DesignTokens.Spacing.sm)

                        Picker("", selection: Binding(
                            get: { llmPreset },
                            set: { preset in
                                llmPreset = preset
                                applyLLMPreset(preset)
                                autoSaveConfig()
                            }
                        )) {
                            ForEach(LLMSummaryPreset.allCases) { preset in
                                Text(preset.title).tag(preset)
                            }
                        }
                        .labelsHidden()
                        .frame(width: DesignTokens.Layout.settingsPickerWidth)
                    }

                    HStack(alignment: .center, spacing: 16) {
                        Text("API Key")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(width: DesignTokens.Layout.settingsLabelWidth, alignment: .leading)

                        SecureField(
                            draftConfig.llmAPIKey == "***"
                                ? "已配置密钥（输入新密钥可替换）"
                                : "输入 \(llmPreset.title) API Key",
                            text: $llmAPIKeyInput
                        )
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: llmAPIKeyInput) { _, newVal in
                            scheduleLLMKeyAutoSave(newVal)
                        }
                        .onSubmit {
                            saveLLMKeyImmediately()
                        }

                        if draftConfig.llmAPIKey == "***" || savedLLMKeyRecently {
                            Text("✓ 已保存")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.green)
                                .fixedSize(horizontal: true, vertical: false)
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
                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
            )
        }
    }

    @ViewBuilder
    private var localModelReadinessRow: some View {
        if let status = appState.modelStatus {
            if status.sensevoiceReady {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Text("离线语音模型已就绪，录音内容仅在本机处理")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.leading, 126)
            } else {
                let isBusy = status.downloading || appState.isStartingModelDownload
                HStack(spacing: 10) {
                    if isBusy {
                        ProgressView(value: min(max(status.progressPct / 100.0, 0), 1))
                            .progressViewStyle(.linear)
                            .tint(EchoTheme.indigoAccent)
                        Text(String(format: "%.0f%%", status.progressPct))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("首次离线转写需下载语音模型（约 228 MB）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("一键准备") {
                            Task { await appState.startSenseVoiceModelDownload(force: false) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(EchoTheme.indigoAccent)
                        .controlSize(.small)
                    }
                }
                .padding(.leading, 126)
            }
        }
    }

    private var cloudASROptionsRows: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 16) {
                Text("语音服务商")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: DesignTokens.Layout.settingsLabelWidth, alignment: .leading)

                Spacer(minLength: DesignTokens.Spacing.sm)

                Picker("", selection: Binding(
                    get: { draftConfig.asrCloudPreset },
                    set: { newPreset in
                        draftConfig.asrCloudPreset = newPreset
                        if let matched = cloudASRPresets.first(where: { $0.id == newPreset }), newPreset != "custom" {
                            draftConfig.asrCloudBaseURL = matched.baseURL
                            draftConfig.asrCloudModel = matched.model
                        }
                        autoSaveConfig()
                    }
                )) {
                    ForEach(cloudASRPresets) { preset in
                        Text(preset.title).tag(preset.id)
                    }
                }
                .labelsHidden()
                .frame(width: DesignTokens.Layout.settingsPickerWidth)
            }

            HStack(alignment: .center, spacing: 16) {
                Text("语音 API Key")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 110, alignment: .leading)

                SecureField(
                    draftConfig.asrCloudAPIKey == "***"
                        ? "已配置密钥（输入新密钥可替换）"
                        : "输入云端语音 API Key",
                    text: $asrAPIKeyInput
                )
                .textFieldStyle(.roundedBorder)
                .onChange(of: asrAPIKeyInput) { _, newVal in
                    scheduleASRKeyAutoSave(newVal)
                }
                .onSubmit {
                    saveASRKeyImmediately()
                }

                if draftConfig.asrCloudAPIKey == "***" || savedASRKeyRecently {
                    Text("✓ 已保存")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    // MARK: - Group 3: 存储与隐私

    private var storageAndPrivacySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("存储与隐私")
                .font(.headline)

            EchoCard {
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(EchoTheme.tealAccent.opacity(0.12))
                            .frame(width: 38, height: 38)
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(EchoTheme.tealAccent)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("本地数据位置：\(EchoTheme.friendlyPathDisplay(draftConfig.obsidianVaultDir))")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text("所有录音、转写文本和每日总结都存储在您的 Mac 本地，由您完全掌控。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    Button("在访达中打开") {
                        appState.openInFinder(draftConfig.obsidianVaultDir)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    // MARK: - Bottom Collapsed Advanced Settings Disclosure

    private var advancedSettingsDisclosure: some View {
        ExpandableSectionCard("高级设置", icon: "slider.horizontal.3", isExpanded: $showAdvancedSettings) {
            VStack(alignment: .leading, spacing: 16) {
                // Custom Base URL & Model Name
                VStack(alignment: .leading, spacing: 10) {
                    Text("自定义模型与接口参数")
                        .font(.subheadline.weight(.semibold))

                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                        GridRow {
                            Text("AI 接口地址").font(.caption).foregroundStyle(.secondary)
                            TextField("https://api.deepseek.com/v1", text: $draftConfig.llmBaseURL)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { autoSaveConfig() }
                        }
                        GridRow {
                            Text("AI 模型名称").font(.caption).foregroundStyle(.secondary)
                            TextField("deepseek-chat", text: $draftConfig.llmModel)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { autoSaveConfig() }
                        }
                        if draftConfig.asrMode == "cloud" {
                            GridRow {
                                Text("云端语音地址").font(.caption).foregroundStyle(.secondary)
                                TextField("https://api.siliconflow.cn/v1", text: $draftConfig.asrCloudBaseURL)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { autoSaveConfig() }
                            }
                            GridRow {
                                Text("云端语音模型").font(.caption).foregroundStyle(.secondary)
                                TextField("FunAudioLLM/SenseVoiceSmall", text: $draftConfig.asrCloudModel)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { autoSaveConfig() }
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Button("测试语音连接") {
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
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(appState.isTestingASR)

                        Button("测试 AI 总结连接") {
                            Task {
                                await appState.testLLMConnection(
                                    provider: draftConfig.llmProvider,
                                    baseURL: draftConfig.llmBaseURL,
                                    model: draftConfig.llmModel,
                                    apiKey: llmAPIKeyInput
                                )
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(appState.isTestingLLM)
                    }

                    if let asrRes = appState.lastASRTestResult {
                        Text(asrRes.ok ? "语音服务检查通过（\(asrRes.latencyMs) ms）" : (ErrorMessageCleaner.clean(asrRes.error) ?? asrRes.error))
                            .font(.caption)
                            .foregroundStyle(asrRes.ok ? .green : .red)
                    }

                    if let llmRes = appState.lastLLMTestResult {
                        Text(llmRes.ok ? "AI 总结检查通过（\(llmRes.latencyMs) ms）" : (ErrorMessageCleaner.clean(llmRes.error) ?? llmRes.error))
                            .font(.caption)
                            .foregroundStyle(llmRes.ok ? .green : .red)
                    }
                }

                Divider()

                // Optional iPhone Companion Pairing
                VStack(alignment: .leading, spacing: 10) {
                    Text("iPhone 扫码配对（可选）")
                        .font(.subheadline.weight(.semibold))

                    ConnectPairView(appState: appState, embedded: true)

                    ExpandableSectionCard("iPhone 安装与快捷指令说明", icon: "iphone", isExpanded: $showIOSGuide, isNested: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("• 数据线安装：使用个人 Apple ID 在 Xcode 中运行 ios 工程并安装到 iPhone。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("• 快捷指令剪藏：在「快捷指令」新建指令打开 echobean://clip?url=[快捷指令输入]，即可一键分享视频到 Echooooo。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Divider()

                // Optional Service Diagnostics
                ExpandableSectionCard("服务运行诊断", icon: "stethoscope", isExpanded: $showServiceDiagnostics, isNested: true) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("状态：\(appState.processManager.runState.detailLabel)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("重启后台服务") {
                                Task { await appState.processManager.restartBackend() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if !appState.processManager.logs.isEmpty {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(appState.processManager.logs.suffix(60)) { entry in
                                        Text("[\(entry.timestamp)] \(entry.message)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(height: 140)
                            .background(Color.primary.opacity(0.04))
                            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.control))
                        }
                    }
                }

                Divider()

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("新手引导")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("重新查看笔记目录、语音模型和 3 秒试录向导")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        appState.showOnboardingSheet = true
                    } label: {
                        Label("重新打开新手引导", systemImage: "sparkles")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minHeight: DesignTokens.Layout.controlHeight)
                }
            }
        }
    }

    // MARK: - Helpers & Auto-Save

    private func inferLLMPreset(from cfg: BackendConfig) -> LLMSummaryPreset {
        let base = cfg.llmBaseURL.lowercased()
        if base.contains("openai.com") {
            return .openai
        }
        if base.isEmpty || base.contains("deepseek.com") {
            return .deepseek
        }
        return .custom
    }

    private func applyLLMPreset(_ preset: LLMSummaryPreset) {
        draftConfig.llmProvider = "openai_compat"
        switch preset {
        case .deepseek:
            draftConfig.llmBaseURL = "https://api.deepseek.com/v1"
            if draftConfig.llmModel.isEmpty || draftConfig.llmModel == "gpt-4o-mini" {
                draftConfig.llmModel = "deepseek-chat"
            }
        case .openai:
            draftConfig.llmBaseURL = "https://api.openai.com/v1"
            if draftConfig.llmModel.isEmpty || draftConfig.llmModel.contains("deepseek") {
                draftConfig.llmModel = "gpt-4o-mini"
            }
        case .custom:
            break
        }
    }

    private func syncDraftFromAppState() {
        draftConfig = appState.config
        llmPreset = inferLLMPreset(from: appState.config)
        didSyncDraft = true
    }

    private func autoSaveConfig(newLLMKey: String? = nil, newASRKey: String? = nil) {
        let cfg = draftConfig
        Task {
            let ok = await appState.saveConfigReturningSuccess(
                cfg,
                newAPIKey: newLLMKey,
                newASRAPIKey: newASRKey,
                showToast: false
            )
            if ok {
                draftConfig = appState.config
                if let k = newLLMKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty {
                    savedLLMKeyRecently = true
                }
                if let k = newASRKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty {
                    savedASRKeyRecently = true
                }
                flashSavedBadge()
            }
        }
    }

    private func scheduleLLMKeyAutoSave(_ value: String) {
        llmKeyDebounceTask?.cancel()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6 else { return }
        llmKeyDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }
            saveLLMKeyImmediately()
        }
    }

    private func saveLLMKeyImmediately() {
        llmKeyDebounceTask?.cancel()
        let trimmed = llmAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if draftConfig.llmProvider == "auto" || draftConfig.llmProvider == "offline" {
            applyLLMPreset(llmPreset)
        }
        autoSaveConfig(newLLMKey: trimmed)
    }

    private func scheduleASRKeyAutoSave(_ value: String) {
        asrKeyDebounceTask?.cancel()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6 else { return }
        asrKeyDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }
            saveASRKeyImmediately()
        }
    }

    private func saveASRKeyImmediately() {
        asrKeyDebounceTask?.cancel()
        let trimmed = asrAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        autoSaveConfig(newASRKey: trimmed)
    }

    private func flashSavedBadge() {
        withAnimation(.easeInOut(duration: 0.15)) {
            showSavedToastBadge = true
        }
        savedBadgeTask?.cancel()
        savedBadgeTask = Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                showSavedToastBadge = false
            }
        }
    }
}
