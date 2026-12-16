import AVFoundation
import Foundation
import WatchConnectivity
import WatchKit

/// Captures compact 16kHz mono AAC/M4A voice memos on Apple Watch with live audio metering,
/// wrist highlight bookmarking, and resilient WatchConnectivity file transfer to iPhone `EchoBean`.
@MainActor
final class WatchRecorderManager: NSObject, ObservableObject {
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var meterLevels: [CGFloat] = [0.16, 0.22, 0.28, 0.22, 0.16]
    @Published private(set) var currentHighlightOffsets: [TimeInterval] = []
    @Published private(set) var pendingTransferCount: Int = 0
    @Published private(set) var isCompanionReachable: Bool = false
    @Published private(set) var isMacConnectedOnPhone: Bool = false
    @Published private(set) var statusBanner: String?
    @Published private(set) var errorMessage: String?

    private struct PendingRecordingMetadata: Codable {
        let chunkId: String
        let fileName: String
        let recordedAt: Double
        let durationSec: Double
        let isHighlight: Bool
        let highlightOffsets: [Double]
        let highlightNote: String
        let deviceName: String

        func toTransferMetadata() -> [String: Any] {
            [
                "chunk_id": chunkId,
                "recorded_at": recordedAt,
                "duration_sec": durationSec,
                "is_highlight": isHighlight,
                "highlight_offsets": highlightOffsets,
                "highlight_note": highlightNote,
                "device_name": deviceName,
                "session_label": "Apple Watch"
            ]
        }
    }

    private var audioRecorder: AVAudioRecorder?
    private var meterTimer: Timer?
    private var activeChunkId: UUID?
    private var activeFileURL: URL?
    private var recordingStartedAt: Date?
    private var bannerClearTask: Task<Void, Never>?

    private let recordingsDirectory: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("WatchRecordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    override init() {
        super.init()
        activateWatchConnectivity()
        refreshPendingTransfersCount()
    }

    deinit {
        meterTimer?.invalidate()
        bannerClearTask?.cancel()
    }

    // MARK: - Recording Controls

    func toggleRecording() {
        if isRecording {
            stopRecordingAndQueueTransfer()
        } else {
            Task {
                await startRecording()
            }
        }
    }

    func startRecording() async {
        guard !isRecording else { return }
        errorMessage = nil

        let granted = await requestMicrophonePermissionIfNeeded()
        guard granted else {
            WKInterfaceDevice.current().play(.failure)
            errorMessage = "请在手表设置中开启麦克风权限"
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [])
            try session.setActive(true)

            let chunkId = UUID()
            let fileURL = recordingsDirectory.appendingPathComponent("\(chunkId.uuidString.lowercased()).m4a", isDirectory: false)

            // 16kHz mono AAC @ 32kbps: crisp speech for SenseVoice/Whisper, ~240 KB/min for fast WatchConnectivity transfer.
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 16_000.0,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
                AVEncoderBitRateKey: 32_000
            ]

            let recorder = try AVAudioRecorder(url: fileURL, settings: settings)
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            guard recorder.record() else {
                throw NSError(
                    domain: "EchoBeanWatch.Recorder",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "无法启动麦克风录音"]
                )
            }

            audioRecorder = recorder
            activeChunkId = chunkId
            activeFileURL = fileURL
            recordingStartedAt = Date()
            elapsedSeconds = 0
            currentHighlightOffsets = []
            isRecording = true
            WKInterfaceDevice.current().play(.start)
            startMeterTimer()
        } catch {
            WKInterfaceDevice.current().play(.failure)
            errorMessage = "录音启动失败：\(error.localizedDescription)"
            cleanupActiveRecorderState()
        }
    }

    func stopRecordingAndQueueTransfer() {
        guard isRecording else { return }
        stopMeterTimer()

        let finalDuration = max(elapsedSeconds, audioRecorder?.currentTime ?? 0)
        let startedAt = recordingStartedAt ?? Date()
        let chunkId = activeChunkId ?? UUID()
        let fileURL = activeFileURL
        let offsets = currentHighlightOffsets

        audioRecorder?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        cleanupActiveRecorderState()

        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else {
            WKInterfaceDevice.current().play(.failure)
            errorMessage = "未保存有效音频"
            return
        }

        if finalDuration < 0.4 {
            try? FileManager.default.removeItem(at: fileURL)
            showTemporaryBanner("录音过短，已忽略")
            refreshPendingTransfersCount()
            return
        }

        let highlightNote: String
        if !offsets.isEmpty {
            let formatted = offsets.map { Self.formatDuration($0) }.joined(separator: ", ")
            highlightNote = "腕上标重点 @ \(formatted)"
        } else {
            highlightNote = ""
        }

        let metadata = PendingRecordingMetadata(
            chunkId: chunkId.uuidString,
            fileName: fileURL.lastPathComponent,
            recordedAt: startedAt.timeIntervalSince1970,
            durationSec: finalDuration,
            isHighlight: !offsets.isEmpty,
            highlightOffsets: offsets,
            highlightNote: highlightNote,
            deviceName: "Apple Watch"
        )

        persistMetadataSidecar(metadata, forAudioURL: fileURL)
        enqueueFileTransferIfPossible(audioURL: fileURL, metadata: metadata)
        refreshPendingTransfersCount()

        WKInterfaceDevice.current().play(.success)
        showTemporaryBanner(isCompanionReachable ? "已发往 iPhone" : "已存本地，靠近 iPhone 自动传")
    }

    /// Marks a highlight timestamp during recording (or sends an instant standalone highlight bookmark when idle).
    func markHighlight() {
        WKInterfaceDevice.current().play(.click)

        if isRecording {
            currentHighlightOffsets.append(elapsedSeconds)
            showTemporaryBanner("★ 已标重点 \(Self.formatDuration(elapsedSeconds))")
            return
        }

        // Standalone instant highlight bookmark sent via WatchConnectivity.
        let payload: [String: Any] = [
            "type": "highlight",
            "id": UUID().uuidString,
            "timestamp": Date().timeIntervalSince1970,
            "note": "Apple Watch 腕上重点"
        ]
        if WCSession.isSupported(), WCSession.default.activationState == .activated {
            if WCSession.default.isReachable {
                WCSession.default.sendMessage(payload, replyHandler: nil) { _ in
                    WCSession.default.transferUserInfo(payload)
                }
            } else {
                WCSession.default.transferUserInfo(payload)
            }
            WKInterfaceDevice.current().play(.success)
            showTemporaryBanner("★ 重点已发往 iPhone")
        } else {
            showTemporaryBanner("正在连接 iPhone…")
        }
    }

    // MARK: - Formatting

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let minutes = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", minutes, secs)
    }

    // MARK: - Permissions & Metering

    private func requestMicrophonePermissionIfNeeded() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return await AVAudioApplication.requestRecordPermission()
        }
    }

    private func startMeterTimer() {
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleAudioMeter()
            }
        }
    }

    private func stopMeterTimer() {
        meterTimer?.invalidate()
        meterTimer = nil
    }

    private func sampleAudioMeter() {
        guard let recorder = audioRecorder, recorder.isRecording else { return }
        recorder.updateMeters()
        elapsedSeconds = recorder.currentTime

        let power = recorder.averagePower(forChannel: 0) // -160 ... 0 dBFS
        let clamped = max(-55.0, min(0.0, power))
        let normalized = CGFloat((clamped + 55.0) / 55.0)
        let boosted = max(0.14, min(1.0, pow(normalized, 1.35)))

        var next = meterLevels
        if next.count == 5 {
            next.removeFirst()
            next.append(boosted)
            meterLevels = next
        } else {
            meterLevels = [0.18, 0.25, boosted, 0.25, 0.18]
        }
    }

    private func cleanupActiveRecorderState() {
        audioRecorder = nil
        activeChunkId = nil
        activeFileURL = nil
        recordingStartedAt = nil
        isRecording = false
        meterLevels = [0.16, 0.22, 0.28, 0.22, 0.16]
    }

    private func showTemporaryBanner(_ text: String) {
        bannerClearTask?.cancel()
        statusBanner = text
        bannerClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.statusBanner == text {
                self.statusBanner = nil
            }
        }
    }

    // MARK: - WatchConnectivity Queue & Persistence

    private func activateWatchConnectivity() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        isCompanionReachable = session.isReachable
        applyApplicationContext(session.receivedApplicationContext)
    }

    private func sidecarURL(forAudioURL audioURL: URL) -> URL {
        audioURL.deletingPathExtension().appendingPathExtension("json")
    }

    private func persistMetadataSidecar(_ metadata: PendingRecordingMetadata, forAudioURL audioURL: URL) {
        if let data = try? JSONEncoder().encode(metadata) {
            try? data.write(to: sidecarURL(forAudioURL: audioURL), options: [.atomic])
        }
    }

    private func loadMetadataSidecar(forAudioURL audioURL: URL) -> PendingRecordingMetadata {
        let url = sidecarURL(forAudioURL: audioURL)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PendingRecordingMetadata.self, from: data) {
            return decoded
        }
        let chunkId = audioURL.deletingPathExtension().lastPathComponent
        return PendingRecordingMetadata(
            chunkId: UUID(uuidString: chunkId)?.uuidString ?? UUID().uuidString,
            fileName: audioURL.lastPathComponent,
            recordedAt: Date().timeIntervalSince1970,
            durationSec: 1.0,
            isHighlight: false,
            highlightOffsets: [],
            highlightNote: "",
            deviceName: "Apple Watch"
        )
    }

    private func enqueueFileTransferIfPossible(audioURL: URL, metadata: PendingRecordingMetadata) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        let alreadyQueued = WCSession.default.outstandingFileTransfers.contains {
            $0.file.fileURL.lastPathComponent == audioURL.lastPathComponent
        }
        guard !alreadyQueued else { return }
        WCSession.default.transferFile(audioURL, metadata: metadata.toTransferMetadata())
    }

    private func flushPendingLocalFiles() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else {
            refreshPendingTransfersCount()
            return
        }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: recordingsDirectory, includingPropertiesForKeys: nil) else {
            refreshPendingTransfersCount()
            return
        }
        for fileURL in files where fileURL.pathExtension.lowercased() == "m4a" {
            if fileURL == activeFileURL && isRecording { continue }
            let meta = loadMetadataSidecar(forAudioURL: fileURL)
            enqueueFileTransferIfPossible(audioURL: fileURL, metadata: meta)
        }
        refreshPendingTransfersCount()
    }

    private func refreshPendingTransfersCount() {
        let fm = FileManager.default
        let localAudioFiles = (try? fm.contentsOfDirectory(at: recordingsDirectory, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension.lowercased() == "m4a" && !($0 == activeFileURL && isRecording) } ?? []
        let outstanding = WCSession.isSupported() ? WCSession.default.outstandingFileTransfers.count : 0
        pendingTransferCount = max(localAudioFiles.count, outstanding)
    }

    private func applyApplicationContext(_ context: [String: Any]) {
        if let macConnected = context["mac_connected"] as? Bool {
            isMacConnectedOnPhone = macConnected
        } else if let macNum = context["mac_connected"] as? NSNumber {
            isMacConnectedOnPhone = macNum.boolValue
        }
    }
}

extension WatchRecorderManager: AVAudioRecorderDelegate {
    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
        let msg = error?.localizedDescription ?? "音频编码中断"
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.stopMeterTimer()
            self.cleanupActiveRecorderState()
            self.errorMessage = msg
            WKInterfaceDevice.current().play(.failure)
        }
    }
}

extension WatchRecorderManager: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let reachable = session.isReachable
        let macConnected = (session.receivedApplicationContext["mac_connected"] as? Bool)
            ?? (session.receivedApplicationContext["mac_connected"] as? NSNumber)?.boolValue
            ?? false
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isCompanionReachable = reachable
            self.isMacConnectedOnPhone = macConnected
            if activationState == .activated {
                self.flushPendingLocalFiles()
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isCompanionReachable = reachable
            if reachable {
                self.flushPendingLocalFiles()
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let macConnected = (applicationContext["mac_connected"] as? Bool)
            ?? (applicationContext["mac_connected"] as? NSNumber)?.boolValue
            ?? false
        Task { @MainActor [weak self] in
            self?.isMacConnectedOnPhone = macConnected
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: (any Error)?) {
        let transferredFileURL = fileTransfer.file.fileURL
        let succeeded = (error == nil)
        Task { @MainActor [weak self] in
            guard let self else { return }
            if succeeded {
                let fm = FileManager.default
                try? fm.removeItem(at: transferredFileURL)
                try? fm.removeItem(at: self.sidecarURL(forAudioURL: transferredFileURL))
            }
            self.refreshPendingTransfersCount()
        }
    }
}
