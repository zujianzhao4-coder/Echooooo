import AppIntents
import SwiftUI
import WidgetKit

// MARK: - iOS 18+ Control Center & Lock Screen Corner Controls (Zero Paid Entitlements)

@available(iOS 18.0, *)
struct EchoRecordControlWidget: ControlWidget {
    static let kind: String = "com.echobean.control.record"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: EchoOpenRecordControlIntent()) {
                Label("一键录音", systemImage: "mic.fill")
            }
        }
        .displayName("Echooooo 录音")
        .description("不解锁、不找图标，轻点瞬间开始 Echooooo 语音录制。")
    }
}

@available(iOS 18.0, *)
struct EchoClipControlWidget: ControlWidget {
    static let kind: String = "com.echobean.control.clip"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: EchoOpenClipControlIntent()) {
                Label("收录链接", systemImage: "link.badge.plus")
            }
        }
        .displayName("Echooooo 收录链接")
        .description("一键打开链接收录并自动识别剪贴板中的视频或播客。")
    }
}
