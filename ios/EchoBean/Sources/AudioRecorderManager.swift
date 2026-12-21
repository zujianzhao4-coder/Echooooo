@preconcurrency import AVFoundation
import Combine
import EchoBeanCore
import Foundation
import os
import UIKit

/// Explicit Sendable transport box for deep-copied PCM buffers handed from the CoreAudio tap
/// to our single serial `audioQueue` (single-owner handoff, zero shared mutation).
private struct SendablePCMBufferBox: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

/// Isolated high-frequency (~20Hz max) live recording meter model.
/// Observed ONLY by the waveform & timer subview so `ContentView`, `TabView`, and `SettingsView`
/// experience zero SwiftUI invalidations during active recording.
@MainActor
final class RecordingLiveMeter: ObservableObject {
    static let barCount = 48

    @Published private(set) var isSpeechActive: Bool = false
    @Published private(set) var currentDBFS: Float = -60.0
    @Published private(set) var elapsedWholeSeconds: Int = 0
    @Published private(set) var sessionElapsedSeconds: TimeInterval = 0
    @Published private(set) var currentChunkDuration: TimeInterval = 0
    @Published private(set) var currentSegmentElapsed: TimeInterval = 0
    @Published private(set) var todaySpeechSeconds: TimeInterval = 0
    @Published private(set) var todaySavedSilenceWholeSeconds: Int = 0
    @Published private(set) var todaySavedSilenceSeconds: TimeInterval = 0
    @Published private(set) var waveformSamples: [Float] = Array(repeating: 0.06, count: barCount)

    func apply(_ telemetry: LiveRecordingTelemetry) {
        if isSpeechActive != telemetry.isSpeechActive {
            isSpeechActive = telemetry.isSpeechActive
        }
        currentDBFS = telemetry.rmsDBFS
        currentChunkDuration = telemetry.currentChunkDuration
        currentSegmentElapsed = telemetry.currentSegmentElapsed
        sessionElapsedSeconds = telemetry.sessionElapsedSeconds

        let wholeElapsed = max(0, Int(telemetry.sessionElapsedSeconds))
        if elapsedWholeSeconds != wholeElapsed {
            elapsedWholeSeconds = wholeElapsed
        }

        todaySpeechSeconds = telemetry.todaySpeechSeconds
        todaySavedSilenceSeconds = telemetry.todaySavedSilenceSeconds
        let wholeSilence = max(0, Int(telemetry.todaySavedSilenceSeconds))
        if todaySavedSilenceWholeSeconds != wholeSilence {
            todaySavedSilenceWholeSeconds = wholeSilence
        }

        waveformSamples = telemetry.waveformSamples
    }

    func applyDailyStats(_ stats: DailyAcousticStats) {
        todaySpeechSeconds = stats.recordedSpeechSec
        todaySavedSilenceSeconds = stats.savedSilenceSec
        let wholeSilence = max(0, Int(stats.savedSilenceSec))
        if todaySavedSilenceWholeSeconds != wholeSilence {
            todaySavedSilenceWholeSeconds = wholeSilence
        }
    }

    func resetLiveSegmentOnly() {
        isSpeechActive = false
        currentDBFS = -60.0
        currentChunkDuration = 0
        currentSegmentElapsed = 0
    }

    func resetSessionVisuals() {
        isSpeechActive = false
        currentDBFS = -60.0
        elapsedWholeSeconds = 0
        sessionElapsedSeconds = 0
        currentChunkDuration = 0
        currentSegmentElapsed = 0
        waveformSamples = Array(repeating: 0.06, count: Self.barCount)
    }

    #if DEBUG
    func applyUITestActiveSample() {
        isSpeechActive = true
        currentDBFS = -24.0
        sessionElapsedSeconds = 18.4
        elapsedWholeSeconds = 18
        todaySavedSilenceSeconds = 6.0
        todaySavedSilenceWholeSeconds = 6
        waveformSamples = [
            0.14, 0.22, 0.45, 0.76, 0.58, 0.31, 0.19, 0.42, 0.84, 0.67, 0.49, 0.28,
            0.20, 0.54, 0.79, 0.63, 0.39, 0.24, 0.46, 0.88, 0.71, 0.52, 0.33, 0.18,
            0.36, 0.68, 0.82, 0.55, 0.29, 0.17, 0.44, 0.73, 0.59, 0.34, 0.21, 0.15,
            0.28, 0.56, 0.74, 0.61, 0.42, 0.25, 0.38, 0.69, 0.81, 0.53, 0.30, 0.16
        ]
    }
    #endif
}

/// Manages zero-friction, background-capable, single-encoder VAD-gated 16kHz mono `.m4a` recording
/// with atomic `.tmp.m4a -> .m4a` rotation, O(1) waveform ring buffering, coalesced 20Hz UI metering,
/// zero synchronous `@MainActor` queue blocking, and full `AVAudioSession`/`AVAudioEngine` self-healing.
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

    /// Dedicated high-frequency telemetry object observed only by the live waveform/timer stage.
    let liveMeter = RecordingLiveMeter()

    // Coarse lifecycle state ONLY — never mutated per audio frame.
    @Published private(set) var state: RecordingState = .idle
    @Published private(set) var currentChunkHighlighted: Bool = false
    @Published private(set) var currentHighlightNote: String = ""
    @Published private(set) var sessionHighlightCount: Int = 0
    @Published private(set) var lastCompletedSessionDuration: TimeInterval = 0
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var audioStatusMessage: String?
    @Published private(set) var isWaitingForAudioResume: Bool = false

    @Published private(set) var currentSessionId: String
    @Published var currentSessionTag: SessionTag {
        didSet {
            UserDefaults.standard.set(currentSessionTag.rawValue, forKey: Self.sessionTagDefaultsKey)
            let label = currentSessionTag.rawValue
            audioQueue.async { [weak self] in
                self?.pipelineSessionLabel = label
            }
        }
    }
    @Published private(set) var todaySessionCount: Int = 0
    @Published private(set) var hasActiveSession: Bool = false

    @Published var vadThresholdDBFS: Float {
        didSet {
            UserDefaults.standard.set(vadThresholdDBFS, forKey: Self.thresholdDefaultsKey)
            let threshold = vadThresholdDBFS
            audioQueue.async { [weak self] in
                self?.pipeline.vadDetector.config.rmsThresholdDBFS = threshold
            }
        }
    }

    @Published var hangoverDuration: TimeInterval {
        didSet {
            UserDefaults.standard.set(hangoverDuration, forKey: Self.hangoverDefaultsKey)
            let hangover = hangoverDuration
            audioQueue.async { [weak self] in
                self?.pipeline.vadDetector.config.hangoverDuration = hangover
            }
        }
    }

    @Published var maxChunkDuration: TimeInterval {
        didSet {
            UserDefaults.standard.set(maxChunkDuration, forKey: Self.maxChunkDefaultsKey)
            let maxDur = maxChunkDuration
            audioQueue.async { [weak self] in
                self?.pipeline.vadDetector.config.maxChunkDuration = maxDur
            }
        }
    }

    // Convenience read-through accessors (non-publishing) for views reading snapshots.
    var isSpeechActive: Bool { liveMeter.isSpeechActive }
    var currentDBFS: Float { liveMeter.currentDBFS }
    var currentChunkDuration: TimeInterval { liveMeter.currentChunkDuration }
    var currentSegmentElapsed: TimeInterval { liveMeter.currentSegmentElapsed }
    var sessionElapsedSeconds: TimeInterval { liveMeter.sessionElapsedSeconds }
    var waveformSamples: [Float] { liveMeter.waveformSamples }
    var todaySpeechSeconds: TimeInterval { liveMeter.todaySpeechSeconds }
    var todaySavedSilenceSeconds: TimeInterval { liveMeter.todaySavedSilenceSeconds }

    // Use `.v2` keys so legacy defaults do not override tuned acoustic & 90s rolling-chunk defaults.
    private static let thresholdDefaultsKey = "echobean.vad.thresholdDBFS.v2"
    private static let hangoverDefaultsKey = "echobean.vad.hangoverSec"
    private static let maxChunkDefaultsKey = "echobean.vad.maxChunkSec.v2"
    private static let sessionTagDefaultsKey = "echobean.session.tag"
    private static let sessionCountDateKey = "echobean.session.countDate"
    private static let sessionCountValueKey = "echobean.session.countValue"
    private nonisolated static let minimumManualSegmentSeconds: TimeInterval = 0.4
    private nonisolated static let maxInFlightTapBuffers = 12

    private let queueStore: SyncQueueStore
    private let onChunkEnqueued: @MainActor () -> Void
    private let cachedDeviceName: String

    // Rebuilt cleanly whenever `mediaServicesWereResetNotification` fires.
    private var audioEngine = AVAudioEngine()

    // Dedicated serial audio processing & file writer queue with per-work-item autorelease draining.
    private let audioQueue = DispatchQueue(
        label: "com.echobean.audio.pipeline",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )

    // Real-time tap bridge state (O(1) unfair lock, zero allocation, zero I/O).
    private struct TapBridgeState {
        var isAcceptingBuffers: Bool = false
        var inFlightCount: Int = 0
        var sessionGeneration: UInt64 = 0
    }
    private let tapBridgeLock = OSAllocatedUnfairLock(initialState: TapBridgeState())

    // Single-slot coalesced telemetry state: at most ONE MainActor flush task can ever be in flight.
    private struct PendingTelemetryState {
        var latest: LiveRecordingTelemetry?
        var isFlushScheduled: Bool = false
    }
    private let telemetryLock = OSAllocatedUnfairLock(initialState: PendingTelemetryState())

    // Accessed exclusively on `audioQueue`.
    nonisolated(unsafe) private let pipeline: RecordingPipelineStateMachine
    nonisolated(unsafe) private var audioConverter: AVAudioConverter?
    nonisolated(unsafe) private var converterInputSampleRate: Double = 0
    nonisolated(unsafe) private var converterInputChannels: AVAudioChannelCount = 0
    nonisolated(unsafe) private var converterInputFormat: AVAudioCommonFormat = .pcmFormatFloat32
    nonisolated(unsafe) private var converterInputInterleaved: Bool = false
    nonisolated(unsafe) private var targetPCMFormat: AVAudioFormat

    // Single-encoder invariant: at most ONE of `activeAudioFile` or `fallbackAudioFile` is open at any time.
    nonisolated(unsafe) private var activeAudioFile: AVAudioFile?
    nonisolated(unsafe) private var activeChunkId: UUID?
    nonisolated(unsafe) private var activeChunkFinalFileName: String?
    nonisolated(unsafe) private var activeChunkTempURL: URL?
    nonisolated(unsafe) private var activeChunkStartDate: Date?
    nonisolated(unsafe) private var activeChunkPreRollDuration: TimeInterval = 0
    nonisolated(unsafe) private var activeChunkWrittenDuration: TimeInterval = 0

    nonisolated(unsafe) private var fallbackAudioFile: AVAudioFile?
    nonisolated(unsafe) private var fallbackChunkId: UUID?
    nonisolated(unsafe) private var fallbackFinalFileName: String?
    nonisolated(unsafe) private var fallbackTempURL: URL?
    nonisolated(unsafe) private var fallbackStartDate: Date?
    nonisolated(unsafe) private var fallbackWrittenDuration: TimeInterval = 0

    nonisolated(unsafe) private var pipelineSessionId: String
    nonisolated(unsafe) private var pipelineSessionLabel: String
    nonisolated(unsafe) private var cachedDailyStats: DailyAcousticStats

    private static let conflictRetryDelaysNanoseconds: [UInt64] = [
        600_000_000,   // 0.6s
        1_800_000_000  // 1.8s
    ]

    // Authoritative finite state machine enforcing lifecycle & tap ownership invariants.
    private var sessionMachine = RecordingSessionStateMachine()

    // Thread-safe tracking of live `.tmp.m4a` filenames so orphan/prune jobs NEVER delete active recordings.
    private let activeTempFilesLock = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    nonisolated func activeTemporaryFileNames() -> Set<String> {
        activeTempFilesLock.withLock { $0 }
    }

    nonisolated private func registerActiveTempFile(_ url: URL) {
        let name = url.lastPathComponent
        _ = activeTempFilesLock.withLock { $0.insert(name) }
    }

    nonisolated private func unregisterActiveTempFile(_ url: URL?) {
        guard let name = url?.lastPathComponent else { return }
        _ = activeTempFilesLock.withLock { $0.remove(name) }
    }

    private var sessionNeedsCountIncrement = true
    private var wasRecordingBeforeInterruption = false
    private var pendingAutoResumeOnConflict = false
    private var isUITestSimulatedRecording = false
    private var hasAppliedUITestPreview = false
    private var conflictRetryAttempt = 0
    nonisolated(unsafe) private var conflictRetryTask: Task<Void, Never>?
    nonisolated(unsafe) private var reconfigureTask: Task<Void, Never>?
    private var installedInputSampleRate: Double = 0
    private var installedInputChannelCount: AVAudioChannelCount = 0
    private var notificationTokens: [NSObjectProtocol] = []

    init(queueStore: SyncQueueStore, onChunkEnqueued: @escaping @MainActor () -> Void) {
        self.queueStore = queueStore
        self.onChunkEnqueued = onChunkEnqueued

        let rawDeviceName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cachedDeviceName = rawDeviceName.isEmpty ? "iPhone" : rawDeviceName

        let storedThreshold = UserDefaults.standard.object(forKey: Self.thresholdDefaultsKey) as? Float ?? -48.0
        let storedHangover = UserDefaults.standard.object(forKey: Self.hangoverDefaultsKey) as? TimeInterval ?? 2.5
        let storedMaxChunk = UserDefaults.standard.object(forKey: Self.maxChunkDefaultsKey) as? TimeInterval ?? 90.0
        let storedTagRaw = UserDefaults.standard.string(forKey: Self.sessionTagDefaultsKey) ?? SessionTag.meeting.rawValue
        let initialTag = SessionTag(rawValue: storedTagRaw) ?? .meeting
        let initialSessionId = Self.makeSessionId()

        self.vadThresholdDBFS = storedThreshold
        self.hangoverDuration = storedHangover
        self.maxChunkDuration = max(60.0, min(300.0, storedMaxChunk))
        self.currentSessionTag = initialTag
        self.currentSessionId = initialSessionId
        self.pipelineSessionId = initialSessionId
        self.pipelineSessionLabel = ""
        self.cachedDailyStats = queueStore.dailyStatsSnapshot()

        let config = VADConfig(
            sampleRate: 16_000,
            rmsThresholdDBFS: storedThreshold,
            minZCR: 0.015,
            maxZCR: 0.50,
            hangoverDuration: storedHangover,
            maxChunkDuration: max(60.0, min(300.0, storedMaxChunk)),
            minChunkDuration: 0.4,
            minVoicedFrames: 2
        )
        self.pipeline = RecordingPipelineStateMachine(
            vadConfig: config,
            preRollMaxDuration: 0.40,
            preRollMaxBuffers: 6,
            waveformCapacity: RecordingLiveMeter.barCount,
            maxMeterHz: 20.0,
            silenceFlushBatchSeconds: 30.0,
            maxFallbackDurationSeconds: 90.0
        )
        self.targetPCMFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) ?? AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
            ?? AVAudioFormat()

        super.init()

        loadTodaySessionCount()
        refreshDailyMetricsFromStore()
        observeSystemAndAudioNotifications()
    }

    deinit {
        conflictRetryTask?.cancel()
        reconfigureTask?.cancel()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Public Controls & Multi-Session Management

    func toggleRecording() {
        switch state {
        case .idle:
            startRecording()
        case .pausedByUser, .pausedByInterruption:
            resumeRecording()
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
        let newId = Self.makeSessionId()
        let label = currentSessionTag.rawValue

        if wasRecording {
            enqueueSplitOnAudioQueue(note: "", nextSessionId: newId, nextSessionLabel: label, resetSessionClock: true)
        } else if hasActiveSession {
            teardownEngineAndFinalizeAsync(
                resetSessionAfterFlush: true,
                nextSessionId: newId,
                nextSessionLabel: label
            )
        } else {
            audioQueue.async { [weak self] in
                guard let self else { return }
                self.pipelineSessionId = newId
                self.pipelineSessionLabel = label
                self.pipeline.resetForNewSession()
            }
        }

        currentSessionId = newId
        hasActiveSession = true
        lastCompletedSessionDuration = 0
        currentChunkHighlighted = false
        currentHighlightNote = ""
        sessionHighlightCount = 0
        liveMeter.resetSessionVisuals()
        sessionNeedsCountIncrement = false
        incrementTodaySessionCount()

        if !wasRecording {
            startRecording()
        }
    }

    func startRecording() {
        if isUITestSimulatedRecording {
            state = .recording
            hasActiveSession = true
            lastCompletedSessionDuration = 0
            return
        }
        clearAudioConflictAndErrorState()
        wasRecordingBeforeInterruption = false

        let now = ProcessInfo.processInfo.systemUptime
        let isResumingExisting = hasActiveSession && (state == .pausedByUser || state == .pausedByInterruption)

        let expectedGeneration: UInt64
        if isResumingExisting {
            if case .preparing = sessionMachine.phase { return }
            if case .recording = sessionMachine.phase { return }
            expectedGeneration = sessionMachine.generation
        } else {
            let prep = sessionMachine.transition(.beginPrepare(sessionId: currentSessionId, now: now))
            guard prep.accepted else { return }
            expectedGeneration = prep.generation
            lastCompletedSessionDuration = 0
        }

        requestMicrophonePermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            // Guard against user stopping/cancelling while the OS permission dialog was visible.
            guard self.sessionMachine.isCurrentGeneration(expectedGeneration) else { return }
            if !isResumingExisting, case .preparing = self.sessionMachine.phase {
                // OK to continue
            } else if isResumingExisting, self.sessionMachine.phase.isPaused {
                // OK to resume
            } else {
                return
            }

            guard granted else {
                let errMsg = Self.friendlyAudioErrorMessage(
                    for: NSError(domain: "EchoBean.Audio.Permission", code: -1),
                    context: .permissionDenied
                )
                self.sessionMachine.transition(.fail(message: errMsg, now: ProcessInfo.processInfo.systemUptime))
                self.state = .idle
                self.lastErrorMessage = errMsg
                return
            }
            if !self.hasActiveSession {
                self.hasActiveSession = true
                if self.sessionNeedsCountIncrement {
                    self.incrementTodaySessionCount()
                    self.sessionNeedsCountIncrement = false
                }
            }
            self.configureAndStartEngine(resetSessionClock: !isResumingExisting)
        }
    }

    func resumeRecording() {
        startRecording()
    }

    func pauseRecording(byUser: Bool = true) {
        if isUITestSimulatedRecording {
            state = byUser ? .pausedByUser : .pausedByInterruption
            return
        }
        guard state == .recording || sessionMachine.phase == .preparing else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if case .preparing = sessionMachine.phase {
            clearAudioConflictAndErrorState()
            wasRecordingBeforeInterruption = false
            let fin = sessionMachine.transition(.beginFinalize(now: now))
            let finGen = fin.generation
            teardownEngineAndFinalizeAsync(
                resetSessionAfterFlush: true,
                nextSessionId: nil,
                nextSessionLabel: nil,
                deactivateSession: true
            ) { [weak self] in
                guard let self, self.sessionMachine.isCurrentGeneration(finGen) else { return }
                self.sessionMachine.transition(.finalizeCompleted(now: ProcessInfo.processInfo.systemUptime))
            }
            state = .idle
            hasActiveSession = false
            currentChunkHighlighted = false
            currentHighlightNote = ""
            sessionHighlightCount = 0
            liveMeter.resetSessionVisuals()
            return
        }
        if byUser {
            clearAudioConflictAndErrorState()
            wasRecordingBeforeInterruption = false
            sessionMachine.transition(.pause(reason: .user, now: now))
        } else {
            cancelConflictRetryTask()
            sessionMachine.transition(.pause(reason: .interruption, now: now))
        }
        teardownEngineAndFinalizeAsync(
            resetSessionAfterFlush: false,
            nextSessionId: nil,
            nextSessionLabel: nil,
            deactivateSession: true
        )
        state = byUser ? .pausedByUser : .pausedByInterruption
        currentChunkHighlighted = false
        currentHighlightNote = ""
        liveMeter.resetLiveSegmentOnly()
    }

    func stopRecording() {
        stopAndFinishSession()
    }

    /// Stops recording, atomically commits any captured audio (>= 0.4s) in the background with
    /// UIApplication background-task protection, and ends the active session without blocking MainActor.
    func stopAndFinishSession() {
        if isUITestSimulatedRecording {
            isUITestSimulatedRecording = false
            lastCompletedSessionDuration = liveMeter.sessionElapsedSeconds
            state = .idle
            hasActiveSession = false
            currentChunkHighlighted = false
            currentHighlightNote = ""
            sessionHighlightCount = 0
            liveMeter.resetSessionVisuals()
            return
        }
        guard state != .idle || hasActiveSession || sessionMachine.phase.isBusy else { return }
        clearAudioConflictAndErrorState()
        wasRecordingBeforeInterruption = false
        let now = ProcessInfo.processInfo.systemUptime
        let fin = sessionMachine.transition(.beginFinalize(now: now))
        let finGen = fin.generation
        let nextId = Self.makeSessionId()

        lastCompletedSessionDuration = liveMeter.sessionElapsedSeconds
        state = .idle
        hasActiveSession = false
        sessionNeedsCountIncrement = true
        currentSessionId = nextId
        currentChunkHighlighted = false
        currentHighlightNote = ""
        sessionHighlightCount = 0
        liveMeter.resetSessionVisuals()

        teardownEngineAndFinalizeAsync(
            resetSessionAfterFlush: true,
            nextSessionId: nextId,
            nextSessionLabel: "",
            deactivateSession: true
        ) { [weak self] in
            guard let self, self.sessionMachine.isCurrentGeneration(finGen) else { return }
            self.sessionMachine.transition(.finalizeCompleted(now: ProcessInfo.processInfo.systemUptime))
        }
    }

    /// Immediately cuts the current live recording into the upload queue (`forceTranscribe: true`)
    /// without stopping recording, then seamlessly continues capturing the next slice in the same session.
    @discardableResult
    func splitAndSendCurrentSegment(note: String = "") -> Bool {
        guard !isUITestSimulatedRecording, state == .recording else { return false }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let likelyHasAudio = liveMeter.currentSegmentElapsed >= Self.minimumManualSegmentSeconds

        enqueueSplitOnAudioQueue(
            note: trimmed,
            nextSessionId: nil,
            nextSessionLabel: nil,
            resetSessionClock: false
        )

        currentChunkHighlighted = false
        currentHighlightNote = ""
        liveMeter.resetLiveSegmentOnly()
        return likelyHasAudio
    }

    /// Marks the currently active speech chunk (or waiting fallback / paused session) as a highlight.
    func markCurrentChunkHighlight(note: String) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        currentChunkHighlighted = true
        sessionHighlightCount += 1
        if !trimmed.isEmpty {
            currentHighlightNote = Self.mergeHighlightNotes(currentHighlightNote, trimmed)
        }
        audioQueue.async { [weak self] in
            self?.pipeline.markHighlight(note: trimmed)
        }
    }

    private nonisolated static func mergeHighlightNotes(_ existing: String, _ incoming: String) -> String {
        var parts = existing
            .split(separator: "；")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for piece in incoming.split(separator: "；") {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !parts.contains(trimmed) {
                parts.append(trimmed)
            }
        }
        return parts.joined(separator: "；")
    }

    func refreshDailyMetricsFromStore() {
        let stats = queueStore.dailyStatsSnapshot()
        liveMeter.applyDailyStats(stats)
        audioQueue.async { [weak self] in
            self?.cachedDailyStats = stats
        }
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

    // MARK: - AVAudioSession & Engine Lifecycle (Zero Blocking, Self-Healing)

    private func requestMicrophonePermissionIfNeeded(completion: @escaping @MainActor (Bool) -> Void) {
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
        // `.default` mode preserves iOS hardware AGC for handheld/desk speech clarity.
        try session.setCategory(.playAndRecord, mode: .default, options: options)
        // Prefer 40ms IO buffer (~25Hz hardware cadence) for crisp latency and low battery/CPU wakeups.
        try? session.setPreferredIOBufferDuration(0.04)
        try session.setActive(true)
    }

    private func configureAndStartEngine(resetSessionClock: Bool) {
        reconfigureTask?.cancel()
        reconfigureTask = nil

        do {
            try configureAudioSession()

            let sessId = currentSessionId
            let stats = queueStore.dailyStatsSnapshot()
            let generation = tapBridgeLock.withLock { state -> UInt64 in
                state.isAcceptingBuffers = false
                state.sessionGeneration &+= 1
                return state.sessionGeneration
            }

            audioQueue.async { [weak self] in
                guard let self else { return }
                self.pipelineSessionId = sessId
                self.cachedDailyStats = stats
                if resetSessionClock {
                    self.pipeline.resetForNewSession()
                    self.discardAllOpenFilesLocked(clearHighlight: true)
                } else {
                    self.pipeline.resetForResumeWithinSession()
                    self.discardAllOpenFilesLocked(clearHighlight: false)
                }
                self.resetConverterLocked()
            }

            try installInputTapSafely(generation: generation)
            audioEngine.prepare()
            if !audioEngine.isRunning {
                try audioEngine.start()
            }

            tapBridgeLock.withLock { state in
                if state.sessionGeneration == generation {
                    state.isAcceptingBuffers = true
                }
            }

            let now = ProcessInfo.processInfo.systemUptime
            if case .preparing = sessionMachine.phase {
                sessionMachine.transition(.engineStarted(now: now))
            } else if sessionMachine.phase.isPaused {
                sessionMachine.transition(.resume(now: now))
            } else if sessionMachine.phase.canStart {
                sessionMachine.transition(.beginPrepare(sessionId: sessId, now: now))
                sessionMachine.transition(.engineStarted(now: now))
            }

            state = .recording
            wasRecordingBeforeInterruption = false
            clearAudioConflictAndErrorState()
        } catch {
            handleAudioConfigurationFailure(error, context: .startRecording)
        }
    }

    private func installInputTapSafely(generation: UInt64) throws {
        let inputNode = audioEngine.inputNode
        if sessionMachine.isTapInstalled {
            inputNode.removeTap(onBus: 0)
            sessionMachine.markTapRemoved()
        }

        // Validate live hardware format first, then pass `format: nil` to `installTap` so AVAudioEngine
        // binds natively to the live hardware format without throwing an uncatchable ObjC NSException
        // if Bluetooth/AirPods sample rate switches mid-call (convertTo16kMonoLocked handles any format dynamically).
        let outputFormat = inputNode.outputFormat(forBus: 0)
        let hwInputFormat = inputNode.inputFormat(forBus: 0)
        let observedFormat: AVAudioFormat
        if outputFormat.sampleRate > 0 && outputFormat.channelCount > 0 {
            observedFormat = outputFormat
        } else if hwInputFormat.sampleRate > 0 && hwInputFormat.channelCount > 0 {
            observedFormat = hwInputFormat
        } else {
            throw NSError(domain: "EchoBean.Audio", code: -1)
        }

        installedInputSampleRate = observedFormat.sampleRate
        installedInputChannelCount = observedFormat.channelCount

        guard sessionMachine.markTapInstalled() else { return }
        // 4096 frames @ 48kHz ≈ 85ms (~11.7 callbacks/sec) — eliminates high-frequency interrupt storms.
        let tapBufferSize: AVAudioFrameCount = 4096
        inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: nil) { [weak self] buffer, _ in
            guard let self else { return }
            self.enqueueTapBufferRealtime(buffer, generation: generation)
        }
    }

    /// Real-time CoreAudio tap callback: ZERO I/O, ZERO heavy locks, bounded backpressure, immediate deep copy.
    nonisolated private func enqueueTapBufferRealtime(_ buffer: AVAudioPCMBuffer, generation: UInt64) {
        guard buffer.frameLength > 0 else { return }

        let accepted = tapBridgeLock.withLock { state -> Bool in
            guard state.isAcceptingBuffers,
                  state.sessionGeneration == generation,
                  state.inFlightCount < Self.maxInFlightTapBuffers else {
                return false
            }
            state.inFlightCount += 1
            return true
        }
        guard accepted else { return }

        guard let copiedBuffer = Self.clonePCMBuffer(buffer) else {
            tapBridgeLock.withLock { state in
                state.inFlightCount = max(0, state.inFlightCount - 1)
            }
            return
        }

        let boxedBuffer = SendablePCMBufferBox(buffer: copiedBuffer)
        let captureUptime = ProcessInfo.processInfo.systemUptime
        audioQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.tapBridgeLock.withLock { state in
                    state.inFlightCount = max(0, state.inFlightCount - 1)
                }
            }
            autoreleasepool {
                let stillValid = self.tapBridgeLock.withLock { state in
                    state.sessionGeneration == generation
                }
                guard stillValid else { return }
                self.processIncomingAudioBuffer(boxedBuffer.buffer, uptime: captureUptime)
            }
        }
    }

    /// Fast O(frames) deep copy so CoreAudio can safely recycle its tap buffer immediately.
    nonisolated private static func clonePCMBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameCount = source.frameLength
        guard frameCount > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: frameCount) else {
            return nil
        }
        copy.frameLength = frameCount

        let channelCount = Int(source.format.channelCount)
        if let srcFloat = source.floatChannelData, let dstFloat = copy.floatChannelData {
            let bytes = Int(frameCount) * MemoryLayout<Float>.stride
            if source.format.isInterleaved {
                memcpy(dstFloat[0], srcFloat[0], bytes * channelCount)
            } else {
                for ch in 0..<channelCount {
                    memcpy(dstFloat[ch], srcFloat[ch], bytes)
                }
            }
            return copy
        }
        if let srcInt16 = source.int16ChannelData, let dstInt16 = copy.int16ChannelData {
            let bytes = Int(frameCount) * MemoryLayout<Int16>.stride
            if source.format.isInterleaved {
                memcpy(dstInt16[0], srcInt16[0], bytes * channelCount)
            } else {
                for ch in 0..<channelCount {
                    memcpy(dstInt16[ch], srcInt16[ch], bytes)
                }
            }
            return copy
        }
        if let srcInt32 = source.int32ChannelData, let dstInt32 = copy.int32ChannelData {
            let bytes = Int(frameCount) * MemoryLayout<Int32>.stride
            if source.format.isInterleaved {
                memcpy(dstInt32[0], srcInt32[0], bytes * channelCount)
            } else {
                for ch in 0..<channelCount {
                    memcpy(dstInt32[ch], srcInt32[ch], bytes)
                }
            }
            return copy
        }
        return nil
    }

    /// Stops engine immediately on MainActor (non-blocking) and flushes/commits open `.tmp.m4a` files
    /// asynchronously on `audioQueue` inside a `UIApplication` background task so iOS never kills mid-flush.
    private func teardownEngineAndFinalizeAsync(
        resetSessionAfterFlush: Bool,
        nextSessionId: String?,
        nextSessionLabel: String?,
        deactivateSession: Bool = true,
        skipEngineTouch: Bool = false,
        onFinished: (@MainActor () -> Void)? = nil
    ) {
        reconfigureTask?.cancel()
        reconfigureTask = nil

        let generation = tapBridgeLock.withLock { state -> UInt64 in
            state.isAcceptingBuffers = false
            state.sessionGeneration &+= 1
            return state.sessionGeneration
        }

        if !skipEngineTouch {
            if sessionMachine.isTapInstalled {
                audioEngine.inputNode.removeTap(onBus: 0)
                sessionMachine.markTapRemoved()
            }
            if audioEngine.isRunning {
                audioEngine.stop()
            }
        } else {
            sessionMachine.markTapRemoved()
        }
        installedInputSampleRate = 0
        installedInputChannelCount = 0

        if deactivateSession && !skipEngineTouch {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }

        let bgTask = OneShotBackgroundTask(name: "EchoBeanAudioFinalize")
        audioQueue.async { [weak self] in
            defer { bgTask.end() }
            guard let self else { return }
            autoreleasepool {
                self.resetConverterLocked()
                _ = self.finalizeCurrentRecordingLocked(
                    note: "",
                    expectedGeneration: generation,
                    flushStandaloneHighlightIfNoAudio: resetSessionAfterFlush
                )
                if resetSessionAfterFlush {
                    if let nextSessionId {
                        self.pipelineSessionId = nextSessionId
                    }
                    if let nextSessionLabel {
                        self.pipelineSessionLabel = nextSessionLabel
                    }
                    self.pipeline.resetForNewSession()
                }
            }
            if let onFinished {
                Task { @MainActor in
                    onFinished()
                }
            }
        }
    }

    private func enqueueSplitOnAudioQueue(
        note: String,
        nextSessionId: String?,
        nextSessionLabel: String?,
        resetSessionClock: Bool
    ) {
        let generation = tapBridgeLock.withLock { $0.sessionGeneration }
        let bgTask = OneShotBackgroundTask(name: "EchoBeanAudioSplit")
        audioQueue.async { [weak self] in
            defer { bgTask.end() }
            guard let self else { return }
            autoreleasepool {
                _ = self.finalizeCurrentRecordingLocked(note: note, expectedGeneration: generation)
                if let nextSessionId {
                    self.pipelineSessionId = nextSessionId
                }
                if let nextSessionLabel {
                    self.pipelineSessionLabel = nextSessionLabel
                }
                if resetSessionClock {
                    self.pipeline.resetForNewSession()
                }
            }
        }
    }

    /// Synchronous flush reserved exclusively for `UIApplication.willTerminateNotification` so sealed
    /// `.tmp.m4a` audio is committed before the OS reaps the process.
    private func flushSynchronouslyForTermination() {
        reconfigureTask?.cancel()
        reconfigureTask = nil
        let generation = tapBridgeLock.withLock { state -> UInt64 in
            state.isAcceptingBuffers = false
            state.sessionGeneration &+= 1
            return state.sessionGeneration
        }
        if sessionMachine.isTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            sessionMachine.markTapRemoved()
        }
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioQueue.sync {
            autoreleasepool {
                self.resetConverterLocked()
                _ = self.finalizeCurrentRecordingLocked(
                    note: "",
                    expectedGeneration: generation,
                    flushStandaloneHighlightIfNoAudio: true
                )
                self.pipeline.resetForNewSession()
            }
        }
        sessionMachine.transition(.reset)
        state = .idle
        hasActiveSession = false
    }

    // MARK: - Audio Processing Pipeline (`audioQueue` only)

    nonisolated private func processIncomingAudioBuffer(_ inputBuffer: AVAudioPCMBuffer, uptime: TimeInterval) {
        guard let convertedBuffer = convertTo16kMonoLocked(inputBuffer),
              let channelData = convertedBuffer.floatChannelData?[0] else {
            return
        }

        let frameCount = Int(convertedBuffer.frameLength)
        guard frameCount > 0 else { return }

        let samples = Array(UnsafeBufferPointer(start: channelData, count: frameCount))
        let duration = Double(frameCount) / targetPCMFormat.sampleRate
        let step = pipeline.processFrame(samples: samples, duration: duration, uptime: uptime)

        if step.silenceDeltaToPersist > 0 {
            try? queueStore.recordSavedSilenceOnly(step.silenceDeltaToPersist)
            cachedDailyStats = queueStore.dailyStatsSnapshot()
        }

        switch step.encoderAction {
        case .writeFallback(let rotateExisting):
            if rotateExisting || fallbackAudioFile == nil {
                // Preserve any pending highlight marked during waiting silence across >90s fallback rotation.
                discardFallbackFileLocked(clearHighlight: false)
                openNewFallbackFileLocked()
            }
            writeBufferToFallbackFileLocked(convertedBuffer, duration: duration)

        case .startActiveSpeech(let preRollFrames, let inheritHighlight, let inheritNote):
            // Single-encoder exclusivity: close & remove idle fallback before opening active speech file.
            discardFallbackFileLocked(clearHighlight: false)
            let preRollDuration = preRollFrames.reduce(0.0) { $0 + $1.duration }
            openNewActiveFileLocked(
                preRollDuration: preRollDuration,
                inheritHighlight: inheritHighlight,
                inheritNote: inheritNote
            )
            for frame in preRollFrames {
                if let pcm = makePCMBufferLocked(from: frame.samples) {
                    writeBufferToActiveFileLocked(pcm, duration: frame.duration)
                }
            }
            writeBufferToActiveFileLocked(convertedBuffer, duration: duration)

        case .writeActiveSpeech:
            if activeAudioFile == nil {
                openNewActiveFileLocked(preRollDuration: 0, inheritHighlight: false, inheritNote: "")
            }
            writeBufferToActiveFileLocked(convertedBuffer, duration: duration)

        case .splitActiveChunk(let completed, let isHighlight, let highlightNote):
            writeBufferToActiveFileLocked(convertedBuffer, duration: duration)
            let gen = tapBridgeLock.withLock { $0.sessionGeneration }
            _ = finalizeActiveFileLocked(
                completed: completed,
                isHighlight: isHighlight,
                highlightNote: highlightNote,
                forceTranscribe: false,
                expectedGeneration: gen
            )
            openNewActiveFileLocked(preRollDuration: 0, inheritHighlight: false, inheritNote: "")

        case .finishActiveSpeech(let completed, let isHighlight, let highlightNote):
            writeBufferToActiveFileLocked(convertedBuffer, duration: duration)
            let gen = tapBridgeLock.withLock { $0.sessionGeneration }
            _ = finalizeActiveFileLocked(
                completed: completed,
                isHighlight: isHighlight,
                highlightNote: highlightNote,
                forceTranscribe: false,
                expectedGeneration: gen
            )
        }

        if step.shouldEmitTelemetry {
            let chunkDur = step.vadResult.currentChunkDuration
            let telemetry = LiveRecordingTelemetry(
                isSpeechActive: step.vadResult.isRecordingActive,
                rmsDBFS: step.vadResult.rmsDBFS,
                currentChunkDuration: chunkDur,
                currentSegmentElapsed: step.currentSegmentElapsed,
                sessionElapsedSeconds: step.sessionElapsedSeconds,
                todaySpeechSeconds: cachedDailyStats.recordedSpeechSec + chunkDur,
                todaySavedSilenceSeconds: cachedDailyStats.savedSilenceSec + pipeline.pendingSilenceFlushCounter,
                waveformSamples: pipeline.waveformRing.orderedSamples()
            )
            scheduleCoalescedTelemetryFlush(telemetry)
        }
    }

    nonisolated private func scheduleCoalescedTelemetryFlush(_ telemetry: LiveRecordingTelemetry) {
        let shouldDispatch = telemetryLock.withLock { state -> Bool in
            state.latest = telemetry
            if state.isFlushScheduled {
                return false
            }
            state.isFlushScheduled = true
            return true
        }
        guard shouldDispatch else { return }

        Task { @MainActor [weak self] in
            self?.drainPendingTelemetry()
        }
    }

    private func drainPendingTelemetry() {
        let snapshot = telemetryLock.withLock { state -> LiveRecordingTelemetry? in
            let value = state.latest
            state.latest = nil
            state.isFlushScheduled = false
            return value
        }
        guard let snapshot, state == .recording else { return }
        liveMeter.apply(snapshot)
    }

    nonisolated private func resetConverterLocked() {
        audioConverter = nil
        converterInputSampleRate = 0
        converterInputChannels = 0
        converterInputFormat = .pcmFormatFloat32
        converterInputInterleaved = false
    }

    nonisolated private func convertTo16kMonoLocked(_ inputBuffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let inFmt = inputBuffer.format
        if inFmt.sampleRate == targetPCMFormat.sampleRate &&
            inFmt.channelCount == 1 &&
            inFmt.commonFormat == .pcmFormatFloat32 &&
            !inFmt.isInterleaved {
            return inputBuffer
        }

        if audioConverter == nil
            || abs(converterInputSampleRate - inFmt.sampleRate) > 0.5
            || converterInputChannels != inFmt.channelCount
            || converterInputFormat != inFmt.commonFormat
            || converterInputInterleaved != inFmt.isInterleaved {
            audioConverter = AVAudioConverter(from: inFmt, to: targetPCMFormat)
            converterInputSampleRate = inFmt.sampleRate
            converterInputChannels = inFmt.channelCount
            converterInputFormat = inFmt.commonFormat
            converterInputInterleaved = inFmt.isInterleaved
        }

        guard let converter = audioConverter else { return nil }
        let ratio = targetPCMFormat.sampleRate / max(1.0, inFmt.sampleRate)
        let outCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 64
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
            resetConverterLocked()
            return nil
        }
        if outputBuffer.frameLength == 0 {
            return nil
        }
        return outputBuffer
    }

    nonisolated private func makePCMBufferLocked(from samples: [Float]) -> AVAudioPCMBuffer? {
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

    // MARK: - Single-Encoder Atomic File Operations (`audioQueue` only)

    @discardableResult
    nonisolated private func finalizeCurrentRecordingLocked(
        note: String,
        expectedGeneration: UInt64,
        flushStandaloneHighlightIfNoAudio: Bool = false
    ) -> Bool {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            pipeline.markHighlight(note: trimmed)
        }

        let capturedHighlight = pipeline.activeHighlightFlag
        let capturedNote = pipeline.activeHighlightNote
        let capturedFallbackHighlight = pipeline.fallbackHighlightFlag
        let capturedFallbackNote = pipeline.fallbackHighlightNote
        let flushedTuple = pipeline.flushForManualSplitOrStopWithHighlight()
        let flushed = flushedTuple?.chunk
        let effectiveHighlight = flushedTuple?.isHighlight ?? capturedHighlight
        let effectiveNote = flushedTuple?.highlightNote ?? capturedNote
        let mergedPendingHighlight = effectiveHighlight || capturedFallbackHighlight
        let mergedPendingNote = Self.mergeHighlightNotes(effectiveNote, capturedFallbackNote)
        var committed = false

        if activeAudioFile != nil && activeChunkWrittenDuration >= Self.minimumManualSegmentSeconds {
            let fallbackChunk = VADCompletedChunk(
                durationSec: activeChunkWrittenDuration,
                pureSpeechSec: flushed?.pureSpeechSec ?? activeChunkWrittenDuration,
                savedSilenceSec: flushed?.savedSilenceSec ?? 0,
                reason: .manualFlush,
                meetsMinimumDuration: true
            )
            committed = finalizeActiveFileLocked(
                completed: flushed ?? fallbackChunk,
                isHighlight: mergedPendingHighlight,
                highlightNote: mergedPendingNote,
                forceTranscribe: true,
                expectedGeneration: expectedGeneration
            )
            discardFallbackFileLocked(clearHighlight: true)
        } else {
            discardActiveFileLocked(clearHighlight: true)
            if fallbackAudioFile != nil && fallbackWrittenDuration >= Self.minimumManualSegmentSeconds {
                pipeline.fallbackHighlightFlag = mergedPendingHighlight
                pipeline.fallbackHighlightNote = mergedPendingNote
                committed = finalizeFallbackFileLocked(
                    forceTranscribe: true,
                    expectedGeneration: expectedGeneration
                )
            } else {
                flushPendingSilenceLocked()
                discardFallbackFileLocked(clearHighlight: flushStandaloneHighlightIfNoAudio)
                if flushStandaloneHighlightIfNoAudio && mergedPendingHighlight {
                    let standalone = HighlightQueueItem(
                        timestamp: Date(),
                        note: mergedPendingNote.isEmpty ? "录音重点" : mergedPendingNote
                    )
                    if (try? queueStore.enqueueHighlight(standalone)) == true {
                        cachedDailyStats = queueStore.dailyStatsSnapshot()
                        let updatedStats = cachedDailyStats
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.liveMeter.applyDailyStats(updatedStats)
                            self.onChunkEnqueued()
                        }
                    }
                } else if !flushStandaloneHighlightIfNoAudio && mergedPendingHighlight {
                    // Retain pending highlight across pause if there was no >= 0.4s audio file to attach it to.
                    pipeline.activeHighlightFlag = true
                    pipeline.activeHighlightNote = mergedPendingNote
                    pipeline.fallbackHighlightFlag = true
                    pipeline.fallbackHighlightNote = mergedPendingNote
                }
            }
        }
        return committed
    }

    nonisolated private func openNewActiveFileLocked(
        preRollDuration: TimeInterval,
        inheritHighlight: Bool,
        inheritNote: String
    ) {
        discardActiveFileLocked(clearHighlight: false)
        let chunkId = UUID()
        let finalFileName = "\(chunkId.uuidString).m4a"
        let tempURL = AtomicAudioFileNaming.temporaryURL(in: queueStore.audioDirectoryURL, finalFileName: finalFileName)

        do {
            activeAudioFile = try AVAudioFile(
                forWriting: tempURL,
                settings: makeAACSettings(),
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            activeChunkId = chunkId
            activeChunkFinalFileName = finalFileName
            activeChunkTempURL = tempURL
            registerActiveTempFile(tempURL)
            activeChunkPreRollDuration = max(0, preRollDuration)
            activeChunkWrittenDuration = 0
            activeChunkStartDate = Date().addingTimeInterval(-max(0, preRollDuration))
            pipeline.activeHighlightFlag = inheritHighlight
            pipeline.activeHighlightNote = inheritNote

            if !inheritHighlight {
                Task { @MainActor [weak self] in
                    self?.currentChunkHighlighted = false
                    self?.currentHighlightNote = ""
                }
            }
        } catch {
            discardActiveFileLocked(clearHighlight: false)
            // Stop accepting buffers immediately to prevent 12Hz disk-full error storms.
            tapBridgeLock.withLock { $0.isAcceptingBuffers = false }
            let errMsg = Self.friendlyAudioErrorMessage(for: error, context: .filePreparation)
            Task { @MainActor [weak self] in
                self?.abortRecordingForFileIOFailure(message: errMsg)
            }
        }
    }

    nonisolated private func writeBufferToActiveFileLocked(_ buffer: AVAudioPCMBuffer, duration: TimeInterval) {
        guard let activeAudioFile, buffer.frameLength > 0 else { return }
        do {
            try activeAudioFile.write(from: buffer)
            activeChunkWrittenDuration += duration
        } catch {
            tapBridgeLock.withLock { $0.isAcceptingBuffers = false }
            let errMsg = Self.friendlyAudioErrorMessage(for: error, context: .fileWrite)
            Task { @MainActor [weak self] in
                self?.abortRecordingForFileIOFailure(message: errMsg)
            }
        }
    }

    private func abortRecordingForFileIOFailure(message: String) {
        guard state == .recording || sessionMachine.phase.isRecording else {
            lastErrorMessage = message
            return
        }
        teardownEngineAndFinalizeAsync(
            resetSessionAfterFlush: false,
            nextSessionId: nil,
            nextSessionLabel: nil,
            deactivateSession: true
        )
        clearAudioConflictAndErrorState()
        wasRecordingBeforeInterruption = false
        liveMeter.resetLiveSegmentOnly()
        if hasActiveSession && liveMeter.sessionElapsedSeconds > 0 {
            syncSessionMachinePausedForInterruption()
            state = .pausedByInterruption
        } else {
            sessionMachine.transition(.fail(message: message, now: ProcessInfo.processInfo.systemUptime))
            state = .idle
            hasActiveSession = false
            sessionNeedsCountIncrement = true
        }
        audioStatusMessage = nil
        lastErrorMessage = message
    }

    @discardableResult
    nonisolated private func finalizeActiveFileLocked(
        completed: VADCompletedChunk,
        isHighlight: Bool,
        highlightNote: String,
        forceTranscribe: Bool,
        expectedGeneration: UInt64
    ) -> Bool {
        let chunkId = activeChunkId
        let finalFileName = activeChunkFinalFileName
        let tempURL = activeChunkTempURL
        let recordedAt = activeChunkStartDate ?? Date()
        let preRollSec = activeChunkPreRollDuration
        let writtenSec = activeChunkWrittenDuration

        // Release AVAudioFile FIRST so CoreAudio flushes the AAC frames and MP4 `moov` atom cleanly.
        activeAudioFile = nil
        activeChunkId = nil
        activeChunkFinalFileName = nil
        activeChunkTempURL = nil
        activeChunkStartDate = nil
        activeChunkPreRollDuration = 0
        activeChunkWrittenDuration = 0
        pipeline.activeHighlightFlag = false
        pipeline.activeHighlightNote = ""
        defer { unregisterActiveTempFile(tempURL) }

        guard let chunkId, let finalFileName, let tempURL else {
            if completed.savedSilenceSec > 0 {
                try? queueStore.recordSavedSilenceOnly(completed.savedSilenceSec)
                cachedDailyStats = queueStore.dailyStatsSnapshot()
            }
            return false
        }

        let effectiveDuration = max(writtenSec, completed.durationSec + preRollSec)
        if forceTranscribe {
            guard effectiveDuration >= Self.minimumManualSegmentSeconds else {
                try? FileManager.default.removeItem(at: tempURL)
                return false
            }
        } else {
            guard completed.meetsMinimumDuration else {
                try? FileManager.default.removeItem(at: tempURL)
                try? queueStore.recordSavedSilenceOnly(completed.savedSilenceSec + completed.durationSec)
                cachedDailyStats = queueStore.dailyStatsSnapshot()
                return false
            }
        }

        let finalURL = AtomicAudioFileNaming.finalURL(in: queueStore.audioDirectoryURL, finalFileName: finalFileName)
        let committedBytes = (try? AtomicAudioFileNaming.commitTemporaryFile(at: tempURL, to: finalURL)) ?? 0
        guard committedBytes > 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }

        let effectiveSavedSilence = forceTranscribe ? 0 : max(0, completed.savedSilenceSec - preRollSec)
        let item = ChunkQueueItem(
            chunkId: chunkId,
            fileName: finalFileName,
            recordedAt: recordedAt,
            durationSec: effectiveDuration,
            savedSilenceSec: effectiveSavedSilence,
            isHighlight: isHighlight,
            highlightNote: highlightNote,
            deviceName: cachedDeviceName,
            sessionId: pipelineSessionId,
            sessionLabel: pipelineSessionLabel,
            forceTranscribe: forceTranscribe
        )

        do {
            try queueStore.enqueueAudio(item)
            cachedDailyStats = queueStore.dailyStatsSnapshot()
            let updatedStats = cachedDailyStats
            Task { @MainActor [weak self] in
                guard let self else { return }
                let liveGen = self.tapBridgeLock.withLock { $0.sessionGeneration }
                if liveGen == expectedGeneration {
                    self.currentChunkHighlighted = false
                    self.currentHighlightNote = ""
                }
                self.liveMeter.applyDailyStats(updatedStats)
                self.onChunkEnqueued()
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

    nonisolated private func discardActiveFileLocked(clearHighlight: Bool = true) {
        activeAudioFile = nil
        let tempURL = activeChunkTempURL
        if let tempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
        unregisterActiveTempFile(tempURL)
        activeChunkId = nil
        activeChunkFinalFileName = nil
        activeChunkTempURL = nil
        activeChunkStartDate = nil
        activeChunkPreRollDuration = 0
        activeChunkWrittenDuration = 0
        if clearHighlight {
            pipeline.activeHighlightFlag = false
            pipeline.activeHighlightNote = ""
        }
    }

    // MARK: - Idle Fallback File Operations (Only Open When Active Speech File Is Nil)

    nonisolated private func openNewFallbackFileLocked() {
        discardFallbackFileLocked(clearHighlight: false)
        let chunkId = UUID()
        let finalFileName = "safety_\(chunkId.uuidString).m4a"
        let tempURL = AtomicAudioFileNaming.temporaryURL(in: queueStore.audioDirectoryURL, finalFileName: finalFileName)

        do {
            fallbackAudioFile = try AVAudioFile(
                forWriting: tempURL,
                settings: makeAACSettings(),
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            fallbackChunkId = chunkId
            fallbackFinalFileName = finalFileName
            fallbackTempURL = tempURL
            registerActiveTempFile(tempURL)
            fallbackStartDate = Date()
            fallbackWrittenDuration = 0
        } catch {
            discardFallbackFileLocked(clearHighlight: false)
        }
    }

    nonisolated private func writeBufferToFallbackFileLocked(_ buffer: AVAudioPCMBuffer, duration: TimeInterval) {
        guard let fallbackAudioFile, buffer.frameLength > 0 else { return }
        do {
            try fallbackAudioFile.write(from: buffer)
            fallbackWrittenDuration += duration
        } catch {
            // Keep VAD pipeline healthy even if fallback capture transiently fails.
        }
    }

    @discardableResult
    nonisolated private func finalizeFallbackFileLocked(
        forceTranscribe: Bool,
        expectedGeneration: UInt64
    ) -> Bool {
        let chunkId = fallbackChunkId
        let finalFileName = fallbackFinalFileName
        let tempURL = fallbackTempURL
        let recordedAt = fallbackStartDate ?? Date()
        let durationSec = fallbackWrittenDuration
        let isHighlight = pipeline.fallbackHighlightFlag
        let highlightNote = pipeline.fallbackHighlightNote

        fallbackAudioFile = nil
        fallbackChunkId = nil
        fallbackFinalFileName = nil
        fallbackTempURL = nil
        fallbackStartDate = nil
        fallbackWrittenDuration = 0
        pipeline.fallbackHighlightFlag = false
        pipeline.fallbackHighlightNote = ""
        defer { unregisterActiveTempFile(tempURL) }

        guard let chunkId, let finalFileName, let tempURL else { return false }
        guard durationSec >= Self.minimumManualSegmentSeconds else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }

        let finalURL = AtomicAudioFileNaming.finalURL(in: queueStore.audioDirectoryURL, finalFileName: finalFileName)
        let committedBytes = (try? AtomicAudioFileNaming.commitTemporaryFile(at: tempURL, to: finalURL)) ?? 0
        guard committedBytes > 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }

        let item = ChunkQueueItem(
            chunkId: chunkId,
            fileName: finalFileName,
            recordedAt: recordedAt,
            durationSec: durationSec,
            savedSilenceSec: 0,
            isHighlight: isHighlight,
            highlightNote: highlightNote,
            deviceName: cachedDeviceName,
            sessionId: pipelineSessionId,
            sessionLabel: pipelineSessionLabel,
            forceTranscribe: forceTranscribe
        )

        do {
            try queueStore.enqueueAudio(item)
            cachedDailyStats = queueStore.dailyStatsSnapshot()
            let updatedStats = cachedDailyStats
            Task { @MainActor [weak self] in
                guard let self else { return }
                let liveGen = self.tapBridgeLock.withLock { $0.sessionGeneration }
                if liveGen == expectedGeneration {
                    self.currentChunkHighlighted = false
                    self.currentHighlightNote = ""
                }
                self.liveMeter.applyDailyStats(updatedStats)
                self.onChunkEnqueued()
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

    nonisolated private func discardFallbackFileLocked(clearHighlight: Bool = true) {
        fallbackAudioFile = nil
        let tempURL = fallbackTempURL
        if let tempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
        unregisterActiveTempFile(tempURL)
        fallbackChunkId = nil
        fallbackFinalFileName = nil
        fallbackTempURL = nil
        fallbackStartDate = nil
        fallbackWrittenDuration = 0
        if clearHighlight {
            pipeline.fallbackHighlightFlag = false
            pipeline.fallbackHighlightNote = ""
        }
    }

    nonisolated private func discardAllOpenFilesLocked(clearHighlight: Bool = true) {
        discardActiveFileLocked(clearHighlight: clearHighlight)
        discardFallbackFileLocked(clearHighlight: clearHighlight)
    }

    nonisolated private func flushPendingSilenceLocked() {
        let delta = pipeline.drainPendingSilence()
        guard delta > 0 else { return }
        try? queueStore.recordSavedSilenceOnly(delta)
        cachedDailyStats = queueStore.dailyStatsSnapshot()
    }

    // MARK: - Interruption, Route Change, Engine Config & Media Reset Self-Healing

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

    private func syncSessionMachinePausedForInterruption() {
        let now = ProcessInfo.processInfo.systemUptime
        switch sessionMachine.phase {
        case .recording:
            sessionMachine.transition(.pause(reason: .interruption, now: now))
        case .preparing:
            sessionMachine.transition(.engineStarted(now: now))
            sessionMachine.transition(.pause(reason: .interruption, now: now))
        case .paused(let reason) where reason != .interruption:
            sessionMachine.transition(.pause(reason: .interruption, now: now))
        case .idle, .failed:
            sessionMachine.transition(.beginPrepare(sessionId: currentSessionId, now: now))
            sessionMachine.transition(.engineStarted(now: now))
            sessionMachine.transition(.pause(reason: .interruption, now: now))
        case .paused, .finalizing:
            break
        }
    }

    private func enterAudioConflictPendingResume() {
        teardownEngineAndFinalizeAsync(
            resetSessionAfterFlush: false,
            nextSessionId: nil,
            nextSessionLabel: nil
        )
        syncSessionMachinePausedForInterruption()
        state = .pausedByInterruption
        currentChunkHighlighted = false
        currentHighlightNote = ""
        liveMeter.resetLiveSegmentOnly()
        lastErrorMessage = nil
        pendingAutoResumeOnConflict = true
        isWaitingForAudioResume = true
        audioStatusMessage = AudioSessionRecoveryHelper.conflictStatusMessage
        scheduleNextConflictRetryIfNeeded()
    }

    private func scheduleNextConflictRetryIfNeeded() {
        cancelConflictRetryTask()
        guard conflictRetryAttempt < Self.conflictRetryDelaysNanoseconds.count else {
            pendingAutoResumeOnConflict = false
            isWaitingForAudioResume = false
            audioStatusMessage = nil
            lastErrorMessage = "其他应用仍在占用声音，请稍后手动点击继续录音。"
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
        guard !isUITestSimulatedRecording else { return }
        guard state != .recording else {
            clearAudioConflictAndErrorState()
            return
        }
        let expectedGeneration = sessionMachine.generation
        requestMicrophonePermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            guard self.sessionMachine.isCurrentGeneration(expectedGeneration),
                  self.state == .pausedByInterruption,
                  self.pendingAutoResumeOnConflict || self.wasRecordingBeforeInterruption else {
                return
            }
            guard granted else {
                let errMsg = AudioSessionRecoveryHelper.friendlyAudioErrorMessage(
                    for: .permissionDenied,
                    context: .permissionDenied
                )
                self.clearAudioConflictAndErrorState()
                self.wasRecordingBeforeInterruption = false
                self.sessionMachine.transition(.fail(message: errMsg, now: ProcessInfo.processInfo.systemUptime))
                self.state = .idle
                self.hasActiveSession = false
                self.sessionNeedsCountIncrement = true
                self.lastErrorMessage = errMsg
                return
            }
            if !self.hasActiveSession {
                self.hasActiveSession = true
                if self.sessionNeedsCountIncrement {
                    self.incrementTodaySessionCount()
                    self.sessionNeedsCountIncrement = false
                }
            }
            self.configureAndStartEngine(resetSessionClock: false)
        }
    }

    private func handleAudioConfigurationFailure(_ error: Error, context: AudioFailureContext) {
        let kind = AudioSessionRecoveryHelper.classifyAudioSessionError(error)
        if kind.isAudioConflict {
            enterAudioConflictPendingResume()
            return
        }

        let hadSessionProgress = hasActiveSession && liveMeter.sessionElapsedSeconds > 0
        teardownEngineAndFinalizeAsync(
            resetSessionAfterFlush: false,
            nextSessionId: nil,
            nextSessionLabel: nil,
            deactivateSession: true
        )
        clearAudioConflictAndErrorState()
        wasRecordingBeforeInterruption = false
        currentChunkHighlighted = false
        currentHighlightNote = ""
        liveMeter.resetLiveSegmentOnly()

        let errMsg = Self.friendlyAudioErrorMessage(for: error, context: context)
        if hadSessionProgress {
            syncSessionMachinePausedForInterruption()
            state = .pausedByInterruption
        } else {
            sessionMachine.transition(.fail(message: errMsg, now: ProcessInfo.processInfo.systemUptime))
            state = .idle
            hasActiveSession = false
            sessionNeedsCountIncrement = true
        }
        lastErrorMessage = errMsg
    }

    private func observeSystemAndAudioNotifications() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        let interruptionToken = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let optionsRaw = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in
                self?.handleInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw)
            }
        }

        let routeToken = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            Task { @MainActor [weak self] in
                self?.handleRouteChange(reasonRaw: reasonRaw)
            }
        }

        let configChangeToken = center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let senderId = notification.object.map { ObjectIdentifier($0 as AnyObject) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard !self.isUITestSimulatedRecording else { return }
                if let senderId, senderId != ObjectIdentifier(self.audioEngine) {
                    return
                }
                guard self.sessionMachine.phase.isRecording || self.wasRecordingBeforeInterruption else {
                    return
                }
                self.scheduleSafeEngineReconfiguration(rebuildEngine: false, context: .routeChange)
            }
        }

        let mediaLostToken = center.addObserver(
            forName: AVAudioSession.mediaServicesWereLostNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isUITestSimulatedRecording, self.state == .recording, self.sessionMachine.phase.isRecording else { return }
                self.wasRecordingBeforeInterruption = true
                self.pauseRecording(byUser: false)
                self.audioStatusMessage = "系统音频服务重置中，稍后自动续录"
            }
        }

        let mediaResetToken = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMediaServicesReset()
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

        let terminateToken = center.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isUITestSimulatedRecording, self.state == .recording || self.hasActiveSession else { return }
                self.flushSynchronouslyForTermination()
            }
        }

        notificationTokens = [
            interruptionToken,
            routeToken,
            configChangeToken,
            mediaLostToken,
            mediaResetToken,
            foregroundToken,
            terminateToken
        ]
    }

    private func handleWillEnterForeground() {
        guard !isUITestSimulatedRecording else { return }
        if state == .recording && sessionMachine.phase.isRecording && !audioEngine.isRunning {
            scheduleSafeEngineReconfiguration(rebuildEngine: false, context: .routeChange)
            return
        }
        guard state != .recording else { return }
        guard pendingAutoResumeOnConflict || wasRecordingBeforeInterruption else { return }
        conflictRetryAttempt = 0
        attemptAutoResume()
    }

    private func handleMediaServicesReset() {
        guard !isUITestSimulatedRecording else { return }
        let shouldResume = ((state == .recording && sessionMachine.phase.isRecording) || wasRecordingBeforeInterruption || pendingAutoResumeOnConflict)
        // Old AVAudioEngine is invalidated after mediaServicesWereReset; never call stop()/removeTap() on dead engine.
        teardownEngineAndFinalizeAsync(
            resetSessionAfterFlush: false,
            nextSessionId: nil,
            nextSessionLabel: nil,
            deactivateSession: false,
            skipEngineTouch: true
        )
        if shouldResume {
            wasRecordingBeforeInterruption = true
            state = .pausedByInterruption
            sessionMachine.transition(.pause(reason: .routeReconfiguring, now: ProcessInfo.processInfo.systemUptime))
            scheduleSafeEngineReconfiguration(rebuildEngine: true, context: .startRecording)
        } else {
            audioEngine = AVAudioEngine()
        }
    }

    private func handleInterruption(typeRaw: UInt?, optionsRaw: UInt) {
        guard !isUITestSimulatedRecording else { return }
        guard let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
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
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            if pendingAutoResumeOnConflict {
                conflictRetryAttempt = 0
                attemptAutoResume()
            } else if wasRecordingBeforeInterruption && (options.contains(.shouldResume) || UIApplication.shared.applicationState == .active) {
                conflictRetryAttempt = 0
                attemptAutoResume()
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reasonRaw: UInt?) {
        guard !isUITestSimulatedRecording, state == .recording, sessionMachine.phase.isRecording, let reasonRaw else { return }

        guard !AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: reasonRaw) else {
            return
        }

        let currentFormat = audioEngine.inputNode.outputFormat(forBus: 0)
        guard AudioSessionRecoveryHelper.needsAudioEngineReconfiguration(
            isEngineRunning: audioEngine.isRunning,
            isTapInstalled: sessionMachine.isTapInstalled,
            currentSampleRate: currentFormat.sampleRate,
            currentChannelCount: currentFormat.channelCount,
            converterSampleRate: installedInputSampleRate > 0 ? installedInputSampleRate : nil,
            converterChannelCount: installedInputChannelCount > 0 ? installedInputChannelCount : nil
        ) else {
            clearAudioConflictAndErrorState()
            return
        }

        scheduleSafeEngineReconfiguration(rebuildEngine: false, context: .routeChange)
    }

    /// Debounced, non-blocking engine reconfiguration that seamlessly recovers from Bluetooth/AirPods
    /// route changes, hardware sample-rate switches, or `AVAudioEngineConfigurationChange`.
    private func scheduleSafeEngineReconfiguration(rebuildEngine: Bool, context: AudioFailureContext) {
        guard !isUITestSimulatedRecording, (state == .recording && sessionMachine.phase.isRecording) || wasRecordingBeforeInterruption else { return }
        reconfigureTask?.cancel()
        reconfigureTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self, !Task.isCancelled else { return }
            guard !self.isUITestSimulatedRecording, (self.state == .recording && self.sessionMachine.phase.isRecording) || self.wasRecordingBeforeInterruption else { return }

            let generation = self.tapBridgeLock.withLock { state -> UInt64 in
                state.isAcceptingBuffers = false
                state.sessionGeneration &+= 1
                return state.sessionGeneration
            }

            if self.sessionMachine.isTapInstalled {
                self.audioEngine.inputNode.removeTap(onBus: 0)
                self.sessionMachine.markTapRemoved()
            }
            if self.audioEngine.isRunning {
                self.audioEngine.stop()
            }

            if rebuildEngine {
                self.audioEngine = AVAudioEngine()
            } else {
                self.audioEngine.reset()
            }

            self.audioQueue.async { [weak self] in
                self?.resetConverterLocked()
            }

            do {
                try self.configureAudioSession()
                try self.installInputTapSafely(generation: generation)
                self.audioEngine.prepare()
                try self.audioEngine.start()

                self.tapBridgeLock.withLock { state in
                    if state.sessionGeneration == generation {
                        state.isAcceptingBuffers = true
                    }
                }
                if self.sessionMachine.phase.isPaused {
                    self.sessionMachine.transition(.resume(now: ProcessInfo.processInfo.systemUptime))
                }
                self.state = .recording
                self.wasRecordingBeforeInterruption = false
                self.clearAudioConflictAndErrorState()
            } catch {
                self.handleAudioConfigurationFailure(error, context: context)
            }
        }
    }

    #if DEBUG
    func applyUITestActiveRecordingIfNeeded() {
        guard !hasAppliedUITestPreview,
              ProcessInfo.processInfo.arguments.contains("-UITestActiveRecording") else { return }
        hasAppliedUITestPreview = true
        isUITestSimulatedRecording = true
        state = .recording
        hasActiveSession = true
        sessionHighlightCount = 2
        currentChunkHighlighted = true
        currentHighlightNote = "Q3 关键结论 · 本地优先"
        liveMeter.applyUITestActiveSample()
    }
    #endif
}
