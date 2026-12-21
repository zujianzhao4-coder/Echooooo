import AppIntents
import AVFoundation
import EchoBeanCore
import Foundation

// MARK: - AppIntentsPackage Registration (Links Shared Intents From EchoBeanCore)

@available(iOS 17.0, *)
struct EchoBeanHostIntentsPackage: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] {
        [EchoBeanCoreIntentsPackage.self]
    }
}

// MARK: - iPhone Action Button / Siri / Spotlight / Lock Screen AppIntents (Zero Extra App IDs)

@available(iOS 17.0, *)
struct StartEchoRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "开始 Echooooo 录音"
    static var description = IntentDescription("立即打开 Echooooo 并开始一键语音录制（支持 iPhone 操作按钮、锁屏快捷入口与 Siri）。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let wasAlreadyRecording = EchoAppActionDispatcher.shared.isRecordingActiveProvider?() ?? false
        await EchoAppActionDispatcher.shared.dispatchAndAwait(.record(RecordURLPayload(source: "intent")))
        if AVAudioApplication.shared.recordPermission == .denied {
            return .result(dialog: "麦克风权限未开启，已打开 Echooooo 供你调整权限")
        }
        if wasAlreadyRecording {
            return .result(dialog: "Echooooo 正在录音中")
        }
        return .result(dialog: "正在用 Echooooo 开始录音")
    }
}

@available(iOS 17.0, *)
struct StopEchoRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "停止 Echooooo 录音"
    static var description = IntentDescription("安全停止当前录音并自动保存到同步队列。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let wasActive = EchoAppActionDispatcher.shared.isRecordingActiveProvider?() ?? false
        await EchoAppActionDispatcher.shared.dispatchAndAwait(.stop)
        if wasActive {
            return .result(dialog: "已停止 Echooooo 录音并保存")
        }
        return .result(dialog: "当前 Echooooo 未在录音")
    }
}

@available(iOS 17.0, *)
struct ClipEchoURLIntent: AppIntent {
    static var title: LocalizedStringResource = "粘贴视频链接到 Echooooo"
    static var description = IntentDescription("打开 Echooooo 链接收藏页，自动识别剪贴板中的抖音、B站、小红书、YouTube 或播客链接。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "链接（可选）")
    var url: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        if let raw = url?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let extracted = URLSchemeParser.extractSharePayload(from: raw) {
            await EchoAppActionDispatcher.shared.dispatchAndAwait(.clip(ClipURLPayload(
                url: extracted.url,
                note: extracted.formattedNote,
                sourceApp: extracted.sourceApp
            )))
            return .result(dialog: "已将链接加入 Echooooo 收藏队列")
        }
        await EchoAppActionDispatcher.shared.dispatchAndAwait(.openClipComposer)
        return .result(dialog: "已打开 Echooooo 链接收藏")
    }
}

@available(iOS 17.0, *)
struct AskEchoMemoryIntent: AppIntent {
    static var title: LocalizedStringResource = "问 Echooooo AI 记忆"
    static var description = IntentDescription("打开 Echooooo 跨录音与笔记的 AI 问答记忆库。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "问题（可选）")
    var query: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        await EchoAppActionDispatcher.shared.dispatchAndAwait(.ask(AskURLPayload(query: trimmed)))
        return .result(dialog: "已打开 Echooooo AI 记忆问答")
    }
}

@available(iOS 17.0, *)
struct MarkEchoHighlightIntent: AppIntent {
    static var title: LocalizedStringResource = "在 Echooooo 标记高光"
    static var description = IntentDescription("为当前录音片段或此刻时间点打上星标高光。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "备注（可选）")
    var note: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = (note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        await EchoAppActionDispatcher.shared.dispatchAndAwait(.highlight(HighlightURLPayload(note: trimmed)))
        let dialog: IntentDialog = trimmed.isEmpty
            ? IntentDialog("已在 Echooooo 标记高光")
            : IntentDialog("已标记高光：\(trimmed)")
        return .result(dialog: dialog)
    }
}

@available(iOS 17.0, *)
struct EchoAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartEchoRecordingIntent(),
            phrases: [
                "用 \(.applicationName) 开始录音",
                "打开 \(.applicationName) 录音",
                "Start recording in \(.applicationName)"
            ],
            shortTitle: "一键录音",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: ClipEchoURLIntent(),
            phrases: [
                "用 \(.applicationName) 收录链接",
                "用 \(.applicationName) 粘贴视频链接",
                "Clip link in \(.applicationName)"
            ],
            shortTitle: "收录视频链接",
            systemImageName: "link.badge.plus"
        )
        AppShortcut(
            intent: AskEchoMemoryIntent(),
            phrases: [
                "问 \(.applicationName) AI 记忆",
                "在 \(.applicationName) 里搜索记忆",
                "Ask \(.applicationName) memory"
            ],
            shortTitle: "问 AI 记忆",
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: MarkEchoHighlightIntent(),
            phrases: [
                "用 \(.applicationName) 标记高光",
                "在 \(.applicationName) 标重点",
                "Mark highlight in \(.applicationName)"
            ],
            shortTitle: "标记高光",
            systemImageName: "star.fill"
        )
    }
}
