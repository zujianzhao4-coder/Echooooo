import EchoBeanCore
import Foundation
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

/// Relays audio files and highlight bookmarks sent from the companion Apple Watch app
/// directly into the local `SyncQueueStore` so recordings play standalone on iPhone
/// and auto-sync to Mac Echooooo over Bonjour/LAN.
@MainActor
final class WatchRelayManager: NSObject, ObservableObject {
    @Published private(set) var isSupported: Bool = false
    @Published private(set) var isPaired: Bool = false
    @Published private(set) var isWatchAppInstalled: Bool = false
    @Published private(set) var isReachable: Bool = false
    @Published private(set) var receivedRecordingsCount: Int = 0
    @Published private(set) var receivedHighlightsCount: Int = 0
    @Published private(set) var lastReceivedSummary: String?
    @Published private(set) var lastReceivedAt: Date?
    @Published private(set) var lastErrorMessage: String?

    private let queueStore: SyncQueueStore
    private let onRelayUpdated: @MainActor (_ toastMessage: String?) -> Void
    private var lastKnownMacConnected: Bool = false
    private var lastKnownPendingCount: Int = 0

    var statusHeadline: String {
        guard isSupported else { return "当前设备不支持 Apple Watch 配对" }
        if !isPaired { return "未配对 Apple Watch" }
        if !isWatchAppInstalled { return "Watch 端尚未安装" }
        return isReachable ? "Apple Watch 在线就绪" : "Apple Watch 已配对 · 后台自动中继"
    }

    var statusSubtitle: String {
        guard isSupported else { return "仅 iPhone 支持与 Apple Watch 通信" }
        if !isPaired { return "配对 Apple Watch 后，可抬腕一键录音并自动回传手机" }
        if !isWatchAppInstalled { return "在 iPhone「Watch」App 中安装 Echooooo 即可抬腕秒录" }
        if let summary = lastReceivedSummary {
            return summary
        }
        return "手表离线录音会通过 WatchConnectivity 自动队列回传并同步到电脑"
    }

    init(
        queueStore: SyncQueueStore,
        onRelayUpdated: @escaping @MainActor (_ toastMessage: String?) -> Void
    ) {
        self.queueStore = queueStore
        self.onRelayUpdated = onRelayUpdated
        super.init()
        activateSessionIfSupported()
    }

    func activateSessionIfSupported() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else {
            isSupported = false
            return
        }
        isSupported = true
        let session = WCSession.default
        session.delegate = self
        if session.activationState == .activated {
            refreshSessionFlags(from: session)
        } else {
            session.activate()
        }
        #else
        isSupported = false
        #endif
    }

    func pushCompanionStatusToWatch(macConnected: Bool, pendingCount: Int) {
        lastKnownMacConnected = macConnected
        lastKnownPendingCount = pendingCount
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired,
              session.isWatchAppInstalled else {
            return
        }
        let context: [String: Any] = [
            "mac_connected": macConnected,
            "pending_count": pendingCount,
            "updated_at": Date().timeIntervalSince1970
        ]
        try? session.updateApplicationContext(context)
        #endif
    }

    #if canImport(WatchConnectivity)
    private func refreshSessionFlags(from session: WCSession) {
        isPaired = session.isPaired
        isWatchAppInstalled = session.isWatchAppInstalled
        isReachable = session.isReachable
    }
    #endif

    // MARK: - Payload Processing Helpers

    nonisolated private static func persistIncomingWatchFile(
        sourceURL: URL,
        metadata: [String: Any],
        queueStore: SyncQueueStore
    ) throws -> (chunk: ChunkQueueItem, inserted: Bool) {
        let rawId = (metadata["chunk_id"] as? String) ?? ""
        let chunkId = UUID(uuidString: rawId) ?? UUID()

        let rawExt = sourceURL.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fileExt = rawExt.isEmpty ? "m4a" : rawExt
        let fileName = "watch_\(chunkId.uuidString.lowercased()).\(fileExt)"
        let destinationURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)

        // Check deduplication BEFORE touching or overwriting disk files so a duplicate WatchConnectivity
        // redelivery can never leave an orphan file or race an in-flight Bonjour upload.
        if queueStore.hasAudioChunk(chunkId: chunkId) {
            let duplicateStub = ChunkQueueItem(
                chunkId: chunkId,
                fileName: fileName,
                recordedAt: Date(),
                durationSec: 0,
                savedSilenceSec: 0,
                deviceName: "Apple Watch",
                deviceType: "apple_watch",
                transport: "watch_connectivity"
            )
            return (duplicateStub, false)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: queueStore.audioDirectoryURL, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.copyItem(at: sourceURL, to: destinationURL)

        let recordedEpoch = (metadata["recorded_at"] as? Double)
            ?? (metadata["recorded_at"] as? NSNumber)?.doubleValue
            ?? Date().timeIntervalSince1970
        let recordedAt = Date(timeIntervalSince1970: recordedEpoch)

        let durationSec = max(
            0.5,
            (metadata["duration_sec"] as? Double)
                ?? (metadata["duration_sec"] as? NSNumber)?.doubleValue
                ?? 0
        )

        let explicitHighlight = (metadata["is_highlight"] as? Bool)
            ?? ((metadata["is_highlight"] as? NSNumber)?.boolValue ?? false)
        let offsets = (metadata["highlight_offsets"] as? [Double])
            ?? ((metadata["highlight_offsets"] as? [NSNumber])?.map { $0.doubleValue } ?? [])
        let rawNote = (metadata["highlight_note"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let resolvedHighlight = explicitHighlight || !offsets.isEmpty || !rawNote.isEmpty
        let resolvedNote: String
        if !rawNote.isEmpty {
            resolvedNote = rawNote
        } else if !offsets.isEmpty {
            let markers = offsets.map { offset -> String in
                let total = max(0, Int(offset.rounded()))
                return String(format: "%02d:%02d", total / 60, total % 60)
            }.joined(separator: ", ")
            resolvedNote = "腕上标重点 @ \(markers)"
        } else {
            resolvedNote = ""
        }

        let trimmedDevice = (metadata["device_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedDevice = trimmedDevice.isEmpty ? "Apple Watch" : trimmedDevice
        let sessionLabel = (metadata["session_label"] as? String) ?? "Apple Watch"
        let sessionId = (metadata["session_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let item = ChunkQueueItem(
            chunkId: chunkId,
            fileName: fileName,
            recordedAt: recordedAt,
            durationSec: durationSec,
            savedSilenceSec: 0,
            isHighlight: resolvedHighlight,
            highlightNote: resolvedNote,
            deviceName: resolvedDevice,
            deviceType: "apple_watch",
            sessionId: (sessionId?.isEmpty == false) ? sessionId : nil,
            sessionLabel: sessionLabel,
            forceTranscribe: true,
            transport: "watch_connectivity"
        )
        let inserted = try queueStore.enqueueAudio(item)
        if !inserted {
            try? fm.removeItem(at: destinationURL)
        }
        return (item, inserted)
    }

    private func handleIncomingControlPayload(_ payload: [String: Any]) {
        let type = (payload["type"] as? String)?.lowercased() ?? ""
        switch type {
        case "highlight":
            let rawId = (payload["id"] as? String) ?? ""
            let highlightId = UUID(uuidString: rawId) ?? UUID()
            let epoch = (payload["timestamp"] as? Double)
                ?? (payload["timestamp"] as? NSNumber)?.doubleValue
                ?? Date().timeIntervalSince1970
            let rawNote = (payload["note"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let note = rawNote.isEmpty ? "Apple Watch 腕上重点" : rawNote
            let item = HighlightQueueItem(
                id: highlightId,
                timestamp: Date(timeIntervalSince1970: epoch),
                note: note
            )
            do {
                let inserted = try queueStore.enqueueHighlight(item)
                if inserted {
                    receivedHighlightsCount += 1
                    lastReceivedAt = Date()
                    lastReceivedSummary = "已接收 Apple Watch 重点标记"
                    lastErrorMessage = nil
                    onRelayUpdated("已接收 Apple Watch 重点标记")
                }
            } catch {
                lastErrorMessage = "保存手表重点失败：\(error.localizedDescription)"
            }
        default:
            break
        }
    }
}

#if canImport(WatchConnectivity)
extension WatchRelayManager: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let paired = session.isPaired
        let installed = session.isWatchAppInstalled
        let reachable = session.isReachable
        let errText = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPaired = paired
            self.isWatchAppInstalled = installed
            self.isReachable = reachable
            if let errText {
                self.lastErrorMessage = errText
            }
            if activationState == .activated {
                self.pushCompanionStatusToWatch(
                    macConnected: self.lastKnownMacConnected,
                    pendingCount: self.lastKnownPendingCount
                )
            }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        // Required on iOS for multi-watch switching.
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        let paired = session.isPaired
        let installed = session.isWatchAppInstalled
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPaired = paired
            self.isWatchAppInstalled = installed
            self.isReachable = reachable
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            self?.isReachable = reachable
        }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        // Hold a short background assertion when woken in background so iPhone finishes persisting
        // AND dispatches Bonjour upload to Mac before iOS suspends the process.
        let bgTask = OneShotBackgroundTask(name: "EchoBeanWatchFileRelay")
        let metadata = file.metadata ?? [:]
        do {
            let result = try Self.persistIncomingWatchFile(
                sourceURL: file.fileURL,
                metadata: metadata,
                queueStore: queueStore
            )
            Task { @MainActor [weak self] in
                defer {
                    // Allow a brief grace window for URLSession upload kick-off before ending assertion.
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        bgTask.end()
                    }
                }
                guard let self else { return }
                if result.inserted {
                    self.receivedRecordingsCount += 1
                    self.lastReceivedAt = Date()
                    let durationLabel = EchoBeanTheme.formatChineseDuration(result.chunk.durationSec)
                    self.lastReceivedSummary = "最近收到 Watch 录音（\(durationLabel)）"
                    self.lastErrorMessage = nil
                    self.onRelayUpdated("已收到 Apple Watch 录音（\(durationLabel)）")
                }
            }
        } catch {
            let msg = error.localizedDescription
            Task { @MainActor [weak self] in
                defer { bgTask.end() }
                self?.lastErrorMessage = "接收手表录音失败：\(msg)"
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        // Extract sendable primitives before hopping to MainActor.
        let type = userInfo["type"] as? String ?? ""
        let id = userInfo["id"] as? String ?? ""
        let note = userInfo["note"] as? String ?? ""
        let timestamp = (userInfo["timestamp"] as? Double)
            ?? (userInfo["timestamp"] as? NSNumber)?.doubleValue
            ?? Date().timeIntervalSince1970
        Task { @MainActor [weak self] in
            self?.handleIncomingControlPayload([
                "type": type,
                "id": id,
                "note": note,
                "timestamp": timestamp
            ])
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let type = message["type"] as? String ?? ""
        let id = message["id"] as? String ?? ""
        let note = message["note"] as? String ?? ""
        let timestamp = (message["timestamp"] as? Double)
            ?? (message["timestamp"] as? NSNumber)?.doubleValue
            ?? Date().timeIntervalSince1970
        Task { @MainActor [weak self] in
            self?.handleIncomingControlPayload([
                "type": type,
                "id": id,
                "note": note,
                "timestamp": timestamp
            ])
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let type = (message["type"] as? String)?.lowercased() ?? ""
        if type == "ping" {
            Task { @MainActor [weak self] in
                let macReady = self?.lastKnownMacConnected ?? false
                let pending = self?.lastKnownPendingCount ?? 0
                replyHandler([
                    "ok": true,
                    "mac_connected": macReady,
                    "pending_count": pending
                ])
            }
            return
        }

        let id = message["id"] as? String ?? ""
        let note = message["note"] as? String ?? ""
        let timestamp = (message["timestamp"] as? Double)
            ?? (message["timestamp"] as? NSNumber)?.doubleValue
            ?? Date().timeIntervalSince1970
        Task { @MainActor [weak self] in
            self?.handleIncomingControlPayload([
                "type": type,
                "id": id,
                "note": note,
                "timestamp": timestamp
            ])
            replyHandler(["ok": true])
        }
    }
}
#endif
