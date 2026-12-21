#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import Foundation

/// Lifecycle phase displayed across iPhone Dynamic Island (Compact / Minimal / Expanded)
/// and the Lock Screen / StandBy Live Activity card.
public enum EchoLiveActivityPhase: String, Codable, Hashable, Sendable {
    case recording
    case paused
    case transcribing
    case syncing
    case completed

    public var shortTitle: String {
        switch self {
        case .recording: return "录音中"
        case .paused: return "已暂停"
        case .transcribing: return "转写整理中"
        case .syncing: return "同步中"
        case .completed: return "已归档"
        }
    }

    public var isSessionControllable: Bool {
        self == .recording || self == .paused
    }
}

/// Shared ActivityKit attributes compiled once in `EchoBeanCore` so host app (`EchoBean`)
/// and WidgetKit extension (`EchoBeanWidget`) always reference the exact same Swift type.
public struct EchoRecordingActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var phase: EchoLiveActivityPhase
        /// Anchor date where `Date() - timerAnchorDate == elapsedSeconds` during active recording.
        /// Powers native 60fps zero-wakeup `Text(timerInterval:countsDown:false)` ticking.
        public var timerAnchorDate: Date
        /// Frozen elapsed duration (seconds) rendered when paused, transcribing, or completed.
        public var frozenElapsedSeconds: Int
        /// Total highlights (`★ N`) bookmarked in the active session.
        public var highlightCount: Int
        /// Normalized 7-bar acoustic energy levels in `[0.12, 1.0]`.
        public var levelBars: [Double]
        /// Whether live human speech (VAD) is currently detected.
        public var isSpeechActive: Bool
        /// Concise engine/connection badge (e.g. "Mac 联动 · 本地 SenseVoice" or "离线本地录制").
        public var engineBadge: String
        /// Capture source label (e.g. "iPhone 录音", "AI Passport 工牌", "Apple Watch 回传", "链接收录").
        public var sourceLabel: String
        /// Optional short detail line (e.g. latest highlight note or clip platform summary).
        public var detailLine: String
        /// Indicates whether Mac local backend is actively connected.
        public var isMacConnected: Bool
        /// Capture origin type ("iphone", "passport_ble", or "transient") so Live Activity controls match capabilities.
        public var sourceKind: String

        public var isRemotePassport: Bool {
            sourceKind == "passport_ble"
        }

        public var isTransient: Bool {
            sourceKind == "transient"
        }

        public init(
            phase: EchoLiveActivityPhase,
            timerAnchorDate: Date = Date(),
            frozenElapsedSeconds: Int = 0,
            highlightCount: Int = 0,
            levelBars: [Double] = [0.22, 0.44, 0.72, 0.88, 0.64, 0.42, 0.24],
            isSpeechActive: Bool = true,
            engineBadge: String = "本地录制 · 静音自动跳过",
            sourceLabel: String = "iPhone 录音",
            detailLine: String = "",
            isMacConnected: Bool = false,
            sourceKind: String = "iphone"
        ) {
            self.phase = phase
            self.timerAnchorDate = timerAnchorDate
            self.frozenElapsedSeconds = max(0, frozenElapsedSeconds)
            self.highlightCount = max(0, highlightCount)
            self.levelBars = levelBars
            self.isSpeechActive = isSpeechActive
            self.engineBadge = engineBadge
            self.sourceLabel = sourceLabel
            self.detailLine = detailLine
            self.isMacConnected = isMacConnected
            self.sourceKind = sourceKind
        }

        enum CodingKeys: String, CodingKey {
            case phase, timerAnchorDate, frozenElapsedSeconds, highlightCount, levelBars
            case isSpeechActive, engineBadge, sourceLabel, detailLine, isMacConnected, sourceKind
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            phase = try c.decode(EchoLiveActivityPhase.self, forKey: .phase)
            timerAnchorDate = try c.decode(Date.self, forKey: .timerAnchorDate)
            frozenElapsedSeconds = try c.decode(Int.self, forKey: .frozenElapsedSeconds)
            highlightCount = try c.decode(Int.self, forKey: .highlightCount)
            levelBars = try c.decode([Double].self, forKey: .levelBars)
            isSpeechActive = try c.decode(Bool.self, forKey: .isSpeechActive)
            engineBadge = try c.decode(String.self, forKey: .engineBadge)
            sourceLabel = try c.decode(String.self, forKey: .sourceLabel)
            detailLine = try c.decode(String.self, forKey: .detailLine)
            isMacConnected = try c.decode(Bool.self, forKey: .isMacConnected)
            sourceKind = try c.decodeIfPresent(String.self, forKey: .sourceKind) ?? "iphone"
        }
    }

    public var sessionId: String
    public var startedAt: Date

    public init(sessionId: String, startedAt: Date = Date()) {
        self.sessionId = sessionId
        self.startedAt = startedAt
    }
}
#endif
