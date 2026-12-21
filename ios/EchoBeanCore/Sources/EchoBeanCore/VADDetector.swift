import Foundation

/// Configuration for the RMS-energy and zero-crossing-rate Voice Activity Detector.
public struct VADConfig: Equatable, Codable, Sendable {
    /// Audio sample rate in Hz.
    public var sampleRate: Double
    /// Minimum RMS level in dBFS required to consider a frame speech-active.
    public var rmsThresholdDBFS: Float
    /// Minimum zero-crossing rate (0.0...1.0) to filter out DC offset and 50/60Hz AC hum.
    public var minZCR: Float
    /// Maximum zero-crossing rate (0.0...1.0) to filter out broadband high-frequency hiss.
    public var maxZCR: Float
    /// Trailing silence duration (seconds) kept after speech stops before splitting a chunk.
    public var hangoverDuration: TimeInterval
    /// Maximum single chunk duration (seconds) before forcing an automatic split (default 300s / 5 min).
    public var maxChunkDuration: TimeInterval
    /// Minimum active speech duration (seconds) for a finalized chunk to be considered valid.
    public var minChunkDuration: TimeInterval
    /// Minimum number of voiced frames required before a finalized chunk is committed.
    public var minVoicedFrames: Int

    public init(
        sampleRate: Double = 16_000,
        rmsThresholdDBFS: Float = -48.0,
        minZCR: Float = 0.015,
        maxZCR: Float = 0.50,
        hangoverDuration: TimeInterval = 2.5,
        maxChunkDuration: TimeInterval = 300.0,
        minChunkDuration: TimeInterval = 0.4,
        minVoicedFrames: Int = 2
    ) {
        self.sampleRate = max(8_000, sampleRate)
        self.rmsThresholdDBFS = rmsThresholdDBFS
        self.minZCR = max(0, minZCR)
        self.maxZCR = min(1, maxZCR)
        self.hangoverDuration = max(0, hangoverDuration)
        self.maxChunkDuration = max(1, maxChunkDuration)
        self.minChunkDuration = max(0, minChunkDuration)
        self.minVoicedFrames = max(1, minVoicedFrames)
    }
}

/// Buffered mono PCM frame retained briefly prior to speech onset to avoid clipping initial syllables.
public struct PreRollFrame: Equatable, Sendable {
    public let samples: [Float]
    public let duration: TimeInterval

    public init(samples: [Float], duration: TimeInterval) {
        self.samples = samples
        self.duration = duration
    }
}

/// Bounded ring buffer holding up to `maxDuration` / `maxBuffers` of recent pre-speech audio.
public final class PreRollRingBuffer {
    public let maxDuration: TimeInterval
    public let maxBuffers: Int

    private var frames: [PreRollFrame] = []
    public private(set) var bufferedDuration: TimeInterval = 0

    public init(maxDuration: TimeInterval = 0.40, maxBuffers: Int = 6) {
        self.maxDuration = max(0, maxDuration)
        self.maxBuffers = max(1, maxBuffers)
    }

    public var count: Int { frames.count }

    public func append(samples: [Float], duration: TimeInterval) {
        guard !samples.isEmpty, duration > 0 else { return }
        frames.append(PreRollFrame(samples: samples, duration: duration))
        bufferedDuration += duration

        while frames.count > maxBuffers || (bufferedDuration > maxDuration && frames.count > 1) {
            let removed = frames.removeFirst()
            bufferedDuration = max(0, bufferedDuration - removed.duration)
        }
    }

    public func drain() -> [PreRollFrame] {
        let output = frames
        frames.removeAll(keepingCapacity: true)
        bufferedDuration = 0
        return output
    }

    public func clear() {
        frames.removeAll(keepingCapacity: true)
        bufferedDuration = 0
    }
}

/// Reason a speech chunk was finalized by `VADDetector`.
public enum ChunkSplitReason: String, Equatable, Sendable {
    case hangoverTimeout
    case maxDurationReached
    case manualFlush
}

/// Finalized chunk summary emitted when a speech segment completes or splits.
public struct VADCompletedChunk: Equatable, Sendable {
    public let durationSec: TimeInterval
    public let pureSpeechSec: TimeInterval
    public let savedSilenceSec: TimeInterval
    public let reason: ChunkSplitReason
    public let meetsMinimumDuration: Bool

    public init(
        durationSec: TimeInterval,
        pureSpeechSec: TimeInterval,
        savedSilenceSec: TimeInterval,
        reason: ChunkSplitReason,
        meetsMinimumDuration: Bool
    ) {
        self.durationSec = durationSec
        self.pureSpeechSec = pureSpeechSec
        self.savedSilenceSec = savedSilenceSec
        self.reason = reason
        self.meetsMinimumDuration = meetsMinimumDuration
    }
}

/// Event emitted on each processed audio buffer.
public enum VADEvent: Equatable, Sendable {
    case none
    case speechStarted
    case chunkSplit(VADCompletedChunk)
    case speechEnded(VADCompletedChunk)
}

/// Per-frame / per-buffer result from `VADDetector`.
public struct VADProcessResult: Equatable, Sendable {
    public let rmsDBFS: Float
    public let zeroCrossingRate: Float
    public let isSpeechFrame: Bool
    public let isRecordingActive: Bool
    public let event: VADEvent
    public let currentChunkDuration: TimeInterval
    public let totalRecordedSeconds: TimeInterval
    public let totalSavedSilenceSeconds: TimeInterval
}

/// Pure-Swift Voice Activity Detector combining RMS energy (dBFS) and zero-crossing rate (ZCR).
/// Supports hangover tail preservation, 5-minute auto-splitting, and saved-silence accounting.
public final class VADDetector {
    public var config: VADConfig

    public private(set) var isSpeechActive: Bool = false
    public private(set) var totalMonitoredSeconds: TimeInterval = 0
    public private(set) var totalRecordedSeconds: TimeInterval = 0
    public private(set) var totalPureSpeechSeconds: TimeInterval = 0
    public private(set) var totalSavedSilenceSeconds: TimeInterval = 0

    private var currentChunkDuration: TimeInterval = 0
    private var currentChunkPureSpeech: TimeInterval = 0
    private var currentChunkVoicedFrames: Int = 0
    private var pendingSilenceBeforeChunk: TimeInterval = 0
    private var silenceSinceLastSpeech: TimeInterval = 0

    public init(config: VADConfig = VADConfig()) {
        self.config = config
    }

    /// Resets session counters and active chunk state.
    public func reset() {
        isSpeechActive = false
        totalMonitoredSeconds = 0
        totalRecordedSeconds = 0
        totalPureSpeechSeconds = 0
        totalSavedSilenceSeconds = 0
        currentChunkDuration = 0
        currentChunkPureSpeech = 0
        currentChunkVoicedFrames = 0
        pendingSilenceBeforeChunk = 0
        silenceSinceLastSpeech = 0
    }

    /// Computes RMS energy in dBFS (`[-120, 0]`) and zero-crossing rate (`[0, 1]`) for mono Float32 samples.
    public static func analyze(samples: [Float]) -> (rmsDBFS: Float, zcr: Float) {
        guard !samples.isEmpty else {
            return (-120.0, 0.0)
        }

        var sumSquares: Double = 0
        var zeroCrossings = 0
        var prev = samples[0]

        for i in 0..<samples.count {
            let sample = samples[i]
            let d = Double(sample)
            sumSquares += d * d
            if i > 0 {
                if (prev >= 0 && sample < 0) || (prev < 0 && sample >= 0) {
                    zeroCrossings += 1
                }
                prev = sample
            }
        }

        let rms = sqrt(sumSquares / Double(samples.count))
        let clampedRMS = max(rms, 1e-6)
        let db = Float(20.0 * log10(clampedRMS))
        let clampedDB = max(-120.0, min(0.0, db))
        let zcr = samples.count > 1 ? Float(zeroCrossings) / Float(samples.count - 1) : 0.0
        return (clampedDB, zcr)
    }

    /// Processes a mono Float32 PCM buffer and returns VAD state and any lifecycle events.
    @discardableResult
    public func process(samples: [Float], duration: TimeInterval? = nil) -> VADProcessResult {
        let frameDuration = duration ?? (Double(samples.count) / config.sampleRate)
        guard frameDuration > 0 else {
            return VADProcessResult(
                rmsDBFS: -120,
                zeroCrossingRate: 0,
                isSpeechFrame: false,
                isRecordingActive: isSpeechActive,
                event: .none,
                currentChunkDuration: currentChunkDuration,
                totalRecordedSeconds: totalRecordedSeconds,
                totalSavedSilenceSeconds: totalSavedSilenceSeconds
            )
        }

        let (db, zcr) = Self.analyze(samples: samples)
        let isSpeechFrame = (db >= config.rmsThresholdDBFS)
            && (zcr >= config.minZCR)
            && (zcr <= config.maxZCR)

        totalMonitoredSeconds += frameDuration
        var emittedEvent: VADEvent = .none

        if isSpeechFrame {
            silenceSinceLastSpeech = 0
            totalPureSpeechSeconds += frameDuration

            if !isSpeechActive {
                isSpeechActive = true
                currentChunkDuration = frameDuration
                currentChunkPureSpeech = frameDuration
                currentChunkVoicedFrames = 1
                totalRecordedSeconds += frameDuration
                emittedEvent = .speechStarted
            } else {
                currentChunkDuration += frameDuration
                currentChunkPureSpeech += frameDuration
                currentChunkVoicedFrames += 1
                totalRecordedSeconds += frameDuration

                if currentChunkDuration >= config.maxChunkDuration {
                    let completed = makeCompletedChunk(reason: .maxDurationReached)
                    resetCurrentChunkCounters()
                    // Speech is still active, so next frame starts a fresh chunk seamlessly.
                    isSpeechActive = true
                    emittedEvent = .chunkSplit(completed)
                }
            }
        } else if isSpeechActive {
            silenceSinceLastSpeech += frameDuration
            currentChunkDuration += frameDuration
            totalRecordedSeconds += frameDuration

            if currentChunkDuration >= config.maxChunkDuration {
                let completed = makeCompletedChunk(reason: .maxDurationReached)
                resetCurrentChunkCounters()
                isSpeechActive = true
                silenceSinceLastSpeech = 0
                emittedEvent = .chunkSplit(completed)
            } else if silenceSinceLastSpeech >= config.hangoverDuration {
                let completed = makeCompletedChunk(reason: .hangoverTimeout)
                resetCurrentChunkCounters()
                isSpeechActive = false
                silenceSinceLastSpeech = 0
                emittedEvent = .speechEnded(completed)
            }
        } else {
            pendingSilenceBeforeChunk += frameDuration
            totalSavedSilenceSeconds += frameDuration
        }

        return VADProcessResult(
            rmsDBFS: db,
            zeroCrossingRate: zcr,
            isSpeechFrame: isSpeechFrame,
            isRecordingActive: isSpeechActive,
            event: emittedEvent,
            currentChunkDuration: currentChunkDuration,
            totalRecordedSeconds: totalRecordedSeconds,
            totalSavedSilenceSeconds: totalSavedSilenceSeconds
        )
    }

    /// Finalizes any currently active speech chunk (e.g., on user pause or call interruption).
    public func flush() -> VADCompletedChunk? {
        guard isSpeechActive || currentChunkDuration > 0 else {
            return nil
        }
        let completed = makeCompletedChunk(reason: .manualFlush)
        resetCurrentChunkCounters()
        isSpeechActive = false
        silenceSinceLastSpeech = 0
        return completed
    }

    private func makeCompletedChunk(reason: ChunkSplitReason) -> VADCompletedChunk {
        let savedSilence = pendingSilenceBeforeChunk
        pendingSilenceBeforeChunk = 0
        let validSpeech = currentChunkPureSpeech >= config.minChunkDuration
            && currentChunkVoicedFrames >= config.minVoicedFrames
        return VADCompletedChunk(
            durationSec: currentChunkDuration,
            pureSpeechSec: currentChunkPureSpeech,
            savedSilenceSec: savedSilence,
            reason: reason,
            meetsMinimumDuration: validSpeech
        )
    }

    private func resetCurrentChunkCounters() {
        currentChunkDuration = 0
        currentChunkPureSpeech = 0
        currentChunkVoicedFrames = 0
    }
}
