import SwiftUI
import WidgetKit

@main
struct EchoBeanWidgetBundle: WidgetBundle {
    var body: some Widget {
        EchoQuickLaunchWidget()
        #if os(iOS) && canImport(ActivityKit)
        if #available(iOS 17.0, *) {
            EchoRecordingLiveActivity()
        }
        #endif
        if #available(iOS 18.0, *) {
            EchoRecordControlWidget()
            EchoClipControlWidget()
        }
    }
}
