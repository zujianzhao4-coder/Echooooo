import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum MainTab: String, CaseIterable, Identifiable {
    case records = "记录"
    case devices = "设备"
    case sync = "同步"
    case settings = "设置"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .records: return "mic.fill"
        case .devices: return "headphones"
        case .sync: return "arrow.triangle.2.circlepath.icloud"
        case .settings: return "gearshape.fill"
        }
    }
}

struct BannerNotice: Equatable {
    let message: String
    let isError: Bool
}

@MainActor
final class AppState: ObservableObject {
    @Published var selectedTab: MainTab = .records
    @Published var selectedDate: String = EchoTheme.todayString()
    @Published var selectedTaskId: String?
    @Published var livePollingEnabled: Bool = true
    @Published var expandPairingInSettings: Bool = false
    @Published var showOnboardingSheet: Bool = false
    @Published private(set) var hasCheckedInitialData: Bool = false

    @Published var health: HealthResponse?
    @Published var tasks: [TaskItem] = []
    @Published var daily: DailyResponse?
    @Published var activity: ActivityResponse?
    @Published var config: BackendConfig = .default
    @Published var gdriveStatus: GDriveStatusResponse?
    @Published var devices: [HardwareDeviceItem] = []
    @Published var devicesOnlineCount: Int = 0
    @Published var watchFolderStatus: WatchFolderStatus?
    @Published var modelStatus: ModelStatusResponse?
    @Published var hardwareEvents: [HardwareEventItem] = []
    @Published var autoSummarizeEnabled: Bool = true
    @Published var autoSummarizeDebounceSec: Int = 45

    @Published var lastSummarizeInfo: SummarizeResponse?
    @Published var lastExportInfo: NotebookLMExportResponse?
    @Published var lastGDriveSyncInfo: GDriveSyncResponse?
    @Published var lastASRTestResult: ASRTestResponse?
    @Published var lastLLMTestResult: LLMTestResponse?
    @Published var lastPlaudTestResult: PlaudTokenTestResponse?

    @Published var isLoadingRefresh: Bool = false
    @Published var isSummarizing: Bool = false
    @Published var isExportingNotebookLM: Bool = false
    @Published var isSavingConfig: Bool = false
    @Published var isSubmittingClip: Bool = false
    @Published var isUploadingAudioFile: Bool = false
    @Published var isUploadingRecording: Bool = false
    @Published var uploadingFileName: String?
    @Published var uploadingFileProgressText: String?
    @Published var isStartingModelDownload: Bool = false
    @Published var isTestingASR: Bool = false
    @Published var isTestingLLM: Bool = false
    @Published var isTestingPlaud: Bool = false
    @Published var isRefreshingGDrive: Bool = false
    @Published var isSyncingGDrive: Bool = false
    @Published var isRefreshingHardware: Bool = false
    @Published var isUpdatingWatchFolder: Bool = false
    @Published var isScanningWatchFolder: Bool = false
    @Published var isLoadingHardwareEvents: Bool = false
    @Published var isSimulatingHardware: Bool = false
    @Published var retranscribingIds: Set<String> = []
    @Published var deletingIds: Set<String> = []

    @Published var banner: BannerNotice?
    @Published var micAlertMessage: String?
    @Published var micAlertNeedsSystemSettings: Bool = false

    @Published var selectedMicrophoneId: String {
        didSet {
            UserDefaults.standard.set(selectedMicrophoneId, forKey: "echobean.selectedMicrophoneId")
        }
    }

    @Published var recognitionLanguage: String {
        didSet {
            UserDefaults.standard.set(recognitionLanguage, forKey: "echobean.recognitionLanguage")
        }
    }

    @Published var obsidianEnabled: Bool {
        didSet {
            UserDefaults.standard.set(obsidianEnabled, forKey: "echobean.obsidianEnabled")
        }
    }

    @Published var localHighlightOverrides: [String: Bool] {
        didSet {
            if let data = try? JSONEncoder().encode(localHighlightOverrides) {
                UserDefaults.standard.set(data, forKey: "echobean.localHighlightOverrides")
            }
        }
    }

    @Published var localPairingToken: String {
        didSet {
            UserDefaults.standard.set(localPairingToken, forKey: "echobean.localPairingToken")
        }
    }

    let processManager: BackendProcessManager
    let bonjourMonitor: BonjourMonitor
    let hardwareDiscovery: HardwareDiscoveryService
    let apiClient: EchoBeanAPIClient
    let audioPlayer: AudioPlayerManager
    let audioRecorder: MacAudioRecorder

    private var pollingTask: Task<Void, Never>?
    private var modelPollingTask: Task<Void, Never>?
    private var bannerClearTask: Task<Void, Never>?
    private var hasLoadedInitialConfig = false
    private var didEvaluateAutoOnboarding = false

    static let onboardingCompletedKey = "echooooo.onboarding.completed.v1"
    static let defaultNotebookLMPath = "~/Documents/Echooooo/NotebookLM"

    static var detectedDefaultObsidianVaultPath: String {
        let obsidianRoot = ("~/Documents/Obsidian Vault" as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: obsidianRoot, isDirectory: &isDir), isDir.boolValue {
            return "~/Documents/Obsidian Vault/Echooooo"
        }
        return "~/Documents/Echooooo"
    }

    static var hasDetectedObsidianVaultRoot: Bool {
        let obsidianRoot = ("~/Documents/Obsidian Vault" as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: obsidianRoot, isDirectory: &isDir) && isDir.boolValue
    }

    init() {
        let pm = BackendProcessManager()
        let client = EchoBeanAPIClient(port: pm.port)
        self.processManager = pm
        self.bonjourMonitor = BonjourMonitor()
        self.hardwareDiscovery = HardwareDiscoveryService()
        self.apiClient = client
        self.audioPlayer = AudioPlayerManager()
        self.audioRecorder = MacAudioRecorder()
        self.localPairingToken = UserDefaults.standard.string(forKey: "echobean.localPairingToken") ?? ""
        self.selectedMicrophoneId = UserDefaults.standard.string(forKey: "echobean.selectedMicrophoneId") ?? MacAudioRecorder.systemDefaultID
        self.recognitionLanguage = UserDefaults.standard.string(forKey: "echobean.recognitionLanguage") ?? "zh-en"
        if UserDefaults.standard.object(forKey: "echobean.obsidianEnabled") == nil {
            self.obsidianEnabled = true
        } else {
            self.obsidianEnabled = UserDefaults.standard.bool(forKey: "echobean.obsidianEnabled")
        }
        if let rawHL = UserDefaults.standard.data(forKey: "echobean.localHighlightOverrides"),
           let decoded = try? JSONDecoder().decode([String: Bool].self, from: rawHL) {
            self.localHighlightOverrides = decoded
        } else {
            self.localHighlightOverrides = [:]
        }
        pm.onPortChanged = { newPort in
            client.updatePort(newPort)
        }
        self.audioPlayer.onError = { [weak self] msg in
            self?.showBanner("音频播放失败：\(msg)", isError: true)
        }
        #if DEBUG
        if let uitestTab = Self.parseUITestTabArgument() {
            self.selectedTab = uitestTab
        }
        if CommandLine.arguments.contains("--uitest-onboarding") {
            self.showOnboardingSheet = true
            self.didEvaluateAutoOnboarding = true
        }
        #endif
    }

    #if DEBUG
    private static func parseUITestTabArgument() -> MainTab? {
        let args = CommandLine.arguments
        var rawValue: String?
        for (idx, arg) in args.enumerated() {
            if arg == "--uitest-tab" || arg == "-UITab", idx + 1 < args.count {
                rawValue = args[idx + 1]
                break
            }
            if arg.hasPrefix("--uitest-tab=") {
                rawValue = String(arg.dropFirst("--uitest-tab=".count))
                break
            }
        }
        guard let key = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return nil
        }
        switch key {
        case "records", "workbench", "digest": return .records
        case "devices", "hardware": return .devices
        case "sync", "knowledge": return .sync
        case "settings", "setup": return .settings
        default: return nil
        }
    }
    #endif

    var externalDevices: [HardwareDeviceItem] {
        devices.filter { !$0.isLocalMacVirtualDevice }
    }

    var isSelectedDateToday: Bool {
        selectedDate >= EchoTheme.todayString()
    }

    func previousDay() {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        guard let current = f.date(from: selectedDate),
              let prev = Calendar.current.date(byAdding: .day, value: -1, to: current) else { return }
        selectedDate = f.string(from: prev)
        Task { await refreshAll() }
    }

    func nextDay() {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let today = EchoTheme.todayString()
        guard selectedDate < today,
              let current = f.date(from: selectedDate),
              let next = Calendar.current.date(byAdding: .day, value: 1, to: current) else { return }
        let nextStr = f.string(from: next)
        selectedDate = nextStr > today ? today : nextStr
        Task { await refreshAll() }
    }

    func goToToday() {
        selectedDate = EchoTheme.todayString()
        Task { await refreshAll() }
    }

    func selectDate(_ dateStr: String, taskId: String? = nil) {
        let trimmed = dateStr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        selectedDate = trimmed
        if let taskId, !taskId.isEmpty {
            selectedTaskId = taskId
        }
        selectedTab = .records
        Task { await refreshAll() }
    }

    func refreshActivity(days: Int = 84) async {
        if let res = try? await apiClient.fetchActivity(days: days, token: localPairingToken) {
            activity = res
        }
    }

    func askMemories(
        question: String,
        days: Int = 90,
        limit: Int = 8,
        includeObsidian: Bool = true
    ) async throws -> AskMemoryResponse {
        try await apiClient.askMemories(
            question: question,
            days: days,
            limit: limit,
            includeObsidian: includeObsidian,
            token: localPairingToken
        )
    }

    func isTaskHighlighted(_ task: TaskItem) -> Bool {
        if let override = localHighlightOverrides[task.id] {
            return override
        }
        return task.isHighlight || task.kind == "highlight"
    }

    func toggleHighlight(for task: TaskItem) {
        let next = !isTaskHighlighted(task)
        localHighlightOverrides[task.id] = next
        showBanner(next ? "已标为重点" : "已取消重点标记", isError: false)
    }

    func toggleRecording() async {
        if audioRecorder.isRecording {
            isUploadingRecording = true
            defer { isUploadingRecording = false }
            var tempURL: URL?
            do {
                let fileURL = try await audioRecorder.stopRecording()
                tempURL = fileURL
                let res = try await apiClient.ingestAudioFile(
                    fileURL: fileURL,
                    vendor: "mac_mic",
                    deviceId: "mac-mic",
                    deviceName: "本机麦克风",
                    captureMode: "ambient",
                    sync: true,
                    token: localPairingToken
                )
                try? FileManager.default.removeItem(at: fileURL)
                if let tid = res.taskId, !tid.isEmpty {
                    selectedTaskId = tid
                }
                await refreshAll()
                if res.ok {
                    showBanner("已完成录音并转为文字", isError: false)
                } else {
                    let msg = ErrorMessageCleaner.clean(res.error) ?? "录音已保存，正在转为文字"
                    showBanner(msg, isError: !msg.contains("正在"))
                }
            } catch MacRecorderError.emptyRecording {
                if let u = tempURL { try? FileManager.default.removeItem(at: u) }
                showBanner("录音时间过短，请多说几秒再停止", isError: true)
            } catch {
                if let u = tempURL { try? FileManager.default.removeItem(at: u) }
                showBanner("录音转写失败：\(error.localizedDescription)", isError: true)
            }
            return
        }

        guard !isUploadingRecording else { return }
        do {
            if !isSelectedDateToday {
                selectedDate = EchoTheme.todayString()
            }
            try await audioRecorder.startRecording(preferredDeviceID: selectedMicrophoneId)
        } catch MacRecorderError.permissionDenied {
            micAlertNeedsSystemSettings = true
            micAlertMessage = MacRecorderError.permissionDenied.errorDescription
        } catch MacRecorderError.noMicrophoneAvailable {
            micAlertNeedsSystemSettings = false
            micAlertMessage = MacRecorderError.noMicrophoneAvailable.errorDescription
        } catch {
            micAlertNeedsSystemSettings = false
            micAlertMessage = error.localizedDescription
        }
    }

    var workbenchTasks: [TaskItem] {
        if let dailyTasks = daily?.tasks, !dailyTasks.isEmpty {
            return dailyTasks
        }
        return tasks
    }

    var hasActiveProcessingTasks: Bool {
        let combined = (daily?.tasks ?? []) + tasks
        return combined.contains { item in
            let s = item.status.lowercased()
            return s == "queued" || s == "processing" || s == "pending" || s == "running"
        }
    }

    func startUp() {
        bonjourMonitor.start()
        hardwareDiscovery.start()
        Task {
            await processManager.ensureStartedOnLaunch()
            await refreshAll(loadConfig: true)
            startPollingLoop()
        }
    }

    func shutdown() {
        pollingTask?.cancel()
        pollingTask = nil
        modelPollingTask?.cancel()
        modelPollingTask = nil
        audioRecorder.cancelRecording()
        audioPlayer.stop()
        bonjourMonitor.stop()
        hardwareDiscovery.stop()
        processManager.stopBackendSyncOnQuit()
    }

    func startPollingLoop() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                let fastMode = self?.hasActiveProcessingTasks ?? false
                let intervalNs: UInt64 = fastMode ? 2_500_000_000 : 3_000_000_000
                try? await Task.sleep(nanoseconds: intervalNs)
                guard let self, !Task.isCancelled else { break }
                if (self.livePollingEnabled || self.hasActiveProcessingTasks), !self.isLoadingRefresh {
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
            autoSummarizeEnabled = h.autoSummarizeEnabled
            autoSummarizeDebounceSec = h.autoSummarizeDebounceSec
            if case .stopped = processManager.runState {
                processManager.runState = .runningExternal
            } else if case .starting = processManager.runState {
                processManager.runState = .runningManaged
            }

            async let tasksCall = apiClient.fetchTasks(date: selectedDate, limit: 80, token: localPairingToken)
            async let dailyCall = apiClient.fetchDaily(date: selectedDate, token: localPairingToken)
            async let activityCall = try? apiClient.fetchActivity(days: 84, token: localPairingToken)
            async let gdriveCall = try? apiClient.fetchGDriveStatus(token: localPairingToken)
            async let devicesCall = try? apiClient.fetchDevices(token: localPairingToken)
            async let watchCall = try? apiClient.fetchWatchFolderStatus(token: localPairingToken)
            async let modelCall = try? apiClient.fetchModelStatus(token: localPairingToken)

            let (tRes, dRes) = try await (tasksCall, dailyCall)
            tasks = tRes.tasks
            daily = dRes
            hasCheckedInitialData = true
            if let actRes = await activityCall {
                activity = actRes
            }
            if let gStatus = await gdriveCall {
                gdriveStatus = gStatus
            }
            if let devRes = await devicesCall {
                devices = devRes.devices
                devicesOnlineCount = devRes.devices.filter { !$0.isLocalMacVirtualDevice && $0.online }.count
            }
            if let wfRes = await watchCall {
                watchFolderStatus = wfRes
            }
            if let mStatus = await modelCall {
                modelStatus = mStatus
                if mStatus.downloading && modelPollingTask == nil {
                    startModelDownloadPolling()
                }
            }

            if loadConfig || !hasLoadedInitialConfig {
                if let cfg = try? await apiClient.fetchConfig(token: localPairingToken) {
                    config = cfg
                    if let enabled = cfg.autoSummarizeEnabled {
                        autoSummarizeEnabled = enabled
                    }
                    if let debounce = cfg.autoSummarizeDebounceSec {
                        autoSummarizeDebounceSec = debounce
                    }
                    if !cfg.pairingToken.isEmpty {
                        localPairingToken = cfg.pairingToken
                    }
                    let wasFirstLoad = !hasLoadedInitialConfig
                    hasLoadedInitialConfig = true
                    if wasFirstLoad {
                        await migrateUnusedLegacyDefaultsIfNeeded(cfg)
                    }
                }
            }
            evaluateAutoOnboardingIfNeeded()
        } catch {
            // Keep existing process state if starting; only mark stopped when external vanished
            if case .runningExternal = processManager.runState {
                processManager.runState = .stopped
            }
        }
    }

    // MARK: - Stage 12 First-Run Model Auto-Init

    func startSenseVoiceModelDownload(force: Bool = false) async {
        guard !isStartingModelDownload else { return }
        isStartingModelDownload = true
        defer { isStartingModelDownload = false }

        do {
            let res = try await apiClient.startModelDownload(force: force, token: localPairingToken)
            if let status = res.status {
                modelStatus = status
            } else if let fetched = try? await apiClient.fetchModelStatus(token: localPairingToken) {
                modelStatus = fetched
            }

            if modelStatus?.sensevoiceReady == true {
                showBanner("本地免费语音模型已准备就绪", isError: false)
                await refreshAll()
                return
            }

            if !res.ok && !res.error.isEmpty {
                let clean = ErrorMessageCleaner.clean(res.error) ?? "模型下载启动失败，请稍后重试"
                showBanner(clean, isError: true)
                return
            }

            showBanner("正在下载并初始化本地免费语音模型...", isError: false)
            startModelDownloadPolling()
        } catch {
            let clean = ErrorMessageCleaner.clean(error.localizedDescription) ?? error.localizedDescription
            showBanner("启动模型下载失败：\(clean)", isError: true)
        }
    }

    func startModelDownloadPolling() {
        modelPollingTask?.cancel()
        modelPollingTask = Task { [weak self] in
            var idleChecks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard let self, !Task.isCancelled else { break }
                do {
                    let status = try await self.apiClient.fetchModelStatus(token: self.localPairingToken)
                    self.modelStatus = status

                    if status.sensevoiceReady {
                        self.modelPollingTask = nil
                        self.showBanner("本地免费语音模型已下载并初始化完成", isError: false)
                        await self.refreshAll()
                        break
                    }

                    let errText = status.error.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !status.downloading {
                        if !errText.isEmpty {
                            self.modelPollingTask = nil
                            self.showBanner(ErrorMessageCleaner.clean(errText) ?? errText, isError: true)
                            break
                        }
                        idleChecks += 1
                        if idleChecks >= 3 {
                            self.modelPollingTask = nil
                            break
                        }
                    } else {
                        idleChecks = 0
                    }
                } catch {
                    idleChecks += 1
                    if idleChecks >= 5 {
                        self.modelPollingTask = nil
                        break
                    }
                }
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
            showBanner("未识别到有效链接，请粘贴完整的网页或分享链接", isError: true)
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
                showBanner("已加入整理队列（\(extracted.platform)）", isError: false)
                await refreshAll()
                if hasActiveProcessingTasks {
                    startPollingLoop()
                }
                return true
            } else {
                showBanner("收藏未能提交，请稍后重试", isError: true)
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
            if let dailyIdx = daily?.tasks.firstIndex(where: { $0.id == segmentId }) {
                daily?.tasks[dailyIdx] = updated
            }
            let statusLower = updated.status.lowercased()
            if statusLower == "error" || statusLower == "failed" {
                let errDetail = updated.cleanedError ?? "请检查链接或网络后重试"
                showBanner("重新处理未成功：\(errDetail)", isError: true)
            } else if updated.kind == "clip" {
                showBanner("已重新整理该条收藏内容", isError: false)
            } else {
                showBanner("已完成重新转写", isError: false)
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
            daily?.tasks.removeAll { $0.id == segmentId }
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
            if !res.usedLLM || (res.llmError?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) {
                showBanner("今日总结已生成（使用本地整理）", isError: false)
            } else {
                showBanner("今日总结已生成，并已同步写入笔记目录", isError: false)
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
                showBanner("AI 总结连接成功（\(res.latencyMs) ms）", isError: false)
            } else {
                showBanner("AI 总结连接失败：\(res.error.isEmpty ? "未知错误" : res.error)", isError: true)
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
                showBanner("已检测到可用云盘同步通道", isError: false)
            } else {
                showBanner("暂未检测到已登录的云盘同步目录", isError: true)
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
                showBanner("云盘同步完成（共同步 \(res.syncedFiles.count) 个文件）", isError: false)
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
            showBanner("已导出近 \(days) 天学习包（共 \(res.files.count) 个文件）", isError: false)
            await refreshAll()
        } catch {
            showBanner("导出失败：\(error.localizedDescription)", isError: true)
        }
    }

    func saveConfig(
        _ updated: BackendConfig,
        newAPIKey: String? = nil,
        newASRAPIKey: String? = nil,
        newPlaudAPIKey: String? = nil,
        showToast: Bool = true
    ) async {
        _ = await saveConfigReturningSuccess(
            updated,
            newAPIKey: newAPIKey,
            newASRAPIKey: newASRAPIKey,
            newPlaudAPIKey: newPlaudAPIKey,
            showToast: showToast
        )
    }

    @discardableResult
    func saveConfigReturningSuccess(
        _ updated: BackendConfig,
        newAPIKey: String? = nil,
        newASRAPIKey: String? = nil,
        newPlaudAPIKey: String? = nil,
        showToast: Bool = false
    ) async -> Bool {
        isSavingConfig = true
        defer { isSavingConfig = false }

        var payload = updated
        if let key = newAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            payload.llmAPIKey = key
        } else if payload.llmAPIKey == "***" {
            payload.llmAPIKey = nil
        }
        if let asrKey = newASRAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines), !asrKey.isEmpty {
            payload.asrCloudAPIKey = asrKey
        } else if payload.asrCloudAPIKey == "***" {
            payload.asrCloudAPIKey = nil
        }
        if let plaudKey = newPlaudAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines), !plaudKey.isEmpty {
            payload.plaudApiKey = plaudKey
        } else if payload.plaudApiKey == "***" {
            payload.plaudApiKey = nil
        }

        do {
            let saved = try await apiClient.updateConfig(payload, token: localPairingToken)
            config = saved
            localPairingToken = saved.pairingToken
            hasLoadedInitialConfig = true
            await refreshAll()
            if showToast {
                showBanner("配置已保存并生效", isError: false)
            }
            return true
        } catch {
            showBanner("保存配置失败：\(error.localizedDescription)", isError: true)
            return false
        }
    }

    private func evaluateAutoOnboardingIfNeeded() {
        guard !didEvaluateAutoOnboarding, hasCheckedInitialData else { return }
        didEvaluateAutoOnboarding = true
        if CommandLine.arguments.contains("--uitest-tab") {
            return
        }
        let completed = UserDefaults.standard.bool(forKey: Self.onboardingCompletedKey)
        let isDailyEmpty = daily?.tasks.isEmpty ?? true
        if !completed && isDailyEmpty {
            showOnboardingSheet = true
        }
    }

    private func migrateUnusedLegacyDefaultsIfNeeded(_ cfg: BackendConfig) async {
        let fm = FileManager.default
        var patchVault: String? = nil
        var patchNLM: String? = nil
        var patchGDriveFolder: String? = nil

        let rawVault = cfg.obsidianVaultDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawVault.hasSuffix("/Obsidian Vault/EchoBean") {
            let expanded = (rawVault as NSString).expandingTildeInPath
            if !fm.fileExists(atPath: expanded) {
                patchVault = Self.detectedDefaultObsidianVaultPath
            }
        }

        let rawNLM = cfg.notebooklmDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawNLM.hasSuffix("/EchoBean/NotebookLM_Sources") {
            let expanded = (rawNLM as NSString).expandingTildeInPath
            if !fm.fileExists(atPath: expanded) {
                patchNLM = Self.defaultNotebookLMPath
            }
        }

        let rawFolder = (cfg.gdriveRemoteFolder ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if rawFolder == "EchoBean" && (daily?.tasks.isEmpty ?? true) {
            patchGDriveFolder = "Echooooo"
        }

        guard patchVault != nil || patchNLM != nil || patchGDriveFolder != nil else {
            return
        }

        _ = await updateConfigPatch(
            obsidianVaultDir: patchVault,
            notebooklmDir: patchNLM,
            gdriveRemoteFolder: patchGDriveFolder
        )
    }

    func markOnboardingCompleted() {
        UserDefaults.standard.set(true, forKey: Self.onboardingCompletedKey)
        didEvaluateAutoOnboarding = true
        showOnboardingSheet = false
    }

    @discardableResult
    func updateConfigPatch(
        obsidianVaultDir: String? = nil,
        obsidianEnabled: Bool? = nil,
        notebooklmDir: String? = nil,
        gdriveRemoteFolder: String? = nil,
        asrMode: String? = nil,
        asrEngine: String? = nil,
        autoSummarizeEnabled: Bool? = nil,
        autoSummarizeDebounceSec: Int? = nil
    ) async -> Bool {
        if let obsidianVaultDir {
            config.obsidianVaultDir = obsidianVaultDir
        }
        if let obsidianEnabled {
            self.obsidianEnabled = obsidianEnabled
        }
        if let notebooklmDir {
            config.notebooklmDir = notebooklmDir
        }
        if let gdriveRemoteFolder {
            config.gdriveRemoteFolder = gdriveRemoteFolder
        }
        if let asrMode {
            config.asrMode = asrMode
        }
        if let asrEngine {
            config.asrEngine = asrEngine
        }
        if let autoSummarizeEnabled {
            self.autoSummarizeEnabled = autoSummarizeEnabled
            config.autoSummarizeEnabled = autoSummarizeEnabled
        }
        if let autoSummarizeDebounceSec {
            self.autoSummarizeDebounceSec = autoSummarizeDebounceSec
            config.autoSummarizeDebounceSec = autoSummarizeDebounceSec
        }

        let patch = ConfigPatchPayload(
            obsidianEnabled: obsidianEnabled,
            obsidianVaultDir: obsidianVaultDir,
            notebooklmDir: notebooklmDir,
            gdriveRemoteFolder: gdriveRemoteFolder,
            asrMode: asrMode,
            asrEngine: asrEngine,
            autoSummarizeEnabled: autoSummarizeEnabled,
            autoSummarizeDebounceSec: autoSummarizeDebounceSec
        )

        isSavingConfig = true
        defer { isSavingConfig = false }

        do {
            let saved = try await apiClient.patchConfig(patch, token: localPairingToken)
            config = saved
            if !saved.pairingToken.isEmpty {
                localPairingToken = saved.pairingToken
            }
            hasLoadedInitialConfig = true
            await refreshAll()
            return true
        } catch APIError.httpError(_, let msg) {
            showBanner("保存配置失败：\(msg)", isError: true)
            return false
        } catch {
            // Backend may still be booting or unreachable during offline UI tests; keep local draft applied
            return true
        }
    }

    // MARK: - Stage 11 Hardware Bus, Watch Folder, Plaud & Drag-Drop Audio

    func openSettingsPairing() {
        expandPairingInSettings = true
        selectedTab = .settings
    }

    func refreshHardwareEcosystem() async {
        isRefreshingHardware = true
        defer { isRefreshingHardware = false }

        async let healthCall = try? apiClient.fetchHealth(token: localPairingToken)
        async let devicesCall = apiClient.fetchDevices(token: localPairingToken)
        async let watchCall = apiClient.fetchWatchFolderStatus(token: localPairingToken)
        async let eventsCall = try? apiClient.fetchHardwareEvents(limit: 30, token: localPairingToken)
        await hardwareDiscovery.refreshAllNow()

        if let h = await healthCall {
            health = h
            autoSummarizeEnabled = h.autoSummarizeEnabled
            autoSummarizeDebounceSec = h.autoSummarizeDebounceSec
        }

        if let evRes = await eventsCall {
            hardwareEvents = evRes.events
        }

        var loadedAny = false
        var lastError: Error?

        do {
            let devRes = try await devicesCall
            devices = devRes.devices
            devicesOnlineCount = devRes.devices.filter { !$0.isLocalMacVirtualDevice && $0.online }.count
            loadedAny = true
        } catch {
            lastError = error
        }

        do {
            let wfRes = try await watchCall
            watchFolderStatus = wfRes
            loadedAny = true
        } catch {
            lastError = error
        }

        if !loadedAny, let lastError {
            showBanner("刷新硬件状态失败：\(lastError.localizedDescription)", isError: true)
        }
    }

    func toggleAutoSummarize(_ enabled: Bool) async {
        let ok = await updateConfigPatch(autoSummarizeEnabled: enabled)
        if ok {
            showBanner(
                enabled ? "已开启自动 AI 总结：回家同步完录音后将自动总结并写入 Obsidian" : "已暂停自动 AI 总结（仍会自动转写并同步原始记录）",
                isError: false
            )
        }
    }

    func refreshHardwareEvents(limit: Int = 30) async {
        isLoadingHardwareEvents = true
        defer { isLoadingHardwareEvents = false }
        if let res = try? await apiClient.fetchHardwareEvents(limit: limit, token: localPairingToken) {
            hardwareEvents = res.events
        }
    }

    func simulateHardwareTest(triggerSummary: Bool = false) async {
        isSimulatingHardware = true
        defer { isSimulatingHardware = false }

        do {
            let res = try await apiClient.simulateHardwareDevice(
                triggerSummary: triggerSummary,
                token: localPairingToken
            )
            if res.ok {
                let obsidianNote = res.obsidianSynced ? "并同步至 Obsidian" : ""
                let summaryNote = res.summaryTriggered ? "（已触发总结）" : ""
                showBanner("模拟硬件推流成功：已生成测试记录\(obsidianNote)\(summaryNote)", isError: false)
                await refreshHardwareEcosystem()
                await refreshAll()
            } else {
                showBanner("模拟硬件推流未成功，请检查后端状态", isError: true)
            }
        } catch {
            showBanner("模拟硬件推流失败：\(error.localizedDescription)", isError: true)
        }
    }

    func importUSBVolume(_ volume: DetectedUSBRecorderVolume) async {
        guard !volume.audioFileURLs.isEmpty else {
            showBanner("「\(volume.volumeName)」中暂未发现可导入的录音文件", isError: false)
            return
        }
        await uploadDroppedAudioFiles(volume.audioFileURLs)
        await refreshHardwareEcosystem()
    }

    func bindUSBVolumeForAutoSync(_ volume: DetectedUSBRecorderVolume) async {
        await addWatchFolder(volume.volumePath, forceEnable: true)
        await scanWatchFoldersNow()
        await refreshHardwareEcosystem()
    }

    func ejectUSBVolume(_ volume: DetectedUSBRecorderVolume) {
        if hardwareDiscovery.ejectVolume(at: volume.volumePath) {
            showBanner("已安全弹出「\(volume.volumeName)」，现在可以拔掉数据线", isError: false)
        } else {
            showBanner("暂时无法弹出「\(volume.volumeName)」，请确认没有文件正在占用", isError: true)
        }
    }

    func toggleWatchFolder(_ enabled: Bool) async {
        let folders = watchFolderStatus?.folders ?? config.watchFolders ?? []
        let pollSec = watchFolderStatus?.pollSec ?? config.watchFolderPollSec ?? 10
        await updateWatchFolder(enabled: enabled, folders: folders, pollSec: pollSec)
    }

    func addWatchFolderViaPanel() async {
        let panel = NSOpenPanel()
        panel.title = "选择自动监听导入的音频文件夹"
        panel.message = "放入该文件夹的录音文件（如 Plaud 导出、录音笔目录）将自动转写"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        await addWatchFolder(url.path)
    }

    func addWatchFolder(_ path: String, forceEnable: Bool = false) async {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var folders = watchFolderStatus?.folders ?? config.watchFolders ?? []
        let currentEnabled = forceEnable ? true : (watchFolderStatus?.enabled ?? config.watchFolderEnabled ?? true)
        let pollSec = watchFolderStatus?.pollSec ?? config.watchFolderPollSec ?? 10
        if folders.contains(trimmed) {
            if forceEnable && !(watchFolderStatus?.enabled ?? false) {
                await updateWatchFolder(enabled: true, folders: folders, pollSec: pollSec, successMessage: "已开启自动同步文件夹")
            } else {
                showBanner("该文件夹已在自动同步列表中", isError: false)
            }
            return
        }
        folders.append(trimmed)
        await updateWatchFolder(enabled: currentEnabled, folders: folders, pollSec: pollSec, successMessage: "已添加并开启自动同步文件夹")
    }

    func enableAndPickWatchFolder() async -> String? {
        let panel = NSOpenPanel()
        panel.title = "选择录音文件自动同步文件夹"
        panel.message = "放入该文件夹的录音文件将自动转写为文字笔记"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        await addWatchFolder(url.path, forceEnable: true)
        return url.path
    }

    func removeWatchFolder(_ path: String) async {
        var folders = watchFolderStatus?.folders ?? config.watchFolders ?? []
        folders.removeAll { $0 == path }
        let currentEnabled = watchFolderStatus?.enabled ?? config.watchFolderEnabled ?? false
        let pollSec = watchFolderStatus?.pollSec ?? config.watchFolderPollSec ?? 10
        await updateWatchFolder(enabled: currentEnabled, folders: folders, pollSec: pollSec, successMessage: "已移除监听文件夹")
    }

    private func updateWatchFolder(
        enabled: Bool,
        folders: [String],
        pollSec: Int,
        successMessage: String? = nil
    ) async {
        isUpdatingWatchFolder = true
        defer { isUpdatingWatchFolder = false }

        do {
            let status = try await apiClient.updateWatchFolderConfig(
                enabled: enabled,
                folders: folders,
                pollSec: max(2, pollSec),
                token: localPairingToken
            )
            watchFolderStatus = status
            config.watchFolderEnabled = status.enabled
            config.watchFolders = status.folders
            config.watchFolderPollSec = status.pollSec
            let msg = successMessage ?? (status.enabled ? "已开启自动监听导入" : "已暂停自动监听导入")
            showBanner(msg, isError: false)
        } catch {
            showBanner("更新监听目录配置失败：\(error.localizedDescription)", isError: true)
        }
    }

    func scanWatchFoldersNow() async {
        isScanningWatchFolder = true
        defer { isScanningWatchFolder = false }

        do {
            let res = try await apiClient.scanWatchFolders(sync: false, token: localPairingToken)
            if let status = res.status {
                watchFolderStatus = status
            }
            if res.ok {
                showBanner("扫描完成：检查 \(res.scannedFiles) 个文件，新导入 \(res.ingestedCount) 个，跳过 \(res.skippedCount) 个", isError: false)
            } else {
                showBanner("扫描未能完成，请检查目录权限", isError: true)
            }
            await refreshAll()
            if hasActiveProcessingTasks {
                startPollingLoop()
            }
        } catch {
            showBanner("立即扫描失败：\(error.localizedDescription)", isError: true)
        }
    }

    func savePlaudConfig(clientId: String, apiKey: String, apiBase: String) async {
        var updated = config
        updated.plaudClientId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.plaudApiBase = apiBase.trimmingCharacters(in: .whitespacesAndNewlines)
        await saveConfig(updated, newAPIKey: nil, newASRAPIKey: nil, newPlaudAPIKey: apiKey)
    }

    func testPlaudConnection(clientId: String, apiKey: String) async {
        isTestingPlaud = true
        defer { isTestingPlaud = false }

        do {
            let res = try await apiClient.testPlaudToken(
                clientId: clientId,
                apiKey: apiKey,
                token: localPairingToken
            )
            lastPlaudTestResult = res
            if res.ok {
                showBanner("Plaud 接口校验成功", isError: false)
            } else {
                let reason = res.error ?? res.hint ?? "请先完善 Client ID 与 API Key，或选择 Plaud 导出文件夹自动导入"
                showBanner(reason, isError: res.configured)
            }
        } catch {
            let errMsg = error.localizedDescription
            lastPlaudTestResult = PlaudTokenTestResponse(
                ok: false,
                configured: false,
                error: errMsg,
                setupGuide: nil,
                hint: nil
            )
            showBanner("Plaud 连接检测失败：\(errMsg)", isError: true)
        }
    }

    func pickAndUploadAudioFiles() async {
        let panel = NSOpenPanel()
        panel.title = "选择要导入并转写的音频文件"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = EchoTheme.supportedAudioExtensions.compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        await uploadDroppedAudioFiles(panel.urls)
    }

    func uploadDroppedAudioFiles(_ urls: [URL]) async {
        let validURLs = urls.filter { url in
            url.isFileURL && EchoTheme.supportedAudioExtensions.contains(url.pathExtension.lowercased())
        }
        guard !validURLs.isEmpty else {
            showBanner("请拖入支持的音频文件（m4a、mp3、wav、opus、ogg、aac、flac）", isError: true)
            return
        }

        isUploadingAudioFile = true
        defer {
            isUploadingAudioFile = false
            uploadingFileName = nil
            uploadingFileProgressText = nil
        }

        var importedCount = 0
        var duplicateCount = 0
        var lastError: String?
        var lastTaskId: String?

        for (index, fileURL) in validURLs.enumerated() {
            let filename = fileURL.lastPathComponent.isEmpty ? "音频文件" : fileURL.lastPathComponent
            uploadingFileName = filename
            if validURLs.count > 1 {
                uploadingFileProgressText = "正在上传并转写 \(filename)（\(index + 1)/\(validURLs.count)）..."
            } else {
                uploadingFileProgressText = "正在上传并转写 \(filename)..."
            }

            do {
                let res = try await apiClient.ingestAudioFile(
                    fileURL: fileURL,
                    vendor: "mac_drop",
                    deviceId: "mac-dragdrop",
                    sync: false,
                    token: localPairingToken
                )
                if res.ok {
                    if res.duplicate {
                        duplicateCount += 1
                    } else {
                        importedCount += 1
                        if let tid = res.taskId, !tid.isEmpty {
                            lastTaskId = tid
                        }
                    }
                } else {
                    lastError = ErrorMessageCleaner.clean(res.error) ?? "后端暂未接收该音频文件"
                }
            } catch {
                lastError = error.localizedDescription
            }
        }

        if let tid = lastTaskId {
            selectedTaskId = tid
        }

        if importedCount > 0 {
            let dupSuffix = duplicateCount > 0 ? "（跳过 \(duplicateCount) 个重复）" : ""
            showBanner("已导入 \(importedCount) 个音频文件，正在自动转写\(dupSuffix)", isError: false)
        } else if duplicateCount > 0 && lastError == nil {
            showBanner("该音频已在今日记录中，已自动跳过重复导入", isError: false)
        } else if let lastError {
            showBanner("音频导入失败：\(lastError)", isError: true)
        }

        await refreshAll()
        if hasActiveProcessingTasks {
            startPollingLoop()
        }
    }

    func addSyncDirViaPanel() async {
        let panel = NSOpenPanel()
        panel.title = "选择同步文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        var updated = config
        if !updated.syncDirs.contains(url.path) {
            updated.syncDirs.append(url.path)
            _ = await saveConfigReturningSuccess(updated, newAPIKey: nil, showToast: false)
        }
    }

    func removeSyncDir(_ path: String) async {
        var updated = config
        updated.syncDirs.removeAll { $0 == path }
        _ = await saveConfigReturningSuccess(updated, newAPIKey: nil, showToast: false)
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
                showBanner("目录尚未生成，已打开上级目录（\(EchoTheme.friendlyPathDisplay(parent))）", isError: false)
            } else {
                showBanner("目录不存在（\(EchoTheme.friendlyPathDisplay(expanded))）", isError: true)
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
