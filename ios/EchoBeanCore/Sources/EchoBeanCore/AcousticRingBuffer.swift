import Foundation

/// Fixed-capacity O(1) circular buffer for live acoustic waveform bars.
/// Guarantees constant memory regardless of recording length (10 min, 1 hr, 10 hr)
/// and avoids O(n) `Array.removeFirst()` shifts on every audio callback.
public struct WaveformRingBuffer: Equatable, Sendable {
    public let capacity: Int
    private var storage: [Float]
    private var writeIndex: Int = 0
    private let baseline: Float

    public init(capacity: Int = 48, baseline: Float = 0.06) {
        let safeCap = max(4, capacity)
        self.capacity = safeCap
        self.baseline = max(0.0, min(1.0, baseline))
        self.storage = Array(repeating: self.baseline, count: safeCap)
    }

    /// Appends a normalized audio level (`0.0...1.0`) in O(1) time and O(1) memory.
    public mutating func append(_ level: Float) {
        let clamped: Float
        if level.isFinite {
            clamped = max(baseline, min(1.0, level))
        } else {
            clamped = baseline
        }
        storage[writeIndex] = clamped
        writeIndex = (writeIndex + 1) % capacity
    }

    /// Returns the buffered samples ordered from oldest to newest with exact length `capacity`.
    public func orderedSamples() -> [Float] {
        var result = [Float]()
        result.reserveCapacity(capacity)
        if writeIndex < capacity {
            result.append(contentsOf: storage[writeIndex..<capacity])
        }
        if writeIndex > 0 {
            result.append(contentsOf: storage[0..<writeIndex])
        }
        return result
    }

    /// Resets all slots to the baseline amplitude while retaining existing backing capacity.
    public mutating func reset() {
        for idx in 0..<capacity {
            storage[idx] = baseline
        }
        writeIndex = 0
    }
}

/// Deterministic frame-rate limiter ensuring live UI telemetry never exceeds a safe budget (default 20 Hz)
/// even when CoreAudio tap callbacks fire at 40-100 Hz.
public struct MeterPublishThrottler: Equatable, Sendable {
    public let minInterval: TimeInterval
    private var lastEmitUptime: TimeInterval = -.greatestFiniteMagnitude

    public init(maxFrequencyHz: Double = 20.0) {
        let safeHz = max(1.0, min(60.0, maxFrequencyHz))
        self.minInterval = 1.0 / safeHz
    }

    public init(minInterval: TimeInterval) {
        self.minInterval = max(1.0 / 60.0, minInterval)
    }

    /// Returns `true` when enough time has elapsed since the previous emit (or when `force` is true).
    public mutating func shouldEmit(at uptime: TimeInterval, force: Bool = false) -> Bool {
        if force || (uptime - lastEmitUptime) >= minInterval {
            lastEmitUptime = uptime
            return true
        }
        return false
    }

    public mutating func reset() {
        lastEmitUptime = -.greatestFiniteMagnitude
    }
}

/// Atomic `.tmp.<ext>` -> final `.<ext>` naming utilities preventing partially-written audio files from entering the sync queue.
/// Preserves the audio file extension (e.g. `.m4a`) so CoreAudio `AVAudioFile` / `ExtAudioFile` always infers the exact container format.
public enum AtomicAudioFileNaming {
    public static let tempMarker = ".tmp."

    /// Returns whether a filename is an in-progress temporary recording file (e.g. `.abc.tmp.m4a` or legacy `abc.m4a.tmp`).
    public static func isTemporaryFileName(_ fileName: String) -> Bool {
        fileName.contains(tempMarker) || fileName.hasSuffix(".tmp")
    }

    /// Returns the temporary write URL (`.<stem>.tmp.<ext>`) preserving the original file extension for CoreAudio `AVAudioFile`.
    public static func temporaryURL(in directory: URL, finalFileName: String) -> URL {
        let finalURL = URL(fileURLWithPath: finalFileName)
        let ext = finalURL.pathExtension
        let stem = finalURL.deletingPathExtension().lastPathComponent
        let tempName = ext.isEmpty ? ".\(stem).tmp" : ".\(stem)\(tempMarker)\(ext)"
        return directory.appendingPathComponent(tempName, isDirectory: false)
    }

    /// Returns the committed final URL (`<chunkId>.m4a`).
    public static func finalURL(in directory: URL, finalFileName: String) -> URL {
        directory.appendingPathComponent(finalFileName, isDirectory: false)
    }

    /// Atomically promotes a sealed temporary audio file to its final `.m4a` path.
    /// Returns the final file size in bytes, or `0` if missing/empty.
    @discardableResult
    public static func commitTemporaryFile(
        at tempURL: URL,
        to finalURL: URL,
        fileManager: FileManager = .default
    ) throws -> Int {
        guard fileManager.fileExists(atPath: tempURL.path) else {
            return 0
        }
        let attrs = try fileManager.attributesOfItem(atPath: tempURL.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 else {
            try? fileManager.removeItem(at: tempURL)
            return 0
        }
        if fileManager.fileExists(atPath: finalURL.path) {
            try fileManager.removeItem(at: finalURL)
        }
        try fileManager.moveItem(at: tempURL, to: finalURL)
        return size
    }

    /// Removes stale temporary recording files left behind by an unexpected power loss or OS termination.
    @discardableResult
    public static func purgeTemporaryFiles(
        in directory: URL,
        excludingFileNames: Set<String> = [],
        fileManager: FileManager = .default
    ) -> Int {
        guard let urls = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return 0
        }
        var removed = 0
        for url in urls where isTemporaryFileName(url.lastPathComponent) {
            if excludingFileNames.contains(url.lastPathComponent) {
                continue
            }
            if (try? fileManager.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        return removed
    }
}

/// Snapshot emitted at throttled frequency to drive live recording UI without MainActor flooding.
public struct LiveRecordingTelemetry: Equatable, Sendable {
    public let isSpeechActive: Bool
    public let rmsDBFS: Float
    public let currentChunkDuration: TimeInterval
    public let currentSegmentElapsed: TimeInterval
    public let sessionElapsedSeconds: TimeInterval
    public let todaySpeechSeconds: TimeInterval
    public let todaySavedSilenceSeconds: TimeInterval
    public let waveformSamples: [Float]

    public init(
        isSpeechActive: Bool,
        rmsDBFS: Float,
        currentChunkDuration: TimeInterval,
        currentSegmentElapsed: TimeInterval,
        sessionElapsedSeconds: TimeInterval,
        todaySpeechSeconds: TimeInterval,
        todaySavedSilenceSeconds: TimeInterval,
        waveformSamples: [Float]
    ) {
        self.isSpeechActive = isSpeechActive
        self.rmsDBFS = rmsDBFS
        self.currentChunkDuration = currentChunkDuration
        self.currentSegmentElapsed = currentSegmentElapsed
        self.sessionElapsedSeconds = sessionElapsedSeconds
        self.todaySpeechSeconds = todaySpeechSeconds
        self.todaySavedSilenceSeconds = todaySavedSilenceSeconds
        self.waveformSamples = waveformSamples
    }
}

/// High-level single-encoder action emitted by `RecordingPipelineStateMachine` on each processed audio buffer.
/// Enforces the invariant that at most ONE `AVAudioFile` encoder (active speech OR silent fallback) is ever open.
public enum RecordingEncoderAction: Equatable, Sendable {
    /// Open fallback file lazily (only while idle/waiting) and write the current frame.
    case writeFallback(rotateExisting: Bool)
    /// Discard any fallback file, open active speech file, write pre-roll frames + current frame.
    case startActiveSpeech(preRollFrames: [PreRollFrame], inheritHighlight: Bool, inheritNote: String)
    /// Write current frame to the open active speech file.
    case writeActiveSpeech
    /// Write current frame, seal & enqueue active speech chunk, then seamlessly open a fresh active speech file.
    case splitActiveChunk(VADCompletedChunk, isHighlight: Bool, highlightNote: String)
    /// Write current frame, seal & enqueue active speech chunk, and return to waiting mode.
    case finishActiveSpeech(VADCompletedChunk, isHighlight: Bool, highlightNote: String)
}

/// Pure-Swift, deterministic recording pipeline state machine combining `VADDetector`,
/// `PreRollRingBuffer`, `WaveformRingBuffer`, `MeterPublishThrottler`, single-encoder exclusivity,
/// batched silence persistence, and bounded memory invariants.
public final class RecordingPipelineStateMachine {
    public let vadDetector: VADDetector
    public let preRollBuffer: PreRollRingBuffer
    public private(set) var waveformRing: WaveformRingBuffer
    public private(set) var meterThrottler: MeterPublishThrottler

    public let silenceFlushBatchSeconds: TimeInterval
    public let maxFallbackDurationSeconds: TimeInterval

    public private(set) var sessionElapsedSeconds: TimeInterval = 0
    public private(set) var fallbackWrittenDuration: TimeInterval = 0
    public private(set) var pendingSilenceFlushCounter: TimeInterval = 0
    private var alreadyPersistedSilenceSinceLastChunk: TimeInterval = 0
    public private(set) var isActiveSpeechOpen: Bool = false
    public private(set) var isFallbackOpen: Bool = false

    public var activeHighlightFlag: Bool = false
    public var activeHighlightNote: String = ""
    public var fallbackHighlightFlag: Bool = false
    public var fallbackHighlightNote: String = ""

    public init(
        vadConfig: VADConfig = VADConfig(),
        preRollMaxDuration: TimeInterval = 0.40,
        preRollMaxBuffers: Int = 6,
        waveformCapacity: Int = 48,
        maxMeterHz: Double = 20.0,
        silenceFlushBatchSeconds: TimeInterval = 30.0,
        maxFallbackDurationSeconds: TimeInterval = 90.0
    ) {
        self.vadDetector = VADDetector(config: vadConfig)
        self.preRollBuffer = PreRollRingBuffer(maxDuration: preRollMaxDuration, maxBuffers: preRollMaxBuffers)
        self.waveformRing = WaveformRingBuffer(capacity: waveformCapacity)
        self.meterThrottler = MeterPublishThrottler(maxFrequencyHz: maxMeterHz)
        self.silenceFlushBatchSeconds = max(1.0, silenceFlushBatchSeconds)
        self.maxFallbackDurationSeconds = max(10.0, maxFallbackDurationSeconds)
    }

    public struct StepOutput: Equatable, Sendable {
        public let vadResult: VADProcessResult
        public let encoderAction: RecordingEncoderAction
        public let silenceDeltaToPersist: TimeInterval
        public let normalizedLevel: Float
        public let shouldEmitTelemetry: Bool
        public let sessionElapsedSeconds: TimeInterval
        public let currentSegmentElapsed: TimeInterval
    }

    public func resetForNewSession() {
        vadDetector.reset()
        preRollBuffer.clear()
        waveformRing.reset()
        meterThrottler.reset()
        sessionElapsedSeconds = 0
        fallbackWrittenDuration = 0
        pendingSilenceFlushCounter = 0
        alreadyPersistedSilenceSinceLastChunk = 0
        isActiveSpeechOpen = false
        isFallbackOpen = false
        activeHighlightFlag = false
        activeHighlightNote = ""
        fallbackHighlightFlag = false
        fallbackHighlightNote = ""
    }

    public func resetForResumeWithinSession() {
        vadDetector.reset()
        preRollBuffer.clear()
        meterThrottler.reset()
        fallbackWrittenDuration = 0
        pendingSilenceFlushCounter = 0
        alreadyPersistedSilenceSinceLastChunk = 0
        isActiveSpeechOpen = false
        isFallbackOpen = false
    }

    public func markHighlight(note: String) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        activeHighlightFlag = true
        fallbackHighlightFlag = true
        if !trimmed.isEmpty {
            activeHighlightNote = Self.mergeHighlightNotes(activeHighlightNote, trimmed)
            fallbackHighlightNote = Self.mergeHighlightNotes(fallbackHighlightNote, trimmed)
        }
    }

    private static func mergeHighlightNotes(_ existing: String, _ incoming: String) -> String {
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

    /// Processes one 16kHz mono PCM frame in O(frameCount) time and O(1) persistent memory.
    public func processFrame(
        samples: [Float],
        duration: TimeInterval,
        uptime: TimeInterval
    ) -> StepOutput {
        sessionElapsedSeconds += duration
        let result = vadDetector.process(samples: samples, duration: duration)
        let normalizedLevel = max(0.06, min(1.0, (result.rmsDBFS + 58.0) / 52.0))
        waveformRing.append(normalizedLevel)

        var silenceDeltaToPersist: TimeInterval = 0
        let action: RecordingEncoderAction

        switch result.event {
        case .none:
            if result.isRecordingActive {
                isActiveSpeechOpen = true
                isFallbackOpen = false
                fallbackWrittenDuration = 0
                action = .writeActiveSpeech
            } else {
                preRollBuffer.append(samples: samples, duration: duration)
                pendingSilenceFlushCounter += duration
                if pendingSilenceFlushCounter + 1e-6 >= silenceFlushBatchSeconds {
                    silenceDeltaToPersist = pendingSilenceFlushCounter
                    alreadyPersistedSilenceSinceLastChunk += silenceDeltaToPersist
                    pendingSilenceFlushCounter = 0
                }
                let needsRotate = isFallbackOpen && (fallbackWrittenDuration + duration > maxFallbackDurationSeconds)
                if needsRotate {
                    fallbackWrittenDuration = 0
                }
                isFallbackOpen = true
                isActiveSpeechOpen = false
                fallbackWrittenDuration += duration
                action = .writeFallback(rotateExisting: needsRotate)
            }

        case .speechStarted:
            pendingSilenceFlushCounter = 0
            let preRoll = preRollBuffer.drain()
            let inheritHL = fallbackHighlightFlag || activeHighlightFlag
            let inheritNote = Self.mergeHighlightNotes(activeHighlightNote, fallbackHighlightNote)
            fallbackHighlightFlag = false
            fallbackHighlightNote = ""
            fallbackWrittenDuration = 0
            isFallbackOpen = false
            isActiveSpeechOpen = true
            activeHighlightFlag = inheritHL
            activeHighlightNote = inheritNote
            action = .startActiveSpeech(
                preRollFrames: preRoll,
                inheritHighlight: inheritHL,
                inheritNote: inheritNote
            )

        case .chunkSplit(let completed):
            // Speech continues seamlessly into a fresh chunk.
            // Preserve highlight metadata BEFORE resetting state so auto-splits never lose highlights.
            let chunkHighlight = activeHighlightFlag
            let chunkNote = activeHighlightNote
            let adjusted = deduplicatedSilenceChunk(from: completed)
            isActiveSpeechOpen = true
            isFallbackOpen = false
            fallbackWrittenDuration = 0
            activeHighlightFlag = false
            activeHighlightNote = ""
            action = .splitActiveChunk(adjusted, isHighlight: chunkHighlight, highlightNote: chunkNote)

        case .speechEnded(let completed):
            let chunkHighlight = activeHighlightFlag
            let chunkNote = activeHighlightNote
            let adjusted = deduplicatedSilenceChunk(from: completed)
            preRollBuffer.clear()
            isActiveSpeechOpen = false
            isFallbackOpen = false
            fallbackWrittenDuration = 0
            activeHighlightFlag = false
            activeHighlightNote = ""
            action = .finishActiveSpeech(adjusted, isHighlight: chunkHighlight, highlightNote: chunkNote)
        }

        let forceEmit = (result.event != .none)
        let shouldEmit = meterThrottler.shouldEmit(at: uptime, force: forceEmit)
        let segmentElapsed = isActiveSpeechOpen ? result.currentChunkDuration : fallbackWrittenDuration

        return StepOutput(
            vadResult: result,
            encoderAction: action,
            silenceDeltaToPersist: silenceDeltaToPersist,
            normalizedLevel: normalizedLevel,
            shouldEmitTelemetry: shouldEmit,
            sessionElapsedSeconds: sessionElapsedSeconds,
            currentSegmentElapsed: segmentElapsed
        )
    }

    public func drainPendingSilence() -> TimeInterval {
        let delta = pendingSilenceFlushCounter
        pendingSilenceFlushCounter = 0
        alreadyPersistedSilenceSinceLastChunk += delta
        return delta
    }

    public func flushForManualSplitOrStop() -> VADCompletedChunk? {
        guard let flushed = vadDetector.flush() else {
            preRollBuffer.clear()
            isActiveSpeechOpen = false
            isFallbackOpen = false
            fallbackWrittenDuration = 0
            return nil
        }
        preRollBuffer.clear()
        isActiveSpeechOpen = false
        isFallbackOpen = false
        fallbackWrittenDuration = 0
        return deduplicatedSilenceChunk(from: flushed)
    }

    /// Atomically flushes the active speech chunk AND captures/resets its highlight flags.
    public func flushForManualSplitOrStopWithHighlight() -> (chunk: VADCompletedChunk, isHighlight: Bool, highlightNote: String)? {
        let chunkHighlight = activeHighlightFlag
        let chunkNote = activeHighlightNote
        guard let chunk = flushForManualSplitOrStop() else {
            return nil
        }
        activeHighlightFlag = false
        activeHighlightNote = ""
        return (chunk, chunkHighlight, chunkNote)
    }

    private func deduplicatedSilenceChunk(from completed: VADCompletedChunk) -> VADCompletedChunk {
        let unpersistedSilence = max(0, completed.savedSilenceSec - alreadyPersistedSilenceSinceLastChunk)
        alreadyPersistedSilenceSinceLastChunk = 0
        return VADCompletedChunk(
            durationSec: completed.durationSec,
            pureSpeechSec: completed.pureSpeechSec,
            savedSilenceSec: unpersistedSilence,
            reason: completed.reason,
            meetsMinimumDuration: completed.meetsMinimumDuration
        )
    }
}
