import SwiftUI

@main
struct EchoBeanWatchApp: App {
    @StateObject private var recorder = WatchRecorderManager()

    var body: some Scene {
        WindowGroup {
            WatchHomeView(recorder: recorder)
        }
    }
}
