import AppIntents
import Foundation

// MARK: - Apple Watch Ultra 2 Action Button & Siri AppIntents (Consumes 0 Extra App IDs!)

@available(watchOS 10.0, *)
struct StartWatchRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "开始 Echooooo 腕上录音"
    static var description = IntentDescription("一键启动 Apple Watch 离线录音（可直接绑定到 Apple Watch Ultra 橙色操作按钮或 Siri）。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let started = await WatchRecorderManager.shared.startRecording()
        let dialog: IntentDialog
        if started {
            dialog = IntentDialog("Echooooo 腕上录音已开始")
        } else {
            let err = WatchRecorderManager.shared.errorMessage ?? "无法启动腕上录音，请打开手表应用查看"
            dialog = IntentDialog("\(err)")
        }
        return .result(dialog: dialog)
    }
}

@available(watchOS 10.0, *)
struct StopWatchRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "停止 Echooooo 腕上录音"
    static var description = IntentDescription("结束当前腕上录音并自动静默回传至 iPhone 与 Mac。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        WatchRecorderManager.shared.stopRecordingAndQueueTransfer()
        return .result(dialog: "已保存腕上录音并排队同步至 iPhone")
    }
}

@available(watchOS 10.0, *)
struct MarkWatchHighlightIntent: AppIntent {
    static var title: LocalizedStringResource = "Echooooo 腕上标记高光"
    static var description = IntentDescription("为正在录制的片段或此刻瞬间打上星标高光。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        WatchRecorderManager.shared.markHighlight()
        return .result(dialog: "已在腕上标记高光时刻")
    }
}

@available(watchOS 10.0, *)
struct EchoWatchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartWatchRecordingIntent(),
            phrases: [
                "用 \(.applicationName) 开始录音",
                "在手表上用 \(.applicationName) 录音",
                "Start \(.applicationName) recording"
            ],
            shortTitle: "一键开录",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: MarkWatchHighlightIntent(),
            phrases: [
                "用 \(.applicationName) 标记高光",
                "在 \(.applicationName) 标重点",
                "Mark highlight in \(.applicationName)"
            ],
            shortTitle: "标记高光",
            systemImageName: "star.fill"
        )
        AppShortcut(
            intent: StopWatchRecordingIntent(),
            phrases: [
                "停止 \(.applicationName) 录音",
                "Stop \(.applicationName) recording"
            ],
            shortTitle: "停止保存",
            systemImageName: "stop.circle.fill"
        )
    }
}
