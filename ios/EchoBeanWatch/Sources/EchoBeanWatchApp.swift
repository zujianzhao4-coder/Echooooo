import SwiftUI

@main
struct EchoBeanWatchApp: App {
    @ObservedObject private var recorder = WatchRecorderManager.shared

    var body: some Scene {
        WindowGroup {
            WatchHomeView(recorder: recorder)
        }
    }
}
