import AppKit
import Foundation
import SwiftUI

enum MainTab: String, CaseIterable, Identifiable {
    case connect = "总览与配对"
    case tasks = "实时任务流"
    case digest = "今日全文与总结"
    case sync = "知识库与同步"
    case setup = "iPhone 装机与配置"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .connect: return "qrcode"
        case .tasks: return "waveform.badge.mic"
        case .digest: return "doc.text.magnifyingglass"
        case .sync: return "externaldrive.connected.to.line.below"
        case .setup: return "iphone.and.arrow.forward"
        }
    }

    var subtitle: String {
        switch self {
        case .connect: return "状态监控 & 扫码配对"
        case .tasks: return "语音切片 & 视频收录"
        case .digest: return "完整转录 & AI 总结"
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
    @Published var selectedTab: MainTab = .connect
    @Published var selectedDate: String = EchoTheme.todayString()
    @Published var livePollingEnabled: Bool = true

    @Published var health: HealthResponse?
    @Published var tasks: [TaskItem] = []
    @Published var daily: DailyResponse?
    @Published var config: BackendConfig = .default

    @Published var lastSummarizeInfo: SummarizeResponse?
    @Published var lastExportInfo: NotebookLMExportResponse?

    @Published var isLoadingRefresh: Bool = false
    @Published var isSummarizing: Bool = false
    @Published var isExportingNotebookLM: Bool = false
    @Published var isSavingConfig: Bool = false
    @Published var isSubmittingClip: Bool = false

    @Published var banner: BannerNotice?
    @Published var localPairingToken: String {
        didSet {
            UserDefaults.standard.set(localPairingToken, forKey: "echobean.localPairingToken")
        }
    }

    let processManager: BackendProcessManager
    let bonjourMonitor: BonjourMonitor
    let apiClient: EchoBeanAPIClient

    private var pollingTask: Task<Void, Never>?
    private var bannerClearTask: Task<Void, Never>?
    private var hasLoadedInitialConfig = false

    init() {
        let pm = BackendProcessManager()
        self.processManager = pm
        self.bonjourMonitor = BonjourMonitor()
        self.apiClient = EchoBeanAPIClient(port: pm.port)
        self.localPairingToken = UserDefaults.standard.string(forKey: "echobean.localPairingToken") ?? ""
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

            let (tRes, dRes) = try await (tasksCall, dailyCall)
            tasks = tRes.tasks
            daily = dRes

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
            showBanner("请输入视频或网页链接", isError: true)
            return false
        }
        isSubmittingClip = true
        defer { isSubmittingClip = false }

        do {
            let res = try await apiClient.submitClip(url: trimmed, note: note, token: localPairingToken)
            if res.ok {
                showBanner("已加入转录队列：\(trimmed)", isError: false)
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

    func summarizeToday() async {
        isSummarizing = true
        defer { isSummarizing = false }
        do {
            let res = try await apiClient.summarize(date: selectedDate, token: localPairingToken)
            lastSummarizeInfo = res
            await refreshAll()
            let engineLabel = res.usedLLM ? res.llmBackend : "离线结构化总结"
            showBanner("总结完成（\(engineLabel)），已同步写入知识库", isError: false)
        } catch {
            showBanner("总结失败：\(error.localizedDescription)", isError: true)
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

    func saveConfig(_ updated: BackendConfig, newAPIKey: String?) async {
        isSavingConfig = true
        defer { isSavingConfig = false }

        var payload = updated
        if let key = newAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            payload.llmAPIKey = key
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
