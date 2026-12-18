import AppKit
import Combine
import EchoBeanCore
import EchoUpdater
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
    static let shared = AppState()

    @Published var selectedTab: MainTab = .records
    @Published var selectedDate: String = EchoTheme.todayString()
    @Published var selectedTaskId: String?
    @Published var requestedSingleReadTaskId: String?
    @Published var livePollingEnabled: Bool = true
    @Published var expandPairingInSettings: Bool = false
    @Published var showOnboardingSheet: Bool = false
    @Published private(set) var hasCheckedInitialData: Bool = false

    @Published var health: HealthResponse?
    @Published var diagnostics: DiagnosticsResponse?
    @Published var tasks: [TaskItem] = []
    @Published var daily: DailyResponse?
    @Published var dailyTodoStates: [String: Bool] = [:]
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
    @Published var segmentInsightsCache: [String: SegmentInsights] = [:]
    @Published var generatingInsightsIds: Set<String> = []
    @Published private(set) var pendingLocalUploadsCount: Int = 0
    @Published private(set) var isRetryingPendingUploads: Bool = false
    @Published var isRunningDiagnosticsRepair: Bool = false

    @Published var pendingAskQuestion: String?
    @Published var showAskSheetFromOmnibox: Bool = false
    @Published var showClipComposerSheet: Bool = false
    @Published var isFloatingHUDVisible: Bool {
        didSet {
            UserDefaults.standard.set(isFloatingHUDVisible, forKey: Self.floatingHUDVisibleKey)
        }
    }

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
            sseClient.updateEndpoint(baseURL: apiClient.baseURL, token: localPairingToken)
        }
    }

    let processManager: BackendProcessManager
    let bonjourMonitor: BonjourMonitor
    let hardwareDiscovery: HardwareDiscoveryService
    let passportBLE: PassportBLEMacManager
    let sseClient: SSEEventClient
    let clipboardMonitor: ClipboardLinkMonitor
    let apiClient: EchoBeanAPIClient
    let audioPlayer: AudioPlayerManager
    let audioRecorder: MacAudioRecorder
    let hotkeyManager: GlobalHotkeyManager
    let updateManager: UpdateManager

    private var floatingHUDController: FloatingHUDController?
    private var mainWindowOpener: (() -> Void)?
    private var cancellables = Set<AnyCancellable>()
    private var routeGate = IdempotentRouteGate(cooldownSeconds: 1.5)
    private var inFlightUploadURLs: Set<URL> = []
    private var pendingUploadFailCounts: [URL: Int] = [:]
    private static let maxPendingUploadRetries = 5
    private var pendingSSERefresh = false
    private var pendingRefreshNeedsConfig = false
    private var consecutiveRefreshFailures = 0
    private var didStartUp = false
    private var didShutdown = false

    private var pollingTask: Task<Void, Never>?
    private var modelPollingTask: Task<Void, Never>?
    private var bannerClearTask: Task<Void, Never>?
    private var sseRefreshDebounceTask: Task<Void, Never>?
    private var hasLoadedInitialConfig = false
    private var didEvaluateAutoOnboarding = false
    private var isSyncingSerialOffline = false
    private var lastBLEHeartbeatAt: Date = .distantPast
    private var lastDiagnosticsRefreshAt: Date = .distantPast

    static let onboardingCompletedKey = "echooooo.onboarding.completed.v1"
    static let floatingHUDVisibleKey = "echobean.floatingHUDVisible"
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
        let sse = SSEEventClient()
        let clipboard = ClipboardLinkMonitor()
        let bonjour = BonjourMonitor()
        let discovery = HardwareDiscoveryService()
        let ble = PassportBLEMacManager()
        let recorder = MacAudioRecorder()
        let hotkeys = GlobalHotkeyManager()
        let updater = UpdateManager()
        self.processManager = pm
        self.bonjourMonitor = bonjour
        self.hardwareDiscovery = discovery
        self.passportBLE = ble
        self.sseClient = sse
        self.clipboardMonitor = clipboard
        self.apiClient = client
        self.audioPlayer = AudioPlayerManager()
        self.audioRecorder = recorder
        self.hotkeyManager = hotkeys
        self.updateManager = updater
        self.isFloatingHUDVisible = UserDefaults.standard.bool(forKey: Self.floatingHUDVisibleKey)
        self.localPairingToken = UserDefaults.standard.string(forKey: "echobean.localPairingToken") ?? ""
        self.selectedMicrophoneId = UserDefaults.standard.string(forKey: "echobean.selectedMicrophoneId") ?? MacAudioRecorder.systemDefaultID
        let savedLang = UserDefaults.standard.string(forKey: "echobean.recognitionLanguage") ?? "auto"
        self.recognitionLanguage = Self.normalizedRecognitionLanguage(savedLang)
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
        self.pendingLocalUploadsCount = MacAudioRecorder.listPendingUploadFiles().count

        // Single Source of Truth: forward nested ObservableObject updates to AppState
        let forwardChange: () -> Void = { [weak self] in
            self?.objectWillChange.send()
        }
        pm.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)
        recorder.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)
        sse.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)
        clipboard.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)
        ble.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)
        bonjour.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)
        discovery.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)
        updater.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)

        updater.activeBlockerProvider = { [weak self] in
            self?.activeUpdateBlocker()
        }
        updater.prepareForTermination = { [weak self] in
            self?.prepareForUpdateTermination()
        }
        updater.bringWindowToFront = { [weak self] in
            self?.bringMainWindowToFront()
        }
        updater.showToast = { [weak self] msg, isErr in
            self?.showBanner(msg, isError: isErr)
        }

        Publishers.CombineLatest4(
            recorder.$isRecording,
            $isUploadingRecording,
            $isUploadingAudioFile,
            $isSubmittingClip
        )
        .combineLatest($isRetryingPendingUploads)
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _ in
            self?.updateManager.notifyActivityStateChanged()
        }
        .store(in: &cancellables)

        pm.onPortChanged = { [weak self] newPort in
            client.updatePort(newPort)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sseClient.updateEndpoint(baseURL: client.baseURL, token: self.localPairingToken)
            }
        }
        pm.onBackendReset = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sseClient.resetCursor(reconnect: false)
                if !self.processManager.runState.isRunning {
                    self.health = nil
                }
            }
        }
        sse.onEvent = { [weak self] event in
            self?.handleSSEEvent(event)
        }
        self.audioPlayer.onError = { [weak self] msg in
            self?.showBanner("音频播放失败：\(msg)", isError: true)
        }
        self.hardwareDiscovery.onSerialOfflinePending = { [weak self] device in
            Task { @MainActor [weak self] in
                await self?.syncSerialDeviceOfflineRecordings(device)
            }
        }
        self.passportBLE.onCompletedWAVChunk = { [weak self] wavData, durationSec, isHL, note, devName, meta in
            guard let self else { return false }
            return await self.handlePassportBLEWAVChunk(
                wavData: wavData,
                durationSec: durationSec,
                isHighlight: isHL,
                highlightNote: note,
                deviceName: devName,
                metadata: meta
            )
        }
        self.passportBLE.onTelemetryUpdated = { [weak self] telem, devName in
            await self?.handlePassportBLETelemetry(telem, deviceName: devName)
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

    func selectDate(_ dateStr: String, taskId: String? = nil, openSingleRead: Bool = false) {
        let trimmed = dateStr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        selectedDate = trimmed
        if let taskId, !taskId.isEmpty {
            selectedTaskId = taskId
            if openSingleRead {
                requestedSingleReadTaskId = taskId
            }
        }
        selectedTab = .records
        Task { await refreshAll() }
    }

    func registerMainWindowOpener(_ opener: @escaping () -> Void) {
        mainWindowOpener = opener
    }

    func bringMainWindowToFront() {
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow = NSApp.windows.first(where: { !($0 is NSPanel) && $0.canBecomeMain }) {
            if mainWindow.isMiniaturized {
                mainWindow.deminiaturize(nil)
            }
            mainWindow.makeKeyAndOrderFront(nil)
            return
        }
        mainWindowOpener?()
    }

    func setFloatingHUDVisible(_ visible: Bool) {
        isFloatingHUDVisible = visible
        if visible {
            if floatingHUDController == nil {
                floatingHUDController = FloatingHUDController(appState: self)
            }
            floatingHUDController?.show()
        } else {
            floatingHUDController?.hide()
        }
    }

    func toggleFloatingHUD() {
        setFloatingHUDVisible(!isFloatingHUDVisible)
    }

    func openAskSheet(with question: String) {
        let clean = question.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingAskQuestion = clean.isEmpty ? nil : clean
        selectedTab = .records
        showAskSheetFromOmnibox = true
    }

    func openAskMemoryFromGlobalTrigger(query: String = "") {
        bringMainWindowToFront()
        openAskSheet(with: query)
    }

    func openClipComposer() {
        bringMainWindowToFront()
        selectedTab = .records
        showClipComposerSheet = true
    }

    @discardableResult
    func quickClipFromClipboardOrOpenComposer() async -> Bool {
        if let clip = clipboardMonitor.inspectCurrentClipboardAnyURL() {
            return await submitClip(url: clip.rawText, note: clip.suggestedNote)
        }
        openClipComposer()
        return false
    }

    func handleDeepLink(_ url: URL) {
        guard let route = try? EchoDeepLink.parse(url) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard routeGate.shouldAccept(route, at: now) else { return }

        switch route {
        case .record:
            Task { await startRecordingIfIdle() }
        case .stop:
            Task { await stopRecordingIfActive() }
        case .highlight(let payload):
            Task {
                await waitForBackendIfStarting()
                await markHighlight(note: payload.note)
            }
        case .clip(let payload):
            Task {
                await waitForBackendIfStarting()
                _ = await submitClip(
                    url: payload.url,
                    note: payload.note,
                    explicitSourceApp: payload.sourceApp
                )
            }
        case .openClipComposer:
            openClipComposer()
        case .ask(let payload):
            openAskMemoryFromGlobalTrigger(query: payload.query)
        case .today:
            bringMainWindowToFront()
            selectedTab = .records
            goToToday()
        case .pair:
            bringMainWindowToFront()
            openSettingsPairing()
        }
    }

    private func waitForBackendIfStarting(timeoutSec: TimeInterval = 8.0) async {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if processManager.runState.isRunning || health != nil {
                return
            }
            if case .error = processManager.runState {
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    static func normalizedRecognitionLanguage(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "zh", "zh-cn", "zh_cn", "chinese": return "zh"
        case "en", "en-us", "english": return "en"
        case "ja", "jp", "japanese": return "ja"
        case "ko", "kr", "korean": return "ko"
        default: return "auto"
        }
    }

    func updateRecognitionLanguage(_ language: String) async {
        let normalized = Self.normalizedRecognitionLanguage(language)
        recognitionLanguage = normalized
        _ = await updateConfigPatch(recognitionLanguage: normalized)
    }

    func refreshActivity(days: Int = 84) async {
        if let res = try? await apiClient.fetchActivity(days: days, token: localPairingToken) {
            activity = res
        }
    }

    func askMemories(
        question: String,
        history: [ChatHistoryMessage] = [],
        days: Int = 90,
        limit: Int = 8,
        includeObsidian: Bool = true
    ) async throws -> AskMemoryResponse {
        try await apiClient.askMemories(
            question: question,
            history: history,
            days: days,
            limit: limit,
            includeObsidian: includeObsidian,
            token: localPairingToken
        )
    }

    func insightsForTask(_ task: TaskItem) -> SegmentInsights? {
        if let cached = segmentInsightsCache[task.id], cached.isMeaningful {
            return cached
        }
        if let embedded = task.insights, embedded.isMeaningful {
            return embedded
        }
        return nil
    }

    @discardableResult
    func generateSegmentInsights(_ segmentId: String, force: Bool = false) async -> SegmentInsights? {
        guard !generatingInsightsIds.contains(segmentId) else { return segmentInsightsCache[segmentId] }
        generatingInsightsIds.insert(segmentId)
        defer { generatingInsightsIds.remove(segmentId) }

        do {
            let res = try await apiClient.fetchSegmentInsights(
                segmentId: segmentId,
                force: force,
                token: localPairingToken
            )
            if let ins = res.insights {
                segmentInsightsCache[segmentId] = ins
                if let idx = tasks.firstIndex(where: { $0.id == segmentId }) {
                    tasks[idx].insights = ins
                }
                if let dailyIdx = daily?.tasks.firstIndex(where: { $0.id == segmentId }) {
                    daily?.tasks[dailyIdx].insights = ins
                }
                return ins
            }
            return nil
        } catch {
            showBanner("生成 AI 洞察失败：\(error.localizedDescription)", isError: true)
            return nil
        }
    }

    func chatWithSegment(
        _ segmentId: String,
        question: String,
        history: [ChatHistoryMessage]
    ) async throws -> SegmentChatResponse {
        try await apiClient.chatWithSegment(
            segmentId: segmentId,
            question: question,
            history: history,
            includeRelated: true,
            token: localPairingToken
        )
    }

    func fetchRelatedMemories(for segmentId: String, limit: Int = 5) async -> [RelatedMemoryItem] {
        do {
            let res = try await apiClient.fetchRelatedMemories(
                segmentId: segmentId,
                limit: limit,
                token: localPairingToken
            )
            return res.related
        } catch {
            return []
        }
    }

    func previewClip(text: String) async -> ClipPreviewResponse? {
        try? await apiClient.previewClip(text: text, token: localPairingToken)
    }

    func isTaskHighlighted(_ task: TaskItem) -> Bool {
        if let override = localHighlightOverrides[task.id] {
            return override
        }
        if let persisted = task.highlighted {
            return persisted
        }
        return task.isHighlight || task.kind == "highlight"
    }

    func toggleHighlight(for task: TaskItem) {
        let next = !isTaskHighlighted(task)
        localHighlightOverrides[task.id] = next
        if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[idx].highlighted = next
        }
        if let dailyIdx = daily?.tasks.firstIndex(where: { $0.id == task.id }) {
            daily?.tasks[dailyIdx].highlighted = next
        }
        showBanner(next ? "已标为重点" : "已取消重点标记", isError: false)
        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await self.apiClient.setSegmentHighlight(
                    segmentId: task.id,
                    highlighted: next,
                    token: self.localPairingToken
                )
                if res.ok {
                    self.localHighlightOverrides.removeValue(forKey: task.id)
                    if let idx = self.tasks.firstIndex(where: { $0.id == task.id }) {
                        self.tasks[idx].highlighted = res.highlighted
                    }
                    if let dailyIdx = self.daily?.tasks.firstIndex(where: { $0.id == task.id }) {
                        self.daily?.tasks[dailyIdx].highlighted = res.highlighted
                    }
                }
            } catch {
                // Keep local override active if backend is offline or older version
            }
        }
    }

    func isTodoCompleted(key: String, defaultDone: Bool) -> Bool {
        if let state = dailyTodoStates[key] {
            return state
        }
        if let persisted = daily?.todoStates?[key] {
            return persisted
        }
        return defaultDone
    }

    func toggleTodo(key: String, defaultDone: Bool) {
        let next = !isTodoCompleted(key: key, defaultDone: defaultDone)
        dailyTodoStates[key] = next
        if daily?.todoStates == nil {
            daily?.todoStates = [key: next]
        } else {
            daily?.todoStates?[key] = next
        }
        let targetDate = selectedDate
        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await self.apiClient.updateDailyTodo(
                    date: targetDate,
                    todoKey: key,
                    completed: next,
                    token: self.localPairingToken
                )
                if res.ok && self.selectedDate == targetDate {
                    self.dailyTodoStates = res.todoStates
                    self.daily?.todoStates = res.todoStates
                }
            } catch {
                // Keep optimistic toggle locally if backend offline
            }
        }
    }

    func refreshDiagnostics(force: Bool = false) async {
        let now = Date()
        guard force || now.timeIntervalSince(lastDiagnosticsRefreshAt) >= 25 else { return }
        lastDiagnosticsRefreshAt = now
        if let diag = try? await apiClient.fetchDiagnostics(token: localPairingToken) {
            diagnostics = diag
        }
    }

    func runDiagnosticsRepair(action: String = "all") async {
        guard !isRunningDiagnosticsRepair else { return }
        isRunningDiagnosticsRepair = true
        defer { isRunningDiagnosticsRepair = false }

        do {
            let res = try await apiClient.repairDiagnostics(action: action, token: localPairingToken)
            await refreshDiagnostics(force: true)
            await refreshAll()
            let msg = res.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if res.ok {
                showBanner(msg.isEmpty ? "已完成一键体检修复（恢复 \(res.recoveredTasks) 条任务）" : msg, isError: false)
            } else {
                showBanner(msg.isEmpty ? "部分项目暂未能自动修复" : msg, isError: true)
            }
        } catch {
            showBanner("执行自动修复失败：\(error.localizedDescription)", isError: true)
        }
    }

    func startRecordingIfIdle() async {
        if audioRecorder.isRecording || audioRecorder.isBusy || isUploadingRecording {
            showBanner("当前已在录音中", isError: false)
            return
        }
        await toggleRecording()
    }

    func stopRecordingIfActive() async {
        if audioRecorder.isRecording {
            await toggleRecording()
        } else {
            showBanner("当前未在录音", isError: false)
        }
    }

    func markHighlight(note: String = "") async {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedNote: String
        if !trimmed.isEmpty {
            resolvedNote = trimmed
        } else if audioRecorder.isRecording {
            resolvedNote = "录音高光 (\(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds)))"
        } else {
            resolvedNote = "快捷高光标记"
        }
        await submitHighlight(note: resolvedNote)
    }

    func toggleRecording() async {
        if audioRecorder.isRecording {
            isUploadingRecording = true
            var trackedUploadURL: URL?
            defer {
                if let trackedUploadURL {
                    inFlightUploadURLs.remove(trackedUploadURL)
                }
                isUploadingRecording = false
                refreshPendingLocalUploadsCount()
            }
            var savedFileURL: URL?
            do {
                let fileURL = try await audioRecorder.stopRecording()
                savedFileURL = fileURL
                let canonical = fileURL.standardizedFileURL
                inFlightUploadURLs.insert(canonical)
                trackedUploadURL = canonical
                refreshPendingLocalUploadsCount()
                let res = try await apiClient.ingestAudioFile(
                    fileURL: fileURL,
                    vendor: "mac_mic",
                    deviceId: "mac-mic",
                    deviceName: "本机麦克风",
                    captureMode: "ambient",
                    sync: true,
                    token: localPairingToken
                )
                if res.ok || res.duplicate {
                    try? FileManager.default.removeItem(at: fileURL)
                    pendingUploadFailCounts.removeValue(forKey: canonical)
                    selectedDate = EchoTheme.todayString()
                    selectedTab = .records
                    if let tid = res.taskId, !tid.isEmpty {
                        selectedTaskId = tid
                        requestedSingleReadTaskId = tid
                    }
                    await refreshAll()
                    showBanner("已完成录音并转为文字", isError: false)
                } else {
                    // Keep audio safely in PendingUploads so it is never lost
                    let msg = ErrorMessageCleaner.clean(res.error) ?? "后端暂未确认接收，录音已安全保存在本地待传队列"
                    showBanner(msg, isError: true)
                }
            } catch MacRecorderError.emptyRecording {
                if let u = savedFileURL {
                    try? FileManager.default.removeItem(at: u)
                    pendingUploadFailCounts.removeValue(forKey: u.standardizedFileURL)
                }
                showBanner("录音时间过短，请多说几秒再停止", isError: true)
            } catch MacRecorderError.notRecording {
                // Duplicate stop attempt safely ignored
            } catch {
                // NEVER delete recorded audio on upload/network failure; it remains in PendingUploads for auto-retry.
                showBanner("录音已安全保留在本地，稍后将自动补传（\(error.localizedDescription)）", isError: true)
            }
            return
        }

        guard !isUploadingRecording, !audioRecorder.isBusy else { return }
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
        } catch MacRecorderError.alreadyRecording {
            // Double-tap while preparing safely ignored
        } catch is CancellationError {
            // Cancelled before engine start
        } catch {
            micAlertNeedsSystemSettings = false
            micAlertMessage = error.localizedDescription
        }
    }

    func refreshPendingLocalUploadsCount() {
        pendingLocalUploadsCount = MacAudioRecorder.listPendingUploadFiles(
            excluding: audioRecorder.currentActiveRecordingURL
        ).count
    }

    func retryPendingLocalUploadsIfNeeded() async {
        guard !isRetryingPendingUploads, !audioRecorder.isRecording, !audioRecorder.isBusy else { return }
        let allPending = MacAudioRecorder.listPendingUploadFiles(excluding: audioRecorder.currentActiveRecordingURL)
        pendingLocalUploadsCount = allPending.count
        let pending = allPending.filter { !inFlightUploadURLs.contains($0.standardizedFileURL) }
        guard !pending.isEmpty else { return }

        isRetryingPendingUploads = true
        defer {
            isRetryingPendingUploads = false
            refreshPendingLocalUploadsCount()
        }

        var uploadedCount = 0
        var quarantinedCount = 0
        for fileURL in pending {
            let canonical = fileURL.standardizedFileURL
            guard !inFlightUploadURLs.contains(canonical) else { continue }
            inFlightUploadURLs.insert(canonical)
            defer { inFlightUploadURLs.remove(canonical) }

            do {
                let res = try await apiClient.ingestAudioFile(
                    fileURL: fileURL,
                    vendor: "mac_mic",
                    deviceId: "mac-mic",
                    deviceName: "本机麦克风（自动补传）",
                    captureMode: "ambient",
                    sync: false,
                    token: localPairingToken
                )
                if res.ok || res.duplicate {
                    try? FileManager.default.removeItem(at: fileURL)
                    pendingUploadFailCounts.removeValue(forKey: canonical)
                    uploadedCount += 1
                } else {
                    let fails = (pendingUploadFailCounts[canonical] ?? 0) + 1
                    pendingUploadFailCounts[canonical] = fails
                    if fails >= Self.maxPendingUploadRetries {
                        MacAudioRecorder.quarantinePendingUploadFile(fileURL)
                        pendingUploadFailCounts.removeValue(forKey: canonical)
                        quarantinedCount += 1
                    }
                }
            } catch let apiErr as APIError {
                if case .networkError = apiErr {
                    // Stop retrying remaining files until next healthy tick
                    break
                }
                let fails = (pendingUploadFailCounts[canonical] ?? 0) + 1
                pendingUploadFailCounts[canonical] = fails
                if fails >= Self.maxPendingUploadRetries {
                    MacAudioRecorder.quarantinePendingUploadFile(fileURL)
                    pendingUploadFailCounts.removeValue(forKey: canonical)
                    quarantinedCount += 1
                }
            } catch {
                let fails = (pendingUploadFailCounts[canonical] ?? 0) + 1
                pendingUploadFailCounts[canonical] = fails
                if fails >= Self.maxPendingUploadRetries {
                    MacAudioRecorder.quarantinePendingUploadFile(fileURL)
                    pendingUploadFailCounts.removeValue(forKey: canonical)
                    quarantinedCount += 1
                }
            }
        }
        if uploadedCount > 0 {
            showBanner("已自动补传 \(uploadedCount) 段本地待传录音", isError: false)
        } else if quarantinedCount > 0 {
            showBanner("已将 \(quarantinedCount) 个连续补传失败的异常录音移入隔离目录", isError: true)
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
        guard !didStartUp else { return }
        didStartUp = true
        didShutdown = false

        bonjourMonitor.start()
        hardwareDiscovery.start()
        passportBLE.start()
        clipboardMonitor.start()

        hotkeyManager.registerAll { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleRecording:
                Task { await self.toggleRecording() }
            case .quickClip:
                Task { _ = await self.quickClipFromClipboardOrOpenComposer() }
            case .askMemory:
                self.openAskMemoryFromGlobalTrigger()
            case .toggleFloatingHUD:
                self.toggleFloatingHUD()
            }
        }

        if isFloatingHUDVisible {
            if floatingHUDController == nil {
                floatingHUDController = FloatingHUDController(appState: self)
            }
            floatingHUDController?.show()
        }

        Task {
            await processManager.ensureStartedOnLaunch()
            sseClient.start(baseURL: apiClient.baseURL, token: localPairingToken)
            await refreshAll(loadConfig: true)
            await refreshDiagnostics(force: true)
            await syncPendingSerialDevicesIfNeeded()
            startPollingLoop()
        }

        updateManager.startBackgroundScheduler()
    }

    func activeUpdateBlocker() -> UpdateActivityBlocker? {
        if audioRecorder.isRecording {
            return .recording
        }
        let pending = (isUploadingRecording ? 1 : 0)
            + (isUploadingAudioFile ? 1 : 0)
            + (isSubmittingClip ? 1 : 0)
            + (isRetryingPendingUploads ? max(1, pendingLocalUploadsCount) : 0)
        if pending > 0 {
            return .uploading(pendingCount: pending)
        }
        return nil
    }

    func checkForUpdatesManually() {
        Task {
            await updateManager.checkForUpdates(userInitiated: true, presentSheetIfFound: true)
        }
    }

    func prepareForUpdateTermination() {
        updateManager.stopBackgroundScheduler()
        stopServicesForTermination()
    }

    func shutdown() {
        guard !didShutdown else { return }
        updateManager.stopBackgroundScheduler()
        stopServicesForTermination()
        updateManager.performInstallOnQuitIfScheduled()
    }

    private func stopServicesForTermination() {
        guard !didShutdown else { return }
        didShutdown = true

        hotkeyManager.unregisterAll()
        floatingHUDController?.close()
        floatingHUDController = nil

        pollingTask?.cancel()
        pollingTask = nil
        modelPollingTask?.cancel()
        modelPollingTask = nil
        sseRefreshDebounceTask?.cancel()
        sseRefreshDebounceTask = nil
        bannerClearTask?.cancel()
        bannerClearTask = nil
        sseClient.stop()
        clipboardMonitor.stop()
        audioRecorder.cancelRecording()
        audioPlayer.stop()
        passportBLE.stop()
        bonjourMonitor.stop()
        hardwareDiscovery.stop()
        processManager.stopBackendSyncOnQuit()
    }

    func startPollingLoop() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                let sseConnected = self?.sseClient.isConnected ?? false
                let fastMode = self?.hasActiveProcessingTasks ?? false
                let intervalNs: UInt64
                if sseConnected {
                    // SSE streams live stage/completion updates; calm 14s background consistency sync
                    intervalNs = 14_000_000_000
                } else {
                    intervalNs = fastMode ? 3_500_000_000 : 12_000_000_000
                }
                try? await Task.sleep(nanoseconds: intervalNs)
                guard let self, !Task.isCancelled else { break }
                if (self.livePollingEnabled || self.hasActiveProcessingTasks), !self.isLoadingRefresh {
                    await self.refreshAll(loadConfig: !self.hasLoadedInitialConfig)
                }
            }
        }
    }

    private func handleSSEEvent(_ event: SSEEventMessage) {
        let p = event.payload
        let evType = event.eventName.lowercased()

        if let tid = p.taskId, !tid.isEmpty {
            applySSETaskPatch(taskId: tid, payload: p)
        }

        switch evType {
        case "task.done":
            if let title = p.title, !title.isEmpty {
                showBanner("已整理完成：\(title)", isError: false)
            }
            scheduleSSERefresh(delayMs: 250)
        case "task.error":
            if let err = ErrorMessageCleaner.clean(p.error), !err.isEmpty {
                showBanner("任务处理异常：\(err)", isError: true)
            }
            scheduleSSERefresh(delayMs: 300)
        case "task.created", "summary.ready":
            scheduleSSERefresh(delayMs: 350)
        case "task.deleted":
            if let tid = p.taskId, !tid.isEmpty {
                tasks.removeAll { $0.id == tid }
                daily?.tasks.removeAll { $0.id == tid }
                if selectedTaskId == tid {
                    selectedTaskId = nil
                }
            }
            scheduleSSERefresh(delayMs: 250)
        case "task.stage":
            if let tid = p.taskId, !tasks.contains(where: { $0.id == tid }) && !(daily?.tasks.contains(where: { $0.id == tid }) ?? false) {
                scheduleSSERefresh(delayMs: 400)
            }
        default:
            break
        }
    }

    private func applySSETaskPatch(taskId: String, payload: SSETaskPayload) {
        func patch(_ item: inout TaskItem) {
            if let st = payload.status, !st.isEmpty { item.status = st }
            if let stage = payload.stage, !stage.isEmpty { item.stage = stage }
            if let label = payload.stageLabel, !label.isEmpty { item.stageLabel = label }
            if let pct = payload.progressPct { item.progressPct = pct }
            if let title = payload.title, !title.isEmpty { item.title = title }
            if let cover = payload.coverUrl, !cover.isEmpty { item.coverUrl = cover }
            if let err = payload.error { item.error = err }
        }
        if let idx = tasks.firstIndex(where: { $0.id == taskId }) {
            patch(&tasks[idx])
        }
        if var currentDaily = daily,
           let dIdx = currentDaily.tasks.firstIndex(where: { $0.id == taskId }) {
            patch(&currentDaily.tasks[dIdx])
            daily = currentDaily
        }
    }

    private func scheduleSSERefresh(delayMs: UInt64) {
        sseRefreshDebounceTask?.cancel()
        sseRefreshDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.isLoadingRefresh {
                self.pendingSSERefresh = true
            } else {
                await self.refreshAll()
            }
        }
    }

    func refreshAll(loadConfig: Bool = false) async {
        if isLoadingRefresh {
            pendingSSERefresh = true
            if loadConfig {
                pendingRefreshNeedsConfig = true
            }
            return
        }
        isLoadingRefresh = true
        defer { isLoadingRefresh = false }

        var shouldLoadConfig = loadConfig
        var passCount = 0
        repeat {
            pendingSSERefresh = false
            pendingRefreshNeedsConfig = false
            passCount += 1
            await performSingleRefresh(loadConfig: shouldLoadConfig)
            shouldLoadConfig = pendingRefreshNeedsConfig
        } while pendingSSERefresh && passCount < 4
    }

    private func performSingleRefresh(loadConfig: Bool) async {
        let requestedDate = selectedDate

        do {
            let h = try await apiClient.fetchHealth(token: localPairingToken)
            consecutiveRefreshFailures = 0
            health = h
            autoSummarizeEnabled = h.autoSummarizeEnabled
            autoSummarizeDebounceSec = h.autoSummarizeDebounceSec
            if processManager.hasRunningManagedProcess {
                if processManager.runState != .runningManaged {
                    processManager.markManagedHealthyFromProbe()
                }
            } else if case .stopped = processManager.runState {
                processManager.runState = .runningExternal
            } else if case .error = processManager.runState {
                processManager.runState = .runningExternal
            }

            async let tasksCall = apiClient.fetchTasks(date: requestedDate, limit: 80, token: localPairingToken)
            async let dailyCall = apiClient.fetchDaily(date: requestedDate, token: localPairingToken)
            async let activityCall = try? apiClient.fetchActivity(days: 84, token: localPairingToken)
            async let gdriveCall = try? apiClient.fetchGDriveStatus(token: localPairingToken)
            async let devicesCall = try? apiClient.fetchDevices(token: localPairingToken)
            async let watchCall = try? apiClient.fetchWatchFolderStatus(token: localPairingToken)
            async let modelCall = try? apiClient.fetchModelStatus(token: localPairingToken)

            let (tRes, dRes) = try await (tasksCall, dailyCall)
            if requestedDate == self.selectedDate {
                tasks = tRes.tasks
                daily = dRes
                if let states = dRes.todoStates {
                    dailyTodoStates = states
                } else {
                    dailyTodoStates = [:]
                }
                for item in (dRes.tasks + tRes.tasks) {
                    if let ins = item.insights, ins.isMeaningful {
                        segmentInsightsCache[item.id] = ins
                    }
                }
            } else {
                pendingSSERefresh = true
            }
            hasCheckedInitialData = true
            if !sseClient.isConnected {
                sseClient.start(baseURL: apiClient.baseURL, token: localPairingToken)
            }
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
                    if let lang = cfg.recognitionLanguage, !lang.isEmpty {
                        recognitionLanguage = Self.normalizedRecognitionLanguage(lang)
                    }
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
            await retryPendingLocalUploadsIfNeeded()
            await refreshDiagnostics(force: false)
            evaluateAutoOnboardingIfNeeded()
        } catch {
            consecutiveRefreshFailures += 1
            // Keep existing process state if starting; only mark stopped when external vanished
            if case .runningExternal = processManager.runState {
                processManager.runState = .stopped
            }
            if consecutiveRefreshFailures >= 2 || !processManager.runState.isRunning {
                self.health = nil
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

    @discardableResult
    func submitClip(url: String, note: String = "", explicitSourceApp: String? = nil) async -> Bool {
        guard !isSubmittingClip else { return false }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showBanner("请输入视频、播客、网页链接或分享文案", isError: true)
            return false
        }
        guard let extracted = ShareTextExtractor.extract(from: trimmed) else {
            showBanner("未识别到有效链接，请粘贴完整的网页、播客或分享链接", isError: true)
            return false
        }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalNote = trimmedNote.isEmpty ? extracted.suggestedNote : trimmedNote
        let cleanedExplicitSource = explicitSourceApp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedSourceApp: String = {
            if !cleanedExplicitSource.isEmpty {
                return cleanedExplicitSource
            }
            return extracted.sourceApp.isEmpty ? "mac_app" : extracted.sourceApp
        }()

        isSubmittingClip = true
        defer { isSubmittingClip = false }

        do {
            let res = try await apiClient.submitClip(
                url: extracted.url,
                note: finalNote,
                sourceApp: resolvedSourceApp,
                token: localPairingToken
            )
            if res.ok {
                clipboardMonitor.markConsumed(extracted.url)
                selectedDate = EchoTheme.todayString()
                selectedTab = .records
                if let newId = res.taskID, !newId.isEmpty {
                    selectedTaskId = newId
                    requestedSingleReadTaskId = newId
                }
                showBanner("已加入整理队列（\(extracted.platform)），正在实时提炼", isError: false)
                await refreshAll()
                if hasActiveProcessingTasks && !sseClient.isConnected {
                    startPollingLoop()
                }
                return true
            } else {
                let msg = ErrorMessageCleaner.clean(res.error) ?? "收藏未能提交，请稍后重试"
                showBanner(msg, isError: true)
                return false
            }
        } catch {
            showBanner(error.localizedDescription, isError: true)
            return false
        }
    }

    @discardableResult
    func submitClipFromClipboard() async -> Bool {
        guard let clip = clipboardMonitor.inspectCurrentClipboardAnyURL() else {
            showBanner("剪贴板中未检测到有效链接，请先复制视频/播客/网页链接", isError: true)
            return false
        }
        return await submitClip(url: clip.rawText, note: clip.suggestedNote)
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
        guard !isSummarizing else { return }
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
        autoSummarizeDebounceSec: Int? = nil,
        recognitionLanguage: String? = nil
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
        if let recognitionLanguage {
            let normalized = Self.normalizedRecognitionLanguage(recognitionLanguage)
            self.recognitionLanguage = normalized
            config.recognitionLanguage = normalized
        }

        let patch = ConfigPatchPayload(
            obsidianEnabled: obsidianEnabled,
            obsidianVaultDir: obsidianVaultDir,
            notebooklmDir: notebooklmDir,
            gdriveRemoteFolder: gdriveRemoteFolder,
            asrMode: asrMode,
            asrEngine: asrEngine,
            autoSummarizeEnabled: autoSummarizeEnabled,
            autoSummarizeDebounceSec: autoSummarizeDebounceSec,
            recognitionLanguage: recognitionLanguage.map(Self.normalizedRecognitionLanguage)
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

        await syncPendingSerialDevicesIfNeeded()
    }

    func syncPendingSerialDevicesIfNeeded() async {
        guard processManager.runState.isRunning || health != nil else { return }
        for dev in hardwareDiscovery.detectedSerialDevices where (dev.probedInfo?.offlinePending ?? 0) > 0 {
            await syncSerialDeviceOfflineRecordings(dev)
        }
    }

    func syncSerialDeviceOfflineRecordings(_ device: DetectedSerialHardware) async {
        guard processManager.runState.isRunning || health != nil else { return }
        guard !isSyncingSerialOffline else { return }
        guard hardwareDiscovery.beginSerialOfflineSync(portPath: device.devicePath) else { return }

        isSyncingSerialOffline = true
        var lastKnownPending: Int?
        defer {
            isSyncingSerialOffline = false
            hardwareDiscovery.endSerialOfflineSync(portPath: device.devicePath, remainingPending: lastKnownPending)
        }

        let probedInfo: SerialDeviceInfo?
        if let existing = device.probedInfo,
           let id = existing.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty {
            probedInfo = existing
        } else {
            probedInfo = await hardwareDiscovery.probeSerialDevice(portPath: device.devicePath) ?? device.probedInfo
        }
        let deviceId = (probedInfo?.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? device.resolvedDeviceId
        let firmwareVersion = probedInfo?.firmware ?? "1.5.0"

        var syncedCount = 0
        syncLoop: for _ in 0..<16 {
            let outcome = await hardwareDiscovery.pullNextOfflineSlot(portPath: device.devicePath)
            switch outcome {
            case .empty:
                lastKnownPending = 0
                break syncLoop
            case .busy:
                return
            case .failed(let message):
                showBanner("USB 同步离线录音中断：\(message)", isError: true)
                return
            case .slot(let slot):
                do {
                    let res = try await apiClient.ingestOfflineADPCMSlot(
                        adpcmData: slot.adpcmData,
                        deviceId: deviceId,
                        deviceName: device.displayName,
                        firmwareVersion: firmwareVersion,
                        seq: slot.seq,
                        sampleRate: slot.sampleRate,
                        crc32Hex: slot.crc32Hex,
                        isHighlight: slot.isHighlight,
                        transport: "usb_serial",
                        sync: false,
                        token: localPairingToken
                    )
                    guard res.ok else {
                        showBanner("USB 上传离线录音失败：\(res.error ?? "服务端未接收")", isError: true)
                        return
                    }
                    let popRes = await hardwareDiscovery.popOfflineSlot(portPath: device.devicePath, seq: slot.seq)
                    if let remaining = popRes.remainingPending {
                        lastKnownPending = remaining
                    }
                    syncedCount += 1
                } catch {
                    showBanner("USB 上传离线录音失败：\(error.localizedDescription)", isError: true)
                    return
                }
            }
        }

        if syncedCount > 0 {
            showBanner("已通过 USB 同步并清理 \(syncedCount) 段离线录音，正在转写…", isError: false)
            await refreshAll()
            await refreshHardwareEcosystem()
        }
    }

    private func handlePassportBLETelemetry(_ telemetry: PassportTelemetry, deviceName: String) async {
        guard processManager.runState.isRunning || health != nil else { return }
        let now = Date()
        guard now.timeIntervalSince(lastBLEHeartbeatAt) >= 18 else { return }
        lastBLEHeartbeatAt = now
        let resolvedId = passportBLE.resolvedDeviceId
        try? await apiClient.sendPassportHeartbeat(
            deviceId: resolvedId,
            deviceName: deviceName,
            firmwareVersion: telemetry.firmwareVersion ?? "1.6.0",
            batteryPct: telemetry.batteryPercent ?? 100,
            transport: "ble_relay",
            offlinePending: telemetry.offlinePendingCount,
            isRecording: telemetry.isRecording,
            token: localPairingToken
        )
    }

    private func handlePassportBLEWAVChunk(
        wavData: Data,
        durationSec: TimeInterval,
        isHighlight: Bool,
        highlightNote: String,
        deviceName: String,
        metadata: PassportSessionMetadata?
    ) async -> Bool {
        guard processManager.runState.isRunning || health != nil else { return false }
        let isOffline = metadata?.isOfflineTransfer ?? false
        let metaDeviceId = metadata?.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let deviceId = metaDeviceId.isEmpty ? passportBLE.resolvedDeviceId : metaDeviceId
        let metaFirmware = metadata?.firmwareVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fw = metaFirmware.isEmpty
            ? (passportBLE.telemetry?.firmwareVersion ?? "1.6.0")
            : metaFirmware
        do {
            let res = try await apiClient.ingestPassportBLEWAV(
                wavData: wavData,
                durationSec: durationSec,
                isHighlight: isHighlight,
                highlightNote: highlightNote,
                deviceId: deviceId,
                deviceName: deviceName,
                firmwareVersion: fw,
                batteryPct: metadata?.batteryPct ?? passportBLE.telemetry?.batteryPercent,
                sessionId: metadata?.sessionId ?? (isOffline ? "offline_ble" : "ble_live"),
                sessionLabel: isOffline ? "AI工牌离线同步 (蓝牙)" : "AI工牌蓝牙录音",
                seq: metadata?.seq,
                crc32Hex: metadata?.crc32 ?? "",
                isOfflineTransfer: isOffline,
                sync: false,
                token: localPairingToken
            )
            if res.ok {
                showBanner(
                    isOffline ? "已通过 Mac 蓝牙同步工牌离线录音，正在转写…" : "已收到 AI 工牌蓝牙录音，正在转写…",
                    isError: false
                )
                await refreshAll()
                await refreshHardwareEcosystem()
                return true
            }
            return false
        } catch {
            showBanner("Mac 蓝牙接收工牌录音失败：\(error.localizedDescription)", isError: true)
            return false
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
            selectedDate = EchoTheme.todayString()
            selectedTab = .records
            selectedTaskId = tid
            requestedSingleReadTaskId = tid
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
        if hasActiveProcessingTasks && !sseClient.isConnected {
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
