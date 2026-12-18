import AppIntents
import EchoBeanCore
import Foundation

// MARK: - iOS 18+ Control Center & Lock Screen Corner Action Intents
// Compiled into BOTH `EchoBean` (host app) and `EchoBeanWidget` (ControlWidget extension)
// per Apple's iOS 18 ControlWidget target-membership requirement so `openAppWhenRun = true`
// launches the host app and executes `perform()` inside the host app process.

@available(iOS 18.0, *)
struct EchoOpenRecordControlIntent: AppIntent {
    static var title: LocalizedStringResource = "Echooooo 一键录音"
    static var description = IntentDescription("从控制中心或锁屏底角瞬间打开 Echooooo 开始录音。")
    static var openAppWhenRun: Bool = true
    static var isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        EchoAppActionDispatcher.shared.dispatch(.record(RecordURLPayload(source: "control_center")))
        return .result()
    }
}

@available(iOS 18.0, *)
struct EchoOpenClipControlIntent: AppIntent {
    static var title: LocalizedStringResource = "Echooooo 收录链接"
    static var description = IntentDescription("从控制中心或锁屏底角快速粘贴视频或播客链接。")
    static var openAppWhenRun: Bool = true
    static var isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        EchoAppActionDispatcher.shared.dispatch(.openClipComposer)
        return .result()
    }
}
