import AppKit
import EchoUpdater
import Foundation
import SwiftUI

@MainActor
final class UpdateManager: ObservableObject {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(checkedAt: Date, feedNotPublished: Bool = false)
        case incompatibleOS(required: String, version: String)
        case available(UpdateManifest)
        case downloading(UpdateManifest, UpdateProgress)
        case verifying(UpdateManifest)
        case readyToInstall(UpdateManifest, StagedUpdate)
        case deferredForActivity(UpdateManifest, StagedUpdate, UpdateActivityBlocker, autoPromptAfterActivity: Bool)
        case installing(UpdateManifest)
        case error(String, manifest: UpdateManifest?)
    }

    @Published private(set) var state: State = .idle
    @Published var isUpdateSheetPresented: Bool = false
    @Published var postUpdateReceipt: UpdateReceipt? = nil
    @Published var showWhatsNewPopover: Bool = false
    @Published private(set) var installOnQuitScheduledVersion: String? = nil

    @Published var autoCheckEnabled: Bool {
        didSet { preferences.autoCheckEnabled = autoCheckEnabled }
    }
    @Published var autoDownloadEnabled: Bool {
        didSet { preferences.autoDownloadEnabled = autoDownloadEnabled }
    }
    @Published var channel: UpdateChannel {
        didSet { preferences.channel = channel }
    }
    @Published var customFeedURLString: String {
        didSet { preferences.customFeedURLString = customFeedURLString }
    }
    @Published private(set) var lastCheckedAt: Date?

    let engine: EchoUpdateEngine
    private let preferences: UpdatePreferences

    var activeBlockerProvider: (() -> UpdateActivityBlocker?)?
    var prepareForTermination: (() -> Void)?
    var bringWindowToFront: (() -> Void)?
    var showToast: ((String, Bool) -> Void)?

    private var backgroundSchedulerTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var checkGeneration = UUID()
    private var isManualCheckInFlight = false
    private var downloadGeneration = UUID()
    private var stagedForInstallOnQuit: (manifest: UpdateManifest, staged: StagedUpdate)?
    private var didConsumePostUpdateReceipt = false

    private static let initialSilentCheckDelayNs: UInt64 = 5_000_000_000
    private static let periodicCheckIntervalNs: UInt64 = 6 * 60 * 60 * 1_000_000_000

    init(
        engine: EchoUpdateEngine = EchoUpdateEngine(),
        preferences: UpdatePreferences? = nil
    ) {
        let resolvedPrefs = preferences ?? engine.preferences
        self.engine = engine
        self.preferences = resolvedPrefs
        self.autoCheckEnabled = resolvedPrefs.autoCheckEnabled
        self.autoDownloadEnabled = resolvedPrefs.autoDownloadEnabled
        self.channel = resolvedPrefs.channel
        self.customFeedURLString = resolvedPrefs.customFeedURLString
        self.lastCheckedAt = resolvedPrefs.lastCheckedAt
    }

    // MARK: - Derived Properties

    var currentShortVersion: String {
        engine.configuration.currentVersion
    }

    var currentBuildNumber: Int {
        engine.configuration.currentBuild
    }

    var currentVersionDisplay: String {
        "v\(currentShortVersion) (\(currentBuildNumber))"
    }

    var installContext: InstallTargetContext {
        EchoUpdateInstaller.detectInstallContext(bundleURL: engine.configuration.currentBundleURL)
    }

    var isRunningFromReadOnlyVolume: Bool {
        if case .readOnlyVolume = installContext { return true }
        return false
    }

    var isRunningFromAppBundle: Bool {
        if case .notAppBundle = installContext { return false }
        return true
    }

    var activeManifest: UpdateManifest? {
        switch state {
        case .available(let m),
             .downloading(let m, _),
             .verifying(let m),
             .readyToInstall(let m, _),
             .deferredForActivity(let m, _, _, _),
             .installing(let m):
            return m
        case .error(_, let m):
            return m
        default:
            return nil
        }
    }

    var shouldShowChromeBadge: Bool {
        switch state {
        case .available(let m):
            return !preferences.isVersionSkipped(m.version)
        case .downloading, .verifying, .readyToInstall, .deferredForActivity:
            return true
        default:
            return false
        }
    }

    var chromeBadgeTitle: String {
        switch state {
        case .available(let m):
            return "有新版本 v\(m.version)"
        case .downloading(_, let p):
            let pct = Int((p.fractionCompleted * 100).rounded())
            return "正在下载 \(pct)%"
        case .verifying:
            return "正在校验更新"
        case .readyToInstall(let m, _):
            return "更新 v\(m.version) 已就绪"
        case .deferredForActivity:
            return "更新待安装"
        default:
            return ""
        }
    }

    var menuBarBadgeTitle: String {
        switch state {
        case .available(let m):
            return "发现新版本 v\(m.version) · 点击更新"
        case .downloading(let m, let p):
            let pct = Int((p.fractionCompleted * 100).rounded())
            return "正在下载 v\(m.version)（\(pct)%）"
        case .verifying(let m):
            return "正在校验 v\(m.version) 数字签名..."
        case .readyToInstall(let m, _):
            return "新版本 v\(m.version) 已就绪 · 点击安装"
        case .deferredForActivity(let m, _, _, _):
            return "新版本 v\(m.version) 已就绪 · 录音完成后安装"
        default:
            return ""
        }
    }

    var isReadyToInstall: Bool {
        switch state {
        case .readyToInstall, .deferredForActivity:
            return true
        default:
            return false
        }
    }

    var isBusyCheckingOrDownloading: Bool {
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }

    // MARK: - Lifecycle

    func startBackgroundScheduler() {
        consumePostUpdateReceiptIfPresent()
        guard backgroundSchedulerTask == nil else { return }

        backgroundSchedulerTask = Task { [weak self] in
            // Delay 5 seconds after launch for zero cold-start impact
            try? await Task.sleep(nanoseconds: Self.initialSilentCheckDelayNs)
            guard let self, !Task.isCancelled else { return }

            if self.autoCheckEnabled {
                await self.checkForUpdates(userInitiated: false, presentSheetIfFound: false)
            }

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.periodicCheckIntervalNs)
                guard !Task.isCancelled else { break }
                if self.autoCheckEnabled {
                    await self.checkForUpdates(userInitiated: false, presentSheetIfFound: false)
                }
            }
        }
    }

    func stopBackgroundScheduler() {
        backgroundSchedulerTask?.cancel()
        backgroundSchedulerTask = nil
    }

    func consumePostUpdateReceiptIfPresent() {
        guard !didConsumePostUpdateReceipt else { return }
        didConsumePostUpdateReceipt = true
        switch engine.installer.consumePendingReceipt(
            currentVersion: currentShortVersion,
            currentBuild: currentBuildNumber
        ) {
        case .none:
            break
        case .verifiedUpgrade(let receipt):
            postUpdateReceipt = receipt
        case .mismatchOrRollback(let expected, let actualVersion, let actualBuild):
            // Never falsely claim "已更新至 vX.Y.Z" if swap failed or rolled back
            postUpdateReceipt = nil
            if actualVersion == expected.fromVersion && actualBuild == expected.fromBuild {
                showToast?("上次更新至 v\(expected.toVersion) 未完成，已保留原版本 v\(actualVersion)，可随时重试。", true)
            }
        }
    }

    func dismissPostUpdateReceipt() {
        showWhatsNewPopover = false
        postUpdateReceipt = nil
    }

    // MARK: - Check & Download

    func openUpdateSheet() {
        bringWindowToFront?()
        isUpdateSheetPresented = true
    }

    func checkForUpdates(userInitiated: Bool, presentSheetIfFound: Bool = true) async {
        // Never interrupt an in-flight installation / termination sequence
        if case .installing = state {
            return
        }

        // If we already have a downloaded/ready update, open sheet directly on manual check
        if userInitiated {
            switch state {
            case .readyToInstall, .deferredForActivity, .downloading, .verifying:
                if presentSheetIfFound {
                    openUpdateSheet()
                }
                return
            case .checking where isManualCheckInFlight:
                if presentSheetIfFound {
                    openUpdateSheet()
                }
                return
            default:
                break
            }
        } else {
            // Do not interrupt active check/download/verification/staged state during silent checks
            switch state {
            case .checking, .downloading, .verifying, .readyToInstall, .deferredForActivity, .installing:
                return
            default:
                break
            }
        }

        let myCheckGen = UUID()
        checkGeneration = myCheckGen
        isManualCheckInFlight = userInitiated
        state = .checking
        defer {
            if checkGeneration == myCheckGen {
                isManualCheckInFlight = false
            }
        }

        do {
            let outcome = try await engine.checkForUpdates(ignoreSkipped: userInitiated)
            guard checkGeneration == myCheckGen else { return }
            lastCheckedAt = preferences.lastCheckedAt ?? Date()

            switch outcome {
            case .upToDate(let latestKnownVersion):
                let feedNotPublished = (latestKnownVersion == nil)
                state = .upToDate(checkedAt: lastCheckedAt ?? Date(), feedNotPublished: feedNotPublished)
                if userInitiated {
                    if feedNotPublished {
                        showToast?("当前已是最新版本 v\(currentShortVersion)，云端暂未发布更新包", false)
                    } else {
                        showToast?("Echooooo \(currentVersionDisplay) 已是最新版本", false)
                    }
                }

            case .incompatibleOS(let required, let version):
                state = .incompatibleOS(required: required, version: version)
                if userInitiated {
                    showToast?("发现新版本 v\(version)，但需要 macOS \(required) 或更高版本", true)
                }

            case .updateAvailable(let manifest):
                state = .available(manifest)
                if userInitiated && presentSheetIfFound {
                    openUpdateSheet()
                } else if !userInitiated && autoDownloadEnabled {
                    startDownload(manifest: manifest)
                }
            }
        } catch let updateErr as UpdateError {
            guard checkGeneration == myCheckGen else { return }
            lastCheckedAt = Date()
            if userInitiated {
                let message = updateErr.localizedDescription
                state = .error(message, manifest: nil)
                if presentSheetIfFound {
                    openUpdateSheet()
                } else {
                    showToast?(message, true)
                }
            } else {
                // Silent checks stay quiet on offline/network errors
                state = .idle
            }
        } catch {
            guard checkGeneration == myCheckGen else { return }
            lastCheckedAt = Date()
            if userInitiated {
                let message = "暂时无法连接到更新服务器，请检查网络后重试。"
                state = .error(message, manifest: nil)
                if presentSheetIfFound {
                    openUpdateSheet()
                } else {
                    showToast?(message, true)
                }
            } else {
                state = .idle
            }
        }
    }

    func startDownload(manifest: UpdateManifest) {
        if case .installing = state { return }
        downloadTask?.cancel()
        engine.cancelDownload()

        let myDownloadGen = UUID()
        downloadGeneration = myDownloadGen
        state = .downloading(
            manifest,
            UpdateProgress(bytesDownloaded: 0, totalBytes: manifest.asset.sizeBytes)
        )

        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let staged = try await self.engine.downloadAndStage(
                    manifest: manifest,
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.downloadGeneration == myDownloadGen else { return }
                            if case .downloading(let activeM, _) = self.state, activeM.version == manifest.version {
                                self.state = .downloading(activeM, progress)
                            }
                        }
                    },
                    onStageChanged: { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.downloadGeneration == myDownloadGen else { return }
                            if case .downloading(let activeM, _) = self.state {
                                self.state = .verifying(activeM)
                            }
                        }
                    }
                )
                guard !Task.isCancelled, self.downloadGeneration == myDownloadGen else { return }
                if let blocker = self.activeBlockerProvider?() {
                    self.state = .deferredForActivity(manifest, staged, blocker, autoPromptAfterActivity: false)
                } else {
                    self.state = .readyToInstall(manifest, staged)
                }
            } catch let updateErr as UpdateError {
                guard !Task.isCancelled, self.downloadGeneration == myDownloadGen else { return }
                if updateErr == .cancelled {
                    self.state = .available(manifest)
                } else {
                    self.state = .error(updateErr.localizedDescription, manifest: manifest)
                }
            } catch {
                guard !Task.isCancelled, self.downloadGeneration == myDownloadGen else { return }
                self.state = .error("下载或校验更新失败，请稍后重试。", manifest: manifest)
            }
        }
    }

    func cancelDownload() {
        downloadGeneration = UUID()
        downloadTask?.cancel()
        downloadTask = nil
        engine.cancelDownload()
        if let manifest = activeManifest {
            state = .available(manifest)
        } else {
            state = .idle
        }
    }

    // MARK: - Activity-Aware Install & Relaunch

    func notifyActivityStateChanged() {
        let blocker = activeBlockerProvider?()
        switch state {
        case .readyToInstall(let manifest, let staged):
            if let blocker {
                state = .deferredForActivity(manifest, staged, blocker, autoPromptAfterActivity: false)
            }
        case .deferredForActivity(let manifest, let staged, _, let autoPrompt):
            if let blocker {
                state = .deferredForActivity(manifest, staged, blocker, autoPromptAfterActivity: autoPrompt)
            } else {
                state = .readyToInstall(manifest, staged)
                if autoPrompt {
                    showToast?("录音与同步已完成，Echooooo v\(manifest.version) 可立即安装", false)
                    openUpdateSheet()
                }
            }
        default:
            break
        }
    }

    func setAutoPromptAfterActivity() {
        guard case .deferredForActivity(let manifest, let staged, let blocker, _) = state else { return }
        state = .deferredForActivity(manifest, staged, blocker, autoPromptAfterActivity: true)
        isUpdateSheetPresented = false
        showToast?("将在当前录音或同步结束后提醒安装 v\(manifest.version)", false)
    }

    func installNow(moveToApplicationsIfReadOnly: Bool = true) {
        let stagedPair: (UpdateManifest, StagedUpdate)?
        switch state {
        case .readyToInstall(let m, let s):
            stagedPair = (m, s)
        case .deferredForActivity(let m, let s, _, _):
            stagedPair = (m, s)
        default:
            stagedPair = nil
        }

        guard let (manifest, staged) = stagedPair else { return }

        // Strict recording & upload protection: never kill an active session
        if let blocker = activeBlockerProvider?() {
            state = .deferredForActivity(manifest, staged, blocker, autoPromptAfterActivity: false)
            return
        }

        let targetURL: URL
        switch installContext {
        case .writableTarget(let url), .requiresAdminElevation(let url):
            targetURL = url
        case .readOnlyVolume(_, let recommended):
            guard moveToApplicationsIfReadOnly else {
                state = .error("当前正从只读磁盘映像运行，请选择「移至应用程序并更新」。", manifest: manifest)
                return
            }
            targetURL = recommended
        case .notAppBundle:
            state = .error("当前为命令行开发模式，请运行打包后的 Echooooo.app 体验应用内一键更新。", manifest: manifest)
            return
        }

        state = .installing(manifest)
        stagedForInstallOnQuit = nil
        installOnQuitScheduledVersion = nil

        do {
            // Pre-validate paths and staged bundle BEFORE stopping backend services
            _ = try EchoUpdateInstaller.validateSwapperPath(staged.stagedAppURL, mustBeAppBundle: true)
            _ = try EchoUpdateInstaller.validateSwapperPath(targetURL, mustBeAppBundle: true)
            _ = try EchoUpdateInstaller.validateSwapperPath(staged.stagingRootURL, mustBeAppBundle: false)
            guard FileManager.default.fileExists(atPath: staged.stagedAppURL.path) else {
                throw UpdateError.swapperLaunchFailed("待安装应用包不存在，请重新下载更新")
            }

            let receipt = engine.makePendingReceipt(for: manifest)
            try engine.installer.writePendingReceipt(receipt)

            // Launch detached swapper FIRST (it waits on our PID before touching disk),
            // so if launch fails, local backend & services remain completely intact.
            try engine.installer.launchDetachedSwapper(
                stagedAppURL: staged.stagedAppURL,
                targetAppURL: targetURL,
                cleanupRootURL: staged.stagingRootURL,
                waitPID: ProcessInfo.processInfo.processIdentifier,
                relaunch: true
            )

            // Swapper is live and waiting for our PID; now shut down local backend cleanly and exit.
            prepareForTermination?()
            NSApplication.shared.terminate(nil)
        } catch let updateErr as UpdateError {
            engine.installer.clearPendingReceipt()
            state = .error(updateErr.localizedDescription, manifest: manifest)
        } catch {
            engine.installer.clearPendingReceipt()
            state = .error("无法启动后台更新安装器，请稍后重试。", manifest: manifest)
        }
    }

    func scheduleInstallOnQuit() {
        let stagedPair: (UpdateManifest, StagedUpdate)?
        switch state {
        case .readyToInstall(let m, let s):
            stagedPair = (m, s)
        case .deferredForActivity(let m, let s, _, _):
            stagedPair = (m, s)
        default:
            stagedPair = nil
        }
        guard let (manifest, staged) = stagedPair else { return }

        stagedForInstallOnQuit = (manifest, staged)
        installOnQuitScheduledVersion = manifest.version
        isUpdateSheetPresented = false
        showToast?("已安排在退出 Echooooo 时自动安装 v\(manifest.version)", false)
    }

    /// Invoked during `AppState.shutdown()` after `BackendProcessManager.stopBackendSyncOnQuit()`.
    func performInstallOnQuitIfScheduled() {
        guard let (manifest, staged) = stagedForInstallOnQuit else { return }
        stagedForInstallOnQuit = nil

        let targetURL: URL
        switch installContext {
        case .writableTarget(let url), .requiresAdminElevation(let url):
            targetURL = url
        case .readOnlyVolume(_, let recommended):
            targetURL = recommended
        case .notAppBundle:
            return
        }

        let receipt = engine.makePendingReceipt(for: manifest)
        try? engine.installer.writePendingReceipt(receipt)
        _ = try? engine.installer.launchDetachedSwapper(
            stagedAppURL: staged.stagedAppURL,
            targetAppURL: targetURL,
            cleanupRootURL: staged.stagingRootURL,
            waitPID: ProcessInfo.processInfo.processIdentifier,
            relaunch: false
        )
    }

    func skipVersion(_ version: String) {
        preferences.skippedVersion = version
        stagedForInstallOnQuit = nil
        installOnQuitScheduledVersion = nil
        state = .idle
        isUpdateSheetPresented = false
        showToast?("已跳过版本 v\(version)，后续版本发布时将再次提醒", false)
    }

    @discardableResult
    func saveCustomFeedURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            customFeedURLString = ""
            showToast?("已恢复使用官方默认更新源", false)
            return true
        }
        guard let url = URL(string: trimmed) else {
            showToast?("更新源地址格式无效，请输入完整的 HTTPS 地址。", true)
            return false
        }
        do {
            // Instant lexical scheme/host/IP validation on @MainActor; full DNS-rebinding check runs off-main on fetch
            try UpdateSecurityVerifier.validateURL(
                url,
                allowLocalhost: engine.configuration.allowLocalhost,
                dnsResolver: { _ in [] }
            )
            customFeedURLString = trimmed
            showToast?("已保存自定义更新源", false)
            return true
        } catch {
            showToast?("自定义更新源必须为受信任的公网 HTTPS 地址。", true)
            return false
        }
    }

    func resetCustomFeedURL() {
        customFeedURLString = ""
        showToast?("已恢复使用官方默认更新源", false)
    }
}
