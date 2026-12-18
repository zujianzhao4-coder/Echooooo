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
        let candidates: [(URL, URL)] = [
            (storeURL, audioDir),
            (
                FileManager.default.temporaryDirectory
                    .appendingPathComponent("EchoBeanFallback-\(UUID().uuidString.prefix(8))", isDirectory: true)
                    .appendingPathComponent("sync_queue.json"),
                FileManager.default.temporaryDirectory
                    .appendingPathComponent("EchoBeanFallback-\(UUID().uuidString.prefix(8))", isDirectory: true)
                    .appendingPathComponent("audio_chunks", isDirectory: true)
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
                toastMessage: $toastMessage,
                externalAction: $pendingContentAction
            )
            .onAppear {
                EchoAppActionDispatcher.shared.attachHandler { route in
                    executeRoute(route)
                }
            }
            .onOpenURL { url in
                handleIncomingURL(url)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    syncManager.handleAppBecameActive()
                }
            }
            .onChange(of: recorder.state) { _, newState in
                syncManager.publishSharedWidgetSnapshotIfEntitled(isRecording: newState == .recording)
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
        case .record:
            pendingContentAction = .switchToRecord
            if recorder.state == .recording {
                presentToast("Echooooo 正在录音中")
            } else if recorder.state == .pausedByUser || recorder.state == .pausedByInterruption {
                recorder.resumeRecording()
                presentToast("已恢复录音")
            } else {
                playbackController.stop()
                recorder.startRecording()
                presentToast("已开始录音")
            }

        case .stop:
            if recorder.state == .recording || recorder.hasActiveSession {
                recorder.stopAndFinishSession()
                presentToast("已停止录音并保存")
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
            presentToast("已收藏\(EchoBeanTheme.sourceDisplayName(payload.sourceApp))内容，正在整理")

        case .openClipComposer:
            pendingContentAction = .openClipComposer

        case .ask(let payload):
            pendingContentAction = .openAsk(query: payload.query)

        case .today:
            pendingContentAction = .openTodaySummary

        case .highlight(let payload):
            if recorder.state == .recording || recorder.hasActiveSession {
                recorder.markCurrentChunkHighlight(note: payload.note)
            } else {
                syncManager.enqueueHighlight(note: payload.note)
            }
            presentToast(payload.note.isEmpty ? "已标重点" : "已标重点：\(payload.note)")
        }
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
