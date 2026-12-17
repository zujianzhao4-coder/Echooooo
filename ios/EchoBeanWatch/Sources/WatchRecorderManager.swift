import AVFoundation
import Foundation
import WatchConnectivity
import WatchKit

/// Captures compact 16kHz mono AAC/M4A voice memos on Apple Watch with pause/resume,
/// automatic 120s rolling chunk rotation (crash-safe `.tmp.m4a -> .m4a`), bounded O(1) metering,
/// wrist highlight bookmarking, and background-serialized WatchConnectivity transfer to iPhone.
@MainActor
final class WatchRecorderManager: NSObject, ObservableObject {
    static let meterBarCount = 9
    static let autoRotateChunkSeconds: TimeInterval = 120.0
    private static let maxHighlightsPerChunk = 200

    @Published private(set) var isRecording: Bool = false
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var elapsedWholeSeconds: Int = 0
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var meterLevels: [CGFloat] = Array(repeating: 0.16, count: meterBarCount)
    @Published private(set) var currentHighlightOffsets: [TimeInterval] = []
    @Published private(set) var currentHighlightTimestamps: [TimeInterval] = []
    @Published private(set) var pendingTransferCount: Int = 0
    @Published private(set) var isCompanionReachable: Bool = false
    @Published private(set) var isMacConnectedOnPhone: Bool = false
    @Published private(set) var statusBanner: String?
    @Published private(set) var errorMessage: String?

    var hasActiveSession: Bool {
        isRecording || isPaused
    }

    private struct PendingRecordingMetadata: Codable, Sendable {
        let chunkId: String
        let fileName: String
        let recordedAt: Double
        let durationSec: Double
        let isHighlight: Bool
        let highlightOffsets: [Double]
        let highlightTimestamps: [Double]?
        let highlightNote: String
        let deviceName: String

        func toTransferMetadata() -> [String: Any] {
            var dict: [String: Any] = [
                "chunk_id": chunkId,
                "recorded_at": recordedAt,
                "duration_sec": durationSec,
                "is_highlight": isHighlight,
                "highlight_offsets": highlightOffsets,
                "highlight_count": highlightOffsets.count,
                "highlight_note": highlightNote,
                "device_name": deviceName,
                "session_label": "Apple Watch"
            ]
            if let highlightTimestamps, !highlightTimestamps.isEmpty {
                dict["highlight_timestamps"] = highlightTimestamps
            }
            return dict
        }
    }

    private let ioQueue = DispatchQueue(
        label: "com.echobean.watch.io",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )

    private var audioRecorder: AVAudioRecorder?
    private var meterTimer: Timer?
    private var activeChunkId: UUID?
    private var activeTempFileURL: URL?
    private var activeFinalFileName: String?
    private var chunkStartedAt: Date?
    private var sessionAccumulatedSeconds: TimeInterval = 0
    private var totalSessionHighlightsCount: Int = 0
    private var isLuminanceReduced: Bool = false

    // Fixed-capacity O(1) circular ring buffer for watch meter bars.
    private var meterRing: [CGFloat] = Array(repeating: 0.16, count: meterBarCount)
    private var meterWriteIndex: Int = 0

    private var bannerClearTask: Task<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?

    private nonisolated let recordingsDirectory: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("WatchRecordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    override init() {
        super.init()
        installAudioSessionObservers()
        activateWatchConnectivity()
        cleanupStaleFilesAndRefreshCountAsync()
    }

    deinit {
        meterTimer?.invalidate()
        bannerClearTask?.cancel()
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = routeChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = mediaResetObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func setLuminanceReduced(_ reduced: Bool) {
        isLuminanceReduced = reduced
    }

    private func installAudioSessionObservers() {
        let session = AVAudioSession.sharedInstance()

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            Task { @MainActor [weak self] in
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                    return
                }
                if type == .began, self.hasActiveSession {
                    self.stopRecordingAndQueueTransfer(interrupted: true)
                }
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            Task { @MainActor [weak self] in
                guard let self, self.isRecording, let reasonRaw else { return }
                let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw)
                if reason == .oldDeviceUnavailable, self.audioRecorder?.isRecording != true {
                    self.stopRecordingAndQueueTransfer(interrupted: true)
                }
            }
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.hasActiveSession else { return }
                self.stopRecordingAndQueueTransfer(interrupted: true)
            }
        }
    }

    // MARK: - Recording Controls

    func toggleRecording() {
        if hasActiveSession {
            stopRecordingAndQueueTransfer()
        } else {
            Task {
                await startRecording()
            }
        }
    }

    func togglePause() {
        guard hasActiveSession else { return }
        if isPaused {
            resumeRecording()
        } else {
            pauseRecording()
        }
    }

    func startRecording() async {
        guard !hasActiveSession else { return }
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

            sessionAccumulatedSeconds = 0
            totalSessionHighlightsCount = 0
            elapsedSeconds = 0
            elapsedWholeSeconds = 0
            resetMeterRing()

            try openNextChunkRecorder()

            isRecording = true
            isPaused = false
            WKInterfaceDevice.current().play(.start)
            startMeterTimer()
        } catch {
            WKInterfaceDevice.current().play(.failure)
            errorMessage = "录音启动失败：\(error.localizedDescription)"
            cleanupActiveRecorderState(resetSession: true)
        }
    }

    func pauseRecording() {
        guard isRecording, !isPaused, let recorder = audioRecorder else { return }
        recorder.pause()
        stopMeterTimer()
        isRecording = false
        isPaused = true
        resetMeterRing()
        WKInterfaceDevice.current().play(.stop)
        showTemporaryBanner("已暂停")
    }

    func resumeRecording() {
        guard isPaused else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            if let recorder = audioRecorder, recorder.record() {
                isPaused = false
                isRecording = true
                WKInterfaceDevice.current().play(.start)
                startMeterTimer()
                showTemporaryBanner("继续录音")
            } else {
                try openNextChunkRecorder()
                isPaused = false
                isRecording = true
                WKInterfaceDevice.current().play(.start)
                startMeterTimer()
            }
        } catch {
            WKInterfaceDevice.current().play(.failure)
            errorMessage = "恢复录音失败"
            stopRecordingAndQueueTransfer(interrupted: true)
        }
    }

    func stopRecordingAndQueueTransfer(interrupted: Bool = false) {
        guard hasActiveSession else { return }
        stopMeterTimer()

        let currentChunkTime = audioRecorder?.currentTime ?? 0
        let finalChunkDuration = max(currentChunkTime, max(0, elapsedSeconds - sessionAccumulatedSeconds))
        let startedAt = chunkStartedAt ?? Date()
        let chunkId = activeChunkId ?? UUID()
        let tempURL = activeTempFileURL
        let finalFileName = activeFinalFileName
        let offsets = currentHighlightOffsets
        let timestamps = currentHighlightTimestamps

        audioRecorder?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        cleanupActiveRecorderState(resetSession: true)

        guard let tempURL, let finalFileName else {
            if !interrupted {
                WKInterfaceDevice.current().play(.failure)
                errorMessage = "未保存有效音频"
            }
            return
        }

        finalizeAndQueueChunkAsync(
            chunkId: chunkId,
            tempURL: tempURL,
            finalFileName: finalFileName,
            startedAt: startedAt,
            durationSec: finalChunkDuration,
            offsets: offsets,
            timestamps: timestamps,
            isRotation: false,
            interrupted: interrupted
        )
    }

    /// Marks a highlight timestamp during recording (or sends an instant standalone highlight bookmark when idle).
    func markHighlight() {
        WKInterfaceDevice.current().play(.click)

        if hasActiveSession {
            let offset = max(elapsedSeconds, sessionAccumulatedSeconds + (audioRecorder?.currentTime ?? 0))
            if currentHighlightOffsets.count < Self.maxHighlightsPerChunk {
                currentHighlightOffsets.append(offset)
                currentHighlightTimestamps.append(Date().timeIntervalSince1970)
                totalSessionHighlightsCount += 1
            }
            showTemporaryBanner("★ 已标高光 \(Self.formatDuration(offset))")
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

    // MARK: - Rolling Chunk Rotation (Crash-Safe Long Recording)

    private func openNextChunkRecorder() throws {
        let chunkId = UUID()
        let finalFileName = "\(chunkId.uuidString.lowercased()).m4a"
        let tempFileName = ".\(chunkId.uuidString.lowercased()).tmp.m4a"
        let tempURL = recordingsDirectory.appendingPathComponent(tempFileName, isDirectory: false)

        // 16kHz mono AAC @ 32kbps: crisp speech for SenseVoice/Whisper, ~240 KB/min for fast WatchConnectivity transfer.
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            AVEncoderBitRateKey: 32_000
        ]

        let recorder = try AVAudioRecorder(url: tempURL, settings: settings)
        recorder.delegate = self
        recorder.isMeteringEnabled = true
        guard recorder.prepareToRecord(), recorder.record() else {
            throw NSError(
                domain: "EchoBeanWatch.Recorder",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "无法启动麦克风录音"]
            )
        }

        audioRecorder = recorder
        activeChunkId = chunkId
        activeTempFileURL = tempURL
        activeFinalFileName = finalFileName
        chunkStartedAt = Date()
        currentHighlightOffsets = []
        currentHighlightTimestamps = []
    }

    private func rotateActiveChunkIfNeeded(currentChunkDuration: TimeInterval) {
        guard isRecording, !isPaused, currentChunkDuration >= Self.autoRotateChunkSeconds else { return }

        let oldChunkId = activeChunkId ?? UUID()
        let oldTempURL = activeTempFileURL
        let oldFinalFileName = activeFinalFileName
        let oldStartedAt = chunkStartedAt ?? Date()
        let oldOffsets = currentHighlightOffsets
        let oldTimestamps = currentHighlightTimestamps

        audioRecorder?.stop()
        audioRecorder = nil
        sessionAccumulatedSeconds += currentChunkDuration

        do {
            try openNextChunkRecorder()
        } catch {
            // If opening next chunk fails, finish session gracefully without losing the sealed chunk.
            stopMeterTimer()
            cleanupActiveRecorderState(resetSession: true)
            errorMessage = "分段切换中断，前段已安全保存"
        }

        if let oldTempURL, let oldFinalFileName {
            finalizeAndQueueChunkAsync(
                chunkId: oldChunkId,
                tempURL: oldTempURL,
                finalFileName: oldFinalFileName,
                startedAt: oldStartedAt,
                durationSec: currentChunkDuration,
                offsets: oldOffsets,
                timestamps: oldTimestamps,
                isRotation: true,
                interrupted: false
            )
        }
    }

    private func finalizeAndQueueChunkAsync(
        chunkId: UUID,
        tempURL: URL,
        finalFileName: String,
        startedAt: Date,
        durationSec: TimeInterval,
        offsets: [TimeInterval],
        timestamps: [TimeInterval],
        isRotation: Bool,
        interrupted: Bool
    ) {
        let dir = recordingsDirectory
        ioQueue.async { [weak self] in
            let fm = FileManager.default
            guard fm.fileExists(atPath: tempURL.path) else {
                Task { @MainActor [weak self] in
                    if !isRotation {
                        WKInterfaceDevice.current().play(.failure)
                        self?.errorMessage = "未保存有效音频"
                    }
                    self?.refreshPendingTransfersCountAsync()
                }
                return
            }

            let fileSize = (try? fm.attributesOfItem(atPath: tempURL.path)[.size] as? NSNumber)?.intValue ?? 0
            if durationSec < 0.4 || fileSize <= 256 {
                try? fm.removeItem(at: tempURL)
                Task { @MainActor [weak self] in
                    if !isRotation {
                        self?.showTemporaryBanner(interrupted ? "中断，片段过短已忽略" : "录音过短，已忽略")
                    }
                    self?.refreshPendingTransfersCountAsync()
                }
                return
            }

            let finalURL = dir.appendingPathComponent(finalFileName, isDirectory: false)
            if fm.fileExists(atPath: finalURL.path) {
                try? fm.removeItem(at: finalURL)
            }
            do {
                try fm.moveItem(at: tempURL, to: finalURL)
            } catch {
                Task { @MainActor [weak self] in
                    if !isRotation {
                        self?.errorMessage = "保存音频失败"
                    }
                }
                return
            }

            let highlightNote: String
            if !offsets.isEmpty {
                let formatted = offsets.prefix(12).map { Self.formatDuration($0) }.joined(separator: ", ")
                highlightNote = "腕上标记高光 @ \(formatted)"
            } else {
                highlightNote = ""
            }

            let metadata = PendingRecordingMetadata(
                chunkId: chunkId.uuidString,
                fileName: finalFileName,
                recordedAt: startedAt.timeIntervalSince1970,
                durationSec: durationSec,
                isHighlight: !offsets.isEmpty,
                highlightOffsets: offsets,
                highlightTimestamps: timestamps.isEmpty ? nil : timestamps,
                highlightNote: highlightNote,
                deviceName: "Apple Watch"
            )

            Self.persistMetadataSidecarSync(metadata, forAudioURL: finalURL)

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.enqueueFileTransferIfPossible(audioURL: finalURL, metadata: metadata)
                self.refreshPendingTransfersCountAsync()

                if isRotation {
                    self.showTemporaryBanner("前 2 分钟已静默保存")
                } else {
                    WKInterfaceDevice.current().play(.success)
                    if interrupted {
                        self.showTemporaryBanner("中断，已安全保存当前段")
                    } else {
                        self.showTemporaryBanner(self.isCompanionReachable ? "已静默传往 iPhone" : "已存本地，靠近自动传")
                    }
                }
            }
        }
    }

    // MARK: - Formatting

    nonisolated static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    // MARK: - Permissions & Low-Power Metering (10Hz O(1) Ring)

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
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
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
        let chunkElapsed = recorder.currentTime
        let totalElapsed = sessionAccumulatedSeconds + chunkElapsed
        elapsedSeconds = totalElapsed

        let whole = max(0, Int(totalElapsed))
        if elapsedWholeSeconds != whole {
            elapsedWholeSeconds = whole
        }

        // Auto-rotate every 2 minutes for zero-loss long recordings.
        if chunkElapsed >= Self.autoRotateChunkSeconds {
            rotateActiveChunkIfNeeded(currentChunkDuration: chunkElapsed)
            return
        }

        // Conserve watchOS GPU/battery during Always-On Display reduced luminance.
        guard !isLuminanceReduced else { return }

        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0) // -160 ... 0 dBFS
        let clamped = max(-55.0, min(0.0, power))
        let normalized = CGFloat((clamped + 55.0) / 55.0)
        let boosted = max(0.14, min(1.0, pow(normalized, 1.35)))

        meterRing[meterWriteIndex] = boosted
        meterWriteIndex = (meterWriteIndex + 1) % Self.meterBarCount

        var ordered: [CGFloat] = []
        ordered.reserveCapacity(Self.meterBarCount)
        ordered.append(contentsOf: meterRing[meterWriteIndex..<Self.meterBarCount])
        if meterWriteIndex > 0 {
            ordered.append(contentsOf: meterRing[0..<meterWriteIndex])
        }
        meterLevels = ordered
    }

    private func resetMeterRing() {
        for idx in 0..<Self.meterBarCount {
            meterRing[idx] = 0.16
        }
        meterWriteIndex = 0
        meterLevels = meterRing
    }

    private func cleanupActiveRecorderState(resetSession: Bool) {
        audioRecorder = nil
        activeChunkId = nil
        activeTempFileURL = nil
        activeFinalFileName = nil
        chunkStartedAt = nil
        isRecording = false
        isPaused = false
        currentHighlightOffsets = []
        currentHighlightTimestamps = []
        resetMeterRing()
        if resetSession {
            sessionAccumulatedSeconds = 0
            totalSessionHighlightsCount = 0
            elapsedSeconds = 0
            elapsedWholeSeconds = 0
        }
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

    // MARK: - WatchConnectivity Queue & Background Disk I/O

    private func activateWatchConnectivity() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        isCompanionReachable = session.isReachable
        applyApplicationContext(session.receivedApplicationContext)
    }

    private nonisolated static func sidecarURL(forAudioURL audioURL: URL) -> URL {
        audioURL.deletingPathExtension().appendingPathExtension("json")
    }

    private nonisolated static func persistMetadataSidecarSync(_ metadata: PendingRecordingMetadata, forAudioURL audioURL: URL) {
        if let data = try? JSONEncoder().encode(metadata) {
            try? data.write(to: sidecarURL(forAudioURL: audioURL), options: [.atomic])
        }
    }

    private nonisolated static func loadMetadataSidecarSync(forAudioURL audioURL: URL) -> PendingRecordingMetadata {
        let url = sidecarURL(forAudioURL: audioURL)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PendingRecordingMetadata.self, from: data) {
            return decoded
        }
        let chunkId = audioURL.deletingPathExtension().lastPathComponent
        let size = (try? FileManager.default.attributesOfItem(atPath: audioURL.path)[.size] as? NSNumber)?.intValue ?? 0
        let estimatedDur = max(1.0, Double(size) / 4_000.0)
        return PendingRecordingMetadata(
            chunkId: UUID(uuidString: chunkId)?.uuidString ?? UUID().uuidString,
            fileName: audioURL.lastPathComponent,
            recordedAt: Date().timeIntervalSince1970,
            durationSec: estimatedDur,
            isHighlight: false,
            highlightOffsets: [],
            highlightTimestamps: nil,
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

    private func cleanupStaleFilesAndRefreshCountAsync() {
        let dir = recordingsDirectory
        let activeTemp = activeTempFileURL
        ioQueue.async { [weak self] in
            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                for url in files {
                    if let activeTemp, url.standardizedFileURL == activeTemp.standardizedFileURL { continue }
                    let name = url.lastPathComponent
                    if name.contains(".tmp.") || name.hasSuffix(".tmp") {
                        try? fm.removeItem(at: url)
                    } else if url.pathExtension.lowercased() == "m4a" {
                        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        if size <= 256 {
                            try? fm.removeItem(at: url)
                            try? fm.removeItem(at: Self.sidecarURL(forAudioURL: url))
                        }
                    }
                }
            }
            Task { @MainActor [weak self] in
                self?.refreshPendingTransfersCountAsync()
            }
        }
    }

    private func flushPendingLocalFilesAsync() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else {
            refreshPendingTransfersCountAsync()
            return
        }
        let dir = recordingsDirectory
        let activeTemp = activeTempFileURL
        ioQueue.async { [weak self] in
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
                Task { @MainActor [weak self] in
                    self?.refreshPendingTransfersCountAsync()
                }
                return
            }
            var ready: [(URL, PendingRecordingMetadata)] = []
            for fileURL in files where fileURL.pathExtension.lowercased() == "m4a" {
                let name = fileURL.lastPathComponent
                if name.contains(".tmp.") { continue }
                if let activeTemp, fileURL.standardizedFileURL == activeTemp.standardizedFileURL { continue }
                let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size <= 256 {
                    try? fm.removeItem(at: fileURL)
                    try? fm.removeItem(at: Self.sidecarURL(forAudioURL: fileURL))
                    continue
                }
                ready.append((fileURL, Self.loadMetadataSidecarSync(forAudioURL: fileURL)))
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for (url, meta) in ready {
                    self.enqueueFileTransferIfPossible(audioURL: url, metadata: meta)
                }
                self.refreshPendingTransfersCountAsync()
            }
        }
    }

    private func refreshPendingTransfersCountAsync() {
        let dir = recordingsDirectory
        let activeTemp = activeTempFileURL
        ioQueue.async { [weak self] in
            let fm = FileManager.default
            let localCount = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
                .filter { url in
                    let name = url.lastPathComponent
                    guard url.pathExtension.lowercased() == "m4a", !name.contains(".tmp.") else { return false }
                    if let activeTemp, url.standardizedFileURL == activeTemp.standardizedFileURL { return false }
                    return true
                }
                .count ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                let outstanding = WCSession.isSupported() ? WCSession.default.outstandingFileTransfers.count : 0
                self.pendingTransferCount = max(localCount, outstanding)
            }
        }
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
            if self.hasActiveSession {
                self.stopRecordingAndQueueTransfer(interrupted: true)
            } else {
                self.stopMeterTimer()
                self.cleanupActiveRecorderState(resetSession: true)
            }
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
                self.flushPendingLocalFilesAsync()
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isCompanionReachable = reachable
            if reachable {
                self.flushPendingLocalFilesAsync()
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
        ioQueue.async { [weak self] in
            if succeeded {
                let fm = FileManager.default
                try? fm.removeItem(at: transferredFileURL)
                try? fm.removeItem(at: Self.sidecarURL(forAudioURL: transferredFileURL))
            }
            Task { @MainActor [weak self] in
                self?.refreshPendingTransfersCountAsync()
            }
        }
    }
}
