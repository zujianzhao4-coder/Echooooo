import AVFoundation
import Combine
import EchoBeanCore
import Foundation
import UIKit

/// Manages background-capable multi-session VAD-gated 16kHz mono `.m4a` recording,
/// continuous session safety capture (zero silent drops on manual split/pause/stop),
/// call interruptions, and audio route changes.
@MainActor
final class AudioRecorderManager: NSObject, ObservableObject {
    enum RecordingState: String {
        case idle
        case recording
        case pausedByUser
        case pausedByInterruption
    }

    enum SessionTag: String, CaseIterable, Identifiable, Codable, Sendable {
        case meeting = "会议"
        case client = "客户"
        case idea = "灵感"
        case review = "复盘"

        var id: String { rawValue }

        var symbolName: String {
            switch self {
            case .meeting: return "person.3.fill"
            case .client: return "briefcase.fill"
            case .idea: return "lightbulb.fill"
            case .review: return "arrow.counterclockwise.circle.fill"
            }
        }
    }

    @Published private(set) var state: RecordingState = .idle
    @Published private(set) var isSpeechActive: Bool = false
    @Published private(set) var currentDBFS: Float = -60.0
    @Published private(set) var currentChunkDuration: TimeInterval = 0
    @Published private(set) var currentSegmentElapsed: TimeInterval = 0
    @Published private(set) var sessionElapsedSeconds: TimeInterval = 0
    @Published private(set) var waveformSamples: [Float] = Array(repeating: 0.06, count: 36)
    @Published private(set) var todaySpeechSeconds: TimeInterval = 0
    @Published private(set) var todaySavedSilenceSeconds: TimeInterval = 0
    @Published private(set) var currentChunkHighlighted: Bool = false
    @Published private(set) var currentHighlightNote: String = ""
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var audioStatusMessage: String?
    @Published private(set) var isWaitingForAudioResume: Bool = false

    @Published private(set) var currentSessionId: String
    @Published var currentSessionTag: SessionTag {
        didSet {
            UserDefaults.standard.set(currentSessionTag.rawValue, forKey: Self.sessionTagDefaultsKey)
            let label = currentSessionTag.rawValue
            vadQueue.async { [weak self] in
                self?.vadSessionLabel = label
            }
        }
    }
    @Published private(set) var todaySessionCount: Int = 0
    @Published private(set) var hasActiveSession: Bool = false

    @Published var vadThresholdDBFS: Float {
        didSet {
            UserDefaults.standard.set(vadThresholdDBFS, forKey: Self.thresholdDefaultsKey)
            vadQueue.async { [weak self, vadThresholdDBFS] in
                self?.vadDetector.config.rmsThresholdDBFS = vadThresholdDBFS
            }
        }
    }

    @Published var hangoverDuration: TimeInterval {
        didSet {
            UserDefaults.standard.set(hangoverDuration, forKey: Self.hangoverDefaultsKey)
            vadQueue.async { [weak self, hangoverDuration] in
                self?.vadDetector.config.hangoverDuration = hangoverDuration
            }
        }
    }

    @Published var maxChunkDuration: TimeInterval {
        didSet {
            UserDefaults.standard.set(maxChunkDuration, forKey: Self.maxChunkDefaultsKey)
            vadQueue.async { [weak self, maxChunkDuration] in
                self?.vadDetector.config.maxChunkDuration = maxChunkDuration
            }
        }
    }

    // Use `.v2` key so older `-38.0` cached values do not override the Stage 9 `-48.0` default.
    private static let thresholdDefaultsKey = "echobean.vad.thresholdDBFS.v2"
    private static let hangoverDefaultsKey = "echobean.vad.hangoverSec"
    private static let maxChunkDefaultsKey = "echobean.vad.maxChunkSec"
    private static let sessionTagDefaultsKey = "echobean.session.tag"
    private static let sessionCountDateKey = "echobean.session.countDate"
    private static let sessionCountValueKey = "echobean.session.countValue"
    private nonisolated static let minimumManualSegmentSeconds: TimeInterval = 0.4

    private let queueStore: SyncQueueStore
    private let onChunkEnqueued: () -> Void
    private let audioEngine = AVAudioEngine()
    private let vadQueue = DispatchQueue(label: "com.echobean.audio.vad", qos: .userInitiated)

    // Accessed exclusively on `vadQueue`.
    nonisolated(unsafe) private let vadDetector: VADDetector
    nonisolated(unsafe) private let preRollBuffer = PreRollRingBuffer(maxDuration: 0.40, maxBuffers: 5)
    nonisolated(unsafe) private var audioConverter: AVAudioConverter?
    nonisolated(unsafe) private var targetPCMFormat: AVAudioFormat

    nonisolated(unsafe) private var activeChunkId: UUID?
    nonisolated(unsafe) private var activeChunkFileName: String?
    nonisolated(unsafe) private var activeChunkStartDate: Date?
    nonisolated(unsafe) private var activeChunkPreRollDuration: TimeInterval = 0
    nonisolated(unsafe) private var activeChunkWrittenDuration: TimeInterval = 0
    nonisolated(unsafe) private var activeAudioFile: AVAudioFile?
    nonisolated(unsafe) private var activeChunkHighlightFlag = false
    nonisolated(unsafe) private var activeChunkHighlightNote = ""

    nonisolated(unsafe) private var safetyChunkId: UUID?
    nonisolated(unsafe) private var safetyFileName: String?
    nonisolated(unsafe) private var safetyStartDate: Date?
    nonisolated(unsafe) private var safetyWrittenDuration: TimeInterval = 0
    nonisolated(unsafe) private var safetyAudioFile: AVAudioFile?
    nonisolated(unsafe) private var safetyHighlightFlag = false
    nonisolated(unsafe) private var safetyHighlightNote = ""

    nonisolated(unsafe) private var pendingSilenceFlushCounter: TimeInterval = 0
    nonisolated(unsafe) private var vadSessionId: String
    nonisolated(unsafe) private var vadSessionLabel: String
    nonisolated(unsafe) private var vadSessionElapsed: TimeInterval = 0

    private static let conflictRetryDelaysNanoseconds: [UInt64] = [
        600_000_000,   // 0.6s
        1_800_000_000  // 1.8s
    ]

    private var sessionNeedsCountIncrement = true
    private var wasRecordingBeforeInterruption = false
    private var pendingAutoResumeOnConflict = false
    private var conflictRetryAttempt = 0
    nonisolated(unsafe) private var conflictRetryTask: Task<Void, Never>?
    private var isTapInstalled = false
    private var installedInputSampleRate: Double = 0
    private var installedInputChannelCount: AVAudioChannelCount = 0
    private var notificationTokens: [NSObjectProtocol] = []

    init(queueStore: SyncQueueStore, onChunkEnqueued: @escaping () -> Void) {
        self.queueStore = queueStore
        self.onChunkEnqueued = onChunkEnqueued

        let storedThreshold = UserDefaults.standard.object(forKey: Self.thresholdDefaultsKey) as? Float ?? -48.0
        let storedHangover = UserDefaults.standard.object(forKey: Self.hangoverDefaultsKey) as? TimeInterval ?? 2.5
        let storedMaxChunk = UserDefaults.standard.object(forKey: Self.maxChunkDefaultsKey) as? TimeInterval ?? 300.0
        let storedTagRaw = UserDefaults.standard.string(forKey: Self.sessionTagDefaultsKey) ?? SessionTag.meeting.rawValue
        let initialTag = SessionTag(rawValue: storedTagRaw) ?? .meeting
        let initialSessionId = Self.makeSessionId()

        self.vadThresholdDBFS = storedThreshold
        self.hangoverDuration = storedHangover
        self.maxChunkDuration = storedMaxChunk
        self.currentSessionTag = initialTag
        self.currentSessionId = initialSessionId
        self.vadSessionId = initialSessionId
        self.vadSessionLabel = ""

        let config = VADConfig(
            sampleRate: 16_000,
            rmsThresholdDBFS: storedThreshold,
            minZCR: 0.015,
            maxZCR: 0.50,
            hangoverDuration: storedHangover,
            maxChunkDuration: storedMaxChunk,
            minChunkDuration: 0.4,
            minVoicedFrames: 2
        )
        self.vadDetector = VADDetector(config: config)
        self.targetPCMFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!

        super.init()

        loadTodaySessionCount()
        refreshDailyMetricsFromStore()
        observeAudioSessionNotifications()
    }

    deinit {
        conflictRetryTask?.cancel()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Public Controls & Multi-Session Management

    func toggleRecording() {
        switch state {
        case .idle, .pausedByUser, .pausedByInterruption:
            startRecording()
        case .recording:
            pauseRecording(byUser: true)
        }
    }

    func switchSessionTag(_ tag: SessionTag) {
        currentSessionTag = tag
    }

    /// Starts a brand-new recording session today (finalizing any in-progress segment cleanly first).
    func startNewSession(tag: SessionTag? = nil) {
        clearAudioConflictAndErrorState()
        wasRecordingBeforeInterruption = false
        if let tag {
            currentSessionTag = tag
        }

        let wasRecording = (state == .recording)
        if wasRecording {
            _ = splitAndFinalizeOnQueue(note: "", reopenSafety: true)
        } else if hasActiveSession {
            stopEngineAndFlushActiveChunk()
        }

        let newId = Self.makeSessionId()
        let label = currentSessionTag.rawValue
        currentSessionId = newId
        hasActiveSession = true
        sessionElapsedSeconds = 0
        currentChunkDuration = 0
        currentSegmentElapsed = 0
        currentChunkHighlighted = false
        currentHighlightNote = ""
        sessionNeedsCountIncrement = false
        incrementTodaySessionCount()

        vadQueue.sync {
            vadSessionId = newId
            vadSessionLabel = label
            vadSessionElapsed = 0
        }

        if !wasRecording {
            startRecording()
        }
    }

    func startRecording() {
        clearAudioConflictAndErrorState()
        wasRecordingBeforeInterruption = false
        requestMicrophonePermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.lastErrorMessage = Self.friendlyAudioErrorMessage(
                    for: NSError(domain: "EchoBean.Audio.Permission", code: -1),
                    context: .permissionDenied
                )
                return
            }
            if !self.hasActiveSession {
                self.hasActiveSession = true
                if self.sessionNeedsCountIncrement {
                    self.incrementTodaySessionCount()
                    self.sessionNeedsCountIncrement = false
                }
            }
            self.configureAndStartEngine()
        }
    }

    func pauseRecording(byUser: Bool = true) {
        if byUser {
            clearAudioConflictAndErrorState()
            wasRecordingBeforeInterruption = false
        } else {
            cancelConflictRetryTask()
        }
        stopEngineAndFlushActiveChunk()
        state = byUser ? .pausedByUser : .pausedByInterruption
        isSpeechActive = false
        currentDBFS = -60.0
        currentChunkDuration = 0
        currentSegmentElapsed = 0
        currentChunkHighlighted = false
        currentHighlightNote = ""
    }

    func stopRecording() {
        stopAndFinishSession()
    }

    /// Stops recording, force-transcribes any captured audio (>= 0.4s), and ends the active session.
    func stopAndFinishSession() {
        clearAudioConflictAndErrorState()
        wasRecordingBeforeInterruption = false
        stopEngineAndFlushActiveChunk()
        state = .idle
        hasActiveSession = false
        sessionNeedsCountIncrement = true
        isSpeechActive = false
        currentDBFS = -60.0
        currentChunkDuration = 0
        currentSegmentElapsed = 0
        sessionElapsedSeconds = 0
        currentChunkHighlighted = false
        currentHighlightNote = ""

        let nextId = Self.makeSessionId()
        currentSessionId = nextId
        vadQueue.sync {
            vadSessionId = nextId
            vadSessionLabel = ""
            vadSessionElapsed = 0
        }
    }

    /// Immediately cuts the current live recording into the upload queue (`forceTranscribe: true`)
    /// without stopping recording, then seamlessly continues capturing the next slice in the same session.
    @discardableResult
    func splitAndSendCurrentSegment(note: String = "") -> Bool {
        guard state == .recording else { return false }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let committed = splitAndFinalizeOnQueue(note: trimmed, reopenSafety: true)

        isSpeechActive = false
        currentChunkDuration = 0
        currentSegmentElapsed = 0
        currentChunkHighlighted = false
        currentHighlightNote = ""
        refreshDailyMetricsFromStore()
        return committed
    }

    /// Marks the currently active speech chunk (and safety capture) as a highlight.
    func markCurrentChunkHighlight(note: String) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        currentChunkHighlighted = true
        if !trimmed.isEmpty {
            currentHighlightNote = trimmed
        }
        vadQueue.async { [weak self] in
            guard let self else { return }
            self.activeChunkHighlightFlag = true
            self.safetyHighlightFlag = true
            if !trimmed.isEmpty {
                self.activeChunkHighlightNote = trimmed
                self.safetyHighlightNote = trimmed
            }
        }
    }

    func refreshDailyMetricsFromStore() {
        let stats = queueStore.currentSnapshot().dailyStats
        todaySpeechSeconds = stats.recordedSpeechSec
        todaySavedSilenceSeconds = stats.savedSilenceSec
    }

    // MARK: - Session Count Persistence

    private static func makeSessionId() -> String {
        let ts = Int(Date().timeIntervalSince1970)
        let suffix = UUID().uuidString.prefix(6).lowercased()
        return "sess_\(ts)_\(suffix)"
    }

    private func loadTodaySessionCount() {
        let today = SyncQueueStore.dateKey(for: Date())
        let savedDate = UserDefaults.standard.string(forKey: Self.sessionCountDateKey)
        if savedDate == today {
            todaySessionCount = UserDefaults.standard.integer(forKey: Self.sessionCountValueKey)
        } else {
            todaySessionCount = 0
            UserDefaults.standard.set(today, forKey: Self.sessionCountDateKey)
            UserDefaults.standard.set(0, forKey: Self.sessionCountValueKey)
        }
    }

    private func incrementTodaySessionCount() {
        let today = SyncQueueStore.dateKey(for: Date())
        let savedDate = UserDefaults.standard.string(forKey: Self.sessionCountDateKey)
        if savedDate != today {
            todaySessionCount = 1
            UserDefaults.standard.set(today, forKey: Self.sessionCountDateKey)
        } else {
            todaySessionCount += 1
        }
        UserDefaults.standard.set(todaySessionCount, forKey: Self.sessionCountValueKey)
    }

    // MARK: - AVAudioSession & Engine

    private func requestMicrophonePermissionIfNeeded(completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted:
                completion(true)
            case .denied:
                completion(false)
            case .undetermined:
                AVAudioApplication.requestRecordPermission { granted in
                    Task { @MainActor in
                        completion(granted)
                    }
                }
            @unknown default:
                completion(false)
            }
        } else {
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted:
                completion(true)
            case .denied:
                completion(false)
            case .undetermined:
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    Task { @MainActor in
                        completion(granted)
                    }
                }
            @unknown default:
                completion(false)
            }
        }
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        #if compiler(>=6.2)
        let options: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothHFP, .defaultToSpeaker]
        #else
        let options: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetooth, .defaultToSpeaker]
        #endif
        // Use `.default` mode instead of `.measurement` so iOS hardware AGC preserves handheld/desk speech clarity.
        try session.setCategory(.playAndRecord, mode: .default, options: options)
        try session.setPreferredSampleRate(16_000)
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)
    }

    private func configureAndStartEngine() {
        do {
            try configureAudioSession()
            let sessId = currentSessionId
            vadQueue.sync {
                vadSessionId = sessId
                vadDetector.reset()
                preRollBuffer.clear()
                openNewSafetyFileLocked()
            }
            try installInputTapIfNeeded()
            audioEngine.prepare()
            if !audioEngine.isRunning {
                try audioEngine.start()
            }
            state = .recording
            wasRecordingBeforeInterruption = false
            clearAudioConflictAndErrorState()
        } catch {
            handleAudioConfigurationFailure(error, context: .startRecording)
        }
    }

    private func installInputTapIfNeeded() throws {
        let inputNode = audioEngine.inputNode
        if isTapInstalled {
            inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "EchoBean.Audio", code: -1)
        }

        let targetFormat = targetPCMFormat
        let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        vadQueue.sync {
            self.audioConverter = converter
        }
        installedInputSampleRate = inputFormat.sampleRate
        installedInputChannelCount = inputFormat.channelCount

        let bufferSize: AVAudioFrameCount = 2048
        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.vadQueue.async {
                self.processIncomingAudioBuffer(buffer)
            }
        }
        isTapInstalled = true
    }

    private func stopEngineAndFlushActiveChunk() {
        if isTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        installedInputSampleRate = 0
        installedInputChannelCount = 0
        vadQueue.sync {
            self.audioConverter = nil
        }
        if audioEngine.isRunning {
            audioEngine.stop()
        }

        _ = splitAndFinalizeOnQueue(note: "", reopenSafety: false)
        refreshDailyMetricsFromStore()
    }

    @discardableResult
    private func splitAndFinalizeOnQueue(note: String, reopenSafety: Bool) -> Bool {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return vadQueue.sync {
            if !trimmed.isEmpty {
                activeChunkHighlightFlag = true
                activeChunkHighlightNote = trimmed
                safetyHighlightFlag = true
                safetyHighlightNote = trimmed
            }

            let flushed = vadDetector.flush()
            var committed = false

            if activeAudioFile != nil && activeChunkWrittenDuration >= Self.minimumManualSegmentSeconds {
                let fallbackChunk = VADCompletedChunk(
                    durationSec: activeChunkWrittenDuration,
                    pureSpeechSec: flushed?.pureSpeechSec ?? activeChunkWrittenDuration,
                    savedSilenceSec: flushed?.savedSilenceSec ?? 0,
                    reason: .manualFlush,
                    meetsMinimumDuration: true
                )
                committed = finalizeActiveFileLocked(completed: flushed ?? fallbackChunk, forceTranscribe: true)
                discardSafetyFileLocked()
            } else {
                discardActiveFileLocked()
                if safetyAudioFile != nil && safetyWrittenDuration >= Self.minimumManualSegmentSeconds {
                    committed = finalizeSafetyFileLocked(forceTranscribe: true)
                } else {
                    flushPendingSilenceLocked()
                    discardSafetyFileLocked()
                }
            }

            preRollBuffer.clear()
            if reopenSafety {
                openNewSafetyFileLocked()
            }
            return committed
        }
    }

    // MARK: - Audio Processing (vadQueue)

    nonisolated private func processIncomingAudioBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        guard let convertedBuffer = convertTo16kMono(inputBuffer),
              let channelData = convertedBuffer.floatChannelData?[0] else {
            return
        }

        let frameCount = Int(convertedBuffer.frameLength)
        guard frameCount > 0 else { return }

        let samples = Array(UnsafeBufferPointer(start: channelData, count: frameCount))
        let duration = Double(frameCount) / targetPCMFormat.sampleRate
        vadSessionElapsed += duration

        if safetyAudioFile == nil {
            openNewSafetyFileLocked()
        }
        writeBufferToSafetyFileLocked(convertedBuffer, duration: duration)

        let result = vadDetector.process(samples: samples, duration: duration)

        switch result.event {
        case .none:
            if result.isRecordingActive {
                writeBufferToActiveFileLocked(convertedBuffer, duration: duration)
            } else {
                preRollBuffer.append(samples: samples, duration: duration)
                pendingSilenceFlushCounter += duration
                if pendingSilenceFlushCounter >= 5.0 {
                    let delta = pendingSilenceFlushCounter
                    pendingSilenceFlushCounter = 0
                    try? queueStore.recordSavedSilenceOnly(delta)
                }
            }

        case .speechStarted:
            pendingSilenceFlushCounter = 0
            let preRollFrames = preRollBuffer.drain()
            let preRollDuration = preRollFrames.reduce(0.0) { $0 + $1.duration }
            openNewAudioFileLocked(
                preRollDuration: preRollDuration,
                inheritHighlight: safetyHighlightFlag,
                inheritNote: safetyHighlightNote
            )
            for frame in preRollFrames {
                if let pcm = makePCMBuffer(from: frame.samples) {
                    writeBufferToActiveFileLocked(pcm, duration: frame.duration)
                }
            }
            writeBufferToActiveFileLocked(convertedBuffer, duration: duration)

        case .chunkSplit(let completed):
            writeBufferToActiveFileLocked(convertedBuffer, duration: duration)
            let committed = finalizeActiveFileLocked(completed: completed, forceTranscribe: false)
            if committed {
                resetSafetyFileLocked()
            }
            openNewAudioFileLocked(preRollDuration: 0, inheritHighlight: false, inheritNote: "")

        case .speechEnded(let completed):
            writeBufferToActiveFileLocked(convertedBuffer, duration: duration)
            let committed = finalizeActiveFileLocked(completed: completed, forceTranscribe: false)
            if committed {
                resetSafetyFileLocked()
            }
            preRollBuffer.clear()
        }

        let snapshot = queueStore.currentSnapshot()
        let normalizedLevel = max(0.05, min(1.0, (result.rmsDBFS + 60.0) / 55.0))
        let isSpeech = result.isRecordingActive
        let chunkDur = result.currentChunkDuration
        let segmentDur = max(chunkDur, safetyWrittenDuration)
        let sessionDur = vadSessionElapsed
        let totalSpeech = snapshot.dailyStats.recordedSpeechSec + chunkDur
        let totalSaved = snapshot.dailyStats.savedSilenceSec + pendingSilenceFlushCounter

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isSpeechActive = isSpeech
            self.currentDBFS = result.rmsDBFS
            self.currentChunkDuration = chunkDur
            self.currentSegmentElapsed = segmentDur
            self.sessionElapsedSeconds = sessionDur
            self.todaySpeechSeconds = totalSpeech
            self.todaySavedSilenceSeconds = totalSaved
            self.appendWaveformBar(normalizedLevel)
        }
    }

    nonisolated private func convertTo16kMono(_ inputBuffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if inputBuffer.format.sampleRate == targetPCMFormat.sampleRate &&
            inputBuffer.format.channelCount == 1 &&
            inputBuffer.format.commonFormat == .pcmFormatFloat32 {
            return inputBuffer
        }

        guard let converter = audioConverter else { return nil }
        let ratio = targetPCMFormat.sampleRate / inputBuffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 16
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetPCMFormat, frameCapacity: outCapacity) else {
            return nil
        }

        var didSupplyInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if didSupplyInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didSupplyInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if status == .error || conversionError != nil {
            return nil
        }
        return outputBuffer
    }

    nonisolated private func makePCMBuffer(from samples: [Float]) -> AVAudioPCMBuffer? {
        let count = AVAudioFrameCount(samples.count)
        guard count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: targetPCMFormat, frameCapacity: count),
              let dst = buffer.floatChannelData?[0] else {
            return nil
        }
        buffer.frameLength = count
        samples.withUnsafeBufferPointer { src in
            guard let baseAddress = src.baseAddress else { return }
            dst.update(from: baseAddress, count: samples.count)
        }
        return buffer
    }

    nonisolated private func makeAACSettings() -> [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000
        ]
    }

    // MARK: - Active VAD File Operations (vadQueue)

    nonisolated private func openNewAudioFileLocked(
        preRollDuration: TimeInterval = 0,
        inheritHighlight: Bool = false,
        inheritNote: String = ""
    ) {
        let chunkId = UUID()
        let fileName = "\(chunkId.uuidString).m4a"
        let fileURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)

        do {
            activeAudioFile = try AVAudioFile(
                forWriting: fileURL,
                settings: makeAACSettings(),
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            activeChunkId = chunkId
            activeChunkFileName = fileName
            activeChunkPreRollDuration = max(0, preRollDuration)
            activeChunkWrittenDuration = 0
            activeChunkStartDate = Date().addingTimeInterval(-max(0, preRollDuration))
            activeChunkHighlightFlag = inheritHighlight
            activeChunkHighlightNote = inheritNote
            if !inheritHighlight {
                Task { @MainActor [weak self] in
                    self?.currentChunkHighlighted = false
                    self?.currentHighlightNote = ""
                }
            }
        } catch {
            activeAudioFile = nil
            activeChunkId = nil
            activeChunkFileName = nil
            activeChunkPreRollDuration = 0
            activeChunkWrittenDuration = 0
            Task { @MainActor [weak self] in
                self?.audioStatusMessage = nil
                self?.lastErrorMessage = Self.friendlyAudioErrorMessage(for: error, context: .filePreparation)
            }
        }
    }

    nonisolated private func writeBufferToActiveFileLocked(_ buffer: AVAudioPCMBuffer, duration: TimeInterval) {
        guard let activeAudioFile, buffer.frameLength > 0 else { return }
        do {
            try activeAudioFile.write(from: buffer)
            activeChunkWrittenDuration += duration
        } catch {
            Task { @MainActor [weak self] in
                self?.audioStatusMessage = nil
                self?.lastErrorMessage = Self.friendlyAudioErrorMessage(for: error, context: .fileWrite)
            }
        }
    }

    @discardableResult
    nonisolated private func finalizeActiveFileLocked(
        completed: VADCompletedChunk,
        forceTranscribe: Bool
    ) -> Bool {
        let chunkId = activeChunkId
        let fileName = activeChunkFileName
        let recordedAt = activeChunkStartDate ?? Date()
        let preRollSec = activeChunkPreRollDuration
        let writtenSec = activeChunkWrittenDuration
        let isHighlight = activeChunkHighlightFlag
        let highlightNote = activeChunkHighlightNote

        // Release AVAudioFile first so the `.m4a` container atom is flushed cleanly to disk.
        activeAudioFile = nil
        activeChunkId = nil
        activeChunkFileName = nil
        activeChunkStartDate = nil
        activeChunkPreRollDuration = 0
        activeChunkWrittenDuration = 0
        activeChunkHighlightFlag = false
        activeChunkHighlightNote = ""

        guard let chunkId, let fileName else {
            if completed.savedSilenceSec > 0 {
                try? queueStore.recordSavedSilenceOnly(completed.savedSilenceSec)
            }
            return false
        }

        let fileURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
        let effectiveDuration = max(writtenSec, completed.durationSec + preRollSec)

        if forceTranscribe {
            guard effectiveDuration >= Self.minimumManualSegmentSeconds else {
                try? FileManager.default.removeItem(at: fileURL)
                return false
            }
        } else {
            guard completed.meetsMinimumDuration else {
                try? FileManager.default.removeItem(at: fileURL)
                try? queueStore.recordSavedSilenceOnly(completed.savedSilenceSec + completed.durationSec)
                return false
            }
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize > 0 else {
            try? FileManager.default.removeItem(at: fileURL)
            return false
        }

        let deviceName = ProcessInfo.processInfo.hostName
        let effectiveSavedSilence = forceTranscribe ? 0 : max(0, completed.savedSilenceSec - preRollSec)
        let item = ChunkQueueItem(
            chunkId: chunkId,
            fileName: fileName,
            recordedAt: recordedAt,
            durationSec: effectiveDuration,
            savedSilenceSec: effectiveSavedSilence,
            isHighlight: isHighlight,
            highlightNote: highlightNote,
            deviceName: deviceName,
            sessionId: vadSessionId,
            sessionLabel: vadSessionLabel,
            forceTranscribe: forceTranscribe
        )

        do {
            try queueStore.enqueueAudio(item)
            Task { @MainActor [weak self] in
                self?.currentChunkHighlighted = false
                self?.currentHighlightNote = ""
                self?.refreshDailyMetricsFromStore()
                self?.onChunkEnqueued()
            }
            return true
        } catch {
            Task { @MainActor [weak self] in
                self?.audioStatusMessage = nil
                self?.lastErrorMessage = Self.friendlyAudioErrorMessage(for: error, context: .queueSave)
            }
            return false
        }
    }

    nonisolated private func discardActiveFileLocked() {
        if let fileName = activeChunkFileName {
            let fileURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
            try? FileManager.default.removeItem(at: fileURL)
        }
        activeAudioFile = nil
        activeChunkId = nil
        activeChunkFileName = nil
        activeChunkStartDate = nil
        activeChunkPreRollDuration = 0
        activeChunkWrittenDuration = 0
        activeChunkHighlightFlag = false
        activeChunkHighlightNote = ""
    }

    // MARK: - Continuous Safety Capture File Operations (vadQueue)

    nonisolated private func openNewSafetyFileLocked() {
        discardSafetyFileLocked()
        let chunkId = UUID()
        let fileName = "safety_\(chunkId.uuidString).m4a"
        let fileURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)

        do {
            safetyAudioFile = try AVAudioFile(
                forWriting: fileURL,
                settings: makeAACSettings(),
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            safetyChunkId = chunkId
            safetyFileName = fileName
            safetyStartDate = Date()
            safetyWrittenDuration = 0
            safetyHighlightFlag = false
            safetyHighlightNote = ""
        } catch {
            safetyAudioFile = nil
            safetyChunkId = nil
            safetyFileName = nil
            safetyStartDate = nil
            safetyWrittenDuration = 0
        }
    }

    nonisolated private func writeBufferToSafetyFileLocked(_ buffer: AVAudioPCMBuffer, duration: TimeInterval) {
        guard let safetyAudioFile, buffer.frameLength > 0 else { return }
        do {
            try safetyAudioFile.write(from: buffer)
            safetyWrittenDuration += duration
        } catch {
            // Keep primary VAD path running even if safety write fails transiently.
        }
    }

    nonisolated private func resetSafetyFileLocked() {
        openNewSafetyFileLocked()
    }

    @discardableResult
    nonisolated private func finalizeSafetyFileLocked(forceTranscribe: Bool) -> Bool {
        let chunkId = safetyChunkId
        let fileName = safetyFileName
        let recordedAt = safetyStartDate ?? Date()
        let durationSec = safetyWrittenDuration
        let isHighlight = safetyHighlightFlag
        let highlightNote = safetyHighlightNote

        // Release AVAudioFile first so the `.m4a` container atom is flushed cleanly to disk.
        safetyAudioFile = nil
        safetyChunkId = nil
        safetyFileName = nil
        safetyStartDate = nil
        safetyWrittenDuration = 0
        safetyHighlightFlag = false
        safetyHighlightNote = ""

        guard let chunkId, let fileName else { return false }
        let fileURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
        guard durationSec >= Self.minimumManualSegmentSeconds else {
            try? FileManager.default.removeItem(at: fileURL)
            return false
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize > 0 else {
            try? FileManager.default.removeItem(at: fileURL)
            return false
        }

        let deviceName = ProcessInfo.processInfo.hostName
        let item = ChunkQueueItem(
            chunkId: chunkId,
            fileName: fileName,
            recordedAt: recordedAt,
            durationSec: durationSec,
            savedSilenceSec: 0,
            isHighlight: isHighlight,
            highlightNote: highlightNote,
            deviceName: deviceName,
            sessionId: vadSessionId,
            sessionLabel: vadSessionLabel,
            forceTranscribe: forceTranscribe
        )

        do {
            try queueStore.enqueueAudio(item)
            Task { @MainActor [weak self] in
                self?.currentChunkHighlighted = false
                self?.currentHighlightNote = ""
                self?.refreshDailyMetricsFromStore()
                self?.onChunkEnqueued()
            }
            return true
        } catch {
            Task { @MainActor [weak self] in
                self?.audioStatusMessage = nil
                self?.lastErrorMessage = Self.friendlyAudioErrorMessage(for: error, context: .queueSave)
            }
            return false
        }
    }

    nonisolated private func discardSafetyFileLocked() {
        if let fileName = safetyFileName {
            let fileURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
            try? FileManager.default.removeItem(at: fileURL)
        }
        safetyAudioFile = nil
        safetyChunkId = nil
        safetyFileName = nil
        safetyStartDate = nil
        safetyWrittenDuration = 0
        safetyHighlightFlag = false
        safetyHighlightNote = ""
    }

    nonisolated private func flushPendingSilenceLocked() {
        guard pendingSilenceFlushCounter > 0 else { return }
        let delta = pendingSilenceFlushCounter
        pendingSilenceFlushCounter = 0
        try? queueStore.recordSavedSilenceOnly(delta)
    }

    private func appendWaveformBar(_ level: Float) {
        var next = waveformSamples
        if !next.isEmpty {
            next.removeFirst()
        }
        next.append(level)
        waveformSamples = next
    }

    // MARK: - Interruption, Foreground & Route Change Handling

    /// Maps audio session / engine / storage errors to plain Chinese copy without OSStatus codes or jargon.
    nonisolated static func friendlyAudioErrorMessage(
        for error: Error,
        context: AudioFailureContext = .startRecording
    ) -> String {
        AudioSessionRecoveryHelper.friendlyAudioErrorMessage(for: error, context: context)
    }

    private func clearAudioConflictAndErrorState(cancelRetry: Bool = true) {
        if cancelRetry {
            cancelConflictRetryTask()
            conflictRetryAttempt = 0
        }
        pendingAutoResumeOnConflict = false
        isWaitingForAudioResume = false
        audioStatusMessage = nil
        lastErrorMessage = nil
    }

    private func cancelConflictRetryTask() {
        conflictRetryTask?.cancel()
        conflictRetryTask = nil
    }

    private func enterAudioConflictPendingResume() {
        stopEngineAndFlushActiveChunk()
        state = .pausedByInterruption
        isSpeechActive = false
        currentDBFS = -60.0
        currentChunkDuration = 0
        currentSegmentElapsed = 0
        currentChunkHighlighted = false
        currentHighlightNote = ""
        lastErrorMessage = nil
        pendingAutoResumeOnConflict = true
        isWaitingForAudioResume = true
        audioStatusMessage = AudioSessionRecoveryHelper.conflictStatusMessage
        scheduleNextConflictRetryIfNeeded()
    }

    private func scheduleNextConflictRetryIfNeeded() {
        cancelConflictRetryTask()
        guard conflictRetryAttempt < Self.conflictRetryDelaysNanoseconds.count else {
            return
        }
        let delayNs = Self.conflictRetryDelaysNanoseconds[conflictRetryAttempt]
        conflictRetryAttempt += 1

        conflictRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard let self, !Task.isCancelled else { return }
            guard self.pendingAutoResumeOnConflict, self.state == .pausedByInterruption else { return }
            self.attemptAutoResume()
        }
    }

    private func attemptAutoResume() {
        guard state != .recording else {
            clearAudioConflictAndErrorState()
            return
        }
        requestMicrophonePermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.clearAudioConflictAndErrorState()
                self.wasRecordingBeforeInterruption = false
                self.state = .idle
                self.lastErrorMessage = AudioSessionRecoveryHelper.friendlyAudioErrorMessage(
                    for: .permissionDenied,
                    context: .permissionDenied
                )
                return
            }
            if !self.hasActiveSession {
                self.hasActiveSession = true
                if self.sessionNeedsCountIncrement {
                    self.incrementTodaySessionCount()
                    self.sessionNeedsCountIncrement = false
                }
            }
            self.configureAndStartEngine()
        }
    }

    private func handleAudioConfigurationFailure(_ error: Error, context: AudioFailureContext) {
        let kind = AudioSessionRecoveryHelper.classifyAudioSessionError(error)
        if kind.isAudioConflict {
            enterAudioConflictPendingResume()
            return
        }

        let hadSessionProgress = hasActiveSession && sessionElapsedSeconds > 0
        stopEngineAndFlushActiveChunk()
        clearAudioConflictAndErrorState()
        wasRecordingBeforeInterruption = false
        isSpeechActive = false
        currentDBFS = -60.0
        currentChunkDuration = 0
        currentSegmentElapsed = 0
        currentChunkHighlighted = false
        currentHighlightNote = ""

        if hadSessionProgress {
            state = .pausedByInterruption
        } else {
            state = .idle
            hasActiveSession = false
        }
        lastErrorMessage = Self.friendlyAudioErrorMessage(for: error, context: context)
    }

    private func observeAudioSessionNotifications() {
        let center = NotificationCenter.default

        let interruptionToken = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                self?.handleInterruption(notification)
            }
        }

        let routeToken = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                self?.handleRouteChange(notification)
            }
        }

        let foregroundToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleWillEnterForeground()
            }
        }

        notificationTokens = [interruptionToken, routeToken, foregroundToken]
    }

    private func handleWillEnterForeground() {
        guard state != .recording else { return }
        guard pendingAutoResumeOnConflict || wasRecordingBeforeInterruption else { return }
        conflictRetryAttempt = 0
        wasRecordingBeforeInterruption = false
        attemptAutoResume()
    }

    private func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeRaw = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
            return
        }

        switch type {
        case .began:
            if state == .recording || pendingAutoResumeOnConflict {
                wasRecordingBeforeInterruption = true
            }
            cancelConflictRetryTask()
            pendingAutoResumeOnConflict = false
            isWaitingForAudioResume = false
            audioStatusMessage = nil
            if state == .recording {
                pauseRecording(byUser: false)
            }
        case .ended:
            let optionsRaw = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            if pendingAutoResumeOnConflict {
                conflictRetryAttempt = 0
                wasRecordingBeforeInterruption = false
                attemptAutoResume()
            } else if wasRecordingBeforeInterruption && options.contains(.shouldResume) {
                conflictRetryAttempt = 0
                wasRecordingBeforeInterruption = false
                attemptAutoResume()
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ notification: Notification) {
        guard state == .recording else { return }
        guard let userInfo = notification.userInfo,
              let reasonRaw = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt else {
            return
        }

        // Ignore `.categoryChange`, `.override`, `.routeConfigurationChange`, and other non-hardware events.
        guard !AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: reasonRaw) else {
            return
        }

        let currentFormat = audioEngine.inputNode.outputFormat(forBus: 0)
        let converterFormat = vadQueue.sync { audioConverter?.inputFormat }
        let expectedSampleRate = converterFormat?.sampleRate ?? installedInputSampleRate
        let expectedChannelCount = converterFormat?.channelCount ?? installedInputChannelCount

        guard AudioSessionRecoveryHelper.needsAudioEngineReconfiguration(
            isEngineRunning: audioEngine.isRunning,
            isTapInstalled: isTapInstalled,
            currentSampleRate: currentFormat.sampleRate,
            currentChannelCount: currentFormat.channelCount,
            converterSampleRate: expectedSampleRate > 0 ? expectedSampleRate : nil,
            converterChannelCount: expectedChannelCount > 0 ? expectedChannelCount : nil
        ) else {
            // Engine is already running cleanly with the same input format; avoid needless session churn.
            clearAudioConflictAndErrorState()
            return
        }

        do {
            try configureAudioSession()
            if audioEngine.isRunning {
                audioEngine.stop()
            }
            try installInputTapIfNeeded()
            audioEngine.prepare()
            try audioEngine.start()
            clearAudioConflictAndErrorState()
        } catch {
            handleAudioConfigurationFailure(error, context: .routeChange)
        }
    }

    #if DEBUG
    func applyUITestActiveRecordingIfNeeded() {
        guard ProcessInfo.processInfo.arguments.contains("-UITestActiveRecording") else { return }
        state = .recording
        hasActiveSession = true
        isSpeechActive = true
        sessionElapsedSeconds = 18.4
        todaySavedSilenceSeconds = 6.0
        waveformSamples = [
            0.14, 0.22, 0.45, 0.76, 0.58, 0.31, 0.19, 0.42, 0.84, 0.67, 0.49, 0.28,
            0.20, 0.54, 0.79, 0.63, 0.39, 0.24, 0.46, 0.88, 0.71, 0.52, 0.33, 0.18,
            0.36, 0.68, 0.82, 0.55, 0.29, 0.17, 0.44, 0.73, 0.59, 0.34, 0.21, 0.15
        ]
    }
    #endif
}
