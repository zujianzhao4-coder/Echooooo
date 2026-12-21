#if os(iOS) && canImport(AppIntents)
import AppIntents
#endif
import EchoBeanCore
import SwiftUI
import WidgetKit

#if os(iOS) && canImport(AppIntents)
@available(iOS 17.0, *)
struct EchoBeanWidgetIntentsPackage: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] {
        [EchoBeanCoreIntentsPackage.self]
    }
}
#endif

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
