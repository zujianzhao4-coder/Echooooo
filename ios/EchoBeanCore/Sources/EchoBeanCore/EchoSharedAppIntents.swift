#if os(iOS) && canImport(AppIntents)
import AppIntents
import Foundation

// MARK: - Shared AppIntents Package (Single Module Identity Across Host App & Widget Extension)

/// Declares all shared Echooooo Live Activity & Control Center AppIntents inside `EchoBeanCore`
/// so both the host app (`EchoBean`) and WidgetKit extension (`EchoBeanWidget`) resolve the exact
/// same mangled Swift symbol and `AppIntents` metadata.
@available(iOS 17.0, *)
public struct EchoBeanCoreIntentsPackage: AppIntentsPackage {
    public init() {}
}

// MARK: - iOS 17+ Dynamic Island & Lock Screen Live Activity Interactive Intents

@available(iOS 17.0, *)
public struct MarkLiveActivityHighlightIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "灵动岛标记重点"
    public static var description = IntentDescription("在不切回 App 的情况下为当前 Echooooo 录音标记重点。")
    public static var openAppWhenRun: Bool = false
    public static var isDiscoverable: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await EchoAppActionDispatcher.shared.dispatchImmediateAndAwait(
            .highlight(HighlightURLPayload(note: ""))
        )
        return .result()
    }
}

/// Background-safe pause intent used while actively recording (`state.phase == .recording`).
@available(iOS 17.0, *)
public struct PauseLiveActivityRecordingIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "灵动岛暂停录音"
    public static var description = IntentDescription("在不切回 App 的情况下暂停当前 Echooooo 录音并安全保存前段。")
    public static var openAppWhenRun: Bool = false
    public static var isDiscoverable: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await EchoAppActionDispatcher.shared.dispatchImmediateAndAwait(.togglePause)
        return .result()
    }
}

/// Foreground-opening resume intent used while paused (`state.phase == .paused`).
/// iOS forbids starting `AVAudioEngine` microphone capture from background; setting
/// `openAppWhenRun = true` brings Echooooo forward so resume succeeds reliably on real hardware.
@available(iOS 17.0, *)
public struct ResumeLiveActivityRecordingIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "灵动岛继续录音"
    public static var description = IntentDescription("打开 Echooooo 并恢复已暂停的录音。")
    public static var openAppWhenRun: Bool = true
    public static var isDiscoverable: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await EchoAppActionDispatcher.shared.dispatchImmediateAndAwait(
            .record(RecordURLPayload(source: "live_activity_resume"))
        )
        return .result()
    }
}

/// Backward-compatible wrapper retained for any existing persisted references.
@available(iOS 17.0, *)
public struct ToggleLiveActivityPauseIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "灵动岛暂停或继续录音"
    public static var description = IntentDescription("从灵动岛或锁屏实时活动一键暂停或继续当前 Echooooo 录音。")
    public static var openAppWhenRun: Bool = false
    public static var isDiscoverable: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await EchoAppActionDispatcher.shared.dispatchImmediateAndAwait(.togglePause)
        return .result()
    }
}

@available(iOS 17.0, *)
public struct StopLiveActivityRecordingIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "灵动岛停止并归档录音"
    public static var description = IntentDescription("从灵动岛或锁屏实时活动安全结束录音并送去转写归档。")
    public static var openAppWhenRun: Bool = false
    public static var isDiscoverable: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await EchoAppActionDispatcher.shared.dispatchImmediateAndAwait(.stop)
        return .result()
    }
}

@available(iOS 17.0, *)
public struct OpenEchoRecordsFromIslandIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "打开 Echooooo 今日记录"
    public static var description = IntentDescription("打开 Echooooo 查看最新转写文字、重点标记与收藏内容。")
    public static var openAppWhenRun: Bool = true
    public static var isDiscoverable: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await EchoAppActionDispatcher.shared.dispatchImmediateAndAwait(.today)
        return .result()
    }
}

// MARK: - iOS 18+ Control Center & Lock Screen Corner Action Intents

@available(iOS 18.0, *)
public struct EchoOpenRecordControlIntent: AppIntent {
    public static var title: LocalizedStringResource = "Echooooo 一键录音"
    public static var description = IntentDescription("从控制中心或锁屏底角瞬间打开 Echooooo 开始录音。")
    public static var openAppWhenRun: Bool = true
    public static var isDiscoverable: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await EchoAppActionDispatcher.shared.dispatchAndAwait(
            .record(RecordURLPayload(source: "control_center"))
        )
        return .result()
    }
}

@available(iOS 18.0, *)
public struct EchoOpenClipControlIntent: AppIntent {
    public static var title: LocalizedStringResource = "Echooooo 收录链接"
    public static var description = IntentDescription("从控制中心或锁屏底角快速粘贴视频或播客链接。")
    public static var openAppWhenRun: Bool = true
    public static var isDiscoverable: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await EchoAppActionDispatcher.shared.dispatchAndAwait(.openClipComposer)
        return .result()
    }
}
#endif
