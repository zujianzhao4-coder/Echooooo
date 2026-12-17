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
            audio.state == .recording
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

        // Crash-recovery: purge stale `.tmp.m4a` fragments and recover any finalized unqueued `.m4a` files off main thread.
        if !isUITestSeed {
            let resolvedDevice = deviceName.isEmpty ? "iPhone" : deviceName
            DispatchQueue.global(qos: .utility).async {
                let recovery = queueStore.recoverOrphanedAudioFiles(deviceName: resolvedDevice)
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
        if let primary = try? SyncQueueStore(storeFileURL: storeURL, audioDirectoryURL: audioDir) {
            return primary
        }
        let fallbackRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoBeanFallback-\(UUID().uuidString.prefix(8))", isDirectory: true)
        if let fallback = try? SyncQueueStore(
            storeFileURL: fallbackRoot.appendingPathComponent("sync_queue.json"),
            audioDirectoryURL: fallbackRoot.appendingPathComponent("audio_chunks", isDirectory: true)
        ) {
            return fallback
        }
        // Final deterministic fallback inside temp root.
        let emergencyRoot = FileManager.default.temporaryDirectory.appendingPathComponent("EchoBeanEmergency", isDirectory: true)
        return try! SyncQueueStore(
            storeFileURL: emergencyRoot.appendingPathComponent("sync_queue.json"),
            audioDirectoryURL: emergencyRoot.appendingPathComponent("audio_chunks", isDirectory: true)
        )
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                recorder: recorder,
                syncManager: syncManager,
                playbackController: playbackController,
                watchRelay: watchRelay,
                passportBLE: passportBLE,
                toastMessage: $toastMessage
            )
            .onOpenURL { url in
                handleIncomingURL(url)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    syncManager.handleAppBecameActive()
                }
            }
        }
    }

    private func handleIncomingURL(_ url: URL) {
        do {
            let route = try URLSchemeParser.parse(url)
            switch route {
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

            case .highlight(let payload):
                if recorder.state == .recording {
                    recorder.markCurrentChunkHighlight(note: payload.note)
                }
                syncManager.enqueueHighlight(note: payload.note)
                presentToast(payload.note.isEmpty ? "已标重点" : "已标重点：\(payload.note)")
            }
        } catch {
            presentToast("暂不支持该链接格式")
        }
    }

    private func presentToast(_ message: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            toastMessage = message
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            withAnimation(.easeOut(duration: 0.25)) {
                if toastMessage == message {
                    toastMessage = nil
                }
            }
        }
    }
}
