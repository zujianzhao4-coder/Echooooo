import SwiftUI
import WidgetKit

@main
struct EchoBeanWidgetBundle: WidgetBundle {
    var body: some Widget {
        EchoQuickLaunchWidget()
        if #available(iOS 18.0, *) {
            EchoRecordControlWidget()
            EchoClipControlWidget()
        }
    }
}
