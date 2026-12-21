import AVFoundation
import Combine
import EchoBeanCore
import SwiftUI
import UIKit

/// Single-source-of-truth UI state for global toasts and external deep-link navigation.
/// Lives at app-launch lifetime so headless background `LiveActivityIntent` dispatches work
/// before `ContentView` ever mounts and there is never a second competing toast timer.
@MainActor
final class EchoAppUIState: ObservableObject {
    @Published var toastMessage: String?
    @Published var pendingContentAction: ContentView.ExternalNavigationRequest?

    private var toastClearTask: Task<Void, Never>?
    var cancellables: Set<AnyCancellable> = []

    func presentToast(_ message: String, durationNanoseconds: UInt64 = 2_800_000_000) {
        toastClearTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            toastMessage = message
        }
        toastClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: durationNanoseconds)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                if self.toastMessage == message {
                    self.toastMessage = nil
                }
            }
        }
    }
}

@main
struct EchoBeanApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var syncManager: BonjourSyncManager
    @StateObject private var recorder: AudioRecorderManager
    @StateObject private var playbackController: AudioPlaybackController
    @StateObject private var watchRelay: WatchRelayManager
    @StateObject private var passportBLE: PassportBLERelayManager
    @StateObject private var liveActivityManager: EchoLiveActivityManager
    @StateObject private var appUIState: EchoAppUIState

    init() {
        let isUITestSeed: Bool
        #if DEBUG
        isUITestSeed = ProcessInfo.processInfo.arguments.contains("-UITestSeed")
        #else
        isUITestSeed = false
        #endif

        let rootDir: URL
        if isUITestSeed {
            rootDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("EchoBeanUITest-\(UUID().uuidString)", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            rootDir = appSupport.appendingPathComponent("EchoBean", isDirectory: true)
        }

        let storeURL = rootDir.appendingPathComponent("sync_queue.json")
        let audioDir = rootDir.appendingPathComponent("audio_chunks", isDirectory: true)

        let queueStore = Self.makeResilientQueueStore(storeURL: storeURL, audioDir: audioDir)
        let deviceName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)

        let sync = BonjourSyncManager(queueStore: queueStore)
        let audio = AudioRecorderManager(queueStore: queueStore) {
            sync.reloadQueueState()
            sync.triggerSync()
        }
        let playback = AudioPlaybackController {
            audio.state == .recording || audio.state == .pausedByInterruption
        }
        let relay = WatchRelayManager(queueStore: queueStore) { _ in
            sync.reloadQueueState()
            sync.triggerSync()
        }
        let passport = PassportBLERelayManager(queueStore: queueStore) { _ in
            sync.reloadQueueState()
            sync.triggerSync()
        }
        let liveActivity = EchoLiveActivityManager()
        let uiState = EchoAppUIState()

        // Bind Live Activity Combine lifecycle & shared widget snapshot publication synchronously at launch
        // so headless background `LiveActivityIntent` execution never waits for `ContentView.onAppear`.
        liveActivity.bindSessionSources(
            recorder: audio,
            syncManager: sync,
            passportBLE: passport,
            watchRelay: relay
        )
        audio.$state
            .dropFirst()
            .removeDuplicates()
            .sink { newState in
                sync.publishSharedWidgetSnapshotIfEntitled(isRecording: newState == .recording)
            }
            .store(in: &uiState.cancellables)

        EchoAppActionDispatcher.shared.isRecordingActiveProvider = {
            audio.state == .recording || audio.hasActiveSession || passport.isRemoteRecording
        }
        EchoAppActionDispatcher.shared.attachAsyncHandler { route in
            await Self.executeRoute(
                route,
                recorder: audio,
                syncManager: sync,
                playbackController: playback,
                passportBLE: passport,
                liveActivityManager: liveActivity,
                uiState: uiState
            )
        }

        _syncManager = StateObject(wrappedValue: sync)
        _recorder = StateObject(wrappedValue: audio)
        _playbackController = StateObject(wrappedValue: playback)
        _watchRelay = StateObject(wrappedValue: relay)
        _passportBLE = StateObject(wrappedValue: passport)
        _liveActivityManager = StateObject(wrappedValue: liveActivity)
        _appUIState = StateObject(wrappedValue: uiState)

        // Crash-recovery: purge stale `.tmp.m4a` fragments (checking live active temp files under lock)
        // and recover unqueued `.m4a` files.
        if !isUITestSeed {
            let resolvedDevice = deviceName.isEmpty ? "iPhone" : deviceName
            DispatchQueue.global(qos: .utility).async {
                let recovery = queueStore.recoverOrphanedAudioFiles(
                    deviceName: resolvedDevice,
                    excludingTempFileNamesProvider: { audio.activeTemporaryFileNames() }
                )
                if recovery.recoveredCount > 0 {
                    Task { @MainActor in
                        sync.reloadQueueState()
                        sync.triggerSync()
                    }
                }
            }
        }
    }

    private static func makeResilientQueueStore(storeURL: URL, audioDir: URL) -> SyncQueueStore {
        let fallbackRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoBeanFallback-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let candidates: [(URL, URL)] = [
            (storeURL, audioDir),
            (
                fallbackRoot.appendingPathComponent("sync_queue.json"),
                fallbackRoot.appendingPathComponent("audio_chunks", isDirectory: true)
            ),
            (
                URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                    .appendingPathComponent("EchoBeanEmergency", isDirectory: true)
                    .appendingPathComponent("sync_queue.json"),
                URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                    .appendingPathComponent("EchoBeanEmergency", isDirectory: true)
                    .appendingPathComponent("audio_chunks", isDirectory: true)
            )
        ]
        for (sURL, aDir) in candidates {
            if let store = try? SyncQueueStore(storeFileURL: sURL, audioDirectoryURL: aDir) {
                return store
            }
        }
        // Final deterministic fallback using temp root directly (guaranteed writable in iOS app sandbox).
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        do {
            return try SyncQueueStore(
                storeFileURL: tempRoot.appendingPathComponent("echobean_sync_queue.json"),
                audioDirectoryURL: tempRoot.appendingPathComponent("echobean_audio_chunks", isDirectory: true)
            )
        } catch {
            preconditionFailure("Unable to initialize SyncQueueStore in writable sandbox temp directory: \(error.localizedDescription)")
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                recorder: recorder,
                syncManager: syncManager,
                playbackController: playbackController,
                watchRelay: watchRelay,
                passportBLE: passportBLE,
                liveActivity: liveActivityManager,
                toastMessage: appUIState.toastMessage,
                externalAction: $appUIState.pendingContentAction,
                onShowToast: { message in
                    appUIState.presentToast(message)
                }
            )
            .onOpenURL { url in
                handleIncomingURL(url)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    syncManager.handleAppBecameActive()
                    passportBLE.ensureAutoDiscovery()
                    liveActivityManager.refreshOnForeground()
                } else if phase == .background {
                    syncManager.handleAppEnteredBackground()
                }
                #if DEBUG
                if phase == .background && ProcessInfo.processInfo.arguments.contains("-UITestExpandIslandOnBackground") {
                    let bgTask = OneShotBackgroundTask(name: "EchoIslandExpandPreview")
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        liveActivityManager.triggerExpandedIslandAlert(
                            title: "Echooooo 已标重点",
                            body: "★ 2 · Mac 联动本地 SenseVoice 实时转写中"
                        )
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        bgTask.end()
                    }
                }
                #endif
            }
        }
    }

    private func handleIncomingURL(_ url: URL) {
        do {
            let route = try EchoDeepLink.parse(url)
            EchoAppActionDispatcher.shared.dispatch(route)
        } catch {
            appUIState.presentToast("暂不支持该链接格式")
        }
    }

    private static func isMicrophonePermissionDenied() -> Bool {
        AVAudioApplication.shared.recordPermission == .denied
    }

    @MainActor
    private static func executeRoute(
        _ route: EchoActionRoute,
        recorder: AudioRecorderManager,
        syncManager: BonjourSyncManager,
        playbackController: AudioPlaybackController,
        passportBLE: PassportBLERelayManager,
        liveActivityManager: EchoLiveActivityManager,
        uiState: EchoAppUIState
    ) async {
        switch route {
        case .record(let payload):
            uiState.pendingContentAction = .switchToRecord
            if payload.source.hasSuffix("_inspect") {
                return
            }
            if payload.source == "live_activity_resume" {
                if recorder.state == .pausedByUser || recorder.state == .pausedByInterruption {
                    playbackController.stop()
                    recorder.resumeRecording()
                    if !isMicrophonePermissionDenied() && recorder.lastErrorMessage == nil {
                        uiState.presentToast("已恢复录音")
                    }
                } else if recorder.state == .idle {
                    uiState.presentToast("当前未在录音")
                }
                await liveActivityManager.waitForPendingUpdates()
                return
            }

            if recorder.state == .recording {
                uiState.presentToast("Echooooo 正在录音中")
            } else if recorder.state == .pausedByUser || recorder.state == .pausedByInterruption {
                playbackController.stop()
                recorder.resumeRecording()
                if !isMicrophonePermissionDenied() && recorder.lastErrorMessage == nil {
                    uiState.presentToast("已恢复录音")
                }
            } else if passportBLE.isRemoteRecording && (payload.source.hasPrefix("dynamic_island") || payload.source.hasPrefix("lockscreen_live")) {
                return
            } else {
                playbackController.stop()
                recorder.startRecording()
                if !isMicrophonePermissionDenied() && recorder.lastErrorMessage == nil && recorder.state == .recording {
                    uiState.presentToast("已开始录音")
                }
            }
            await liveActivityManager.waitForPendingUpdates()

        case .togglePause:
            if recorder.state == .recording {
                recorder.pauseRecording(byUser: true)
                uiState.presentToast("已暂停录音，前段已安全保存")
            } else if recorder.state == .pausedByUser || recorder.state == .pausedByInterruption {
                if UIApplication.shared.applicationState == .active {
                    playbackController.stop()
                    recorder.resumeRecording()
                    if !isMicrophonePermissionDenied() && recorder.lastErrorMessage == nil {
                        uiState.presentToast("已继续录音")
                    }
                } else {
                    // iOS forbids starting microphone capture from background; refresh Live Activity
                    // so the island displays the foreground-opening Resume intent cleanly.
                    liveActivityManager.syncFromBoundRecorder()
                }
            } else {
                uiState.presentToast("当前未在录音")
            }
            await liveActivityManager.waitForPendingUpdates()

        case .stop:
            if liveActivityManager.isShowingRemotePassport && passportBLE.isRemoteRecording {
                passportBLE.stopRemoteRecording()
                uiState.presentToast("已停止 AI Passport 录音")
            } else if recorder.state == .recording {
                recorder.stopAndFinishSession()
                uiState.presentToast("已停止录音并保存")
            } else if passportBLE.isRemoteRecording {
                passportBLE.stopRemoteRecording()
                uiState.presentToast("已停止 AI Passport 录音")
            } else if recorder.hasActiveSession {
                recorder.stopAndFinishSession()
                uiState.presentToast("已停止录音并保存")
            } else {
                uiState.presentToast("当前未在录音")
            }
            await liveActivityManager.waitForPendingUpdates()

        case .pair(let payload):
            syncManager.applyPairing(payload)
            uiState.presentToast("已配对电脑：\(payload.name)")

        case .clip(let payload):
            syncManager.enqueueClip(
                url: payload.url,
                sourceApp: payload.sourceApp,
                note: payload.note
            )
            let sourceName = EchoBeanTheme.sourceDisplayName(payload.sourceApp)
            if !recorder.hasActiveSession && recorder.state == .idle && !passportBLE.isRemoteRecording {
                liveActivityManager.showTransientPulse(
                    phase: .transcribing,
                    sourceLabel: "\(sourceName)收录",
                    engineBadge: syncManager.connectionState.isConnected
                        ? "Mac 联动 · 本地 \(syncManager.activeASREngineDisplayName)"
                        : "已加入本地收录队列",
                    detailLine: payload.note.isEmpty ? "正在提取音视频并整理文字" : payload.note,
                    isMacConnected: syncManager.connectionState.isConnected
                )
            }
            uiState.presentToast("已收藏\(sourceName)内容，正在整理")

        case .openClipComposer:
            uiState.pendingContentAction = .openClipComposer

        case .ask(let payload):
            uiState.pendingContentAction = .openAsk(query: payload.query)

        case .today:
            uiState.pendingContentAction = .openTodaySummary

        case .highlight(let payload):
            if recorder.state == .recording || recorder.hasActiveSession {
                recorder.markCurrentChunkHighlight(note: payload.note)
            } else if passportBLE.isRemoteRecording {
                passportBLE.markRemoteHighlight()
            } else {
                syncManager.enqueueHighlight(note: payload.note)
            }
            uiState.presentToast(payload.note.isEmpty ? "已标重点" : "已标重点：\(payload.note)")
            await liveActivityManager.waitForPendingUpdates()
        }
    }
}
