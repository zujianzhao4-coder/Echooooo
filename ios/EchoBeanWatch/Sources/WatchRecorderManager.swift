import AVFoundation
import EchoBeanCore
import Foundation
import os
import WatchConnectivity
import WatchKit

/// Captures compact 16kHz mono AAC/M4A voice memos on Apple Watch with a deterministic
/// `RecordingSessionStateMachine`, `AVAudioRecorderDelegate` `moov`-safe finalization,
/// automatic 120s rolling chunk rotation (shared `sessionId`, chunk-local highlights),
/// persistent standalone highlight queue, and automatic retry WatchConnectivity transfer to iPhone.
@MainActor
final class WatchRecorderManager: NSObject, ObservableObject {
    static let shared = WatchRecorderManager()

    static let meterBarCount = 9
    static let autoRotateChunkSeconds: TimeInterval = 120.0
    private static let maxHighlightsPerChunk = 200

    @Published private(set) var isRecording: Bool = false
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var isFinalizing: Bool = false
    @Published private(set) var elapsedWholeSeconds: Int = 0
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var meterLevels: [CGFloat] = Array(repeating: 0.16, count: meterBarCount)
    @Published private(set) var currentHighlightOffsets: [TimeInterval] = []
    @Published private(set) var currentHighlightTimestamps: [TimeInterval] = []
    @Published private(set) var pendingTransferCount: Int = 0
    @Published private(set) var isTransferringToPhone: Bool = false
    @Published private(set) var isCompanionReachable: Bool = false
    @Published private(set) var isMacConnectedOnPhone: Bool = false
    @Published private(set) var statusBanner: String?
    @Published private(set) var errorMessage: String?

    var hasActiveSession: Bool {
        sessionMachine.phase.isActiveSession
    }

    private struct PendingRecordingMetadata: Codable, Sendable {
        let chunkId: String
        let sessionId: String?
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
            if let sessionId, !sessionId.isEmpty {
                dict["session_id"] = sessionId
            }
            if let highlightTimestamps, !highlightTimestamps.isEmpty {
                dict["highlight_timestamps"] = highlightTimestamps
            }
            return dict
        }
    }

    private struct PendingStandaloneHighlight: Codable, Equatable, Sendable {
        let id: String
        let timestamp: Double
        let note: String

        func toPayload() -> [String: Any] {
            [
                "type": "highlight",
                "id": id,
                "timestamp": timestamp,
                "note": note
            ]
        }
    }

    private struct PendingFinalizationJob {
        let recorder: AVAudioRecorder?
        let chunkId: UUID
        let sessionId: String
        let tempURL: URL
        let finalFileName: String
        let startedAt: Date
        let durationSec: TimeInterval
        let offsets: [TimeInterval]
        let timestamps: [TimeInterval]
        let isRotation: Bool
        let interrupted: Bool
        var onSealed: (() -> Void)?
        var fallbackTimer: Task<Void, Never>?
    }

    private let ioQueue = DispatchQueue(
        label: "com.echobean.watch.io",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )

    private var sessionMachine = RecordingSessionStateMachine()
    private let activeTempNamesLock = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    private var audioRecorder: AVAudioRecorder?
    private var meterTimer: Timer?
    private var activeChunkId: UUID?
    private var activeTempFileURL: URL?
    private var activeFinalFileName: String?
    private var chunkStartedAt: Date?
    private var sessionAccumulatedSeconds: TimeInterval = 0
    private var totalSessionHighlightsCount: Int = 0
    private var isLuminanceReduced: Bool = false
    private var wasRecordingBeforeInterruption: Bool = false

    // Pending `AVAudioRecorderDelegate` seal callbacks keyed by standardized temp file path.
    private var pendingFinalizations: [String: PendingFinalizationJob] = [:]

    // Deduplication sets preventing duplicate `transferFile` before async post-transfer delete finishes.
    private var inFlightTransferNames: Set<String> = []
    private var completedTransferNames: Set<String> = []
    private var inFlightStandaloneHighlightIDs: Set<String> = []
    private var isRotatingChunk: Bool = false
    private var retryTransferTask: Task<Void, Never>?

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

    private nonisolated var pendingHighlightsFileURL: URL {
        recordingsDirectory.appendingPathComponent("pending_highlights.json", isDirectory: false)
    }

    override init() {
        super.init()
        installAudioSessionObservers()
        activateWatchConnectivity()
        cleanupStaleFilesAndRefreshCountAsync()
    }

    deinit {
        meterTimer?.invalidate()
        bannerClearTask?.cancel()
        retryTransferTask?.cancel()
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

    private nonisolated func registerProtectedTempFile(_ url: URL) {
        let name = url.lastPathComponent
        _ = activeTempNamesLock.withLock { $0.insert(name) }
    }

    private nonisolated func unregisterProtectedTempFile(_ url: URL?) {
        guard let name = url?.lastPathComponent else { return }
        _ = activeTempNamesLock.withLock { $0.remove(name) }
    }

    private nonisolated func snapshotProtectedTempFileNames() -> Set<String> {
        activeTempNamesLock.withLock { $0 }
    }

    private func syncPublishedFlagsFromMachine() {
        isRecording = sessionMachine.phase.isRecording
        isPaused = sessionMachine.phase.isPaused
        if case .finalizing = sessionMachine.phase {
            isFinalizing = true
        } else {
            isFinalizing = false
        }
    }

    private func installAudioSessionObservers() {
        let session = AVAudioSession.sharedInstance()

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let optionsRaw = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                    return
                }
                switch type {
                case .began:
                    if self.isRecording {
                        self.wasRecordingBeforeInterruption = true
                        self.pauseRecording(reason: .interruption)
                    }
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                    if self.wasRecordingBeforeInterruption && self.isPaused && options.contains(.shouldResume) {
                        self.wasRecordingBeforeInterruption = false
                        self.resumeRecording()
                    } else {
                        self.wasRecordingBeforeInterruption = false
                    }
                @unknown default:
                    break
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

    // MARK: - Recording Controls (State-Machine Guarded & Idempotent)

    func toggleRecording() {
        if sessionMachine.phase.isActiveSession {
            stopRecordingAndQueueTransfer()
        } else if sessionMachine.phase.canStart {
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
            pauseRecording(reason: .user)
        }
    }

    /// Idempotently starts or resumes Watch recording (safe for Action Button / Siri / rapid taps).
    @discardableResult
    func startRecording() async -> Bool {
        if sessionMachine.phase.isRecording {
            return true
        }
        if sessionMachine.phase.isPaused {
            resumeRecording()
            return isRecording
        }

        let now = ProcessInfo.processInfo.systemUptime
        let sessionId = "watch_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6).lowercased())"
        let prep = sessionMachine.transition(.beginPrepare(sessionId: sessionId, now: now))
        guard prep.accepted else { return false }
        let expectedGen = prep.generation
        syncPublishedFlagsFromMachine()
        errorMessage = nil

        let granted = await requestMicrophonePermissionIfNeeded()
        // Reject stale completion if user stopped/cancelled while permission prompt was shown.
        guard sessionMachine.isCurrentGeneration(expectedGen), sessionMachine.phase == .preparing else {
            return false
        }
        guard granted else {
            WKInterfaceDevice.current().play(.failure)
            errorMessage = "请在手表设置中开启麦克风权限"
            sessionMachine.transition(.fail(message: errorMessage ?? "", now: ProcessInfo.processInfo.systemUptime))
            syncPublishedFlagsFromMachine()
            return false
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

            sessionMachine.transition(.engineStarted(now: ProcessInfo.processInfo.systemUptime))
            syncPublishedFlagsFromMachine()
            WKInterfaceDevice.current().play(.start)
            startMeterTimer()
            return true
        } catch {
            WKInterfaceDevice.current().play(.failure)
            errorMessage = "录音启动失败：\(error.localizedDescription)"
            sessionMachine.transition(.fail(message: errorMessage ?? "", now: ProcessInfo.processInfo.systemUptime))
            cleanupActiveRecorderState(resetSession: true)
            syncPublishedFlagsFromMachine()
            return false
        }
    }

    func pauseRecording(reason: RecordingPauseReason = .user) {
        guard isRecording, let recorder = audioRecorder else { return }
        recorder.pause()
        stopMeterTimer()
        sessionMachine.transition(.pause(reason: reason, now: ProcessInfo.processInfo.systemUptime))
        syncPublishedFlagsFromMachine()
        resetMeterRing()
        WKInterfaceDevice.current().play(.stop)
        showTemporaryBanner(reason == .interruption ? "通话中断已暂停" : "已暂停")
    }

    func resumeRecording() {
        guard isPaused else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            if let recorder = audioRecorder, recorder.record() {
                sessionMachine.transition(.resume(now: ProcessInfo.processInfo.systemUptime))
                syncPublishedFlagsFromMachine()
                WKInterfaceDevice.current().play(.start)
                startMeterTimer()
                showTemporaryBanner("继续录音")
            } else {
                // Preserve any audio captured BEFORE the interruption before opening a replacement chunk recorder.
                let oldRec = audioRecorder
                let oldChunkDuration = max(0, max(oldRec?.currentTime ?? 0, elapsedSeconds - sessionAccumulatedSeconds))
                let oldChunkId = activeChunkId ?? UUID()
                let oldSessionId = sessionMachine.activeSessionId ?? "watch_\(Int(Date().timeIntervalSince1970))"
                let oldTempURL = activeTempFileURL
                let oldFinalFileName = activeFinalFileName
                let oldStartedAt = chunkStartedAt ?? Date()
                let oldOffsets = currentHighlightOffsets
                let oldTimestamps = currentHighlightTimestamps

                audioRecorder = nil
                if oldChunkDuration > 0 {
                    sessionAccumulatedSeconds += oldChunkDuration
                }
                if let oldTempURL, let oldFinalFileName {
                    isRotatingChunk = true
                    scheduleMoovSafeFinalization(
                        recorder: oldRec,
                        chunkId: oldChunkId,
                        sessionId: oldSessionId,
                        tempURL: oldTempURL,
                        finalFileName: oldFinalFileName,
                        startedAt: oldStartedAt,
                        durationSec: oldChunkDuration,
                        offsets: oldOffsets,
                        timestamps: oldTimestamps,
                        isRotation: true,
                        interrupted: true,
                        onSealed: { [weak self] in
                            guard let self else { return }
                            self.isRotatingChunk = false
                            guard self.isPaused else { return }
                            do {
                                try self.openNextChunkRecorder()
                                self.sessionMachine.transition(.resume(now: ProcessInfo.processInfo.systemUptime))
                                self.syncPublishedFlagsFromMachine()
                                WKInterfaceDevice.current().play(.start)
                                self.startMeterTimer()
                                self.showTemporaryBanner("继续录音")
                            } catch {
                                WKInterfaceDevice.current().play(.failure)
                                self.errorMessage = "恢复录音失败"
                                self.stopRecordingAndQueueTransfer(interrupted: true)
                            }
                        }
                    )
                } else {
                    oldRec?.stop()
                    try openNextChunkRecorder()
                    sessionMachine.transition(.resume(now: ProcessInfo.processInfo.systemUptime))
                    syncPublishedFlagsFromMachine()
                    WKInterfaceDevice.current().play(.start)
                    startMeterTimer()
                    showTemporaryBanner("继续录音")
                }
            }
        } catch {
            WKInterfaceDevice.current().play(.failure)
            errorMessage = "恢复录音失败"
            stopRecordingAndQueueTransfer(interrupted: true)
        }
    }

    func stopRecordingAndQueueTransfer(interrupted: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let fin = sessionMachine.transition(.beginFinalize(now: now))
        guard fin.accepted else { return }
        syncPublishedFlagsFromMachine()
        wasRecordingBeforeInterruption = false
        stopMeterTimer()

        let activeRec = audioRecorder
        let currentChunkTime = activeRec?.currentTime ?? 0
        let finalChunkDuration = max(0, max(currentChunkTime, elapsedSeconds - sessionAccumulatedSeconds))
        let startedAt = chunkStartedAt ?? Date()
        let chunkId = activeChunkId ?? UUID()
        let sessionId = fin.sessionId ?? "watch_\(Int(Date().timeIntervalSince1970))"
        let tempURL = activeTempFileURL
        let finalFileName = activeFinalFileName
        let offsets = currentHighlightOffsets
        let timestamps = currentHighlightTimestamps

        // Clear live state BEFORE waiting for CoreAudio `audioRecorderDidFinishRecording` callback.
        cleanupActiveRecorderState(resetSession: true)

        guard let tempURL, let finalFileName else {
            activeRec?.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionMachine.transition(.finalizeCompleted(now: ProcessInfo.processInfo.systemUptime))
            syncPublishedFlagsFromMachine()
            if !interrupted {
                WKInterfaceDevice.current().play(.failure)
                errorMessage = "未保存有效音频"
            }
            return
        }

        scheduleMoovSafeFinalization(
            recorder: activeRec,
            chunkId: chunkId,
            sessionId: sessionId,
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

    /// Marks a chunk-local highlight timestamp during recording, or queues a persistent standalone highlight when idle.
    func markHighlight() {
        WKInterfaceDevice.current().play(.click)

        if hasActiveSession {
            // Store CHUNK-LOCAL offset so rotated 120s chunks always have accurate in-chunk timestamps.
            let chunkOffset = max(0, audioRecorder?.currentTime ?? (elapsedSeconds - sessionAccumulatedSeconds))
            let totalDisplay = max(0, sessionAccumulatedSeconds + chunkOffset)
            if currentHighlightOffsets.count < Self.maxHighlightsPerChunk {
                currentHighlightOffsets.append(chunkOffset)
                currentHighlightTimestamps.append(Date().timeIntervalSince1970)
                totalSessionHighlightsCount += 1
            }
            showTemporaryBanner("★ 已标高光 \(Self.formatDuration(totalDisplay))")
            return
        }

        let item = PendingStandaloneHighlight(
            id: UUID().uuidString,
            timestamp: Date().timeIntervalSince1970,
            note: "Apple Watch 腕上重点"
        )
        persistAndSendStandaloneHighlight(item)
    }

    // MARK: - Rolling Chunk Rotation & `moov`-Safe Finalization

    private func openNextChunkRecorder() throws {
        let chunkId = UUID()
        let finalFileName = "\(chunkId.uuidString.lowercased()).m4a"
        let tempURL = AtomicAudioFileNaming.temporaryURL(in: recordingsDirectory, finalFileName: finalFileName)
        registerProtectedTempFile(tempURL)

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            AVEncoderBitRateKey: 32_000
        ]

        do {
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
        } catch {
            unregisterProtectedTempFile(tempURL)
            throw error
        }
    }

    private func rotateActiveChunkIfNeeded(currentChunkDuration: TimeInterval) {
        guard isRecording, !isPaused, !isRotatingChunk, currentChunkDuration >= Self.autoRotateChunkSeconds else { return }

        let oldRec = audioRecorder
        let oldChunkId = activeChunkId ?? UUID()
        let oldSessionId = sessionMachine.activeSessionId ?? "watch_\(Int(Date().timeIntervalSince1970))"
        let oldTempURL = activeTempFileURL
        let oldFinalFileName = activeFinalFileName
        let oldStartedAt = chunkStartedAt ?? Date()
        let oldOffsets = currentHighlightOffsets
        let oldTimestamps = currentHighlightTimestamps

        audioRecorder = nil
        activeChunkId = nil
        activeTempFileURL = nil
        activeFinalFileName = nil
        chunkStartedAt = nil
        currentHighlightOffsets = []
        currentHighlightTimestamps = []
        sessionAccumulatedSeconds += max(0, currentChunkDuration)
        isRotatingChunk = true

        let openReplacement: () -> Void = { [weak self] in
            guard let self else { return }
            self.isRotatingChunk = false
            guard self.sessionMachine.phase.isRecording else { return }
            do {
                try self.openNextChunkRecorder()
            } catch {
                self.stopMeterTimer()
                self.sessionMachine.transition(.pause(reason: .interruption, now: ProcessInfo.processInfo.systemUptime))
                self.syncPublishedFlagsFromMachine()
                self.errorMessage = "分段切换受阻，前段已安全保存，点击继续可续录"
            }
        }

        if let oldTempURL, let oldFinalFileName {
            scheduleMoovSafeFinalization(
                recorder: oldRec,
                chunkId: oldChunkId,
                sessionId: oldSessionId,
                tempURL: oldTempURL,
                finalFileName: oldFinalFileName,
                startedAt: oldStartedAt,
                durationSec: currentChunkDuration,
                offsets: oldOffsets,
                timestamps: oldTimestamps,
                isRotation: true,
                interrupted: false,
                onSealed: openReplacement
            )
        } else {
            oldRec?.stop()
            openReplacement()
        }
    }

    /// Stops `AVAudioRecorder` and waits for `audioRecorderDidFinishRecording(_:successfully:)` (with a 1.5s fallback)
    /// BEFORE renaming `.tmp.m4a -> .m4a`, guaranteeing CoreAudio flushes the MP4 `moov` atom cleanly.
    private func scheduleMoovSafeFinalization(
        recorder: AVAudioRecorder?,
        chunkId: UUID,
        sessionId: String,
        tempURL: URL,
        finalFileName: String,
        startedAt: Date,
        durationSec: TimeInterval,
        offsets: [TimeInterval],
        timestamps: [TimeInterval],
        isRotation: Bool,
        interrupted: Bool,
        onSealed: (() -> Void)? = nil
    ) {
        let key = tempURL.standardizedFileURL.path
        var job = PendingFinalizationJob(
            recorder: recorder,
            chunkId: chunkId,
            sessionId: sessionId,
            tempURL: tempURL,
            finalFileName: finalFileName,
            startedAt: startedAt,
            durationSec: durationSec,
            offsets: offsets,
            timestamps: timestamps,
            isRotation: isRotation,
            interrupted: interrupted,
            onSealed: onSealed,
            fallbackTimer: nil
        )
        job.fallbackTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.completeMoovFinalization(forPathKey: key)
        }
        pendingFinalizations[key] = job

        if let recorder {
            recorder.stop()
        } else {
            completeMoovFinalization(forPathKey: key)
        }
    }

    private func completeMoovFinalization(forPathKey key: String) {
        guard var job = pendingFinalizations.removeValue(forKey: key) else { return }
        job.fallbackTimer?.cancel()
        job.fallbackTimer = nil
        let sealedCallback = job.onSealed
        job.onSealed = nil

        if !job.isRotation {
            if !hasActiveSession {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            if case .finalizing = sessionMachine.phase {
                sessionMachine.transition(.finalizeCompleted(now: ProcessInfo.processInfo.systemUptime))
                syncPublishedFlagsFromMachine()
            }
        }

        sealedCallback?()

        finalizeAndQueueChunkAsync(
            chunkId: job.chunkId,
            sessionId: job.sessionId,
            tempURL: job.tempURL,
            finalFileName: job.finalFileName,
            startedAt: job.startedAt,
            durationSec: job.durationSec,
            offsets: job.offsets,
            timestamps: job.timestamps,
            isRotation: job.isRotation,
            interrupted: job.interrupted
        )
    }

    private func finalizeAndQueueChunkAsync(
        chunkId: UUID,
        sessionId: String,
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
            defer { self?.unregisterProtectedTempFile(tempURL) }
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

            let finalURL = AtomicAudioFileNaming.finalURL(in: dir, finalFileName: finalFileName)
            do {
                let committed = try AtomicAudioFileNaming.commitTemporaryFile(at: tempURL, to: finalURL, fileManager: fm)
                guard committed > 256 else {
                    try? fm.removeItem(at: finalURL)
                    return
                }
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
                sessionId: sessionId,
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

    // MARK: - Persistent Standalone Highlight Queue

    private func persistAndSendStandaloneHighlight(_ item: PendingStandaloneHighlight) {
        let queueURL = pendingHighlightsFileURL
        ioQueue.async { [weak self] in
            var list = Self.loadPendingHighlightsSync(from: queueURL)
            if !list.contains(where: { $0.id == item.id }) {
                list.append(item)
                Self.savePendingHighlightsSync(list, to: queueURL)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.flushPendingStandaloneHighlightsIfPossible()
                WKInterfaceDevice.current().play(.success)
                self.showTemporaryBanner(self.isCompanionReachable ? "★ 重点已发往 iPhone" : "★ 重点已暂存，靠近自动同步")
            }
        }
    }

    private func removePersistedStandaloneHighlight(id: String) {
        inFlightStandaloneHighlightIDs.remove(id)
        let queueURL = pendingHighlightsFileURL
        ioQueue.async {
            let remaining = Self.loadPendingHighlightsSync(from: queueURL)
                .filter { $0.id != id }
            Self.savePendingHighlightsSync(remaining, to: queueURL)
        }
    }

    private func flushPendingStandaloneHighlightsIfPossible() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        let queueURL = pendingHighlightsFileURL
        ioQueue.async { [weak self] in
            let list = Self.loadPendingHighlightsSync(from: queueURL)
            guard !list.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
                for item in list {
                    guard !self.inFlightStandaloneHighlightIDs.contains(item.id) else { continue }
                    self.inFlightStandaloneHighlightIDs.insert(item.id)
                    let payload = item.toPayload()
                    let highlightId = item.id
                    if WCSession.default.isReachable {
                        WCSession.default.sendMessage(
                            payload,
                            replyHandler: { [weak self] _ in
                                Task { @MainActor [weak self] in
                                    self?.removePersistedStandaloneHighlight(id: highlightId)
                                }
                            },
                            errorHandler: { [weak self] _ in
                                WCSession.default.transferUserInfo(payload)
                                Task { @MainActor [weak self] in
                                    self?.removePersistedStandaloneHighlight(id: highlightId)
                                }
                            }
                        )
                    } else {
                        WCSession.default.transferUserInfo(payload)
                        self.removePersistedStandaloneHighlight(id: highlightId)
                    }
                }
            }
        }
    }

    private nonisolated static func loadPendingHighlightsSync(from url: URL) -> [PendingStandaloneHighlight] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([PendingStandaloneHighlight].self, from: data) else {
            return []
        }
        return decoded
    }

    private nonisolated static func savePendingHighlightsSync(_ list: [PendingStandaloneHighlight], to url: URL) {
        if list.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: url, options: [.atomic])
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
        let chunkElapsed = max(0, recorder.currentTime)
        let totalElapsed = max(0, sessionAccumulatedSeconds + chunkElapsed)
        elapsedSeconds = totalElapsed

        let whole = max(0, Int(totalElapsed))
        if elapsedWholeSeconds != whole {
            elapsedWholeSeconds = whole
        }

        if chunkElapsed >= Self.autoRotateChunkSeconds {
            rotateActiveChunkIfNeeded(currentChunkDuration: chunkElapsed)
            return
        }

        guard !isLuminanceReduced else { return }

        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0)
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
        if session.activationState == .activated {
            isCompanionReachable = session.isReachable
            applyApplicationContext(session.receivedApplicationContext)
            flushPendingLocalFilesAsync()
            flushPendingStandaloneHighlightsIfPossible()
        } else {
            session.activate()
        }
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
            sessionId: nil,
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
        let fileName = audioURL.lastPathComponent
        guard !completedTransferNames.contains(fileName), !inFlightTransferNames.contains(fileName) else { return }
        let alreadyQueued = WCSession.default.outstandingFileTransfers.contains {
            $0.file.fileURL.lastPathComponent == fileName
        }
        guard !alreadyQueued else {
            inFlightTransferNames.insert(fileName)
            isTransferringToPhone = true
            return
        }
        inFlightTransferNames.insert(fileName)
        isTransferringToPhone = true
        WCSession.default.transferFile(audioURL, metadata: metadata.toTransferMetadata())
    }

    private func scheduleTransferRetry() {
        retryTransferTask?.cancel()
        retryTransferTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.flushPendingLocalFilesAsync()
            self.flushPendingStandaloneHighlightsIfPossible()
        }
    }

    private func cleanupStaleFilesAndRefreshCountAsync() {
        let dir = recordingsDirectory
        ioQueue.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                for url in files {
                    let name = url.lastPathComponent
                    // Re-check protected active/finalizing files atomically right before each delete (no TOCTOU).
                    let currentProtected = self.snapshotProtectedTempFileNames()
                    if currentProtected.contains(name) { continue }
                    if AtomicAudioFileNaming.isTemporaryFileName(name) {
                        try? fm.removeItem(at: url)
                        continue
                    }
                    guard url.pathExtension.lowercased() == "m4a" else { continue }
                    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if size <= 256 && !self.snapshotProtectedTempFileNames().contains(name) {
                        try? fm.removeItem(at: url)
                        try? fm.removeItem(at: Self.sidecarURL(forAudioURL: url))
                    }
                }
            }
            Task { @MainActor [weak self] in
                self?.refreshPendingTransfersCountAsync()
            }
        }
    }

    func flushPendingLocalFilesAsync() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else {
            refreshPendingTransfersCountAsync()
            return
        }
        let dir = recordingsDirectory
        ioQueue.async { [weak self] in
            guard let self else { return }
            let protectedNames = self.snapshotProtectedTempFileNames()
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
                if AtomicAudioFileNaming.isTemporaryFileName(name) || protectedNames.contains(name) { continue }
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
        ioQueue.async { [weak self] in
            guard let self else { return }
            let protectedNames = self.snapshotProtectedTempFileNames()
            let fm = FileManager.default
            let localCount = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
                .filter { url in
                    let name = url.lastPathComponent
                    guard url.pathExtension.lowercased() == "m4a",
                          !AtomicAudioFileNaming.isTemporaryFileName(name),
                          !protectedNames.contains(name) else {
                        return false
                    }
                    return true
                }
                .count ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                let outstanding: Int
                if WCSession.isSupported(), WCSession.default.activationState == .activated {
                    outstanding = WCSession.default.outstandingFileTransfers.count
                } else {
                    outstanding = 0
                }
                self.pendingTransferCount = max(localCount, outstanding)
                self.isTransferringToPhone = outstanding > 0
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
    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let pathKey = recorder.url.standardizedFileURL.path
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.pendingFinalizations[pathKey] != nil {
                self.completeMoovFinalization(forPathKey: pathKey)
            } else if self.activeTempFileURL?.standardizedFileURL.path == pathKey, self.hasActiveSession {
                // System stopped AVAudioRecorder unexpectedly; save captured audio instead of freezing UI.
                self.stopRecordingAndQueueTransfer(interrupted: true)
            }
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
        let msg = error?.localizedDescription ?? "音频编码中断"
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.hasActiveSession {
                self.stopRecordingAndQueueTransfer(interrupted: true)
            } else {
                self.stopMeterTimer()
                self.cleanupActiveRecorderState(resetSession: true)
                self.sessionMachine.transition(.fail(message: msg, now: ProcessInfo.processInfo.systemUptime))
                self.syncPublishedFlagsFromMachine()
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
        let reachable = (activationState == .activated) ? session.isReachable : false
        let macConnected = (activationState == .activated)
            ? ((session.receivedApplicationContext["mac_connected"] as? Bool)
                ?? (session.receivedApplicationContext["mac_connected"] as? NSNumber)?.boolValue
                ?? false)
            : false
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isCompanionReachable = reachable
            self.isMacConnectedOnPhone = macConnected
            if activationState == .activated {
                self.flushPendingLocalFilesAsync()
                self.flushPendingStandaloneHighlightsIfPossible()
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = (session.activationState == .activated) ? session.isReachable : false
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isCompanionReachable = reachable
            if reachable {
                self.flushPendingLocalFilesAsync()
                self.flushPendingStandaloneHighlightsIfPossible()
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
        let fileName = transferredFileURL.lastPathComponent
        let succeeded = (error == nil)

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.inFlightTransferNames.remove(fileName)
            if succeeded {
                self.completedTransferNames.insert(fileName)
            }
            self.ioQueue.async { [weak self] in
                if succeeded {
                    let fm = FileManager.default
                    try? fm.removeItem(at: transferredFileURL)
                    try? fm.removeItem(at: Self.sidecarURL(forAudioURL: transferredFileURL))
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if succeeded {
                        self.completedTransferNames.remove(fileName)
                    } else {
                        self.scheduleTransferRetry()
                    }
                    self.refreshPendingTransfersCountAsync()
                }
            }
        }
    }
}
