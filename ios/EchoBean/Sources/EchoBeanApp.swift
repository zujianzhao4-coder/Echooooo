import EchoBeanCore
import SwiftUI

@main
struct EchoBeanApp: App {
    @StateObject private var syncManager: BonjourSyncManager
    @StateObject private var recorder: AudioRecorderManager
    @StateObject private var playbackController: AudioPlaybackController
    @State private var toastMessage: String?

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let rootDir = appSupport.appendingPathComponent("EchoBean", isDirectory: true)
        let storeURL = rootDir.appendingPathComponent("sync_queue.json")
        let audioDir = rootDir.appendingPathComponent("audio_chunks", isDirectory: true)

        let queueStore: SyncQueueStore
        do {
            queueStore = try SyncQueueStore(storeFileURL: storeURL, audioDirectoryURL: audioDir)
        } catch {
            // Fallback to temporary directory if Application Support is temporarily unavailable.
            let fallbackRoot = FileManager.default.temporaryDirectory.appendingPathComponent("EchoBeanFallback", isDirectory: true)
            queueStore = try! SyncQueueStore(
                storeFileURL: fallbackRoot.appendingPathComponent("sync_queue.json"),
                audioDirectoryURL: fallbackRoot.appendingPathComponent("audio_chunks", isDirectory: true)
            )
        }

        let sync = BonjourSyncManager(queueStore: queueStore)
        let audio = AudioRecorderManager(queueStore: queueStore) {
            Task { @MainActor in
                sync.reloadQueueState()
                sync.triggerSync()
            }
        }
        let playback = AudioPlaybackController {
            audio.state == .recording
        }
        _syncManager = StateObject(wrappedValue: sync)
        _recorder = StateObject(wrappedValue: audio)
        _playbackController = StateObject(wrappedValue: playback)
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                recorder: recorder,
                syncManager: syncManager,
                playbackController: playbackController,
                toastMessage: $toastMessage
            )
            .onOpenURL { url in
                handleIncomingURL(url)
            }
        }
    }

    private func handleIncomingURL(_ url: URL) {
        do {
            let route = try URLSchemeParser.parse(url)
            switch route {
            case .pair(let payload):
                syncManager.applyPairing(payload)
                presentToast("已扫码配对 Mac：\(payload.name)")

            case .clip(let payload):
                syncManager.enqueueClip(
                    url: payload.url,
                    sourceApp: payload.sourceApp,
                    note: payload.note
                )
                presentToast("已收到\(EchoBeanTheme.sourceDisplayName(payload.sourceApp))链接，正在同步")

            case .highlight(let payload):
                if recorder.state == .recording && recorder.isSpeechActive {
                    recorder.markCurrentChunkHighlight(note: payload.note)
                }
                syncManager.enqueueHighlight(note: payload.note)
                presentToast(payload.note.isEmpty ? "已添加高光打标" : "已添加高光：\(payload.note)")
            }
        } catch {
            presentToast("无法处理链接：\(error.localizedDescription)")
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
