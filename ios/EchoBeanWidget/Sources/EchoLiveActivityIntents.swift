import AppIntents
import EchoBeanCore
import Foundation

// MARK: - iOS 17+ Dynamic Island & Lock Screen Live Activity Interactive Intents
// Compiled into BOTH `EchoBean` (host app) and `EchoBeanWidget` (Live Activity extension)
// so `LiveActivityIntent` executes directly inside the host app process without forcing
// a foreground switch when tapping `★ 标重点`, `暂停/继续`, or `停止归档`.

@available(iOS 17.0, *)
struct MarkLiveActivityHighlightIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "灵动岛标记重点"
    static var description = IntentDescription("在不切回 App 的情况下为当前 Echooooo 录音标记重点。")
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        EchoAppActionDispatcher.shared.dispatchImmediate(.highlight(HighlightURLPayload(note: "")))
        return .result()
    }
}

@available(iOS 17.0, *)
struct ToggleLiveActivityPauseIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "灵动岛暂停或继续录音"
    static var description = IntentDescription("从灵动岛或锁屏实时活动一键暂停或继续当前 Echooooo 录音。")
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        EchoAppActionDispatcher.shared.dispatchImmediate(.togglePause)
        return .result()
    }
}

@available(iOS 17.0, *)
struct StopLiveActivityRecordingIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "灵动岛停止并归档录音"
    static var description = IntentDescription("从灵动岛或锁屏实时活动安全结束录音并送去转写归档。")
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        EchoAppActionDispatcher.shared.dispatchImmediate(.stop)
        return .result()
    }
}

@available(iOS 17.0, *)
struct OpenEchoRecordsFromIslandIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "打开 Echooooo 今日记录"
    static var description = IntentDescription("打开 Echooooo 查看最新转写文字、重点标记与收藏内容。")
    static var openAppWhenRun: Bool = true
    static var isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        EchoAppActionDispatcher.shared.dispatchImmediate(.today)
        return .result()
    }
}
