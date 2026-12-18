import EchoBeanCore
import SwiftUI
import UIKit

@main
struct EchoBeanApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var syncManager: BonjourSyncManager
    @StateObject private var recorder: AudioRecorderManager
    @StateObject private var playbackController: AudioPlaybackController
    @StateObject private var watchRelay: WatchRelayManager
    @StateObject private var passportBLE: PassportBLERelayManager
    @StateObject private var liveActivityManager = EchoLiveActivityManager()
    @State private var toastMessage: String?
    @State private var toastClearTask: Task<Void, Never>?
    @State private var pendingContentAction: ContentView.ExternalNavigationRequest?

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
        _syncManager = StateObject(wrappedValue: sync)
        _recorder = StateObject(wrappedValue: audio)
        _playbackController = StateObject(wrappedValue: playback)
        _watchRelay = StateObject(wrappedValue: relay)
        _passportBLE = StateObject(wrappedValue: passport)

        // Crash-recovery: purge stale `.tmp.m4a` fragments (NEVER active live recordings) and recover unqueued `.m4a` files.
        if !isUITestSeed {
            let resolvedDevice = deviceName.isEmpty ? "iPhone" : deviceName
            DispatchQueue.global(qos: .utility).async {
                let activeTemps = audio.activeTemporaryFileNames()
                let recovery = queueStore.recoverOrphanedAudioFiles(
                    deviceName: resolvedDevice,
                    excludingTempFileNames: activeTemps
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
                toastMessage: $toastMessage,
                externalAction: $pendingContentAction
            )
            .onAppear {
                EchoAppActionDispatcher.shared.attachHandler { route in
                    executeRoute(route)
                }
                configureLiveActivityBindings()
                syncLiveActivityFromRecorder()
            }
            .onOpenURL { url in
                handleIncomingURL(url)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    syncManager.handleAppBecameActive()
                    liveActivityManager.refreshSystemAvailability()
                }
                #if DEBUG
                if phase == .background && ProcessInfo.processInfo.arguments.contains("-UITestExpandIslandOnBackground") {
                    let bgTask = UIApplication.shared.beginBackgroundTask(withName: "EchoIslandExpandPreview")
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        liveActivityManager.triggerExpandedIslandAlert(
                            title: "Echooooo 已标重点",
                            body: "★ 2 · Mac 联动本地 SenseVoice 实时转写中"
                        )
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        if bgTask != .invalid {
                            UIApplication.shared.endBackgroundTask(bgTask)
                        }
                    }
                }
                #endif
            }
            .onChange(of: recorder.state) { _, newState in
                syncManager.publishSharedWidgetSnapshotIfEntitled(isRecording: newState == .recording)
                syncLiveActivityFromRecorder()
            }
            .onChange(of: recorder.sessionHighlightCount) { _, _ in
                syncLiveActivityFromRecorder()
            }
            .onChange(of: recorder.currentHighlightNote) { _, _ in
                syncLiveActivityFromRecorder()
            }
            .onChange(of: syncManager.connectionState) { _, _ in
                if recorder.hasActiveSession {
                    syncLiveActivityFromRecorder()
                }
            }
            .onChange(of: syncManager.remoteAsrEngine) { _, _ in
                if recorder.hasActiveSession {
                    syncLiveActivityFromRecorder()
                }
            }
            .onChange(of: passportBLE.isRemoteRecording) { _, isRemote in
                liveActivityManager.syncPassportRemoteRecording(
                    isRemoteRecording: isRemote,
                    deviceName: passportBLE.deviceName,
                    durationSec: isRemote ? passportBLE.activeSessionDurationSec : passportBLE.lastCompletedSessionDurationSec,
                    liveLevel: passportBLE.liveAudioLevel,
                    isMacConnected: syncManager.connectionState.isConnected,
                    asrEngineLabel: syncManager.activeASREngineDisplayName,
                    iPhoneIsRecording: recorder.state == .recording
                )
            }
            .onChange(of: watchRelay.lastReceivedAt) { _, _ in
                if let summary = watchRelay.lastReceivedSummary, !recorder.hasActiveSession {
                    liveActivityManager.showTransientPulse(
                        phase: .syncing,
                        sourceLabel: "Apple Watch 回传",
                        engineBadge: syncManager.connectionState.isConnected
                            ? "Mac 联动 · 本地 \(syncManager.activeASREngineDisplayName)"
                            : "已接收至 iPhone 本地队列",
                        detailLine: summary,
                        isMacConnected: syncManager.connectionState.isConnected
                    )
                }
            }
        }
    }

    private func handleIncomingURL(_ url: URL) {
        do {
            let route = try EchoDeepLink.parse(url)
            EchoAppActionDispatcher.shared.dispatch(route)
        } catch {
            presentToast("暂不支持该链接格式")
        }
    }

    private func executeRoute(_ route: EchoActionRoute) {
        switch route {
        case .record(let payload):
            pendingContentAction = .switchToRecord
            if payload.source.hasSuffix("_inspect") {
                return
            }
            if recorder.state == .recording {
                presentToast("Echooooo 正在录音中")
            } else if recorder.state == .pausedByUser || recorder.state == .pausedByInterruption {
                recorder.resumeRecording()
                presentToast("已恢复录音")
            } else if passportBLE.isRemoteRecording && (payload.source.hasPrefix("dynamic_island") || payload.source.hasPrefix("lockscreen_live")) {
                return
            } else {
                playbackController.stop()
                recorder.startRecording()
                presentToast("已开始录音")
            }

        case .togglePause:
            if recorder.state == .recording {
                recorder.pauseRecording(byUser: true)
                presentToast("已暂停录音，前段已安全保存")
            } else if recorder.state == .pausedByUser || recorder.state == .pausedByInterruption {
                playbackController.stop()
                recorder.resumeRecording()
                presentToast("已继续录音")
            }

        case .stop:
            if recorder.state == .recording || recorder.hasActiveSession {
                recorder.stopAndFinishSession()
                presentToast("已停止录音并保存")
            } else if passportBLE.isRemoteRecording {
                passportBLE.stopRemoteRecording()
                presentToast("已停止 AI Passport 录音")
            } else {
                presentToast("当前未在录音")
            }

        case .pair(let payload):
            syncManager.applyPairing(payload)
            presentToast("已配对电脑：\(payload.name)")

        case .clip(let payload):
            syncManager.enqueueClip(
                url: payload.url,
                sourceApp: payload.sourceApp,
                note: payload.note
            )
            let sourceName = EchoBeanTheme.sourceDisplayName(payload.sourceApp)
            if !recorder.hasActiveSession {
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
            presentToast("已收藏\(sourceName)内容，正在整理")

        case .openClipComposer:
            pendingContentAction = .openClipComposer

        case .ask(let payload):
            pendingContentAction = .openAsk(query: payload.query)

        case .today:
            pendingContentAction = .openTodaySummary

        case .highlight(let payload):
            if recorder.state == .recording || recorder.hasActiveSession {
                recorder.markCurrentChunkHighlight(note: payload.note)
            } else if passportBLE.isRemoteRecording {
                passportBLE.markRemoteHighlight()
            } else {
                syncManager.enqueueHighlight(note: payload.note)
            }
            presentToast(payload.note.isEmpty ? "已标重点" : "已标重点：\(payload.note)")
        }
    }

    private func configureLiveActivityBindings() {
        let sync = syncManager
        let rec = recorder
        liveActivityManager.bindMeter(to: rec)
        liveActivityManager.bindPassportMeter(
            to: passportBLE,
            isMacConnected: { [weak sync] in sync?.connectionState.isConnected ?? false },
            asrEngineLabel: { [weak sync] in sync?.activeASREngineDisplayName ?? "SenseVoice" },
            isPhoneRecording: { [weak rec] in rec?.state == .recording }
        )
    }

    private func syncLiveActivityFromRecorder() {
        liveActivityManager.syncRecordingSession(
            recorderState: recorder.state,
            hasActiveSession: recorder.hasActiveSession,
            sessionId: recorder.currentSessionId,
            elapsedSeconds: recorder.liveMeter.sessionElapsedSeconds,
            highlightCount: recorder.sessionHighlightCount,
            highlightNote: recorder.currentHighlightNote,
            waveformSamples: recorder.liveMeter.waveformSamples,
            isSpeechActive: recorder.liveMeter.isSpeechActive,
            isMacConnected: syncManager.connectionState.isConnected,
            asrEngineLabel: syncManager.activeASREngineDisplayName
        )
    }

    private func presentToast(_ message: String) {
        toastClearTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            toastMessage = message
        }
        toastClearTask = Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                if toastMessage == message {
                    toastMessage = nil
                }
            }
        }
    }
}
