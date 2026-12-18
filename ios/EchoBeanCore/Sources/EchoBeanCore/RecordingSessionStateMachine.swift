import Foundation

/// Explicit reason why an active recording session is paused.
public enum RecordingPauseReason: String, Codable, Equatable, Sendable {
    case user
    case interruption
    case routeReconfiguring
}

/// Strongly-typed lifecycle phase for a recording session across iPhone, Apple Watch, and Mac.
/// Replaces fragile combinations of booleans (`isRecording`, `isPaused`, `isStopping`, `hasActiveSession`).
public enum RecordingSessionPhase: Equatable, Sendable {
    case idle
    case preparing
    case recording
    case paused(RecordingPauseReason)
    case finalizing
    case failed(String)

    public var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    public var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    public var isActiveSession: Bool {
        switch self {
        case .recording, .paused:
            return true
        case .idle, .preparing, .finalizing, .failed:
            return false
        }
    }

    public var isBusy: Bool {
        switch self {
        case .preparing, .recording, .paused, .finalizing:
            return true
        case .idle, .failed:
            return false
        }
    }

    public var canStart: Bool {
        switch self {
        case .idle, .failed:
            return true
        case .preparing, .recording, .paused, .finalizing:
            return false
        }
    }

    public var canStop: Bool {
        switch self {
        case .preparing, .recording, .paused:
            return true
        case .idle, .finalizing, .failed:
            return false
        }
    }

    public var canPause: Bool {
        if case .recording = self { return true }
        return false
    }

    public var canResume: Bool {
        if case .paused = self { return true }
        return false
    }

    public var canMarkHighlight: Bool {
        isActiveSession
    }

    public var failureMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// Events accepted by `RecordingSessionStateMachine`.
public enum RecordingSessionEvent: Equatable, Sendable {
    case beginPrepare(sessionId: String = UUID().uuidString, now: TimeInterval)
    case engineStarted(now: TimeInterval)
    case pause(reason: RecordingPauseReason, now: TimeInterval)
    case resume(now: TimeInterval)
    case beginFinalize(now: TimeInterval)
    case finalizeCompleted(now: TimeInterval)
    case fail(message: String, now: TimeInterval)
    case reset
}

/// Outcome of a state-machine transition attempt.
public struct RecordingTransitionResult: Equatable, Sendable {
    public let accepted: Bool
    public let previousPhase: RecordingSessionPhase
    public let currentPhase: RecordingSessionPhase
    public let generation: UInt64
    public let sessionId: String?
    public let rejectionReason: String?

    public init(
        accepted: Bool,
        previousPhase: RecordingSessionPhase,
        currentPhase: RecordingSessionPhase,
        generation: UInt64,
        sessionId: String?,
        rejectionReason: String? = nil
    ) {
        self.accepted = accepted
        self.previousPhase = previousPhase
        self.currentPhase = currentPhase
        self.generation = generation
        self.sessionId = sessionId
        self.rejectionReason = rejectionReason
    }
}

/// Pure-Swift finite state machine enforcing recording lifecycle invariants:
/// - No duplicate start while preparing/recording/paused/finalizing
/// - No duplicate stop while idle/finalizing/failed
/// - Single audio tap ownership (`markTapInstalled` / `markTapRemoved`)
/// - Strictly monotonic session generation preventing stale async callbacks from clobbering new sessions
/// - Non-negative monotonic elapsed duration clamped against clock jitter and frozen while paused
public struct RecordingSessionStateMachine: Equatable, Sendable {
    public private(set) var phase: RecordingSessionPhase = .idle
    public private(set) var generation: UInt64 = 0
    public private(set) var activeSessionId: String?
    public private(set) var isTapInstalled: Bool = false

    private var accumulatedElapsedSeconds: TimeInterval = 0
    private var activeSegmentStartedAt: TimeInterval?

    public init() {}

    /// Returns whether an asynchronous callback tagged with `candidateGeneration` still belongs to the active session.
    public func isCurrentGeneration(_ candidateGeneration: UInt64) -> Bool {
        candidateGeneration == generation
    }

    /// Returns the total active recording duration at `now`, guaranteed `>= 0` and frozen while paused or stopped.
    public func elapsedSeconds(at now: TimeInterval) -> TimeInterval {
        let runningDelta: TimeInterval
        if case .recording = phase, let startedAt = activeSegmentStartedAt {
            runningDelta = max(0, now - startedAt)
        } else {
            runningDelta = 0
        }
        return max(0, accumulatedElapsedSeconds + runningDelta)
    }

    /// Claims ownership of the hardware audio input tap. Returns `false` if already installed (prevents double `installTap` crashes).
    @discardableResult
    public mutating func markTapInstalled() -> Bool {
        guard !isTapInstalled else { return false }
        isTapInstalled = true
        return true
    }

    /// Releases ownership of the hardware audio input tap.
    public mutating func markTapRemoved() {
        isTapInstalled = false
    }

    /// Applies an event according to the deterministic transition table.
    @discardableResult
    public mutating func transition(_ event: RecordingSessionEvent) -> RecordingTransitionResult {
        let previous = phase

        switch event {
        case .beginPrepare(let sessionId, _):
            guard phase.canStart else {
                return rejected(previous: previous, reason: "Cannot start from phase \(phase)")
            }
            generation &+= 1
            activeSessionId = sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? UUID().uuidString
                : sessionId
            accumulatedElapsedSeconds = 0
            activeSegmentStartedAt = nil
            isTapInstalled = false
            phase = .preparing
            return accepted(previous: previous)

        case .engineStarted(let now):
            guard case .preparing = phase else {
                return rejected(previous: previous, reason: "Engine can only start from preparing, got \(phase)")
            }
            activeSegmentStartedAt = now
            phase = .recording
            return accepted(previous: previous)

        case .pause(let reason, let now):
            switch phase {
            case .recording:
                accumulateRunningTime(until: now)
                phase = .paused(reason)
                return accepted(previous: previous)
            case .paused(let existingReason):
                if existingReason == reason {
                    return rejected(previous: previous, reason: "Already paused for \(reason.rawValue)")
                }
                phase = .paused(reason)
                return accepted(previous: previous)
            case .idle, .preparing, .finalizing, .failed:
                return rejected(previous: previous, reason: "Cannot pause from phase \(phase)")
            }

        case .resume(let now):
            guard case .paused = phase else {
                return rejected(previous: previous, reason: "Cannot resume from phase \(phase)")
            }
            activeSegmentStartedAt = now
            phase = .recording
            return accepted(previous: previous)

        case .beginFinalize(let now):
            switch phase {
            case .recording:
                accumulateRunningTime(until: now)
                phase = .finalizing
                return accepted(previous: previous)
            case .preparing, .paused:
                activeSegmentStartedAt = nil
                phase = .finalizing
                return accepted(previous: previous)
            case .idle, .finalizing, .failed:
                return rejected(previous: previous, reason: "Cannot finalize from phase \(phase)")
            }

        case .finalizeCompleted:
            guard case .finalizing = phase else {
                return rejected(previous: previous, reason: "Cannot complete finalize from phase \(phase)")
            }
            activeSegmentStartedAt = nil
            activeSessionId = nil
            isTapInstalled = false
            phase = .idle
            return accepted(previous: previous)

        case .fail(let message, let now):
            switch phase {
            case .recording:
                accumulateRunningTime(until: now)
            default:
                activeSegmentStartedAt = nil
            }
            isTapInstalled = false
            let cleaned = message.trimmingCharacters(in: .whitespacesAndNewlines)
            phase = .failed(cleaned.isEmpty ? "录音会话发生未知错误" : cleaned)
            return accepted(previous: previous)

        case .reset:
            accumulatedElapsedSeconds = 0
            activeSegmentStartedAt = nil
            activeSessionId = nil
            isTapInstalled = false
            phase = .idle
            return accepted(previous: previous)
        }
    }

    private mutating func accumulateRunningTime(until now: TimeInterval) {
        if let startedAt = activeSegmentStartedAt {
            accumulatedElapsedSeconds = max(0, accumulatedElapsedSeconds + max(0, now - startedAt))
        }
        activeSegmentStartedAt = nil
    }

    private func accepted(previous: RecordingSessionPhase) -> RecordingTransitionResult {
        RecordingTransitionResult(
            accepted: true,
            previousPhase: previous,
            currentPhase: phase,
            generation: generation,
            sessionId: activeSessionId
        )
    }

    private func rejected(previous: RecordingSessionPhase, reason: String) -> RecordingTransitionResult {
        RecordingTransitionResult(
            accepted: false,
            previousPhase: previous,
            currentPhase: phase,
            generation: generation,
            sessionId: activeSessionId,
            rejectionReason: reason
        )
    }
}
