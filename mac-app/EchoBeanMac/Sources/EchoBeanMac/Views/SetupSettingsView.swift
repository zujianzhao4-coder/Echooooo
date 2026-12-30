import AppKit
import SwiftUI

private enum LLMSummaryPreset: String, CaseIterable, Identifiable {
    case deepseek = "deepseek"
    case doubao = "doubao"
    case qwen = "qwen"
    case kimi = "kimi"
    case openai = "openai"
    case custom = "custom"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .doubao: return "豆包（火山方舟）"
        case .qwen: return "通义千问"
        case .kimi: return "Kimi"
        case .openai: return "OpenAI"
        case .custom: return "自定义 OpenAI 兼容"
        }
    }

    var defaultBaseURL: String? {
        switch self {
        case .deepseek: return "https://api.deepseek.com/v1"
        case .doubao: return "https://ark.cn-beijing.volces.com/api/v3"
        case .qwen: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .kimi: return "https://api.moonshot.cn/v1"
        case .openai: return "https://api.openai.com/v1"
        case .custom: return nil
        }
    }

    var defaultModel: String? {
        switch self {
        case .deepseek: return "deepseek-chat"
        case .doubao: return ""
        case .qwen: return "qwen-plus"
        case .kimi: return "moonshot-v1-8k"
        case .openai: return "gpt-4o-mini"
        case .custom: return nil
        }
    }

    var modelPlaceholder: String {
        switch self {
        case .deepseek: return "deepseek-chat"
        case .doubao: return "填写 Ark 接入点 ID（如 ep-...）或模型 ID"
        case .qwen: return "qwen-plus"
        case .kimi: return "moonshot-v1-8k"
        case .openai: return "gpt-4o-mini"
        case .custom: return "如 gpt-4o-mini / qwen-plus"
        }
    }

    var showsInlineDetails: Bool {
        switch self {
        case .doubao, .qwen, .kimi, .custom:
            return true
        case .deepseek, .openai:
            return false
        }
    }

    var showsInlineBaseURL: Bool {
        self == .custom || self == .doubao
    }

    func isLikelyCompatibleModel(_ model: String) -> Bool {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        switch self {
        case .deepseek:
            return lower.contains("deepseek")
        case .doubao:
            return lower.hasPrefix("ep-") || lower.contains("doubao")
        case .qwen:
            return lower.contains("qwen")
        case .kimi:
            return lower.contains("moonshot") || lower.contains("kimi")
        case .openai:
            return lower.contains("gpt") || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4")
        case .custom:
            return true
        }
    }
}

/// Isolated leaf view observing MacAudioRecorder device list so 11Hz mic ticks never re-render SetupSettingsView.
private struct MicrophonePickerRow: View {
    @ObservedObject var appState: AppState
    @ObservedObject var audioRecorder: MacAudioRecorder
    let onSaved: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            Text("输入麦克风")
                .font(.subheadline)
                .frame(width: DesignTokens.Layout.settingsLabelWidth, alignment: .leading)

            Spacer(minLength: DesignTokens.Spacing.sm)

            Picker("", selection: Binding(
                get: { appState.selectedMicrophoneId },
                set: { newVal in
                    appState.selectedMicrophoneId = newVal
                    onSaved()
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
    }
}

/// Isolated leaf view observing GlobalHotkeyManager registration state & conflict warnings.
private struct GlobalHotkeySettingsRows: View {
    @ObservedObject var appState: AppState
    @ObservedObject var hotkeyManager: GlobalHotkeyManager
    let onSaved: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("启用全局快捷键")
                        .font(.subheadline)
                    Text("在任意应用中随时触发录音、剪藏、问 AI 或切换悬浮胶囊")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: DesignTokens.Spacing.sm)

                Toggle("", isOn: Binding(
                    get: { appState.globalHotkeysEnabled },
                    set: { newVal in
                        appState.globalHotkeysEnabled = newVal
                        onSaved()
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            if appState.globalHotkeysEnabled {
                HStack(alignment: .center, spacing: 16) {
                    Text("快捷键组合")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: DesignTokens.Layout.settingsLabelWidth, alignment: .leading)

                    Spacer(minLength: DesignTokens.Spacing.sm)

                    Picker("", selection: Binding(
                        get: { appState.globalHotkeyPreset },
                        set: { newPreset in
                            appState.globalHotkeyPreset = newPreset
                            onSaved()
                        }
                    )) {
                        ForEach(GlobalHotkeyPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .frame(width: DesignTokens.Layout.settingsPickerWidth)
                }

                if !hotkeyManager.failedActions.isEmpty {
                    let conflictSummary = hotkeyManager.failedActions
                        .map { "\($0.displayName) (\($0.shortcutLabel(for: hotkeyManager.activePreset)))" }
                        .joined(separator: "、")
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.amber)
                            .padding(.top, 1)
                        Text("以下全局快捷键已被其他应用占用，暂未注册：\(conflictSummary)。建议切换「推荐无冲突组合 (⌃⌥)」。")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.amber)
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DesignTokens.Colors.amber.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
        .padding(16)
    }
}

/// Isolated leaf view observing BackendProcessManager stdout logs so every log line doesn't re-render the whole app.
private struct BackendServiceLogsLeaf: View {
    @ObservedObject var processManager: BackendProcessManager

    var body: some View {
        if !processManager.logs.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(processManager.logs.suffix(60)) { entry in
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

struct SetupSettingsView: View {
    @ObservedObject var appState: AppState

    @State private var draftConfig: BackendConfig = .default
    @State private var llmPreset: LLMSummaryPreset = .deepseek
    @State private var llmAPIKeyInput: String = ""
    @State private var asrAPIKeyInput: String = ""
    @State private var didSyncDraft = false
    @State private var isHydratingDraft = false
    @State private var hasUnsavedTextDraft = false

    @State private var showSavedToastBadge = false
    @State private var savedLLMKeyRecently = false
    @State private var savedASRKeyRecently = false
    @State private var savedBadgeTask: Task<Void, Never>?
    @State private var llmKeyDebounceTask: Task<Void, Never>?
    @State private var asrKeyDebounceTask: Task<Void, Never>?
    @State private var textFieldsDebounceTask: Task<Void, Never>?

    @State private var showAdvancedSettings = false
    @State private var showIOSGuide = false
    @State private var showServiceDiagnostics = false
    @State private var isResettingWebSession = false
    @State private var didResetWebSession = false

    private let cloudASRPresets = ASREngineCatalog.cloudPresets

    private let recognitionLanguages: [(id: String, title: String)] = [
        ("auto", "自动识别（中英日韩）"),
        ("zh", "中文优先"),
        ("en", "英文优先"),
        ("ja", "日文优先"),
        ("ko", "韩文优先")
    ]

    init(appState: AppState) {
        self.appState = appState
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                headerBar
                generalAndRecordingSection
                transcriptionAndSummarySection
                storageAndPrivacySection
                EnvironmentPreflightSection(appState: appState, mode: .settings)
                systemHealthAndRepairSection
                UpdateSettingsSection(
                    updateManager: appState.updateManager,
                    onCopyCompanionGuide: {
                        let ver = appState.updateManager.currentShortVersion
                        appState.copyToClipboard(
                            "Echooooo 伴侣端同步指引（当前基线 v\(ver)）：\n"
                            + "1. TestFlight 商业轨：在 iPhone 打开 TestFlight 一键更新，Apple Watch 将自动伴随更新。\n"
                            + "2. 个人开发同步轨：连接数据线在 Xcode 打开 ios/EchoBean.xcodeproj，分别运行 EchoBean 与 EchoBeanWatch 即可同步至 v\(ver)。",
                            label: "iPhone / Watch 伴侣端更新指引"
                        )
                    }
                )
                advancedSettingsDisclosure
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Colors.windowBackground)
        .onAppear {
            appState.audioRecorder.refreshInputDevices()
            syncDraftFromAppState()
            Task {
                await appState.refreshEnvironmentPreflight()
                await appState.refreshDiagnostics(force: true)
                await appState.loadGlossary()
            }
            if appState.expandPairingInSettings {
                showAdvancedSettings = true
            }
        }
        .onDisappear {
            flushPendingDraftEditsIfNeeded()
        }
        .sheet(isPresented: $appState.showGlossarySheet) {
            GlossaryManagerSheet(appState: appState)
        }
        .onChange(of: appState.config) { _, newVal in
            if !didSyncDraft && appState.hasLoadedInitialConfig {
                isHydratingDraft = true
                draftConfig = newVal
                llmPreset = inferLLMPreset(from: newVal)
                didSyncDraft = true
                Task { @MainActor in isHydratingDraft = false }
            } else {
                // Keep independently patched fields in sync so Settings never holds stale non-settings fields.
                draftConfig.autoPolishAfterTranscribe = newVal.autoPolishAfterTranscribe
                draftConfig.glossaryEnabled = newVal.glossaryEnabled
                draftConfig.sessionGapMinutes = newVal.sessionGapMinutes
                draftConfig.obsidianEnabled = newVal.obsidianEnabled
                draftConfig.obsidianVaultDir = newVal.obsidianVaultDir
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
                MicrophonePickerRow(
                    appState: appState,
                    audioRecorder: appState.audioRecorder,
                    onSaved: { flashSavedBadge() }
                )

                Divider()
                    .padding(.horizontal, 16)

                HStack(alignment: .center, spacing: 16) {
                    Text("识别语言")
                        .font(.subheadline)
                        .frame(width: DesignTokens.Layout.settingsLabelWidth, alignment: .leading)

                    Spacer(minLength: DesignTokens.Spacing.sm)

                    Picker("", selection: Binding(
                        get: { AppState.normalizedRecognitionLanguage(appState.recognitionLanguage) },
                        set: { newVal in
                            appState.recognitionLanguage = newVal
                            draftConfig.recognitionLanguage = newVal
                            Task {
                                await appState.updateRecognitionLanguage(newVal)
                                flashSavedBadge()
                            }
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

                Divider()
                    .padding(.horizontal, 16)

                GlobalHotkeySettingsRows(
                    appState: appState,
                    hotkeyManager: appState.hotkeyManager,
                    onSaved: { flashSavedBadge() }
                )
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
                                let changed = (preset != llmPreset)
                                llmPreset = preset
                                applyLLMPreset(preset)
                                if changed {
                                    llmKeyDebounceTask?.cancel()
                                    llmAPIKeyInput = ""
                                    savedLLMKeyRecently = false
                                }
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

                    if llmPreset.showsInlineDetails {
                        if llmPreset.showsInlineBaseURL {
                            HStack(alignment: .center, spacing: 16) {
                                Text("AI 接口地址")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .frame(width: DesignTokens.Layout.settingsLabelWidth, alignment: .leading)

                                TextField(
                                    llmPreset.defaultBaseURL ?? "https://api.example.com/v1",
                                    text: $draftConfig.llmBaseURL
                                )
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: draftConfig.llmBaseURL) { _, _ in scheduleTextFieldAutoSave() }
                                .onSubmit { autoSaveConfig() }
                            }
                        }

                        HStack(alignment: .center, spacing: 16) {
                            Text("AI 模型 / 接入点")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: DesignTokens.Layout.settingsLabelWidth, alignment: .leading)

                            TextField(llmPreset.modelPlaceholder, text: $draftConfig.llmModel)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: draftConfig.llmModel) { _, _ in scheduleTextFieldAutoSave() }
                                .onSubmit { autoSaveConfig() }

                            Button(appState.isTestingLLM ? "测试中…" : "测试连接") {
                                runInlineLLMTest()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(appState.isTestingLLM)
                            .fixedSize(horizontal: true, vertical: false)
                        }

                        if llmPreset == .doubao {
                            Text("火山方舟需填写推理接入点 ID（ep-...）或已开通的模型 ID。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.leading, DesignTokens.Layout.settingsLabelWidth + 16)
                        }

                        llmTestResultFeedback
                            .padding(.leading, DesignTokens.Layout.settingsLabelWidth + 16)
                    }

                    Text("支持 DeepSeek / 豆包火山方舟 / 通义 / Kimi / 任意 OpenAI 兼容接口；不填 Key 时自动使用本地离线结构化总结。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, DesignTokens.Layout.settingsLabelWidth + 16)

                    Divider()
                        .padding(.vertical, 6)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("转写完善与个人词库")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Button {
                                appState.showGlossarySheet = true
                            } label: {
                                let pending = appState.pendingGlossaryCount
                                Label(
                                    pending > 0 ? "管理词库（\(pending) 条待确认）" : "管理个人词库…",
                                    systemImage: "character.book.closed"
                                )
                                .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        Toggle(isOn: Binding(
                            get: { appState.config.autoPolishAfterTranscribe ?? false },
                            set: { val in
                                draftConfig.autoPolishAfterTranscribe = val
                                Task { await appState.updateConfigPatch(autoPolishAfterTranscribe: val) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("转录完成后自动用 LLM 完善")
                                    .font(.caption.weight(.medium))
                                Text("默认关闭（先出原始转写，在场次页按需点「AI 完善」）。原稿始终保留。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)

                        Toggle(isOn: Binding(
                            get: { appState.config.glossaryEnabled ?? true },
                            set: { val in
                                draftConfig.glossaryEnabled = val
                                Task { await appState.updateConfigPatch(glossaryEnabled: val) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("启用个人词库与日常学习")
                                    .font(.caption.weight(.medium))
                                Text("自动将已采纳的专有名词注入 Whisper 提示词、AI 完善和搜索谐音匹配。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)

                        HStack {
                            Text("无会话 ID 切片自动合并间隔")
                                .font(.caption.weight(.medium))
                            Spacer()
                            Picker("", selection: Binding(
                                get: { appState.config.sessionGapMinutes ?? 15 },
                                set: { val in
                                    draftConfig.sessionGapMinutes = val
                                    Task { await appState.updateConfigPatch(sessionGapMinutes: val) }
                                }
                            )) {
                                Text("5 分钟").tag(5)
                                Text("10 分钟").tag(10)
                                Text("15 分钟（默认）").tag(15)
                                Text("30 分钟").tag(30)
                                Text("60 分钟").tag(60)
                            }
                            .labelsHidden()
                            .frame(width: 150)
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
                        Text("首次离线转写需从国内镜像下载轻量语音模型（约 228 MB，¥0 永久本地运行）")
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

            Text("支持 SiliconFlow / Groq / OpenAI 及任意 OpenAI 兼容语音转写接口（/audio/transcriptions）")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, DesignTokens.Layout.settingsLabelWidth + 16)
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

            EchoCard {
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(EchoTheme.indigoAccent.opacity(0.12))
                            .frame(width: 38, height: 38)
                        Image(systemName: "globe")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(EchoTheme.indigoAccent)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("内置网页会话")
                            .font(.subheadline.weight(.medium))
                        Text("收藏视频时用于打开分享页面，只保存在这台 Mac 上。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    if didResetWebSession {
                        Text("已重置")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button(isResettingWebSession ? "正在重置…" : "重置会话") {
                        isResettingWebSession = true
                        didResetWebSession = false
                        Task {
                            await appState.resetClipWebSession()
                            isResettingWebSession = false
                            didResetWebSession = true
                            try? await Task.sleep(nanoseconds: 3_000_000_000)
                            didResetWebSession = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isResettingWebSession)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    // MARK: - Group 3B: 系统健康与一键修复

    private var systemHealthAndRepairSection: some View {
        let diag = appState.diagnostics
        let hasIssues = diag?.hasIssues ?? false

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("系统健康与一键修复")
                    .font(.headline)
                Spacer()
                Button {
                    Task {
                        await appState.refreshDiagnostics(force: true)
                        await appState.refreshEnvironmentPreflight()
                    }
                } label: {
                    Label("重新检测", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill((hasIssues ? DesignTokens.Colors.amber : DesignTokens.Colors.accent).opacity(0.13))
                            .frame(width: 36, height: 36)
                        Image(systemName: hasIssues ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(hasIssues ? DesignTokens.Colors.amber : DesignTokens.Colors.accent)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(hasIssues ? "发现待修复项" : "本地引擎运行健康")
                            .font(.subheadline.weight(.semibold))
                        Text(
                            hasIssues
                                ? "点击右侧按钮可自动恢复卡住任务并检测音视频解析组件。"
                                : "语音识别、音视频解析与本地知识库写入通道均正常。"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    Button {
                        Task { await appState.runDiagnosticsRepair(action: "all") }
                    } label: {
                        HStack(spacing: 5) {
                            if appState.isRunningDiagnosticsRepair {
                                ProgressView().controlSize(.mini).tint(.white)
                            } else {
                                Image(systemName: "wrench.and.screwdriver.fill")
                                    .font(.caption2)
                            }
                            Text(appState.isRunningDiagnosticsRepair ? "修复中..." : "诊断修复")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(hasIssues ? DesignTokens.Colors.amber : DesignTokens.Colors.accent)
                    .controlSize(.small)
                    .disabled(appState.isRunningDiagnosticsRepair)
                }

                if let checks = diag?.checks, !checks.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(checks) { item in
                            let sev = item.severity.lowercased()
                            let iconName = sev == "error" ? "xmark.circle.fill" : ((sev == "warning" || sev == "warn") ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                            let tint: Color = sev == "error" ? .red : ((sev == "warning" || sev == "warn") ? DesignTokens.Colors.amber : .green)
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: iconName)
                                    .font(.caption)
                                    .foregroundStyle(tint)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    if !item.detail.isEmpty {
                                        Text(item.detail)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 6)
                                if let action = item.repairAction, !action.isEmpty {
                                    Button("修复") {
                                        Task { await appState.runDiagnosticsRepair(action: action) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .disabled(appState.isRunningDiagnosticsRepair)
                                }
                            }
                        }
                    }
                }

                if appState.pendingLocalUploadsCount > 0 {
                    Divider()
                    HStack(spacing: 8) {
                        Image(systemName: "tray.full.fill")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.indigo)
                        Text("本地有 \(appState.pendingLocalUploadsCount) 段待补传录音（已安全保存）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(appState.isRetryingPendingUploads ? "补传中..." : "立即补传") {
                            Task { await appState.retryPendingLocalUploadsIfNeeded() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(appState.isRetryingPendingUploads)
                    }
                }

                if appState.quarantinedLocalUploadsCount > 0 {
                    Divider()
                    HStack {
                        Label("有 \(appState.quarantinedLocalUploadsCount) 段录音需要手动处理", systemImage: "tray.and.arrow.down")
                            .font(.caption)
                        Spacer()
                        Button("在访达中查看") {
                            NSWorkspace.shared.open(MacAudioRecorder.quarantinedUploadsDirectory)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(
                        hasIssues ? DesignTokens.Colors.amber.opacity(0.32) : DesignTokens.Colors.hairlineBorder,
                        lineWidth: DesignTokens.Layout.hairline
                    )
            )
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
                            TextField(llmPreset.defaultBaseURL ?? "https://api.deepseek.com/v1", text: $draftConfig.llmBaseURL)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: draftConfig.llmBaseURL) { _, _ in scheduleTextFieldAutoSave() }
                                .onSubmit { autoSaveConfig() }
                        }
                        GridRow {
                            Text("AI 模型名称").font(.caption).foregroundStyle(.secondary)
                            TextField(llmPreset.modelPlaceholder, text: $draftConfig.llmModel)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: draftConfig.llmModel) { _, _ in scheduleTextFieldAutoSave() }
                                .onSubmit { autoSaveConfig() }
                        }
                        if draftConfig.asrMode == "cloud" {
                            GridRow {
                                Text("云端语音地址").font(.caption).foregroundStyle(.secondary)
                                TextField("https://api.siliconflow.cn/v1", text: $draftConfig.asrCloudBaseURL)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: draftConfig.asrCloudBaseURL) { _, _ in scheduleTextFieldAutoSave() }
                                    .onSubmit { autoSaveConfig() }
                            }
                            GridRow {
                                Text("云端语音模型").font(.caption).foregroundStyle(.secondary)
                                TextField("FunAudioLLM/SenseVoiceSmall", text: $draftConfig.asrCloudModel)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: draftConfig.asrCloudModel) { _, _ in scheduleTextFieldAutoSave() }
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

                    llmTestResultFeedback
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
                            Text("• 快捷指令剪藏：在「快捷指令」先对「快捷指令输入」执行「URL 编码」，再打开 echobean://clip?url=[URL编码后的文本]，即可一键分享视频到 Echooooo。")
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

                        BackendServiceLogsLeaf(processManager: appState.processManager)
                    }
                }

                Divider()

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("新手引导")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("重新查看环境检测、笔记目录和 3 秒试录向导")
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

    @ViewBuilder
    private var llmTestResultFeedback: some View {
        if let llmRes = appState.lastLLMTestResult {
            Text(llmRes.ok ? "AI 总结检查通过（\(llmRes.latencyMs) ms）" : (ErrorMessageCleaner.clean(llmRes.error) ?? llmRes.error))
                .font(.caption)
                .foregroundStyle(llmRes.ok ? .green : .red)
        }
    }

    private func runInlineLLMTest() {
        let pendingKey = llmAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await saveSettingsPatchNow(newLLMKey: pendingKey.isEmpty ? nil : pendingKey)
            await appState.testLLMConnection(
                provider: draftConfig.llmProvider,
                baseURL: draftConfig.llmBaseURL,
                model: draftConfig.llmModel,
                apiKey: llmAPIKeyInput
            )
        }
    }

    private func inferLLMPreset(from cfg: BackendConfig) -> LLMSummaryPreset {
        let base = cfg.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if base.contains("volces.com") {
            return .doubao
        }
        if base.contains("dashscope.aliyuncs.com") {
            return .qwen
        }
        if base.contains("moonshot.cn") {
            return .kimi
        }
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
        if let defaultBaseURL = preset.defaultBaseURL {
            draftConfig.llmBaseURL = defaultBaseURL
        }
        if let defaultModel = preset.defaultModel {
            if draftConfig.llmModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !preset.isLikelyCompatibleModel(draftConfig.llmModel) {
                draftConfig.llmModel = defaultModel
            }
        }
    }

    private func syncDraftFromAppState() {
        isHydratingDraft = true
        draftConfig = appState.config
        llmPreset = inferLLMPreset(from: appState.config)
        if appState.hasLoadedInitialConfig {
            didSyncDraft = true
        }
        Task { @MainActor in
            isHydratingDraft = false
        }
    }

    private func scheduleTextFieldAutoSave() {
        guard !isHydratingDraft else { return }
        hasUnsavedTextDraft = true
        textFieldsDebounceTask?.cancel()
        textFieldsDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled else { return }
            await saveSettingsPatchNow()
        }
    }

    private func flushPendingDraftEditsIfNeeded() {
        textFieldsDebounceTask?.cancel()
        textFieldsDebounceTask = nil
        llmKeyDebounceTask?.cancel()
        llmKeyDebounceTask = nil
        asrKeyDebounceTask?.cancel()
        asrKeyDebounceTask = nil

        let pendingLLMKey = llmAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingASRKey = asrAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasUnsavedTextDraft || !pendingLLMKey.isEmpty || !pendingASRKey.isEmpty else { return }
        hasUnsavedTextDraft = false
        Task {
            await saveSettingsPatchNow(
                newLLMKey: pendingLLMKey.isEmpty ? nil : pendingLLMKey,
                newASRKey: pendingASRKey.isEmpty ? nil : pendingASRKey
            )
        }
    }

    private func buildSettingsPatch(newLLMKey: String? = nil, newASRKey: String? = nil) -> ConfigPatchPayload {
        var patch = ConfigPatchPayload()
        patch.asrMode = draftConfig.asrMode
        patch.asrEngine = draftConfig.asrEngine
        patch.asrCloudPreset = draftConfig.asrCloudPreset
        patch.asrCloudBaseURL = draftConfig.asrCloudBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        patch.asrCloudModel = draftConfig.asrCloudModel.trimmingCharacters(in: .whitespacesAndNewlines)
        patch.llmProvider = draftConfig.llmProvider
        patch.llmBaseURL = draftConfig.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        patch.llmModel = draftConfig.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if let k = newLLMKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty, k != "***" {
            patch.llmAPIKey = k
        }
        if let k = newASRKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty, k != "***" {
            patch.asrCloudAPIKey = k
        }
        return patch
    }

    private func saveSettingsPatchNow(newLLMKey: String? = nil, newASRKey: String? = nil) async {
        hasUnsavedTextDraft = false
        let patch = buildSettingsPatch(newLLMKey: newLLMKey, newASRKey: newASRKey)
        let ok = await appState.patchSettingsConfig(patch, showToast: false)
        if ok {
            draftConfig.llmAPIKey = appState.config.llmAPIKey
            draftConfig.asrCloudAPIKey = appState.config.asrCloudAPIKey
            if let k = newLLMKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty {
                savedLLMKeyRecently = true
                llmAPIKeyInput = ""
            }
            if let k = newASRKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty {
                savedASRKeyRecently = true
                asrAPIKeyInput = ""
            }
            flashSavedBadge()
        }
    }

    private func autoSaveConfig(newLLMKey: String? = nil, newASRKey: String? = nil) {
        textFieldsDebounceTask?.cancel()
        Task {
            await saveSettingsPatchNow(newLLMKey: newLLMKey, newASRKey: newASRKey)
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
