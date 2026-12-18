import EchoBeanCore
import SwiftUI

/// Stage 10 zero-learning-curve 3-Tab root container:
/// Tab 1: 录音 | Tab 2: 记录 | Tab 3: 设置
struct ContentView: View {
    enum RootTab: String, Hashable {
        case record
        case records
        case settings
    }

    enum ExternalNavigationRequest: Equatable {
        case switchToRecord
        case openClipComposer
        case openAsk(query: String)
        case openTodaySummary
    }

    @ObservedObject var recorder: AudioRecorderManager
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController
    @ObservedObject var watchRelay: WatchRelayManager
    @ObservedObject var passportBLE: PassportBLERelayManager
    @ObservedObject var liveActivity: EchoLiveActivityManager
    @Binding var toastMessage: String?
    @Binding var externalAction: ExternalNavigationRequest?

    @State private var selectedTab: RootTab = .record
    @State private var showAddClipSheet = false
    @State private var showWearableHubSheet = false
    @State private var showAskEchoesSheet = false
    @State private var pendingAskQuery: String = ""
    @State private var showQRScannerFromHome = false
    @State private var localToastTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .top) {
            TabView(selection: $selectedTab) {
                RecordHomeView(
                    recorder: recorder,
                    syncManager: syncManager,
                    playbackController: playbackController,
                    watchRelay: watchRelay,
                    passportBLE: passportBLE,
                    liveActivity: liveActivity,
                    onSwitchToSettings: {
                        selectedTab = .settings
                    },
                    onOpenManualClipSheet: {
                        showAddClipSheet = true
                    },
                    onOpenWearableHub: {
                        showWearableHubSheet = true
                    },
                    onOpenAskEchoes: {
                        showAskEchoesSheet = true
                    },
                    onScanPairingQR: {
                        showQRScannerFromHome = true
                    },
                    onShowToast: { message in
                        showToast(message)
                    }
                )
                .tabItem {
                    Label("录音", systemImage: "mic.fill")
                }
                .tag(RootTab.record)

                RecordsHistoryView(
                    syncManager: syncManager,
                    playbackController: playbackController,
                    onGoToRecordTab: {
                        selectedTab = .record
                    },
                    onOpenManualClipSheet: {
                        showAddClipSheet = true
                    },
                    onOpenAskEchoes: {
                        showAskEchoesSheet = true
                    },
                    onShowToast: { message in
                        showToast(message)
                    }
                )
                .tabItem {
                    Label("记录", systemImage: "doc.text.fill")
                }
                .tag(RootTab.records)

                SettingsView(
                    syncManager: syncManager,
                    recorder: recorder,
                    playbackController: playbackController,
                    watchRelay: watchRelay,
                    passportBLE: passportBLE,
                    onOpenWearableHub: {
                        showWearableHubSheet = true
                    },
                    onScannedPairingURL: { code in
                        handleScannedPairingCode(code)
                    },
                    onShowToast: { message in
                        showToast(message)
                    }
                )
                .tabItem {
                    Label("设置", systemImage: "gearshape.fill")
                }
                .tag(RootTab.settings)
            }
            .tint(EchoBeanTheme.teal)

            if let toastMessage {
                toastBanner(toastMessage)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(10)
            }
        }
        .sheet(isPresented: $showAddClipSheet) {
            AddClipSheet { url, sourceApp, note in
                syncManager.enqueueClip(url: url, sourceApp: sourceApp, note: note)
                let sourceName = EchoBeanTheme.sourceDisplayName(sourceApp)
                if !recorder.hasActiveSession {
                    liveActivity.showTransientPulse(
                        phase: .transcribing,
                        sourceLabel: "\(sourceName)收录",
                        engineBadge: syncManager.connectionState.isConnected
                            ? "Mac 联动 · 本地 \(syncManager.activeASREngineDisplayName)"
                            : "已加入本地收录队列",
                        detailLine: note.isEmpty ? "正在提取音视频并整理文字" : note,
                        isMacConnected: syncManager.connectionState.isConnected
                    )
                }
                showToast("已收录\(sourceName)内容，正在整理")
            }
        }
        .sheet(isPresented: $showWearableHubSheet) {
            WearableHubView(
                syncManager: syncManager,
                watchRelay: watchRelay,
                passportBLE: passportBLE,
                onShowToast: { message in
                    showToast(message)
                }
            )
        }
        .sheet(isPresented: $showAskEchoesSheet, onDismiss: {
            pendingAskQuery = ""
        }) {
            AskEchoesMobileView(
                syncManager: syncManager,
                playbackController: playbackController,
                initialQuery: pendingAskQuery,
                onShowToast: { message in
                    showToast(message)
                }
            )
        }
        .sheet(isPresented: $showQRScannerFromHome) {
            QRScannerView { code in
                handleScannedPairingCode(code)
            }
        }
        .onChange(of: syncManager.connectionState) { _, newState in
            watchRelay.pushCompanionStatusToWatch(
                macConnected: newState.isConnected,
                pendingCount: syncManager.totalPendingCount
            )
        }
        .onChange(of: syncManager.totalPendingCount) { _, newCount in
            watchRelay.pushCompanionStatusToWatch(
                macConnected: syncManager.connectionState.isConnected,
                pendingCount: newCount
            )
        }
        .onChange(of: watchRelay.lastReceivedAt) { _, _ in
            if let summary = watchRelay.lastReceivedSummary {
                showToast(summary)
            }
        }
        .onChange(of: passportBLE.lastReceivedAt) { _, _ in
            if let summary = passportBLE.lastEventSummary {
                showToast(summary)
            }
        }
        .onChange(of: externalAction) { _, action in
            consumeExternalAction(action)
        }
        .onAppear {
            watchRelay.pushCompanionStatusToWatch(
                macConnected: syncManager.connectionState.isConnected,
                pendingCount: syncManager.totalPendingCount
            )
            consumeExternalAction(externalAction)
            #if DEBUG
            applyUITestInitialTabIfNeeded()
            #endif
        }
    }

    private func consumeExternalAction(_ action: ExternalNavigationRequest?) {
        guard let action else { return }
        externalAction = nil
        switch action {
        case .switchToRecord:
            selectedTab = .record
        case .openClipComposer:
            showAskEchoesSheet = false
            showWearableHubSheet = false
            showAddClipSheet = true
        case .openAsk(let query):
            showAddClipSheet = false
            showWearableHubSheet = false
            pendingAskQuery = query
            showAskEchoesSheet = true
        case .openTodaySummary:
            showAddClipSheet = false
            showAskEchoesSheet = false
            selectedTab = .records
            Task {
                await syncManager.fetchRemoteDailyAndTasks()
            }
        }
    }

    private func toastBanner(_ message: String) -> some View {
        Text(message)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(EchoBeanTheme.teal.opacity(0.95), in: Capsule())
            .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
    }

    private func handleScannedPairingCode(_ code: String) {
        do {
            let route = try URLSchemeParser.parse(code)
            if case .pair(let payload) = route {
                syncManager.applyPairing(payload)
                showToast("已配对电脑：\(payload.name)")
            } else {
                showToast("该二维码不是电脑配对码")
            }
        } catch {
            showToast("无法识别配对二维码")
        }
    }

    private func showToast(_ text: String) {
        localToastTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            toastMessage = text
        }
        localToastTask = Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                if toastMessage == text {
                    toastMessage = nil
                }
            }
        }
    }

    #if DEBUG
    private func applyUITestInitialTabIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-UITestTabRecords") {
            selectedTab = .records
        } else if args.contains("-UITestTabSettings") {
            selectedTab = .settings
        }
        if args.contains("-UITestOpenClip") {
            showAddClipSheet = true
        }
    }
    #endif
}
