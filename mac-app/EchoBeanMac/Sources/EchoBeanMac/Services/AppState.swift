import AppKit
import Foundation
import SwiftUI

enum MainTab: String, CaseIterable, Identifiable {
    case digest = "知识工作台"
    case tasks = "实时任务流"
    case connect = "总览与配对"
    case sync = "知识库与同步"
    case setup = "iPhone 装机与配置"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .digest: return "sparkles.rectangle.stack"
        case .tasks: return "waveform.badge.mic"
        case .connect: return "qrcode"
        case .sync: return "externaldrive.connected.to.line.below"
        case .setup: return "iphone.and.arrow.forward"
        }
    }

    var subtitle: String {
        switch self {
        case .digest: return "时间线转录 & AI 画布"
        case .tasks: return "语音切片 & 视频收录"
        case .connect: return "状态监控 & 扫码配对"
        case .sync: return "Obsidian / 云盘 / NotebookLM"
        case .setup: return "免付费装机 & 引擎配置"
        }
    }
}

struct BannerNotice: Equatable {
    let message: String
    let isError: Bool
}

@MainActor
final class AppState: ObservableObject {
    @Published var selectedTab: MainTab = .digest
    @Published var selectedDate: String = EchoTheme.todayString()
    @Published var selectedTaskId: String?
    @Published var livePollingEnabled: Bool = true

    @Published var health: HealthResponse?
    @Published var tasks: [TaskItem] = []
    @Published var daily: DailyResponse?
    @Published var config: BackendConfig = .default
    @Published var gdriveStatus: GDriveStatusResponse?

    @Published var lastSummarizeInfo: SummarizeResponse?
    @Published var lastExportInfo: NotebookLMExportResponse?
    @Published var lastGDriveSyncInfo: GDriveSyncResponse?
    @Published var lastASRTestResult: ASRTestResponse?
    @Published var lastLLMTestResult: LLMTestResponse?

    @Published var isLoadingRefresh: Bool = false
    @Published var isSummarizing: Bool = false
    @Published var isExportingNotebookLM: Bool = false
    @Published var isSavingConfig: Bool = false
    @Published var isSubmittingClip: Bool = false
    @Published var isTestingASR: Bool = false
    @Published var isTestingLLM: Bool = false
    @Published var isRefreshingGDrive: Bool = false
    @Published var isSyncingGDrive: Bool = false
    @Published var retranscribingIds: Set<String> = []
    @Published var deletingIds: Set<String> = []

    @Published var banner: BannerNotice?
    @Published var localPairingToken: String {
        didSet {
            UserDefaults.standard.set(localPairingToken, forKey: "echobean.localPairingToken")
        }
    }

    let processManager: BackendProcessManager
    let bonjourMonitor: BonjourMonitor
    let apiClient: EchoBeanAPIClient
    let audioPlayer: AudioPlayerManager

    private var pollingTask: Task<Void, Never>?
    private var bannerClearTask: Task<Void, Never>?
    private var hasLoadedInitialConfig = false

    init() {
        let pm = BackendProcessManager()
        let client = EchoBeanAPIClient(port: pm.port)
        self.processManager = pm
        self.bonjourMonitor = BonjourMonitor()
        self.apiClient = client
        self.audioPlayer = AudioPlayerManager()
        self.localPairingToken = UserDefaults.standard.string(forKey: "echobean.localPairingToken") ?? ""
        pm.onPortChanged = { newPort in
            client.updatePort(newPort)
        }
        self.audioPlayer.onError = { [weak self] msg in
            self?.showBanner("音频播放失败：\(msg)", isError: true)
        }
    }

    var workbenchTasks: [TaskItem] {
        if let dailyTasks = daily?.tasks, !dailyTasks.isEmpty {
            return dailyTasks
        }
        return tasks
    }

    func startUp() {
        bonjourMonitor.start()
        Task {
            await processManager.ensureStartedOnLaunch()
            await refreshAll(loadConfig: true)
            startPollingLoop()
        }
    }

    func shutdown() {
        pollingTask?.cancel()
        pollingTask = nil
        audioPlayer.stop()
        bonjourMonitor.stop()
        processManager.stopBackendSyncOnQuit()
    }

    func startPollingLoop() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled else { break }
                if self.livePollingEnabled {
                    await self.refreshAll(loadConfig: !self.hasLoadedInitialConfig)
                }
            }
        }
    }

    func refreshAll(loadConfig: Bool = false) async {
        isLoadingRefresh = true
        defer { isLoadingRefresh = false }

        do {
            let h = try await apiClient.fetchHealth(token: localPairingToken)
            health = h
            if case .stopped = processManager.runState {
                processManager.runState = .runningExternal
            } else if case .starting = processManager.runState {
                processManager.runState = .runningManaged
            }

            async let tasksCall = apiClient.fetchTasks(date: selectedDate, limit: 80, token: localPairingToken)
            async let dailyCall = apiClient.fetchDaily(date: selectedDate, token: localPairingToken)
            async let gdriveCall = try? apiClient.fetchGDriveStatus(token: localPairingToken)

            let (tRes, dRes) = try await (tasksCall, dailyCall)
            tasks = tRes.tasks
            daily = dRes
            if let gStatus = await gdriveCall {
                gdriveStatus = gStatus
            }

            if loadConfig || !hasLoadedInitialConfig {
                if let cfg = try? await apiClient.fetchConfig(token: localPairingToken) {
                    config = cfg
                    if !cfg.pairingToken.isEmpty {
                        localPairingToken = cfg.pairingToken
                    }
                    hasLoadedInitialConfig = true
                }
            }
        } catch {
            // Keep existing process state if starting; only mark stopped when external vanished
            if case .runningExternal = processManager.runState {
                processManager.runState = .stopped
            }
        }
    }

    func submitClip(url: String, note: String) async -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showBanner("请输入视频、网页链接或分享文案", isError: true)
            return false
        }
        guard let extracted = ShareTextExtractor.extract(from: trimmed) else {
            showBanner("未识别到有效链接（请包含 http:// 或 https://）", isError: true)
            return false
        }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalNote = trimmedNote.isEmpty ? extracted.suggestedNote : trimmedNote

        isSubmittingClip = true
        defer { isSubmittingClip = false }

        do {
            let res = try await apiClient.submitClip(url: extracted.url, note: finalNote, token: localPairingToken)
            if res.ok {
                if let newId = res.taskID, !newId.isEmpty {
                    selectedTaskId = newId
                }
                showBanner("已加入转录队列（\(extracted.platform)）：\(extracted.url)", isError: false)
                await refreshAll()
                return true
            } else {
                showBanner("提交失败，请检查后端日志", isError: true)
                return false
            }
        } catch {
            showBanner(error.localizedDescription, isError: true)
            return false
        }
    }

    func submitHighlight(note: String) async {
        do {
            let res = try await apiClient.submitHighlight(note: note, token: localPairingToken)
            if res.ok {
                showBanner("已记录高光标记", isError: false)
                await refreshAll()
            }
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    func toggleAudioPlayback(for task: TaskItem) {
        audioPlayer.togglePlayPause(
            segmentId: task.id,
            audioPath: task.audioURL,
            apiClient: apiClient,
            token: localPairingToken
        )
    }

    func retranscribeSegment(_ segmentId: String, engine: String? = nil) async {
        guard !retranscribingIds.contains(segmentId) else { return }
        retranscribingIds.insert(segmentId)
        defer { retranscribingIds.remove(segmentId) }

        do {
            let updated = try await apiClient.retranscribeSegment(
                segmentId: segmentId,
                engine: engine,
                token: localPairingToken
            )
            if let idx = tasks.firstIndex(where: { $0.id == segmentId }) {
                tasks[idx] = updated
            }
            let statusLower = updated.status.lowercased()
            if statusLower == "error" || statusLower == "failed" {
                let errDetail = updated.cleanedError ?? "请检查链接或网络后重试"
                showBanner("重新解析未成功：\(errDetail)", isError: true)
            } else if updated.kind == "clip" {
                showBanner("已重新解析视频/网页内容", isError: false)
            } else {
                let engineLabel = updated.displayASREngine ?? (engine.map { ASREngineCatalog.shortBadgeName($0) } ?? "默认引擎")
                showBanner("已使用 \(engineLabel) 重新转录", isError: false)
            }
            await refreshAll()
        } catch {
            showBanner("重新解析失败：\(error.localizedDescription)", isError: true)
        }
    }

    func deleteSegment(_ segmentId: String) async {
        guard !deletingIds.contains(segmentId) else { return }
        deletingIds.insert(segmentId)
        defer { deletingIds.remove(segmentId) }

        do {
            audioPlayer.invalidateCache(for: segmentId)
            try await apiClient.deleteSegment(segmentId: segmentId, token: localPairingToken)
            tasks.removeAll { $0.id == segmentId }
            if selectedTaskId == segmentId {
                selectedTaskId = nil
            }
            showBanner("已删除该条记录", isError: false)
            await refreshAll()
        } catch {
            showBanner("删除失败：\(error.localizedDescription)", isError: true)
        }
    }

    func summarizeToday() async {
        isSummarizing = true
        defer { isSummarizing = false }
        do {
            let res = try await apiClient.summarize(date: selectedDate, token: localPairingToken)
            lastSummarizeInfo = res
            await refreshAll()
            let engineLabel = res.usedLLM ? (res.llmBackend ?? "DeepSeek") : "离线结构化兜底"
            if let err = res.llmError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
                showBanner("总结完成（已降级为 \(engineLabel)）：\(err)", isError: false)
            } else {
                showBanner("总结完成（\(engineLabel)），已同步写入知识库", isError: false)
            }
        } catch {
            showBanner("总结失败：\(error.localizedDescription)", isError: true)
        }
    }

    func testASRConnection(
        mode: String?,
        engine: String?,
        preset: String?,
        baseURL: String?,
        model: String?,
        apiKey: String?
    ) async {
        isTestingASR = true
        defer { isTestingASR = false }

        let cleanMode = mode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEngine = engine?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPreset = preset?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBaseURL = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            let res = try await apiClient.testASRConnection(
                mode: (cleanMode?.isEmpty == false) ? cleanMode : nil,
                engine: (cleanEngine?.isEmpty == false) ? cleanEngine : nil,
                preset: (cleanPreset?.isEmpty == false) ? cleanPreset : nil,
                baseURL: (cleanBaseURL?.isEmpty == false) ? cleanBaseURL : nil,
                model: (cleanModel?.isEmpty == false) ? cleanModel : nil,
                apiKey: (cleanKey?.isEmpty == false && cleanKey != "***") ? cleanKey : nil,
                token: localPairingToken
            )
            lastASRTestResult = res
            if res.ok {
                showBanner("ASR 引擎就绪（\(res.asrEngine): \(res.asrModel)，\(res.latencyMs) ms）", isError: false)
            } else {
                showBanner("ASR 检查未通过：\(res.error.isEmpty ? "未知错误" : res.error)", isError: true)
            }
        } catch {
            let errMsg = error.localizedDescription
            lastASRTestResult = ASRTestResponse(
                ok: false,
                asrMode: cleanMode ?? config.asrMode,
                asrEngine: cleanEngine ?? config.asrEngine,
                asrModel: cleanModel ?? "",
                message: "",
                latencyMs: 0,
                error: errMsg
            )
            showBanner("ASR 测试请求失败：\(errMsg)", isError: true)
        }
    }

    func testLLMConnection(
        provider: String?,
        baseURL: String?,
        model: String?,
        apiKey: String?
    ) async {
        isTestingLLM = true
        defer { isTestingLLM = false }

        let cleanProvider = provider?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBaseURL = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            let res = try await apiClient.testLLMConnection(
                provider: (cleanProvider?.isEmpty == false) ? cleanProvider : nil,
                baseURL: (cleanBaseURL?.isEmpty == false) ? cleanBaseURL : nil,
                model: (cleanModel?.isEmpty == false) ? cleanModel : nil,
                apiKey: (cleanKey?.isEmpty == false && cleanKey != "***") ? cleanKey : nil,
                token: localPairingToken
            )
            lastLLMTestResult = res
            if res.ok {
                showBanner("DeepSeek 连接成功（\(res.llmBackend)，\(res.latencyMs) ms）", isError: false)
            } else {
                showBanner("DeepSeek 连接失败：\(res.error.isEmpty ? "未知错误" : res.error)", isError: true)
            }
        } catch {
            let errMsg = error.localizedDescription
            lastLLMTestResult = LLMTestResponse(
                ok: false,
                llmBackend: cleanProvider ?? config.llmProvider,
                reply: "",
                latencyMs: 0,
                error: errMsg
            )
            showBanner("连接测试请求失败：\(errMsg)", isError: true)
        }
    }

    func refreshGDriveStatus() async {
        isRefreshingGDrive = true
        defer { isRefreshingGDrive = false }
        do {
            let status = try await apiClient.fetchGDriveStatus(token: localPairingToken)
            gdriveStatus = status
            if status.desktopAvailable || status.rcloneAvailable {
                showBanner("已检测到可用 Google Drive 通道（模式：\(status.activeMode)）", isError: false)
            } else {
                showBanner("暂未检测到 Google Drive 桌面盘或 rclone 远端", isError: true)
            }
        } catch {
            showBanner("检测 Google Drive 通道失败：\(error.localizedDescription)", isError: true)
        }
    }

    func syncGDriveNow(mode: String? = nil) async {
        isSyncingGDrive = true
        defer { isSyncingGDrive = false }
        do {
            let res = try await apiClient.syncGDriveNow(date: selectedDate, mode: mode, token: localPairingToken)
            lastGDriveSyncInfo = res
            if res.ok {
                showBanner("Google Drive 同步完成（\(res.mode)，共 \(res.syncedFiles.count) 个文件）", isError: false)
            } else {
                let errSummary = res.errors.first ?? "同步返回失败"
                showBanner("Google Drive 同步异常：\(errSummary)", isError: true)
            }
            await refreshGDriveStatus()
        } catch {
            showBanner("Google Drive 同步失败：\(error.localizedDescription)", isError: true)
        }
    }

    func exportNotebookLM(days: Int = 7) async {
        isExportingNotebookLM = true
        defer { isExportingNotebookLM = false }
        do {
            let res = try await apiClient.exportNotebookLM(date: selectedDate, days: days, token: localPairingToken)
            lastExportInfo = res
            showBanner("已导出近 \(days) 天 NotebookLM 来源包（共 \(res.files.count) 个文件）", isError: false)
            await refreshAll()
        } catch {
            showBanner("导出失败：\(error.localizedDescription)", isError: true)
        }
    }

    func saveConfig(_ updated: BackendConfig, newAPIKey: String? = nil, newASRAPIKey: String? = nil) async {
        isSavingConfig = true
        defer { isSavingConfig = false }

        var payload = updated
        if let key = newAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            payload.llmAPIKey = key
        }
        if let asrKey = newASRAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines), !asrKey.isEmpty {
            payload.asrCloudAPIKey = asrKey
        }

        do {
            let saved = try await apiClient.updateConfig(payload, token: localPairingToken)
            config = saved
            localPairingToken = saved.pairingToken
            hasLoadedInitialConfig = true
            await refreshAll()
            showBanner("配置已保存并生效", isError: false)
        } catch {
            showBanner("保存配置失败：\(error.localizedDescription)", isError: true)
        }
    }

    func addSyncDirViaPanel() async {
        let panel = NSOpenPanel()
        panel.title = "选择同步目录（如 Google Drive / iCloud / Dropbox）"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        var updated = config
        if !updated.syncDirs.contains(url.path) {
            updated.syncDirs.append(url.path)
            await saveConfig(updated, newAPIKey: nil)
        }
    }

    func removeSyncDir(_ path: String) async {
        var updated = config
        updated.syncDirs.removeAll { $0 == path }
        await saveConfig(updated, newAPIKey: nil)
    }

    func openInFinder(_ rawPath: String) {
        let expanded = (rawPath as NSString).expandingTildeInPath
        guard !expanded.isEmpty else {
            showBanner("路径尚未配置", isError: true)
            return
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: expanded) {
            NSWorkspace.shared.open(URL(fileURLWithPath: expanded))
        } else {
            let parent = (expanded as NSString).deletingLastPathComponent
            if fm.fileExists(atPath: parent) {
                NSWorkspace.shared.open(URL(fileURLWithPath: parent))
                showBanner("目录尚未生成，已打开上级目录：\(parent)", isError: false)
            } else {
                showBanner("目录不存在：\(expanded)", isError: true)
            }
        }
    }

    func openURL(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    func copyToClipboard(_ text: String, label: String = "内容") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showBanner("已复制\(label)到剪贴板", isError: false)
    }

    func showBanner(_ message: String, isError: Bool) {
        banner = BannerNotice(message: message, isError: isError)
        bannerClearTask?.cancel()
        bannerClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.banner = nil
        }
    }
}
