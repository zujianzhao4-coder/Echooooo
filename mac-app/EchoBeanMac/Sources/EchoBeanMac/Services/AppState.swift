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

enum FloatingHUDDockAlignment: Equatable {
    case topCenter
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing

    var swiftUIAlignment: Alignment {
        switch self {
        case .topCenter: return .top
        case .topLeading: return .topLeading
        case .topTrailing: return .topTrailing
        case .bottomLeading: return .bottomLeading
        case .bottomTrailing: return .bottomTrailing
        }
    }

    var isBottomAnchored: Bool {
        self == .bottomLeading || self == .bottomTrailing
    }
}

struct BannerNotice: Equatable {
    let message: String
    let isError: Bool
}

struct IslandClipActivity: Equatable, Identifiable {
    enum Phase: Equatable {
        case submitting
        case processing(stageLabel: String, progressPct: Int?)
        case completed(destination: String)
        case failed(message: String)
    }

    let id: String
    var taskId: String?
    let sourceApp: String
    let platformLabel: String
    var title: String
    var phase: Phase

    var platformVisual: ClipPlatformVisual {
        ClipPlatformVisual.forSourceApp(sourceApp, fallbackLabel: platformLabel)
    }

    var isInProgress: Bool {
        switch phase {
        case .submitting, .processing: return true
        case .completed, .failed: return false
        }
    }

    var isCompleted: Bool {
        if case .completed = phase { return true }
        return false
    }

    var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    var statusHeadline: String {
        switch phase {
        case .submitting:
            return "正在解析链接…"
        case .processing(let stageLabel, _):
            return stageLabel
        case .completed(let destination):
            return "已写入 \(destination) ✓"
        case .failed(let message):
            return message.isEmpty ? "收录异常 · 点击查看" : message
        }
    }

    var progressPct: Int? {
        if case .processing(_, let pct) = phase {
            return pct
        }
        return nil
    }
}

struct IslandHardwareSyncToast: Equatable, Identifiable {
    let id: UUID
    let deviceIcon: String
    let deviceName: String
    let transportLabel: String
    var segmentCount: Int
    let destinationLabel: String
    var isSyncing: Bool
    let updatedAt: Date

    var headline: String {
        if isSyncing {
            return "\(deviceName) 正在同步录音…"
        }
        return "\(deviceName) 已归档 \(max(1, segmentCount)) 段 → \(destinationLabel)"
    }
}

struct OnlineDevicePill: Identifiable, Equatable {
    let id: String
    let name: String
    let icon: String
    let detail: String?
    let isOnline: Bool
    let isPrimaryMac: Bool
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
    @Published var showEnvironmentSetupSheet: Bool = false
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
    @Published var plaudOAuthStatus: PlaudOAuthStatusResponse?
    @Published var plaudRecordings: [PlaudRecordingItem] = []
    @Published var voiceMemosStatus: VoiceMemosStatusResponse?
    @Published var voiceMemosList: [VoiceMemoItem] = []
    @Published var feishuStatus: FeishuStatusResponse?
    @Published var feishuMinutes: [FeishuMinuteItem] = []
    @Published var modelStatus: ModelStatusResponse?
    @Published var hardwareEvents: [HardwareEventItem] = []
    @Published var autoSummarizeEnabled: Bool = true
    @Published var autoSummarizeDebounceSec: Int = 45
    @Published var segmentInsightsCache: [String: SegmentInsights] = [:]
    @Published var generatingInsightsIds: Set<String> = []
    @Published var sessionsById: [String: SessionRecord] = [:]
    @Published var summarizingSessionIds: Set<String> = []
    @Published var polishingSessionIds: Set<String> = []
    @Published var retranscribingSessionIds: Set<String> = []
    @Published var polishingSegmentIds: Set<String> = []
    @Published var glossaryTerms: [GlossaryTerm] = []
    @Published var isLoadingGlossary: Bool = false
    @Published var showGlossarySheet: Bool = false
    @Published var preferPolishedTranscript: Bool = true
    @Published var groupedSearchResponse: GroupedSearchResponse?
    @Published var isSearchingGrouped: Bool = false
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
    @Published var isFloatingHUDDockedTopCenter: Bool = true
    @Published var floatingHUDDockAlignment: FloatingHUDDockAlignment = .topCenter
    @Published var floatingHUDResetHoverTrigger: Int = 0
    @Published var islandClipActivity: IslandClipActivity?
    @Published var islandHardwareToast: IslandHardwareSyncToast?
    @Published private(set) var recordingSessionHighlightCount: Int = 0
    @Published var pairingAuthRequired: Bool = false

    @Published var globalHotkeysEnabled: Bool {
        didSet {
            UserDefaults.standard.set(globalHotkeysEnabled, forKey: Self.globalHotkeysEnabledKey)
            if didStartUp {
                applyGlobalHotkeyConfiguration()
            }
        }
    }

    @Published var globalHotkeyPreset: GlobalHotkeyPreset {
        didSet {
            UserDefaults.standard.set(globalHotkeyPreset.rawValue, forKey: Self.globalHotkeyPresetKey)
            if didStartUp {
                applyGlobalHotkeyConfiguration()
            }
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
    @Published var isStartingPlaudOAuth: Bool = false
    @Published var isLoadingPlaudRecordings: Bool = false
    @Published var isSyncingPlaud: Bool = false
    @Published var isLoadingVoiceMemos: Bool = false
    @Published var isSyncingVoiceMemos: Bool = false
    @Published var isUpdatingVoiceMemos: Bool = false
    @Published var isTestingFeishu: Bool = false
    @Published var isPushingFeishu: Bool = false
    @Published var isSyncingFeishuMinute: Bool = false
    @Published var isExportingFeishuDoc: Bool = false
    @Published var isExportingFeishuBitable: Bool = false
    @Published var lastFeishuActionMessage: String?
    @Published var isRefreshingGDrive: Bool = false
    @Published var isSyncingGDrive: Bool = false
    @Published var isRefreshingHardware: Bool = false
    @Published var isUpdatingWatchFolder: Bool = false
    @Published var isScanningWatchFolder: Bool = false
    @Published var isLoadingHardwareEvents: Bool = false
    @Published var isSimulatingHardware: Bool = false
    @Published var retranscribingIds: Set<String> = []
    @Published var deletingIds: Set<String> = []

    /// Page confirmations the backend is waiting for, keyed by task id.
    var pendingVerifyRequests: [String: PendingVerifyRequest] { verificationRegistry.pendingByTask }
    private var verificationRegistry = ClipVerificationRegistry()
    /// Confirmation windows are keyed by request id so a new request for the same task never collides.
    private var verifyWindowControllers: [String: ClipVerifyWindowController] = [:]
    private var handledWebViewRequestIds: [String] = []
    private let webExtractor = WebExtractor.shared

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
    let environmentPreflight: EnvironmentPreflightService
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
    private var plaudOAuthPollTask: Task<Void, Never>?
    private var bannerClearTask: Task<Void, Never>?
    private var islandClipClearTask: Task<Void, Never>?
    private var islandHardwareToastClearTask: Task<Void, Never>?
    private var sseRefreshDebounceTask: Task<Void, Never>?
    private var knownExternalCompletedTaskIds: Set<String> = []
    private var hasSeededExternalTaskIds: Bool = false
    @Published private(set) var hasLoadedInitialConfig = false
    private var didEvaluateAutoOnboarding = false
    private var isSyncingSerialOffline = false
    private var lastBLEHeartbeatAt: Date = .distantPast
    private var lastDiagnosticsRefreshAt: Date = .distantPast
    private var requestedActivityDays: Int = 84
    private var groupedSearchGeneration: UInt64 = 0
    private var highlightMutationGen: [String: UInt64] = [:]
    private var todoMutationGen: [String: UInt64] = [:]
    private var sessionTodoMutationGen: [String: UInt64] = [:]
    private var sessionsCacheOrder: [String] = []
    private var insightsCacheOrder: [String] = []
    private static let maxCachedSessions = 120
    private static let maxCachedSegmentInsights = 200

    static let onboardingCompletedKey = "echooooo.onboarding.completed.v1"
    static let floatingHUDVisibleKey = "echobean.floatingHUDVisible"
    static let globalHotkeysEnabledKey = "echobean.globalHotkeysEnabled"
    static let globalHotkeyPresetKey = "echobean.globalHotkeyPreset"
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
        let envPreflight = EnvironmentPreflightService()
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
        self.environmentPreflight = envPreflight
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
        if UserDefaults.standard.object(forKey: Self.globalHotkeysEnabledKey) == nil {
            self.globalHotkeysEnabled = true
        } else {
            self.globalHotkeysEnabled = UserDefaults.standard.bool(forKey: Self.globalHotkeysEnabledKey)
        }
        if let rawPreset = UserDefaults.standard.string(forKey: Self.globalHotkeyPresetKey),
           let parsedPreset = GlobalHotkeyPreset(rawValue: rawPreset) {
            self.globalHotkeyPreset = parsedPreset
        } else {
            self.globalHotkeyPreset = .controlOption
        }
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

        // Forward ONLY coarse state changes to AppState so high-frequency ticks
        // (process stdout logs, updater download byte ticks, 11Hz mic level, 20Hz audio progress, BLE level)
        // never trigger full-app view-tree re-diffs!
        let forwardChange: () -> Void = { [weak self] in
            self?.objectWillChange.send()
        }
        Publishers.MergeMany([
            pm.$runState.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pm.$port.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pm.$resolvedRepoPath.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pm.$isBundledRuntimeAvailable.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            pm.$isUserDeployedRuntimeAvailable.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
        ]).sink { _ in forwardChange() }.store(in: &cancellables)
        envPreflight.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)
        Publishers.MergeMany([
            recorder.$availableDevices.map { _ in () }.eraseToAnyPublisher(),
            recorder.$sessionPhase.map { _ in () }.eraseToAnyPublisher(),
            recorder.$isRecording.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            recorder.$isPaused.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            recorder.$permissionDenied.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
        ]).sink { _ in forwardChange() }.store(in: &cancellables)
        sse.$isConnected.removeDuplicates().sink { _ in forwardChange() }.store(in: &cancellables)
        clipboard.$detectedClip.removeDuplicates().sink { _ in forwardChange() }.store(in: &cancellables)
        Publishers.MergeMany([
            ble.$connectionState.map { _ in () }.eraseToAnyPublisher(),
            ble.$isPassportConnected.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            ble.$isDeviceRecording.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            ble.$isReceivingOfflineSlot.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            ble.$telemetry.map { _ in () }.eraseToAnyPublisher(),
            ble.$offlineSyncedCount.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            ble.$syncedLiveCount.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            ble.$statusMessage.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            ble.$lastError.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            ble.$nearbyPlaudDevices.map { _ in () }.eraseToAnyPublisher(),
            ble.$isScanningPlaudNearby.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
        ]).sink { _ in forwardChange() }.store(in: &cancellables)
        bonjour.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)
        discovery.objectWillChange.sink { _ in forwardChange() }.store(in: &cancellables)
        Publishers.MergeMany([
            updater.$state.map { Self.coarseUpdaterStateKey($0) }.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            updater.$isUpdateSheetPresented.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            updater.$postUpdateReceipt.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            updater.$installOnQuitScheduledVersion.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
        ]).sink { _ in forwardChange() }.store(in: &cancellables)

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
        sse.onFatalHTTPStatus = { [weak self] statusCode in
            guard let self else { return }
            if statusCode == 401 || statusCode == 403 {
                self.pairingAuthRequired = true
            }
        }
        recorder.onUnexpectedRecordingStop = { [weak self] preservedURL, reason in
            guard let self else { return }
            self.recordingSessionHighlightCount = 0
            self.refreshPendingLocalUploadsCount()
            self.showBanner(reason, isError: true)
            self.bringMainWindowToFront()
            if preservedURL != nil {
                Task { @MainActor [weak self] in
                    await self?.retryPendingLocalUploadsIfNeeded()
                }
            }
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

    private static func coarseUpdaterStateKey(_ state: UpdateManager.State) -> String {
        switch state {
        case .idle: return "idle"
        case .checking: return "checking"
        case .upToDate: return "upToDate"
        case .incompatibleOS(let req, let ver): return "incompatible:\(req):\(ver)"
        case .available(let m): return "available:\(m.version)"
        case .downloading(let m, let p):
            let bucket = Int((p.fractionCompleted * 20.0).rounded(.down))
            return "downloading:\(m.version):\(bucket)"
        case .verifying(let m): return "verifying:\(m.version)"
        case .readyToInstall(let m, _): return "ready:\(m.version)"
        case .deferredForActivity(let m, _, _, let autoPrompt): return "deferred:\(m.version):\(autoPrompt)"
        case .installing(let m): return "installing:\(m.version)"
        case .error(let msg, _): return "error:\(msg)"
        }
    }

    func shortcutLabel(for action: GlobalHotkeyAction) -> String {
        action.shortcutLabel(for: globalHotkeyPreset)
    }

    func applyGlobalHotkeyConfiguration() {
        hotkeyManager.registerAll(
            enabled: globalHotkeysEnabled,
            preset: globalHotkeyPreset
        ) { [weak self] action in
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
    }

    private func storeSessionInCache(_ session: SessionRecord) {
        let id = session.sessionId
        sessionsById[id] = session
        sessionsCacheOrder.removeAll { $0 == id }
        sessionsCacheOrder.append(id)
        if sessionsCacheOrder.count > Self.maxCachedSessions {
            let dropCount = sessionsCacheOrder.count - Self.maxCachedSessions
            let dropped = sessionsCacheOrder.prefix(dropCount)
            sessionsCacheOrder.removeFirst(dropCount)
            for key in dropped {
                sessionsById.removeValue(forKey: key)
            }
        }
    }

    private func storeInsightsInCache(_ insights: SegmentInsights, for segmentId: String) {
        segmentInsightsCache[segmentId] = insights
        insightsCacheOrder.removeAll { $0 == segmentId }
        insightsCacheOrder.append(segmentId)
        if insightsCacheOrder.count > Self.maxCachedSegmentInsights {
            let dropCount = insightsCacheOrder.count - Self.maxCachedSegmentInsights
            let dropped = insightsCacheOrder.prefix(dropCount)
            insightsCacheOrder.removeFirst(dropCount)
            for key in dropped {
                segmentInsightsCache.removeValue(forKey: key)
            }
        }
    }

    func previousDay() {
        guard let current = EchoTheme.parseYYYYMMDD(selectedDate),
              let prev = Calendar.current.date(byAdding: .day, value: -1, to: current) else { return }
        selectedDate = EchoTheme.formatYYYYMMDD(prev)
        Task { await refreshAll() }
    }

    func nextDay() {
        let today = EchoTheme.todayString()
        guard selectedDate < today,
              let current = EchoTheme.parseYYYYMMDD(selectedDate),
              let next = Calendar.current.date(byAdding: .day, value: 1, to: current) else { return }
        let nextStr = EchoTheme.formatYYYYMMDD(next)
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

    func recenterFloatingHUD() {
        if !isFloatingHUDVisible {
            setFloatingHUDVisible(true)
        }
        floatingHUDController?.recenterToTopCenter(animated: true)
    }

    func toggleRecordingPause() {
        audioRecorder.togglePause()
    }

    func dismissIslandClipActivity() {
        islandClipClearTask?.cancel()
        islandClipClearTask = nil
        islandClipActivity = nil
    }

    func dismissIslandHardwareToast() {
        islandHardwareToastClearTask?.cancel()
        islandHardwareToastClearTask = nil
        islandHardwareToast = nil
    }

    func openIslandTaskInWorkbench(taskId: String?) {
        bringMainWindowToFront()
        selectedTab = .records
        if !isSelectedDateToday {
            selectedDate = EchoTheme.todayString()
        }
        if let tid = taskId, !tid.isEmpty {
            selectedTaskId = tid
            requestedSingleReadTaskId = tid
        }
        Task { await refreshAll() }
    }

    var asrIslandBadgeText: String {
        let mode = (health?.asrMode ?? config.asrMode).lowercased()
        if mode == "local" {
            if modelStatus?.sensevoiceReady == false {
                return "SenseVoice 待就绪"
            }
            return "SenseVoice 本地 · ¥0"
        }
        return "云端增强"
    }

    var primaryDestinationLabel: String {
        obsidianEnabled ? "Obsidian" : "工作台"
    }

    /// Concise snippet of the latest completed capture today for the hover-expanded recording island preview.
    var latestCapturePreviewSnippet: String? {
        for item in workbenchTasks {
            let statusLower = item.status.lowercased()
            guard statusLower == "done" || statusLower == "completed" else { continue }
            if let text = item.transcript?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
            if let note = item.highlightNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                return note
            }
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty && title != "未命名任务" {
                return title
            }
        }
        return nil
    }

    /// Deduplicated online/known device pills shown in the MenuBar workbench & Island hover shelf.
    var connectedDevicePills: [OnlineDevicePill] {
        var pills: [OnlineDevicePill] = [
            OnlineDevicePill(
                id: "mac-local",
                name: "Mac",
                icon: "laptopcomputer",
                detail: audioRecorder.isRecording ? (audioRecorder.isPaused ? "暂停" : "录音中") : "在线",
                isOnline: true,
                isPrimaryMac: true
            )
        ]

        var seenNames = Set<String>(["mac"])

        // 1. USB Serial AI Passport / ESP32
        for serial in hardwareDiscovery.detectedSerialDevices {
            let name = serial.displayName.contains("Passport") ? "AI Passport" : serial.displayName
            let key = name.lowercased()
            guard !seenNames.contains(key) else { continue }
            seenNames.insert(key)
            pills.append(
                OnlineDevicePill(
                    id: "serial-\(serial.devicePath)",
                    name: name,
                    icon: "wave.3.right.circle.fill",
                    detail: "USB",
                    isOnline: true,
                    isPrimaryMac: false
                )
            )
        }

        // 2. Direct Mac CoreBluetooth AI Passport
        if passportBLE.isPassportConnected {
            let key = "ai passport"
            if !seenNames.contains(key) {
                seenNames.insert(key)
                let bat = passportBLE.telemetry?.batteryPercent.map { "\($0)%" } ?? "蓝牙"
                pills.append(
                    OnlineDevicePill(
                        id: "ble-\(passportBLE.resolvedDeviceId)",
                        name: "AI Passport",
                        icon: "wave.3.right.circle.fill",
                        detail: bat,
                        isOnline: true,
                        isPrimaryMac: false
                    )
                )
            }
        }

        // 3. Registered wireless companions (iPhone, Apple Watch, AI Passport Wi-Fi, Plaud, Omi)
        let sortedExternal = externalDevices.sorted { lhs, rhs in
            if lhs.online != rhs.online { return lhs.online && !rhs.online }
            return lhs.chunksIngested > rhs.chunksIngested
        }
        for device in sortedExternal where device.online {
            let v = device.vendor.lowercased()
            let (displayName, icon): (String, String) = {
                if v.contains("watch") || device.deviceName.lowercased().contains("watch") {
                    return ("Watch", "applewatch")
                }
                if v == "ios" || v == "iphone" || device.deviceName.lowercased().contains("iphone") {
                    return ("iPhone", "iphone")
                }
                if v.contains("passport") || v.contains("folotoy") || v.contains("esp32") {
                    return ("AI Passport", "wave.3.right.circle.fill")
                }
                if v == "plaud" {
                    return ("Plaud", "creditcard.fill")
                }
                return (device.displayDeviceName, device.vendorIcon)
            }()
            let key = displayName.lowercased()
            guard !seenNames.contains(key) else { continue }
            seenNames.insert(key)
            let detail = device.batteryPct.map { "\($0)%" } ?? "在线"
            pills.append(
                OnlineDevicePill(
                    id: "dev-\(device.deviceId)",
                    name: displayName,
                    icon: icon,
                    detail: detail,
                    isOnline: true,
                    isPrimaryMac: false
                )
            )
        }

        // 4. Mounted USB Recorders or Active Plaud / Watch Folders
        if !hardwareDiscovery.detectedUSBVolumes.isEmpty && !seenNames.contains("plaud") {
            let first = hardwareDiscovery.detectedUSBVolumes[0]
            let label = first.volumeName.lowercased().contains("plaud") ? "Plaud" : first.volumeName
            seenNames.insert(label.lowercased())
            pills.append(
                OnlineDevicePill(
                    id: "usbvol-\(first.volumePath)",
                    name: label,
                    icon: "externaldrive.fill",
                    detail: first.audioCount > 0 ? "\(first.audioCount)段" : "USB",
                    isOnline: true,
                    isPrimaryMac: false
                )
            )
        } else if watchFolderStatus?.enabled == true,
                  let folders = watchFolderStatus?.folders,
                  !folders.isEmpty,
                  !seenNames.contains("plaud") {
            let isPlaud = folders.contains { $0.lowercased().contains("plaud") }
            pills.append(
                OnlineDevicePill(
                    id: "watch-folder",
                    name: isPlaud ? "Plaud" : "自动目录",
                    icon: isPlaud ? "creditcard.fill" : "folder.badge.gearshape",
                    detail: "监听",
                    isOnline: true,
                    isPrimaryMac: false
                )
            )
        }

        if plaudOAuthStatus?.connected == true {
            pills.append(
                OnlineDevicePill(
                    id: "plaud-oauth",
                    name: "Plaud",
                    icon: "creditcard.fill",
                    detail: "云端同步",
                    isOnline: true,
                    isPrimaryMac: false
                )
            )
        }

        if voiceMemosStatus?.enabled == true {
            pills.append(
                OnlineDevicePill(
                    id: "apple-voicememos",
                    name: "语音备忘录",
                    icon: "waveform",
                    detail: "iCloud",
                    isOnline: voiceMemosStatus?.running == true,
                    isPrimaryMac: false
                )
            )
        }

        return pills
    }

    func showIslandHardwareSync(
        deviceIcon: String,
        deviceName: String,
        transportLabel: String,
        segmentCount: Int,
        isSyncing: Bool
    ) {
        islandHardwareToastClearTask?.cancel()
        islandHardwareToastClearTask = nil

        let now = Date()
        var resolvedCount = max(1, segmentCount)
        if !isSyncing,
           let existing = islandHardwareToast,
           !existing.isSyncing,
           existing.deviceName == deviceName,
           now.timeIntervalSince(existing.updatedAt) < 6.0 {
            resolvedCount = existing.segmentCount + max(1, segmentCount)
        }

        islandHardwareToast = IslandHardwareSyncToast(
            id: UUID(),
            deviceIcon: deviceIcon,
            deviceName: deviceName,
            transportLabel: transportLabel,
            segmentCount: resolvedCount,
            destinationLabel: primaryDestinationLabel,
            isSyncing: isSyncing,
            updatedAt: now
        )

        if !isSyncing {
            let currentId = islandHardwareToast?.id
            islandHardwareToastClearTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_600_000_000)
                guard let self, !Task.isCancelled else { return }
                if self.islandHardwareToast?.id == currentId {
                    self.islandHardwareToast = nil
                }
            }
        }
    }

    private func scheduleIslandClipAutoClear(activityId: String, delaySeconds: Double) {
        islandClipClearTask?.cancel()
        islandClipClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            if self.islandClipActivity?.id == activityId {
                self.islandClipActivity = nil
            }
        }
    }

    private static func islandClipStageLabel(stage: String?, fallbackLabel: String?) -> String {
        switch (stage ?? "").lowercased() {
        case "queued", "resolving_url", "fetching_metadata":
            return "解析视频信息中…"
        case "extracting_audio", "transcribing":
            return "抽音转写中…"
        case "generating_insights", "exporting":
            return "AI 提炼写入中…"
        case "done":
            return "已归档 ✓"
        case "error":
            return "收录异常"
        default:
            if let label = fallbackLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                return label
            }
            return "抽音转写中…"
        }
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
        case .togglePause:
            toggleRecordingPause()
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
        requestedActivityDays = max(requestedActivityDays, days)
        if let res = try? await apiClient.fetchActivity(days: requestedActivityDays, token: localPairingToken) {
            if (activity?.days ?? 0) <= res.days || res.days >= requestedActivityDays {
                activity = res
            }
        }
    }

    func askMemories(
        question: String,
        history: [ChatHistoryMessage] = [],
        days: Int = 90,
        limit: Int = 8,
        includeObsidian: Bool = true,
        sessionId: String? = nil
    ) async throws -> AskMemoryResponse {
        try await apiClient.askMemories(
            question: question,
            history: history,
            days: days,
            limit: limit,
            includeObsidian: includeObsidian,
            sessionId: sessionId,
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
                storeInsightsInCache(ins, for: segmentId)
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
        let previousOverride = localHighlightOverrides[task.id]
        let previousValue = isTaskHighlighted(task)
        let next = !previousValue
        let nextGen = (highlightMutationGen[task.id] ?? 0) &+ 1
        highlightMutationGen[task.id] = nextGen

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
                guard self.highlightMutationGen[task.id] == nextGen else { return }
                if res.ok {
                    self.localHighlightOverrides.removeValue(forKey: task.id)
                    if let idx = self.tasks.firstIndex(where: { $0.id == task.id }) {
                        self.tasks[idx].highlighted = res.highlighted
                    }
                    if let dailyIdx = self.daily?.tasks.firstIndex(where: { $0.id == task.id }) {
                        self.daily?.tasks[dailyIdx].highlighted = res.highlighted
                    }
                } else {
                    self.revertHighlightOptimistic(taskId: task.id, previousOverride: previousOverride, previousValue: previousValue)
                    self.showBanner("更新重点标记失败", isError: true)
                }
            } catch APIError.httpError(let statusCode, let msg) {
                guard self.highlightMutationGen[task.id] == nextGen else { return }
                if statusCode == 404 {
                    self.localHighlightOverrides.removeValue(forKey: task.id)
                } else {
                    self.revertHighlightOptimistic(taskId: task.id, previousOverride: previousOverride, previousValue: previousValue)
                }
                self.showBanner("更新重点标记失败：\(ErrorMessageCleaner.clean(msg) ?? "HTTP \(statusCode)")", isError: true)
            } catch {
                guard self.highlightMutationGen[task.id] == nextGen else { return }
                self.revertHighlightOptimistic(taskId: task.id, previousOverride: previousOverride, previousValue: previousValue)
                self.showBanner("更新重点标记失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    private func revertHighlightOptimistic(taskId: String, previousOverride: Bool?, previousValue: Bool) {
        if let prev = previousOverride {
            localHighlightOverrides[taskId] = prev
        } else {
            localHighlightOverrides.removeValue(forKey: taskId)
        }
        if let idx = tasks.firstIndex(where: { $0.id == taskId }) {
            tasks[idx].highlighted = previousValue
        }
        if let dailyIdx = daily?.tasks.firstIndex(where: { $0.id == taskId }) {
            daily?.tasks[dailyIdx].highlighted = previousValue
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
        let targetDate = selectedDate
        let previousState = dailyTodoStates[key]
        let previousValue = isTodoCompleted(key: key, defaultDone: defaultDone)
        let next = !previousValue
        let genKey = "\(targetDate)|\(key)"
        let nextGen = (todoMutationGen[genKey] ?? 0) &+ 1
        todoMutationGen[genKey] = nextGen

        dailyTodoStates[key] = next
        if daily?.todoStates == nil {
            daily?.todoStates = [key: next]
        } else {
            daily?.todoStates?[key] = next
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await self.apiClient.updateDailyTodo(
                    date: targetDate,
                    todoKey: key,
                    completed: next,
                    token: self.localPairingToken
                )
                guard self.todoMutationGen[genKey] == nextGen else { return }
                if res.ok && self.selectedDate == targetDate {
                    self.dailyTodoStates = res.todoStates
                    self.daily?.todoStates = res.todoStates
                } else if self.selectedDate == targetDate {
                    self.revertDailyTodoOptimistic(key: key, previousState: previousState, previousValue: previousValue)
                    self.showBanner("更新待办状态失败", isError: true)
                }
            } catch {
                guard self.todoMutationGen[genKey] == nextGen, self.selectedDate == targetDate else { return }
                self.revertDailyTodoOptimistic(key: key, previousState: previousState, previousValue: previousValue)
                self.showBanner("更新待办状态失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    private func revertDailyTodoOptimistic(key: String, previousState: Bool?, previousValue: Bool) {
        if let prev = previousState {
            dailyTodoStates[key] = prev
        } else {
            dailyTodoStates.removeValue(forKey: key)
        }
        daily?.todoStates?[key] = previousValue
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
            await environmentPreflight.refreshBackendEnvironment(apiClient: apiClient, token: localPairingToken)
            if action == "deploy_ffmpeg" || action == "deploy_yt_dlp" || action == "download_asr_model" {
                environmentPreflight.startPollingBackendEnvironment(apiClient: apiClient, token: localPairingToken)
            }
            let msg = res.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if res.ok {
                showBanner(msg.isEmpty ? "已完成诊断修复（恢复 \(res.recoveredTasks) 条任务）" : msg, isError: false)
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
            recordingSessionHighlightCount += 1
        } else {
            resolvedNote = "快捷高光标记"
        }
        await submitHighlight(note: resolvedNote)
    }

    func toggleRecording() async {
        if audioRecorder.isRecording {
            isUploadingRecording = true
            let hadRecordingHighlight = recordingSessionHighlightCount > 0
            let highlightCountSnapshot = recordingSessionHighlightCount
            var trackedUploadURL: URL?
            defer {
                if let trackedUploadURL {
                    inFlightUploadURLs.remove(trackedUploadURL)
                }
                isUploadingRecording = false
                recordingSessionHighlightCount = 0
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
                    isHighlight: hadRecordingHighlight,
                    highlightNote: hadRecordingHighlight ? "录音中标记了 \(highlightCountSnapshot) 处重点" : "",
                    sync: false,
                    token: localPairingToken
                )
                if res.ok || res.duplicate || res.safeToDelete == true {
                    try? FileManager.default.removeItem(at: fileURL)
                    pendingUploadFailCounts.removeValue(forKey: canonical)
                    selectedDate = EchoTheme.todayString()
                    selectedTab = .records
                    if let tid = res.taskId, !tid.isEmpty {
                        selectedTaskId = tid
                        requestedSingleReadTaskId = tid
                    }
                    await refreshAll()
                    let isAlreadyDone = (res.status ?? "").lowercased() == "done"
                    showBanner(isAlreadyDone ? "已完成录音并转为文字" : "录音已接收，正在后台转写…", isError: false)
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
        // Stop any active audio playback BEFORE opening the microphone so speaker output doesn't bleed into capture
        audioPlayer.stop()
        do {
            if !isSelectedDateToday {
                selectedDate = EchoTheme.todayString()
            }
            recordingSessionHighlightCount = 0
            try await audioRecorder.startRecording(preferredDeviceID: selectedMicrophoneId)
        } catch MacRecorderError.permissionDenied {
            micAlertNeedsSystemSettings = true
            micAlertMessage = MacRecorderError.permissionDenied.errorDescription
            showBanner(MacRecorderError.permissionDenied.errorDescription ?? "未获得麦克风权限", isError: true)
            bringMainWindowToFront()
        } catch MacRecorderError.noMicrophoneAvailable {
            micAlertNeedsSystemSettings = false
            micAlertMessage = MacRecorderError.noMicrophoneAvailable.errorDescription
            showBanner(MacRecorderError.noMicrophoneAvailable.errorDescription ?? "未检测到可用麦克风", isError: true)
            bringMainWindowToFront()
        } catch MacRecorderError.alreadyRecording {
            // Double-tap while preparing safely ignored
        } catch is CancellationError {
            // Cancelled before engine start
        } catch {
            micAlertNeedsSystemSettings = false
            micAlertMessage = error.localizedDescription
            showBanner("启动录音失败：\(error.localizedDescription)", isError: true)
            bringMainWindowToFront()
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
                if res.ok || res.duplicate || res.safeToDelete == true {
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

        // Avoid cold-start Local Network & Bluetooth TCC popups for users who only record on Mac or read notes.
        if !localPairingToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bonjourMonitor.startIfNeeded()
        }
        hardwareDiscovery.start()
        passportBLE.startIfAuthorizedOrPaired()
        clipboardMonitor.start()

        applyGlobalHotkeyConfiguration()

        if isFloatingHUDVisible {
            if floatingHUDController == nil {
                floatingHUDController = FloatingHUDController(appState: self)
            }
            floatingHUDController?.show()
        }

        Task {
            await environmentPreflight.refreshNativePreflight(
                processManager: processManager,
                customMirrorURL: updateManager.customFeedURLString
            )
            await processManager.ensureStartedOnLaunch()
            if !processManager.runState.isRunning && health == nil && !environmentPreflight.isBackendRuntimeReady {
                if !CommandLine.arguments.contains("--uitest-tab") {
                    showEnvironmentSetupSheet = true
                }
            } else {
                sseClient.start(baseURL: apiClient.baseURL, token: localPairingToken)
                await refreshAll(loadConfig: true)
                await refreshDiagnostics(force: true)
                await environmentPreflight.refreshBackendEnvironment(apiClient: apiClient, token: localPairingToken)
                await syncPendingSerialDevicesIfNeeded()
            }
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
        plaudOAuthPollTask?.cancel()
        plaudOAuthPollTask = nil
        isStartingPlaudOAuth = false
        sseRefreshDebounceTask?.cancel()
        sseRefreshDebounceTask = nil
        bannerClearTask?.cancel()
        bannerClearTask = nil
        islandClipClearTask?.cancel()
        islandClipClearTask = nil
        islandHardwareToastClearTask?.cancel()
        islandHardwareToastClearTask = nil
        sseClient.stop()
        clipboardMonitor.stop()
        if audioRecorder.isRecording {
            // Forced logout / system shutdown safety net: finalize & preserve audio in PendingUploads (never delete!)
            audioRecorder.finalizeAndPreserveForTermination()
        }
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
            if let tid = p.taskId, !tid.isEmpty {
                closeVerification(for: tid)
            }
            let statusLower = (p.status ?? "done").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isActuallyDone = statusLower == "done" || statusLower == "completed"
            if let tid = p.taskId, !tid.isEmpty, var activeClip = islandClipActivity, activeClip.taskId == tid {
                if let title = p.title, !title.isEmpty {
                    activeClip.title = title
                }
                if isActuallyDone {
                    activeClip.phase = .completed(destination: primaryDestinationLabel)
                    islandClipActivity = activeClip
                    scheduleIslandClipAutoClear(activityId: activeClip.id, delaySeconds: 4.2)
                } else {
                    let err = ErrorMessageCleaner.clean(p.error) ?? "收录异常"
                    activeClip.phase = .failed(message: err)
                    islandClipActivity = activeClip
                    scheduleIslandClipAutoClear(activityId: activeClip.id, delaySeconds: 4.5)
                }
            }
            if isActuallyDone, let title = p.title, !title.isEmpty {
                showBanner("已整理完成：\(title)", isError: false)
            } else if !isActuallyDone, let err = ErrorMessageCleaner.clean(p.error), !err.isEmpty {
                showBanner("任务处理异常：\(err)", isError: true)
            }
            scheduleSSERefresh(delayMs: 250)
        case "device.heartbeat":
            Task { [weak self] in
                guard let self else { return }
                if let devRes = try? await self.apiClient.fetchDevices(token: self.localPairingToken) {
                    self.devices = devRes.devices
                    self.devicesOnlineCount = devRes.devices.filter { !$0.isLocalMacVirtualDevice && $0.online }.count
                }
            }
        case "task.error":
            if let tid = p.taskId, !tid.isEmpty {
                closeVerification(for: tid)
            }
            if let tid = p.taskId, !tid.isEmpty, var activeClip = islandClipActivity, activeClip.taskId == tid {
                let err = ErrorMessageCleaner.clean(p.error) ?? "收录异常"
                activeClip.phase = .failed(message: err)
                islandClipActivity = activeClip
                scheduleIslandClipAutoClear(activityId: activeClip.id, delaySeconds: 4.5)
            }
            if let err = ErrorMessageCleaner.clean(p.error), !err.isEmpty {
                showBanner("任务处理异常：\(err)", isError: true)
            }
            scheduleSSERefresh(delayMs: 300)
        case "task.created", "summary.ready":
            scheduleSSERefresh(delayMs: 350)
        case "voice_memos.synced":
            showBanner("已自动同步 Apple 语音备忘录", isError: false)
            scheduleSSERefresh(delayMs: 250)
        case "task.deleted":
            if let tid = p.taskId, !tid.isEmpty {
                closeVerification(for: tid)
                tasks.removeAll { $0.id == tid }
                daily?.tasks.removeAll { $0.id == tid }
                if selectedTaskId == tid {
                    selectedTaskId = nil
                }
                if islandClipActivity?.taskId == tid {
                    dismissIslandClipActivity()
                }
            }
            scheduleSSERefresh(delayMs: 250)
        case "task.stage":
            if let tid = p.taskId, !tid.isEmpty, var activeClip = islandClipActivity, activeClip.taskId == tid {
                if let title = p.title, !title.isEmpty {
                    activeClip.title = title
                }
                let stageText = Self.islandClipStageLabel(stage: p.stage, fallbackLabel: p.stageLabel)
                activeClip.phase = .processing(stageLabel: stageText, progressPct: p.progressPct)
                islandClipActivity = activeClip
            }
            if let tid = p.taskId, !tasks.contains(where: { $0.id == tid }) && !(daily?.tasks.contains(where: { $0.id == tid }) ?? false) {
                scheduleSSERefresh(delayMs: 400)
            }
        case "clip.webview_request":
            if let request = p.webViewRequest {
                handleWebViewRequest(request)
            }
        case "environment.deploy.progress", "environment.deploy.done", "environment.deploy.error":
            if let target = p.target, !target.isEmpty {
                environmentPreflight.handleSSEEnvironmentEvent(
                    eventName: evType,
                    target: target,
                    method: p.method ?? "",
                    progressPct: p.progressPct,
                    message: p.message,
                    error: p.error
                )
                if evType == "environment.deploy.done" {
                    Task { [weak self] in
                        guard let self else { return }
                        await self.refreshEnvironmentPreflight()
                        await self.refreshDiagnostics(force: true)
                        if target == "sensevoice_model" {
                            if let mStatus = try? await self.apiClient.fetchModelStatus(token: self.localPairingToken) {
                                self.modelStatus = mStatus
                            }
                        }
                    }
                } else if evType == "environment.deploy.error", let err = p.error, !err.isEmpty {
                    showBanner("环境部署失败（\(target)）：\(err)", isError: true)
                }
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
        var lastFetchedDate = ""
        repeat {
            pendingSSERefresh = false
            pendingRefreshNeedsConfig = false
            passCount += 1
            lastFetchedDate = selectedDate
            await performSingleRefresh(loadConfig: shouldLoadConfig)
            shouldLoadConfig = pendingRefreshNeedsConfig
            // Always allow an extra pass if selectedDate changed mid-flight (rapid date stepping),
            // while bounding repeated same-date SSE coalescing passes.
        } while (selectedDate != lastFetchedDate) || (pendingSSERefresh && passCount < 4)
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

            if h.tokenRequired && !h.authOk {
                pairingAuthRequired = true
                sseClient.stop()
                hasCheckedInitialData = true
                return
            }
            if pairingAuthRequired {
                pairingAuthRequired = false
            }

            let activityDaysToFetch = requestedActivityDays
            async let tasksCall = apiClient.fetchTasks(date: requestedDate, limit: 80, token: localPairingToken)
            async let dailyCall = apiClient.fetchDaily(date: requestedDate, token: localPairingToken)
            async let activityCall = try? apiClient.fetchActivity(days: activityDaysToFetch, token: localPairingToken)
            async let gdriveCall = try? apiClient.fetchGDriveStatus(token: localPairingToken)
            async let devicesCall = try? apiClient.fetchDevices(token: localPairingToken)
            async let watchCall = try? apiClient.fetchWatchFolderStatus(token: localPairingToken)
            async let modelCall = try? apiClient.fetchModelStatus(token: localPairingToken)
            async let plaudOAuthCall = try? apiClient.fetchPlaudOAuthStatus(token: localPairingToken)
            async let voiceMemosCall = try? apiClient.fetchVoiceMemosStatus(token: localPairingToken)
            async let feishuCall = try? apiClient.fetchFeishuStatus(verifyLarkCLI: false, token: localPairingToken)

            let (tRes, dRes) = try await (tasksCall, dailyCall)
            if requestedDate == self.selectedDate {
                tasks = tRes.tasks
                daily = dRes
                if let sessionList = dRes.sessions {
                    for s in sessionList {
                        storeSessionInCache(s)
                    }
                }
                if let states = dRes.todoStates {
                    dailyTodoStates = states
                } else {
                    dailyTodoStates = [:]
                }
                for item in (dRes.tasks + tRes.tasks) {
                    if let ins = item.insights, ins.isMeaningful {
                        storeInsightsInCache(ins, for: item.id)
                    }
                }
                reconcileIslandStatesAfterRefresh(tasks: dRes.tasks.isEmpty ? tRes.tasks : dRes.tasks)
            } else {
                pendingSSERefresh = true
            }
            hasCheckedInitialData = true
            if !sseClient.isConnected {
                sseClient.start(baseURL: apiClient.baseURL, token: localPairingToken)
            }
            if let actRes = await activityCall {
                if (activity?.days ?? 0) <= actRes.days || actRes.days >= requestedActivityDays {
                    activity = actRes
                }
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
            if let poRes = await plaudOAuthCall {
                plaudOAuthStatus = poRes
            }
            if let vmRes = await voiceMemosCall {
                voiceMemosStatus = vmRes
            }
            if let fsRes = await feishuCall {
                feishuStatus = fsRes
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
                    if let obsEnabled = cfg.obsidianEnabled {
                        obsidianEnabled = obsEnabled
                    }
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

    private func reconcileIslandStatesAfterRefresh(tasks currentTasks: [TaskItem]) {
        // 1. Keep in-flight clip pipeline pill synchronized even if SSE dropped a packet
        if var activeClip = islandClipActivity, let tid = activeClip.taskId,
           let matched = currentTasks.first(where: { $0.id == tid }) {
            let statusLower = matched.status.lowercased()
            if !matched.title.isEmpty && matched.title != "未命名任务" {
                activeClip.title = matched.title
            }
            if statusLower == "done" || statusLower == "completed" {
                if !activeClip.isCompleted {
                    activeClip.phase = .completed(destination: primaryDestinationLabel)
                    islandClipActivity = activeClip
                    scheduleIslandClipAutoClear(activityId: activeClip.id, delaySeconds: 4.2)
                }
            } else if statusLower == "error" || statusLower == "failed" {
                if !activeClip.isFailed {
                    activeClip.phase = .failed(message: matched.cleanedError ?? "收录异常")
                    islandClipActivity = activeClip
                    scheduleIslandClipAutoClear(activityId: activeClip.id, delaySeconds: 4.5)
                }
            } else if matched.isProcessingActive {
                let stageText = Self.islandClipStageLabel(stage: matched.stage, fallbackLabel: matched.stageLabel)
                activeClip.phase = .processing(stageLabel: stageText, progressPct: matched.progressPct)
                islandClipActivity = activeClip
            }
        }

        // 2. Detect newly archived external-device segments (iPhone / Apple Watch / AI Passport Wi-Fi / Plaud)
        guard isSelectedDateToday else { return }
        let completedExternal = currentTasks.filter { item in
            let st = item.status.lowercased()
            guard st == "done" || st == "completed" else { return false }
            guard let raw = item.deviceType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !raw.isEmpty else {
                return false
            }
            return raw != "mac_mic" && raw != "mac-mic" && raw != "mac_drop" && raw != "mac_app" && raw != "mac" && raw != "macos"
        }

        if !hasSeededExternalTaskIds {
            knownExternalCompletedTaskIds = Set(completedExternal.map(\.id))
            hasSeededExternalTaskIds = true
            return
        }

        let newlyCompleted = completedExternal.filter { !knownExternalCompletedTaskIds.contains($0.id) }
        for item in newlyCompleted {
            knownExternalCompletedTaskIds.insert(item.id)
        }
        guard !newlyCompleted.isEmpty else { return }

        if let first = newlyCompleted.first {
            let raw = (first.deviceType ?? "").lowercased()
            let (devName, devIcon, transport): (String, String, String) = {
                if raw.contains("watch") {
                    return ("Apple Watch", "applewatch", "Wi-Fi")
                }
                if raw == "ios" || raw == "iphone" || raw.contains(".local") {
                    return ("iPhone", "iphone", "Wi-Fi")
                }
                if raw.contains("passport") || raw.contains("folotoy") || raw.contains("esp32") {
                    return ("AI Passport", "wave.3.right.circle.fill", "Wi-Fi")
                }
                if raw == "plaud" || raw == "watch_folder" {
                    return ("Plaud", "creditcard.fill", "自动同步")
                }
                if raw == "omi" {
                    return ("Omi", "dot.radiowaves.left.and.right", "蓝牙")
                }
                let badge = first.sourceBadge
                return (badge?.label ?? "外部设备", badge?.icon ?? "waveform.and.mic", "Wi-Fi")
            }()
            showIslandHardwareSync(
                deviceIcon: devIcon,
                deviceName: devName,
                transportLabel: transport,
                segmentCount: newlyCompleted.count,
                isSyncing: false
            )
        }
    }

    private var environmentCustomMirrorURL: String {
        let raw = updateManager.customFeedURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        let lower = raw.lowercased()
        // Never pass an OTA JSON/XML manifest feed URL as an archive mirror download URL.
        if lower.hasSuffix(".json") || lower.hasSuffix(".xml") {
            return ""
        }
        return raw
    }

    func refreshEnvironmentPreflight() async {
        await environmentPreflight.refreshAll(
            processManager: processManager,
            apiClient: apiClient,
            token: localPairingToken,
            customMirrorURL: environmentCustomMirrorURL
        )
    }

    func deployEnvironmentComponent(componentId: String, method: String = "auto") async {
        await environmentPreflight.deploy(
            componentId: componentId,
            method: method,
            processManager: processManager,
            apiClient: apiClient,
            token: localPairingToken,
            customMirrorURL: environmentCustomMirrorURL
        )
        if componentId == "microphone_permission" {
            audioRecorder.refreshInputDevices()
        }
        if processManager.runState.isRunning {
            sseClient.start(baseURL: apiClient.baseURL, token: localPairingToken)
            await refreshAll(loadConfig: true)
            await refreshDiagnostics(force: true)
        }
    }

    func deployAllMissingEnvironment(includeOptional: Bool = false) async {
        await environmentPreflight.deployAllMissing(
            includeOptional: includeOptional,
            processManager: processManager,
            apiClient: apiClient,
            token: localPairingToken,
            customMirrorURL: environmentCustomMirrorURL
        )
        audioRecorder.refreshInputDevices()
        if processManager.runState.isRunning {
            sseClient.start(baseURL: apiClient.baseURL, token: localPairingToken)
            await refreshAll(loadConfig: true)
            await refreshDiagnostics(force: true)
            if let mStatus = try? await apiClient.fetchModelStatus(token: localPairingToken) {
                modelStatus = mStatus
                if mStatus.downloading && modelPollingTask == nil {
                    startModelDownloadPolling()
                }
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
        let clipActivityId = UUID().uuidString
        let clipPreviewTitle = finalNote.isEmpty ? DetectedClipboardLink.compactDisplayURL(extracted.url) : finalNote
        islandClipClearTask?.cancel()
        islandClipActivity = IslandClipActivity(
            id: clipActivityId,
            taskId: nil,
            sourceApp: resolvedSourceApp,
            platformLabel: extracted.platform,
            title: clipPreviewTitle,
            phase: .submitting
        )
        defer { isSubmittingClip = false }

        do {
            let res = try await apiClient.submitClip(
                url: extracted.url,
                note: finalNote,
                sourceApp: resolvedSourceApp,
                rawShareText: extracted.hadSurroundingCopy ? extracted.rawText : nil,
                token: localPairingToken
            )
            if res.ok {
                clipboardMonitor.markConsumed(extracted.url)
                selectedDate = EchoTheme.todayString()
                selectedTab = .records
                if let newId = res.taskID, !newId.isEmpty {
                    selectedTaskId = newId
                    requestedSingleReadTaskId = newId
                    if var active = islandClipActivity, active.id == clipActivityId {
                        active.taskId = newId
                        active.phase = .processing(stageLabel: "抽音转写中…", progressPct: nil)
                        islandClipActivity = active
                    }
                } else if var active = islandClipActivity, active.id == clipActivityId {
                    active.phase = .completed(destination: primaryDestinationLabel)
                    islandClipActivity = active
                    scheduleIslandClipAutoClear(activityId: clipActivityId, delaySeconds: 3.8)
                }
                showBanner("已加入整理队列（\(extracted.platform)），正在实时提炼", isError: false)
                await refreshAll()
                if hasActiveProcessingTasks && !sseClient.isConnected {
                    startPollingLoop()
                }
                return true
            } else {
                let msg = ErrorMessageCleaner.clean(res.error) ?? "收藏未能提交，请稍后重试"
                if var active = islandClipActivity, active.id == clipActivityId {
                    active.phase = .failed(message: msg)
                    islandClipActivity = active
                    scheduleIslandClipAutoClear(activityId: clipActivityId, delaySeconds: 4.2)
                }
                showBanner(msg, isError: true)
                return false
            }
        } catch {
            if var active = islandClipActivity, active.id == clipActivityId {
                active.phase = .failed(message: ErrorMessageCleaner.clean(error.localizedDescription) ?? "提交失败")
                islandClipActivity = active
                scheduleIslandClipAutoClear(activityId: clipActivityId, delaySeconds: 4.2)
            }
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

    func playAndSeekAudio(for task: TaskItem, fraction: Double) {
        audioPlayer.playAndSeek(
            segmentId: task.id,
            audioPath: task.audioURL,
            seekFraction: fraction,
            apiClient: apiClient,
            token: localPairingToken
        )
    }

    @discardableResult
    func patchSettingsConfig(_ patch: ConfigPatchPayload, showToast: Bool = false) async -> Bool {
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
            if showToast {
                showBanner("配置已保存并生效", isError: false)
            }
            return true
        } catch {
            showBanner("保存配置失败：\(error.localizedDescription)", isError: true)
            return false
        }
    }

    func applyPairingTokenAndReconnect(_ token: String) async {
        localPairingToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        pairingAuthRequired = false
        await refreshAll(loadConfig: true)
        if !pairingAuthRequired {
            sseClient.start(baseURL: apiClient.baseURL, token: localPairingToken)
            showBanner("配对口令已生效，已重新连接本地服务", isError: false)
        } else {
            showBanner("口令校验仍未通过，请确认与服务端配置一致", isError: true)
        }
    }

    // MARK: - Built-in web page extraction (`clip.webview_request`)

    func hasOpenableVerification(for taskId: String) -> Bool {
        verificationRegistry.hasOpenableVerification(for: taskId)
    }

    /// Closes any pending confirmation for a task and clears its window (task ended/retried/deleted).
    private func closeVerification(for taskId: String) {
        guard let requestId = verificationRegistry.clearTask(taskId) else { return }
        if let controller = verifyWindowControllers.removeValue(forKey: requestId) {
            controller.closeSilently()
        }
    }

    /// Same as above but only when the callback still belongs to the active request id.
    private func closeVerification(taskId: String, requestId: String) {
        guard verificationRegistry.clear(taskId: taskId, requestId: requestId) != nil else { return }
        if let controller = verifyWindowControllers.removeValue(forKey: requestId) {
            controller.closeSilently()
        }
    }

    /// Sends one ack phase; returns false only when the backend no longer knows the request (404).
    private func sendWebViewAck(_ request: WebViewExtractRequest, phase: String) async -> Bool {
        do {
            try await apiClient.ackWebViewRequest(
                taskId: request.taskId,
                requestId: request.requestId,
                phase: phase,
                token: localPairingToken
            )
            return true
        } catch {
            return WebViewAckPolicy.shouldContinue(after: error)
        }
    }

    func handleWebViewRequest(_ request: WebViewExtractRequest) {
        // SSE replays after reconnects; handle each request once.
        guard !handledWebViewRequestIds.contains(request.requestId) else { return }
        handledWebViewRequestIds.append(request.requestId)
        if handledWebViewRequestIds.count > 64 {
            handledWebViewRequestIds.removeFirst(handledWebViewRequestIds.count - 64)
        }

        // A new request id for the same task supersedes any pending confirmation/window.
        if verificationRegistry.activeRequestId(for: request.taskId) != request.requestId
            || verificationRegistry.pending(for: request.taskId)?.request.requestId != request.requestId {
            closeVerification(for: request.taskId)
        }

        Task { [weak self] in
            guard let self else { return }
            // P1-2: ack queued first; a 404 stale replay is silently discarded before extraction starts.
            let queuedOK = await self.sendWebViewAck(request, phase: "queued")
            if !queuedOK { return }
            if !request.isSilent {
                await self.requestHumanConfirmation(for: request, reportToBackend: true)
                return
            }
            let outcome = await self.webExtractor.extractSilently(request: request) { [weak self] in
                guard let self else { return false }
                // Send running right before the hidden page starts; 404 also discards silently.
                return await self.sendWebViewAck(request, phase: "running")
            }
            switch outcome {
            case .ok(let payload):
                await self.sendWebViewResult(
                    taskId: request.taskId,
                    payload: payload.resultPayload(requestId: request.requestId)
                )
            case .needsHuman:
                await self.requestHumanConfirmation(for: request, reportToBackend: true)
            case .failed(let code):
                await self.sendWebViewResult(
                    taskId: request.taskId,
                    payload: WebViewExtractResultPayload(
                        requestId: request.requestId,
                        status: .failed,
                        errorCode: code
                    )
                )
            case .discarded:
                return
            }
        }
    }

    private func requestHumanConfirmation(for request: WebViewExtractRequest, reportToBackend: Bool) async {
        let previousRequestId = verificationRegistry.begin(for: request, now: Date())
        if let previousRequestId, previousRequestId != request.requestId {
            if let controller = verifyWindowControllers.removeValue(forKey: previousRequestId) {
                controller.closeSilently()
            }
        }
        if reportToBackend {
            await sendWebViewResult(
                taskId: request.taskId,
                payload: WebViewExtractResultPayload(requestId: request.requestId, status: .needsHuman)
            )
        }
        scheduleSSERefresh(delayMs: 200)
        // Only open on its own while the user is already in Echooooo; otherwise the card shows a button.
        if NSApplication.shared.isActive {
            presentVerifyWindow(for: request.taskId, activate: false)
        }
    }

    private func sendWebViewResult(taskId: String, payload: WebViewExtractResultPayload) async {
        do {
            try await apiClient.submitWebViewResult(taskId: taskId, payload: payload, token: localPairingToken)
        } catch {
            if case APIError.httpError(let statusCode, _) = error, statusCode == 404 {
                // 任务已结束或确认超时：静默关闭对应窗口，不弹出红色错误横幅。
                closeVerification(taskId: taskId, requestId: payload.requestId)
                return
            }
            if payload.status != .needsHuman {
                showBanner("网页内容暂时未能送达，可稍后重试", isError: true)
            }
        }
    }

    /// Opens the confirmation window, or restarts the clip when the earlier request is gone.
    func openClipVerifyWindow(for taskId: String) {
        if hasOpenableVerification(for: taskId) {
            presentVerifyWindow(for: taskId, activate: true)
        } else {
            closeVerification(for: taskId)
            Task { [weak self] in
                await self?.retranscribeSegment(taskId)
            }
        }
    }

    private func presentVerifyWindow(for taskId: String, activate: Bool) {
        guard let pending = verificationRegistry.pending(for: taskId), !pending.isExpired else { return }
        let request = pending.request
        let requestId = request.requestId
        if let existing = verifyWindowControllers[requestId] {
            existing.show(activate: activate)
            return
        }
        let controller = ClipVerifyWindowController(request: request) { [weak self] outcome in
            guard let self else { return }
            self.verifyWindowControllers.removeValue(forKey: requestId)
            let wasActive = self.verificationRegistry.clear(taskId: taskId, requestId: requestId) != nil
            guard wasActive else { return }
            Task { [weak self] in
                guard let self else { return }
                switch outcome {
                case .verified(let payload):
                    await self.sendWebViewResult(
                        taskId: taskId,
                        payload: payload.resultPayload(requestId: requestId)
                    )
                case .cancelled:
                    await self.sendWebViewResult(
                        taskId: taskId,
                        payload: WebViewExtractResultPayload(requestId: requestId, status: .cancelled)
                    )
                }
                self.scheduleSSERefresh(delayMs: 250)
            }
        }
        verifyWindowControllers[requestId] = controller
        controller.show(activate: activate)
    }

    /// Clears everything the built-in web session remembered (settings "重置会话").
    func resetClipWebSession() async {
        for controller in Array(verifyWindowControllers.values) {
            controller.closeProgrammatically()
        }
        verifyWindowControllers.removeAll()
        verificationRegistry.clearAll()
        await webExtractor.resetSession()
    }

    func retranscribeSegment(_ segmentId: String, engine: String? = nil) async {
        guard !retranscribingIds.contains(segmentId) else { return }
        closeVerification(for: segmentId)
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

    func retranscribeFailedInSession(_ group: SessionGroup) async {
        guard !retranscribingSessionIds.contains(group.id) else { return }
        let failedTasks = group.retryableErrorTasks
        guard !failedTasks.isEmpty else {
            showBanner("当前场次没有可重试的失败切片", isError: false)
            return
        }

        retranscribingSessionIds.insert(group.id)
        defer { retranscribingSessionIds.remove(group.id) }

        var succeeded = 0
        var stillFailed = 0
        for item in failedTasks {
            guard !retranscribingIds.contains(item.id) else { continue }
            closeVerification(for: item.id)
            retranscribingIds.insert(item.id)
            defer { retranscribingIds.remove(item.id) }
            do {
                let updated = try await apiClient.retranscribeSegment(
                    segmentId: item.id,
                    engine: nil,
                    token: localPairingToken
                )
                replaceTaskInMemory(updated)
                if updated.isError {
                    stillFailed += 1
                } else {
                    succeeded += 1
                }
            } catch {
                stillFailed += 1
            }
        }

        if stillFailed == 0 {
            showBanner("已重新转写全部 \(succeeded) 个失败切片", isError: false)
        } else if succeeded > 0 {
            showBanner("批量重试完成：成功 \(succeeded) 片，仍有 \(stillFailed) 片失败", isError: true)
        } else {
            showBanner("批量重试失败（共 \(stillFailed) 片），请检查本地 ASR 环境或日志", isError: true)
        }
        await refreshAll()
    }

    func deleteSegment(_ segmentId: String) async {
        guard !deletingIds.contains(segmentId) else { return }
        closeVerification(for: segmentId)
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
        autoPolishAfterTranscribe: Bool? = nil,
        sessionGapMinutes: Int? = nil,
        glossaryEnabled: Bool? = nil,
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
        if let autoPolishAfterTranscribe {
            config.autoPolishAfterTranscribe = autoPolishAfterTranscribe
        }
        if let sessionGapMinutes {
            config.sessionGapMinutes = sessionGapMinutes
        }
        if let glossaryEnabled {
            config.glossaryEnabled = glossaryEnabled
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
            autoPolishAfterTranscribe: autoPolishAfterTranscribe,
            sessionGapMinutes: sessionGapMinutes,
            glossaryEnabled: glossaryEnabled,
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
            if ProcessInfo.processInfo.environment["ECHOBEAN_OFFLINE_UI_TEST"] == "1" {
                return true
            }
            showBanner("保存配置失败：\(error.localizedDescription)", isError: true)
            return false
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
        bonjourMonitor.startIfNeeded()
        passportBLE.startIfAuthorizedOrPaired()

        async let healthCall = try? apiClient.fetchHealth(token: localPairingToken)
        async let devicesCall = apiClient.fetchDevices(token: localPairingToken)
        async let watchCall = apiClient.fetchWatchFolderStatus(token: localPairingToken)
        async let eventsCall = try? apiClient.fetchHardwareEvents(limit: 30, token: localPairingToken)
        async let plaudOAuthCall = try? apiClient.fetchPlaudOAuthStatus(token: localPairingToken)
        async let voiceMemosCall = try? apiClient.fetchVoiceMemosStatus(token: localPairingToken)
        await hardwareDiscovery.refreshAllNow()
        if let po = await plaudOAuthCall {
            plaudOAuthStatus = po
        }
        if let vm = await voiceMemosCall {
            voiceMemosStatus = vm
        }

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

        let deviceLabel = device.displayName.contains("Passport") ? "AI Passport" : device.displayName
        showIslandHardwareSync(
            deviceIcon: "wave.3.right.circle.fill",
            deviceName: deviceLabel,
            transportLabel: "USB",
            segmentCount: 1,
            isSyncing: true
        )

        var syncedCount = 0
        defer {
            if syncedCount == 0 && islandHardwareToast?.isSyncing == true {
                dismissIslandHardwareToast()
            }
        }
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
                    if let tid = res.taskId, !tid.isEmpty {
                        knownExternalCompletedTaskIds.insert(tid)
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
            showIslandHardwareSync(
                deviceIcon: "wave.3.right.circle.fill",
                deviceName: deviceLabel,
                transportLabel: "USB",
                segmentCount: syncedCount,
                isSyncing: false
            )
            showBanner("已通过 USB 同步并清理 \(syncedCount) 段离线录音，正在转写…", isError: false)
            await refreshAll()
            await refreshHardwareEcosystem()
        } else if islandHardwareToast?.isSyncing == true {
            dismissIslandHardwareToast()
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
            firmwareVersion: telemetry.firmwareVersion ?? "1.6.1",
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
            ? (passportBLE.telemetry?.firmwareVersion ?? "1.6.1")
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
                if let tid = res.taskId, !tid.isEmpty {
                    knownExternalCompletedTaskIds.insert(tid)
                }
                showIslandHardwareSync(
                    deviceIcon: "wave.3.right.circle.fill",
                    deviceName: "AI Passport",
                    transportLabel: "蓝牙",
                    segmentCount: 1,
                    isSyncing: false
                )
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
        let deviceName = volume.volumeName.lowercased().contains("plaud") ? "Plaud" : volume.volumeName
        let icon = volume.volumeName.lowercased().contains("plaud") ? "creditcard.fill" : "externaldrive.fill"
        showIslandHardwareSync(
            deviceIcon: icon,
            deviceName: deviceName,
            transportLabel: "USB",
            segmentCount: volume.audioFileURLs.count,
            isSyncing: true
        )
        let result = await uploadDroppedAudioFiles(volume.audioFileURLs)
        let succeededTotal = result.imported + result.duplicates
        if succeededTotal > 0 {
            showIslandHardwareSync(
                deviceIcon: icon,
                deviceName: deviceName,
                transportLabel: "USB",
                segmentCount: succeededTotal,
                isSyncing: false
            )
        } else if islandHardwareToast?.isSyncing == true {
            dismissIslandHardwareToast()
        }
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
                if res.ingestedCount > 0 {
                    let folders = watchFolderStatus?.folders ?? config.watchFolders ?? []
                    let isPlaud = folders.contains { $0.lowercased().contains("plaud") }
                    showIslandHardwareSync(
                        deviceIcon: isPlaud ? "creditcard.fill" : "folder.badge.gearshape",
                        deviceName: isPlaud ? "Plaud" : "自动目录",
                        transportLabel: "目录同步",
                        segmentCount: res.ingestedCount,
                        isSyncing: false
                    )
                }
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

    // MARK: - Plaud OAuth & Cloud Sync

    func refreshPlaudOAuthStatus() async {
        if let res = try? await apiClient.fetchPlaudOAuthStatus(token: localPairingToken) {
            plaudOAuthStatus = res
        }
    }

    func startPlaudOAuthLogin() async {
        plaudOAuthPollTask?.cancel()
        plaudOAuthPollTask = nil
        isStartingPlaudOAuth = true
        do {
            let startRes = try await apiClient.startPlaudOAuth(openBrowser: true, token: localPairingToken)
            await refreshPlaudOAuthStatus()
            if !startRes.authUrl.isEmpty {
                showBanner("已在浏览器打开 Plaud 官方授权页，完成确认后将自动接通", isError: false)
            }
            let pollTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.isStartingPlaudOAuth = false
                    self.plaudOAuthPollTask = nil
                }
                for _ in 0..<60 {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { return }
                    await self.refreshPlaudOAuthStatus()
                    if self.plaudOAuthStatus?.connected == true {
                        self.showBanner("Plaud 官方账号已连接：\(self.plaudOAuthStatus?.userLabel ?? "")", isError: false)
                        await self.loadPlaudRecordings()
                        return
                    }
                    let flow = self.plaudOAuthStatus?.flowStatus ?? ""
                    if flow == "error" {
                        let msg = self.plaudOAuthStatus?.flowError ?? "授权未完成"
                        self.showBanner(msg, isError: true)
                        return
                    }
                    if flow != "awaiting_browser" && flow != "exchanging" {
                        return
                    }
                }
            }
            plaudOAuthPollTask = pollTask
            await pollTask.value
        } catch {
            isStartingPlaudOAuth = false
            showBanner("启动 Plaud 官方授权失败：\(error.localizedDescription)", isError: true)
        }
    }

    func disconnectPlaudOAuth() async {
        plaudOAuthPollTask?.cancel()
        plaudOAuthPollTask = nil
        isStartingPlaudOAuth = false
        do {
            _ = try await apiClient.disconnectPlaudOAuth(token: localPairingToken)
            plaudRecordings = []
            await refreshPlaudOAuthStatus()
            showBanner("已断开 Plaud 官方账号连接", isError: false)
        } catch {
            showBanner("断开 Plaud 失败：\(error.localizedDescription)", isError: true)
        }
    }

    func loadPlaudRecordings(limit: Int = 25) async {
        isLoadingPlaudRecordings = true
        defer { isLoadingPlaudRecordings = false }
        do {
            let res = try await apiClient.fetchPlaudRecordings(limit: limit, token: localPairingToken)
            plaudRecordings = res.items
        } catch {
            showBanner("拉取 Plaud 录音列表失败：\(error.localizedDescription)", isError: true)
        }
    }

    func syncPlaudRecordings(fileIds: [String] = [], limit: Int = 10) async {
        isSyncingPlaud = true
        defer { isSyncingPlaud = false }
        do {
            let res = try await apiClient.syncPlaudRecordings(fileIds: fileIds, limit: limit, token: localPairingToken)
            if res.ingestedCount > 0 {
                showBanner("已同步 \(res.ingestedCount) 条 Plaud 录音并开始本地处理", isError: false)
                await refreshAll()
                await loadPlaudRecordings()
            } else if res.skippedCount > 0 {
                showBanner("所选 Plaud 录音均已在工作台里（跳过 \(res.skippedCount) 条）", isError: false)
            } else {
                showBanner("暂无新的 Plaud 录音需要导入", isError: false)
            }
        } catch {
            showBanner("同步 Plaud 录音失败：\(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Apple Voice Memos (iPhone / Watch Zero-App-Store Pipeline)

    func refreshVoiceMemosStatusAndList() async {
        isLoadingVoiceMemos = true
        defer { isLoadingVoiceMemos = false }
        async let st = try? apiClient.fetchVoiceMemosStatus(token: localPairingToken)
        async let ls = try? apiClient.fetchVoiceMemosList(limit: 40, sinceEpoch: 0, includeTranscripts: false, token: localPairingToken)
        if let s = await st { voiceMemosStatus = s }
        if let l = await ls { voiceMemosList = l.items }
    }

    func updateVoiceMemosSettings(
        enabled: Bool? = nil,
        preferAppleTranscript: Bool? = nil,
        sinceEpoch: Double? = nil,
        pollSec: Int? = nil
    ) async {
        isUpdatingVoiceMemos = true
        defer { isUpdatingVoiceMemos = false }
        var patch = ConfigPatchPayload()
        patch.voiceMemosEnabled = enabled
        patch.voiceMemosPreferAppleTranscript = preferAppleTranscript
        patch.voiceMemosSinceTs = sinceEpoch
        patch.voiceMemosPollSec = pollSec
        do {
            let saved = try await apiClient.patchConfig(patch, token: localPairingToken)
            config = saved
            await refreshVoiceMemosStatusAndList()
        } catch {
            showBanner("更新语音备忘录设置失败：\(error.localizedDescription)", isError: true)
        }
    }

    func syncVoiceMemos(uniqueIds: [String] = [], limit: Int = 15) async {
        isSyncingVoiceMemos = true
        defer { isSyncingVoiceMemos = false }
        do {
            let res = try await apiClient.syncVoiceMemos(uniqueIds: uniqueIds, limit: limit, token: localPairingToken)
            if !res.ok {
                showBanner(res.error.isEmpty ? "同步语音备忘录失败" : res.error, isError: true)
                return
            }
            if res.ingestedCount > 0 {
                showBanner("已导入 \(res.ingestedCount) 条 Apple 语音备忘录（免传直享内置转写）", isError: false)
                await refreshAll()
                await refreshVoiceMemosStatusAndList()
            } else {
                showBanner("所选语音备忘录均已导入工作台", isError: false)
            }
        } catch {
            showBanner("导入语音备忘录失败：\(error.localizedDescription)", isError: true)
        }
    }

    func enableICloudShortcutInboxWatcher() async {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let inboxURL = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Echooooo Inbox")
        do {
            try FileManager.default.createDirectory(at: inboxURL, withIntermediateDirectories: true)
            await addWatchFolder(inboxURL.path, forceEnable: true)
            showBanner("已创建并监听 iCloud「Echooooo Inbox」目录", isError: false)
        } catch {
            showBanner("无法创建 iCloud 目录，请确认 Mac 已登录 iCloud Drive", isError: true)
        }
    }

    func openVoiceMemosInboxShortcutFile() {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("shortcuts/Echooooo_VoiceMemo_Inbox.shortcut"))
            candidates.append(resURL.appendingPathComponent("Echooooo_VoiceMemo_Inbox.shortcut"))
        }
        candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("shortcuts/Echooooo_VoiceMemo_Inbox.shortcut"))
        let cwd = FileManager.default.currentDirectoryPath
        if !BackendProcessManager.isProtectedUserFolder(cwd) {
            candidates.append(URL(fileURLWithPath: cwd).appendingPathComponent("shortcuts/Echooooo_VoiceMemo_Inbox.shortcut"))
        }
        if let found = candidates.first(where: { fm.fileExists(atPath: $0.path) }) {
            NSWorkspace.shared.open(found)
        } else if let homeInbox = URL(string: "shortcuts://create-shortcut") {
            NSWorkspace.shared.open(homeInbox)
        }
    }

    // MARK: - Feishu / Lark Ecosystem

    func refreshFeishuStatus(verifyLarkCLI: Bool = true) async {
        if let res = try? await apiClient.fetchFeishuStatus(verifyLarkCLI: verifyLarkCLI, token: localPairingToken) {
            feishuStatus = res
        }
    }

    func testFeishuWebhookConnection(webhookURL: String, secret: String) async {
        isTestingFeishu = true
        defer { isTestingFeishu = false }
        do {
            _ = try await apiClient.testFeishuWebhook(
                webhookURL: webhookURL.trimmingCharacters(in: .whitespacesAndNewlines),
                secret: secret.trimmingCharacters(in: .whitespacesAndNewlines),
                token: localPairingToken
            )
            lastFeishuActionMessage = "已发送测试卡片到飞书群"
            showBanner("飞书机器人测试消息发送成功", isError: false)
        } catch {
            lastFeishuActionMessage = error.localizedDescription
            showBanner("飞书测试失败：\(error.localizedDescription)", isError: true)
        }
    }

    func pushDailySummaryToFeishu(date: String? = nil) async {
        isPushingFeishu = true
        defer { isPushingFeishu = false }
        do {
            let res = try await apiClient.pushDailyToFeishu(date: date ?? selectedDate, token: localPairingToken)
            let count = res.taskCount ?? 0
            lastFeishuActionMessage = "已推送 \(res.date ?? selectedDate) 简报（\(count) 条）"
            showBanner("已将今日简报推送至飞书群", isError: false)
        } catch {
            lastFeishuActionMessage = error.localizedDescription
            showBanner("推送飞书失败：\(error.localizedDescription)", isError: true)
        }
    }

    func loadFeishuMinutes(query: String = "") async {
        do {
            let res = try await apiClient.fetchFeishuMinutes(query: query, count: 12, token: localPairingToken)
            feishuMinutes = res.items
        } catch {
            showBanner("获取飞书妙记列表失败：\(error.localizedDescription)", isError: true)
        }
    }

    func syncFeishuMinute(urlOrToken: String) async {
        let clean = urlOrToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        isSyncingFeishuMinute = true
        defer { isSyncingFeishuMinute = false }
        do {
            let res = try await apiClient.syncFeishuMinute(urlOrToken: clean, token: localPairingToken)
            if res.duplicate == true {
                showBanner("该飞书妙记已存在于工作台", isError: false)
            } else {
                showBanner("已导入飞书妙记并生成要点闪卡", isError: false)
                await refreshAll()
                await loadFeishuMinutes()
            }
        } catch {
            showBanner("导入飞书妙记失败：\(error.localizedDescription)", isError: true)
        }
    }

    func exportDailyToFeishuDoc() async {
        isExportingFeishuDoc = true
        defer { isExportingFeishuDoc = false }
        do {
            let res = try await apiClient.exportDailyToFeishuDoc(date: selectedDate, token: localPairingToken)
            if let docUrl = res.url, let u = URL(string: docUrl) {
                lastFeishuActionMessage = "已生成飞书文档：《\(res.title ?? selectedDate)》"
                NSWorkspace.shared.open(u)
            }
            showBanner("已导出为飞书云文档", isError: false)
        } catch {
            lastFeishuActionMessage = error.localizedDescription
            showBanner("导出飞书云文档失败：\(error.localizedDescription)", isError: true)
        }
    }

    func exportDailyToFeishuBitable() async {
        isExportingFeishuBitable = true
        defer { isExportingFeishuBitable = false }
        do {
            let _ = try await apiClient.exportDailyToFeishuBitable(date: selectedDate, token: localPairingToken)
            lastFeishuActionMessage = "已追加今日记录至飞书多维表格"
            showBanner("已写入飞书多维表格", isError: false)
        } catch {
            lastFeishuActionMessage = error.localizedDescription
            showBanner("写入多维表格失败：\(error.localizedDescription)", isError: true)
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

    @discardableResult
    func uploadDroppedAudioFiles(_ urls: [URL]) async -> (imported: Int, duplicates: Int, failed: Int) {
        let validURLs = urls.filter { url in
            url.isFileURL && EchoTheme.supportedAudioExtensions.contains(url.pathExtension.lowercased())
        }
        guard !validURLs.isEmpty else {
            showBanner("请拖入支持的音频文件（m4a、mp3、wav、opus、ogg、aac、flac）", isError: true)
            return (0, 0, 0)
        }

        isUploadingAudioFile = true
        defer {
            isUploadingAudioFile = false
            uploadingFileName = nil
            uploadingFileProgressText = nil
        }

        var importedCount = 0
        var duplicateCount = 0
        var failedCount = 0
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
                    failedCount += 1
                    lastError = ErrorMessageCleaner.clean(res.error) ?? "后端暂未接收该音频文件"
                }
            } catch {
                failedCount += 1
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
        return (importedCount, duplicateCount, failedCount)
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
        clipboardMonitor.ignoreCurrentClipboardChange()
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

    // MARK: - Sessions, Polishing, Glossary & Grouped Search

    var pendingGlossaryCount: Int {
        glossaryTerms.filter { !$0.approved }.count
    }

    func replaceTaskInMemory(_ updated: TaskItem) {
        if let idx = tasks.firstIndex(where: { $0.id == updated.id }) {
            tasks[idx] = updated
        }
        if let dIdx = daily?.tasks.firstIndex(where: { $0.id == updated.id }) {
            daily?.tasks[dIdx] = updated
        }
    }

    func playSessionQueue(group: SessionGroup, startingAt taskId: String? = nil) {
        let playable = group.tasks.filter { $0.hasAudio }
        guard !playable.isEmpty else {
            showBanner("该场次暂无可播放音频", isError: false)
            return
        }
        audioPlayer.playQueue(
            items: playable.map { ($0.id, $0.audioURL) },
            startingAt: taskId,
            sessionId: group.id,
            apiClient: apiClient,
            token: localPairingToken
        )
    }

    func summarizeSession(_ sessionId: String, force: Bool = false) async {
        guard !summarizingSessionIds.contains(sessionId) else { return }
        summarizingSessionIds.insert(sessionId)
        defer { summarizingSessionIds.remove(sessionId) }
        do {
            let res = try await apiClient.summarizeSession(
                sessionId: sessionId,
                force: force,
                date: selectedDate,
                token: localPairingToken
            )
            if let rec = res.session {
                storeSessionInCache(rec)
                showBanner(rec.usedLLM ? "已生成本场 AI 纪要与章节" : "已生成离线章节大纲", isError: false)
            }
            if let learned = res.learnedTerms, !learned.isEmpty {
                await loadGlossary()
            }
        } catch {
            showBanner("生成本场纪要失败：\(error.localizedDescription)", isError: true)
        }
    }

    func polishSession(_ sessionId: String, force: Bool = false) async {
        guard !polishingSessionIds.contains(sessionId) else { return }
        polishingSessionIds.insert(sessionId)
        defer { polishingSessionIds.remove(sessionId) }
        do {
            let res = try await apiClient.polishSession(
                sessionId: sessionId,
                force: force,
                date: selectedDate,
                token: localPairingToken
            )
            for t in res.tasks {
                replaceTaskInMemory(t)
            }
            let termHint = res.learnedTerms.isEmpty ? "" : "，新发现 \(res.learnedTerms.count) 个候选词条"
            if res.usedLLM {
                showBanner("已用 AI 完善 \(res.polishedCount) 个切片\(termHint)", isError: false)
            } else {
                showBanner("已应用词库与基础整理（\(res.polishedCount) 片，未配置 LLM）", isError: false)
            }
            preferPolishedTranscript = true
            await loadGlossary()
        } catch {
            showBanner("AI 完善本场失败：\(error.localizedDescription)", isError: true)
        }
    }

    func polishSegment(_ segmentId: String) async {
        guard !polishingSegmentIds.contains(segmentId) else { return }
        polishingSegmentIds.insert(segmentId)
        defer { polishingSegmentIds.remove(segmentId) }
        do {
            let res = try await apiClient.polishSegment(segmentId: segmentId, token: localPairingToken)
            replaceTaskInMemory(res.task)
            let termHint = res.learnedTerms.isEmpty ? "" : "，发现 \(res.learnedTerms.count) 个候选词条"
            showBanner(res.usedLLM ? "已用 AI 完善该片段\(termHint)" : "已应用词库整理该片段", isError: false)
            preferPolishedTranscript = true
            if !res.learnedTerms.isEmpty {
                await loadGlossary()
            }
        } catch {
            showBanner("完善片段失败：\(error.localizedDescription)", isError: true)
        }
    }

    func renameSession(_ sessionId: String, title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            if let rec = try await apiClient.updateSession(
                sessionId: sessionId,
                title: trimmed,
                dateStr: selectedDate,
                token: localPairingToken
            ) {
                storeSessionInCache(rec)
            }
        } catch {
            showBanner("重命名失败：\(error.localizedDescription)", isError: true)
        }
    }

    func toggleSessionTodo(_ sessionId: String, todoText: String, done: Bool) async {
        let genKey = "\(sessionId)|\(todoText)"
        let nextGen = (sessionTodoMutationGen[genKey] ?? 0) &+ 1
        sessionTodoMutationGen[genKey] = nextGen
        let previousValue = sessionsById[sessionId]?.todoStates[todoText]

        var states = sessionsById[sessionId]?.todoStates ?? [:]
        states[todoText] = done
        sessionsById[sessionId]?.todoStates = states
        do {
            if let rec = try await apiClient.updateSession(
                sessionId: sessionId,
                todoStates: [todoText: done],
                dateStr: selectedDate,
                token: localPairingToken
            ) {
                guard sessionTodoMutationGen[genKey] == nextGen else { return }
                storeSessionInCache(rec)
            }
        } catch {
            guard sessionTodoMutationGen[genKey] == nextGen else { return }
            if let prev = previousValue {
                sessionsById[sessionId]?.todoStates[todoText] = prev
            } else {
                sessionsById[sessionId]?.todoStates.removeValue(forKey: todoText)
            }
            showBanner("更新待办状态失败：\(error.localizedDescription)", isError: true)
        }
    }

    func splitSession(_ sessionId: String, atTaskId taskId: String) async {
        do {
            let res = try await apiClient.splitSession(
                sessionId: sessionId,
                splitTaskId: taskId,
                date: selectedDate,
                token: localPairingToken
            )
            sessionsById.removeValue(forKey: sessionId)
            showBanner("已拆分为 2 个场次（\(res.firstCount) 片 / \(res.secondCount) 片）", isError: false)
            await refreshAll()
        } catch {
            showBanner("拆分场次失败：\(error.localizedDescription)", isError: true)
        }
    }

    func mergeSessions(_ sessionIds: [String], title: String = "") async {
        do {
            let res = try await apiClient.mergeSessions(
                sessionIds: sessionIds,
                title: title,
                date: selectedDate,
                token: localPairingToken
            )
            for sid in sessionIds { sessionsById.removeValue(forKey: sid) }
            showBanner("已合并为 1 个场次（共 \(res.mergedCount) 片）", isError: false)
            await refreshAll()
        } catch {
            showBanner("合并场次失败：\(error.localizedDescription)", isError: true)
        }
    }

    @discardableResult
    func saveEditedTranscript(
        segmentId: String,
        polishedText: String,
        learnAlias: String? = nil,
        learnCanonical: String? = nil
    ) async -> Bool {
        do {
            let res = try await apiClient.patchSegmentTranscript(
                segmentId: segmentId,
                polishedTranscript: polishedText,
                learnAlias: learnAlias,
                learnCanonical: learnCanonical,
                token: localPairingToken
            )
            replaceTaskInMemory(res.task)
            if let term = res.learnedTerm {
                showBanner("已保存修订，并记住词条「\(term.canonical)」", isError: false)
                await loadGlossary()
            } else {
                showBanner("已保存修订文本", isError: false)
            }
            return true
        } catch {
            showBanner("保存修订失败：\(error.localizedDescription)", isError: true)
            return false
        }
    }

    func loadGlossary() async {
        isLoadingGlossary = true
        defer { isLoadingGlossary = false }
        if let res = try? await apiClient.fetchGlossary(approvedOnly: false, includePending: true, token: localPairingToken) {
            glossaryTerms = res.terms
        }
    }

    func addGlossaryTerm(canonical: String, aliases: [String], category: String = "", note: String = "") async {
        let clean = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        do {
            _ = try await apiClient.createGlossaryTerm(
                canonical: clean,
                aliases: aliases,
                category: category,
                note: note,
                approved: true,
                token: localPairingToken
            )
            await loadGlossary()
            showBanner("已加入个人词库：\(clean)", isError: false)
        } catch {
            showBanner("添加词条失败：\(error.localizedDescription)", isError: true)
        }
    }

    func approveGlossaryTerm(_ term: GlossaryTerm) async {
        do {
            _ = try await apiClient.updateGlossaryTerm(termId: term.id, approved: true, token: localPairingToken)
            await loadGlossary()
            showBanner("已采纳词条：\(term.canonical)", isError: false)
        } catch {
            showBanner("采纳词条失败：\(error.localizedDescription)", isError: true)
        }
    }

    func deleteGlossaryTerm(_ termId: String) async {
        do {
            try await apiClient.deleteGlossaryTerm(termId: termId, token: localPairingToken)
            glossaryTerms.removeAll { $0.id == termId }
        } catch {
            showBanner("删除词条失败：\(error.localizedDescription)", isError: true)
        }
    }

    func searchGrouped(query: String, scope: String = "day", sessionId: String? = nil) async {
        groupedSearchGeneration &+= 1
        let gen = groupedSearchGeneration
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            groupedSearchResponse = nil
            isSearchingGrouped = false
            return
        }
        isSearchingGrouped = true
        defer {
            if groupedSearchGeneration == gen {
                isSearchingGrouped = false
            }
        }
        do {
            let response = try await apiClient.searchGrouped(
                query: trimmed,
                scope: scope,
                date: selectedDate,
                sessionId: sessionId,
                token: localPairingToken
            )
            guard groupedSearchGeneration == gen, !Task.isCancelled else { return }
            groupedSearchResponse = response
        } catch {
            guard groupedSearchGeneration == gen else { return }
            groupedSearchResponse = nil
        }
    }
}
