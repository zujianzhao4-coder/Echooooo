import SwiftUI

struct DailyDigestView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        WorkbenchView(appState: appState)
    }
}
