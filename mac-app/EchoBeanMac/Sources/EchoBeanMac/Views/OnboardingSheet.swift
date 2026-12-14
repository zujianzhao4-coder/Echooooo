import AppKit
import SwiftUI

private enum OnboardingStep: Int, CaseIterable {
    case directory = 1
    case model = 2
    case testRecord = 3

    var shortTitle: String {
        switch self {
        case .directory: return "笔记目录"
        case .model: return "语音模型"
        case .testRecord: return "3秒试录"
        }
    }
}

struct OnboardingSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject var audioRecorder: MacAudioRecorder
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var currentStep: OnboardingStep = .directory
    @State private var isMovingForward: Bool = true
    @State private var selectedVaultPath: String = ""
    @State private var isSavingDirectory: Bool = false

    @State private var isTestingUpload: Bool = false
    @State private var didStartTestRecording: Bool = false
    @State private var testTranscript: String? = nil
    @State private var testResultMessage: String? = nil
    @State private var testErrorMessage: String? = nil
    @State private var testNeedsMicSettings: Bool = false
    @State private var pulseHalo: Bool = false

    init(appState: AppState) {
        self.appState = appState
        self.audioRecorder = appState.audioRecorder
    }

    private var isObsidianDetected: Bool {
        selectedVaultPath.localizedCaseInsensitiveContains("Obsidian Vault")
            || AppState.hasDetectedObsidianVaultRoot
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, DesignTokens.Spacing.xxl)
                .padding(.top, DesignTokens.Spacing.xl)
                .padding(.bottom, DesignTokens.Spacing.lg)

            Divider()

            stepContentContainer
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(DesignTokens.Spacing.xxl)

            Divider()

            footerSection
                .padding(.horizontal, DesignTokens.Spacing.xxl)
                .padding(.vertical, DesignTokens.Spacing.lg)
        }
        .frame(width: 600)
        .frame(minHeight: 460)
        .background(DesignTokens.Colors.windowBackground)
        .onAppear {
            initializeDefaultVaultPath()
            Task {
                if let status = try? await appState.apiClient.fetchModelStatus(token: appState.localPairingToken) {
                    appState.modelStatus = status
                }
            }
        }
        .onDisappear {
            cleanupActiveTestRecordingIfNeeded()
        }
        .onChange(of: audioRecorder.isRecording) { _, recording in
            if recording && !reduceMotion {
                pulseHalo = false
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulseHalo = true
                }
            } else {
                pulseHalo = false
            }
        }
    }

    // MARK: - Header & 3-Step Indicator

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                ZStack {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                        .fill(EchoTheme.heroGradient)
                        .frame(width: 32, height: 32)
                    Image(systemName: "waveform")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("欢迎使用 Echooooo")
                        .font(.headline)
                    Text("只需 3 步，完成个人语音笔记空间配置")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("跳过引导") {
                    cleanupActiveTestRecordingIfNeeded()
                    appState.markOnboardingCompleted()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minHeight: 28)
            }

            stepProgressHeader
        }
    }

    private var stepProgressHeader: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: 0) {
                ForEach(Array(OnboardingStep.allCases.enumerated()), id: \.element.rawValue) { idx, step in
                    stepPill(step)

                    if idx < OnboardingStep.allCases.count - 1 {
                        let filled = currentStep.rawValue > step.rawValue
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(filled ? DesignTokens.Colors.accent : .secondary.opacity(0.45))
                            .padding(.horizontal, DesignTokens.Spacing.sm)
                    }
                }
                Spacer(minLength: 0)
            }

            GeometryReader { geo in
                let fraction = CGFloat(currentStep.rawValue) / CGFloat(OnboardingStep.allCases.count)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                        .frame(height: 4)

                    Capsule(style: .continuous)
                        .fill(DesignTokens.Colors.accent)
                        .frame(width: max(geo.size.width * fraction, 12), height: 4)
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86),
                            value: currentStep
                        )
                }
            }
            .frame(height: 4)
        }
    }

    private func stepPill(_ step: OnboardingStep) -> some View {
        let isCompleted = currentStep.rawValue > step.rawValue
        let isActive = currentStep == step
        let badgeColor: Color = isCompleted ? .green : (isActive ? DesignTokens.Colors.accent : .secondary.opacity(0.35))

        return HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(badgeColor)
                    .frame(width: 20, height: 20)
                if isCompleted {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                } else {
                    Text("\(step.rawValue)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
            }

            Text(step.shortTitle)
                .font(.caption.weight(isActive ? .semibold : .medium))
                .foregroundStyle(isActive ? .primary : .secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule(style: .continuous)
                .fill(isActive ? DesignTokens.Colors.accent.opacity(0.10) : Color.primary.opacity(0.04))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    isActive ? DesignTokens.Colors.accent.opacity(0.28) : DesignTokens.Colors.hairlineBorder,
                    lineWidth: DesignTokens.Layout.hairline
                )
        )
    }

    // MARK: - Step Content Container

    @ViewBuilder
    private var stepContentContainer: some View {
        ZStack(alignment: .topLeading) {
            switch currentStep {
            case .directory:
                stepOneDirectoryView
                    .id(OnboardingStep.directory)
                    .transition(stepTransition)
            case .model:
                stepTwoModelView
                    .id(OnboardingStep.model)
                    .transition(stepTransition)
            case .testRecord:
                stepThreeTestRecordView
                    .id(OnboardingStep.testRecord)
                    .transition(stepTransition)
            }
        }
        .clipped()
    }

    private var stepTransition: AnyTransition {
        if reduceMotion {
            return .identity
        }
        return .asymmetric(
            insertion: .move(edge: isMovingForward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: isMovingForward ? .leading : .trailing).combined(with: .opacity)
        )
    }

    // MARK: - Step 1: 选择笔记保存位置

    private var stepOneDirectoryView: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            VStack(alignment: .leading, spacing: 6) {
                Text("选择笔记保存位置")
                    .font(.title3.bold())
                Text("录音转写和每日总结会自动整理为整洁的 Markdown 笔记，全程保存在您的 Mac 本地。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            EchoCard {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        ZStack {
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous)
                                .fill(DesignTokens.Colors.accent.opacity(0.12))
                                .frame(width: 42, height: 42)
                            Image(systemName: isObsidianDetected ? "books.vertical.fill" : "folder.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(DesignTokens.Colors.accent)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                Text(EchoTheme.friendlyPathDisplay(selectedVaultPath))
                                    .font(.headline)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if isObsidianDetected {
                                    StatusPill(text: "已检测到 Obsidian", color: .green)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }

                            Text(isObsidianDetected
                                 ? "将自动同步进您的 Obsidian Vault / Echooooo，打开 Obsidian 即可阅读。"
                                 : "推荐保存在 Documents / Echooooo，随时可在访达中查看或接入 Obsidian。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: DesignTokens.Spacing.sm)

                        Button("更改位置") {
                            pickVaultDirectory()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .frame(minHeight: DesignTokens.Layout.controlHeight)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "lock.shield.fill")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.teal)
                Text("隐私提示：笔记文件只写在您指定的本地文件夹，不会上传第三方云端。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, DesignTokens.Spacing.xs)

            Spacer(minLength: 0)
        }
    }

    // MARK: - Step 2: 准备免费本地语音识别

    private var stepTwoModelView: some View {
        let status = appState.modelStatus
        let isReady = status?.sensevoiceReady ?? false
        let isDownloading = (status?.downloading ?? false) || appState.isStartingModelDownload
        let progressPct = status?.progressPct ?? 0
        let downloadedBytes = status?.downloadedBytes ?? 0
        let totalBytes = (status?.totalBytes ?? 0) > 0 ? (status?.totalBytes ?? 0) : Int64(228 * 1024 * 1024)
        let cleanedError = ErrorMessageCleaner.clean(status?.error)

        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            VStack(alignment: .leading, spacing: 6) {
                Text("准备免费本地语音识别")
                    .font(.title3.bold())
                Text("下载一次轻量级离线语音模型后，即可完全免费在本机将语音转为中文与英文笔记。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            EchoCard {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        ZStack {
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous)
                                .fill((isReady ? Color.green : DesignTokens.Colors.accent).opacity(0.12))
                                .frame(width: 42, height: 42)
                            if isDownloading {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: isReady ? "checkmark.seal.fill" : "waveform.badge.mic")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(isReady ? .green : DesignTokens.Colors.accent)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("本地离线语音模型（SenseVoiceSmall）")
                                .font(.headline)

                            if isReady {
                                StatusPill(
                                    text: "免费本地模型已就绪（完全免费离线可用）",
                                    color: .green,
                                    icon: "checkmark.circle.fill"
                                )
                                .fixedSize(horizontal: true, vertical: false)
                            } else {
                                Text("约 228 MB · ¥0 免费 · 无需联网即可高速识别")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer(minLength: 0)
                    }

                    if !isReady && isDownloading {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: min(max(progressPct / 100.0, 0), 1))
                                .progressViewStyle(.linear)
                                .tint(DesignTokens.Colors.accent)

                            HStack {
                                Text("\(formatMegabytes(downloadedBytes)) / \(formatMegabytes(totalBytes)) (\(Int(progressPct.rounded()))%)")
                                    .font(.caption.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if let file = status?.currentFile, !file.isEmpty {
                                    Text(file)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }

                    if !isReady, !isDownloading, let cleanedError, !cleanedError.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                            Text(cleanedError)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                        }
                        .padding(DesignTokens.Spacing.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous))
                    }

                    if !isReady {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            Button {
                                Task { await appState.startSenseVoiceModelDownload(force: false) }
                            } label: {
                                if isDownloading {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.small)
                                        Text("正在下载语音模型...")
                                    }
                                } else {
                                    Label("一键下载语音模型 (~228 MB，¥0 免费)", systemImage: "arrow.down.circle.fill")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(DesignTokens.Colors.accent)
                            .controlSize(.regular)
                            .frame(minHeight: DesignTokens.Layout.controlHeight)
                            .disabled(isDownloading)

                            Spacer()

                            Button("改用云端接口跳过下载") {
                                advance(to: .testRecord)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .onAppear {
            Task {
                if let status = try? await appState.apiClient.fetchModelStatus(token: appState.localPairingToken) {
                    appState.modelStatus = status
                    if status.downloading {
                        appState.startModelDownloadPolling()
                    }
                }
            }
        }
    }

    // MARK: - Step 3: 3 秒试录体验

    private var stepThreeTestRecordView: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            VStack(alignment: .leading, spacing: 6) {
                Text("3 秒试录体验")
                    .font(.title3.bold())
                Text("对着 Mac 麦克风说一句话试试，体验秒级转写与自动整理。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            EchoCard {
                VStack(spacing: DesignTokens.Spacing.lg) {
                    testRecordButton

                    if !audioRecorder.isRecording && !isTestingUpload && testTranscript == nil && testErrorMessage == nil {
                        Text("建议试说：“今天下午三点记得和团队同步阶段进展”")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let transcript = testTranscript {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                                Text("识别结果")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                                Spacer()
                                Text("已添加到「记录」")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            Text(transcript.isEmpty ? (testResultMessage ?? "已完成录音，可稍后在「设置」确认语音识别配置。") : transcript)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(DesignTokens.Spacing.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.green.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous)
                                .strokeBorder(Color.green.opacity(0.22), lineWidth: DesignTokens.Layout.hairline)
                        )
                    } else if let err = testErrorMessage {
                        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if testNeedsMicSettings {
                                Button("打开系统设置") {
                                    audioRecorder.openMicrophonePrivacySettings()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(DesignTokens.Spacing.md)
                        .background(Color.red.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.banner, style: .continuous))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, DesignTokens.Spacing.sm)
            }

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var testRecordButton: some View {
        if isTestingUpload {
            Button {} label: {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在转写这句话...")
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.accent)
            .controlSize(.large)
            .disabled(true)
        } else if audioRecorder.isRecording {
            Button {
                Task { await toggleStepThreeTestRecording() }
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        if !reduceMotion {
                            Circle()
                                .fill(Color.white.opacity(0.32))
                                .frame(width: 16, height: 16)
                                .scaleEffect(pulseHalo ? 1.45 : 0.85)
                                .opacity(pulseHalo ? 0.1 : 0.6)
                        }
                        Circle()
                            .fill(Color.white)
                            .frame(width: 8, height: 8)
                    }
                    .frame(width: 16, height: 16)

                    if !reduceMotion {
                        RecordingMicroWaveformBars(level: audioRecorder.currentLevel)
                    }

                    Text("停止并查看结果")
                        .fontWeight(.semibold)

                    Text(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.22))
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
        } else {
            Button {
                Task { await toggleStepThreeTestRecording() }
            } label: {
                Label(
                    testTranscript == nil ? "点我录一句话测试" : "再录一句试试",
                    systemImage: "mic.fill"
                )
                .font(.body.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.accent)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
        }
    }

    // MARK: - Footer Navigation

    private var footerSection: some View {
        HStack {
            if currentStep != .directory {
                Button {
                    let prev = OnboardingStep(rawValue: currentStep.rawValue - 1) ?? .directory
                    retreat(to: prev)
                } label: {
                    Label("上一步", systemImage: "chevron.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .frame(minHeight: DesignTokens.Layout.controlHeight)
                .disabled(audioRecorder.isRecording || isTestingUpload)
            }

            Spacer()

            switch currentStep {
            case .directory:
                Button {
                    confirmDirectoryAndContinue()
                } label: {
                    if isSavingDirectory {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("保存中...")
                        }
                    } else {
                        Text("确认并使用")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
                .controlSize(.regular)
                .frame(minHeight: DesignTokens.Layout.controlHeight)
                .disabled(isSavingDirectory)

            case .model:
                if appState.modelStatus?.sensevoiceReady == true {
                    Button("下一步") {
                        advance(to: .testRecord)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)
                    .controlSize(.regular)
                    .frame(minHeight: DesignTokens.Layout.controlHeight)
                } else {
                    Button("稍后下载，先体验") {
                        advance(to: .testRecord)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minHeight: DesignTokens.Layout.controlHeight)
                }

            case .testRecord:
                Button("开始使用 Echooooo") {
                    cleanupActiveTestRecordingIfNeeded()
                    appState.markOnboardingCompleted()
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
                .controlSize(.regular)
                .frame(minHeight: DesignTokens.Layout.controlHeight)
                .disabled(isTestingUpload)
            }
        }
    }

    // MARK: - Actions

    private func initializeDefaultVaultPath() {
        let current = appState.config.obsidianVaultDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty && !current.hasSuffix("/Obsidian Vault/EchoBean") {
            selectedVaultPath = current
        } else {
            selectedVaultPath = AppState.detectedDefaultObsidianVaultPath
        }
    }

    private func pickVaultDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择笔记保存位置"
        panel.message = "Echooooo 会将每日语音笔记与总结保存在该目录下"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            selectedVaultPath = url.path
        }
    }

    private func confirmDirectoryAndContinue() {
        let chosen = selectedVaultPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalPath = chosen.isEmpty ? AppState.detectedDefaultObsidianVaultPath : chosen
        let legacyNLM = appState.config.notebooklmDir.hasSuffix("/EchoBean/NotebookLM_Sources")
            || appState.config.notebooklmDir.isEmpty
        let legacyFolder = (appState.config.gdriveRemoteFolder ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        isSavingDirectory = true
        Task {
            let ok = await appState.updateConfigPatch(
                obsidianVaultDir: finalPath,
                obsidianEnabled: true,
                notebooklmDir: legacyNLM ? AppState.defaultNotebookLMPath : nil,
                gdriveRemoteFolder: (legacyFolder.isEmpty || legacyFolder == "EchoBean") ? "Echooooo" : nil
            )
            isSavingDirectory = false
            if ok {
                advance(to: .model)
            }
        }
    }

    private func toggleStepThreeTestRecording() async {
        if audioRecorder.isRecording {
            isTestingUpload = true
            defer {
                isTestingUpload = false
                didStartTestRecording = false
            }
            var tempURL: URL?
            do {
                let fileURL = try await audioRecorder.stopRecording()
                tempURL = fileURL
                let res = try await appState.apiClient.ingestAudioFile(
                    fileURL: fileURL,
                    vendor: "mac_mic",
                    deviceId: "mac-mic",
                    deviceName: "本机麦克风",
                    captureMode: "ambient",
                    sync: true,
                    token: appState.localPairingToken
                )
                try? FileManager.default.removeItem(at: fileURL)
                await appState.refreshAll()
                testErrorMessage = nil
                testNeedsMicSettings = false
                let cleanedText = SummaryMarkdownParser.stripInlineMarkdown(res.transcript ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if res.ok {
                    testTranscript = cleanedText
                    if cleanedText.isEmpty {
                        testResultMessage = ErrorMessageCleaner.clean(res.error)
                            ?? "试录音频已保存（当前未检测到语音识别文字，可在「设置」配置识别引擎）"
                    } else {
                        testResultMessage = nil
                    }
                } else {
                    testTranscript = nil
                    testErrorMessage = ErrorMessageCleaner.clean(res.error) ?? "录音识别未能完成，请重试"
                }
            } catch MacRecorderError.emptyRecording {
                if let u = tempURL { try? FileManager.default.removeItem(at: u) }
                testTranscript = nil
                testErrorMessage = "录音时间太短，请多说一两个字再点击停止"
                testNeedsMicSettings = false
            } catch {
                if let u = tempURL { try? FileManager.default.removeItem(at: u) }
                testTranscript = nil
                testErrorMessage = ErrorMessageCleaner.clean(error.localizedDescription) ?? error.localizedDescription
                testNeedsMicSettings = false
            }
            return
        }

        guard !isTestingUpload else { return }
        testErrorMessage = nil
        testNeedsMicSettings = false
        do {
            try await audioRecorder.startRecording(preferredDeviceID: appState.selectedMicrophoneId)
            didStartTestRecording = true
        } catch MacRecorderError.permissionDenied {
            testNeedsMicSettings = true
            testErrorMessage = MacRecorderError.permissionDenied.errorDescription
        } catch MacRecorderError.noMicrophoneAvailable {
            testNeedsMicSettings = false
            testErrorMessage = MacRecorderError.noMicrophoneAvailable.errorDescription
        } catch {
            testNeedsMicSettings = false
            testErrorMessage = error.localizedDescription
        }
    }

    private func cleanupActiveTestRecordingIfNeeded() {
        if didStartTestRecording && audioRecorder.isRecording {
            audioRecorder.cancelRecording()
            didStartTestRecording = false
        }
    }

    private func advance(to next: OnboardingStep) {
        isMovingForward = true
        if reduceMotion {
            currentStep = next
        } else {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                currentStep = next
            }
        }
    }

    private func retreat(to previous: OnboardingStep) {
        isMovingForward = false
        if reduceMotion {
            currentStep = previous
        } else {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                currentStep = previous
            }
        }
    }

    private func formatMegabytes(_ bytes: Int64) -> String {
        let mb = max(0, Double(bytes)) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }
}
