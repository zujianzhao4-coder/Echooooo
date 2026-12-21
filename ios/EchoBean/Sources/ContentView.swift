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

    private enum ActiveSheet: Identifiable, Equatable {
        case addClip
        case wearableHub
        case askEchoes(query: String)
        case qrScanner

        var id: String {
            switch self {
            case .addClip: return "addClip"
            case .wearableHub: return "wearableHub"
            case .askEchoes(let query): return "askEchoes:\(query)"
            case .qrScanner: return "qrScanner"
            }
        }
    }

    @ObservedObject var recorder: AudioRecorderManager
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController
    @ObservedObject var watchRelay: WatchRelayManager
    @ObservedObject var passportBLE: PassportBLERelayManager
    @ObservedObject var liveActivity: EchoLiveActivityManager
    let toastMessage: String?
    @Binding var externalAction: ExternalNavigationRequest?
    let onShowToast: (String) -> Void

    @State private var selectedTab: RootTab = .record
    @State private var activeSheet: ActiveSheet?
    @State private var sheetSwapTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottom) {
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
                        presentSheet(.addClip)
                    },
                    onOpenWearableHub: {
                        presentSheet(.wearableHub)
                    },
                    onOpenAskEchoes: {
                        presentSheet(.askEchoes(query: ""))
                    },
                    onScanPairingQR: {
                        presentSheet(.qrScanner)
                    },
                    onShowToast: onShowToast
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
                        presentSheet(.addClip)
                    },
                    onOpenAskEchoes: {
                        presentSheet(.askEchoes(query: ""))
                    },
                    onShowToast: onShowToast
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
                        presentSheet(.wearableHub)
                    },
                    onScannedPairingURL: { code in
                        handleScannedPairingCode(code)
                    },
                    onShowToast: onShowToast
                )
                .tabItem {
                    Label("设置", systemImage: "gearshape.fill")
                }
                .tag(RootTab.settings)
            }
            .tint(EchoBeanTheme.teal)

            if activeSheet == nil, let toastMessage {
                toastBanner(toastMessage)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 64)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .zIndex(10)
            }
        }
        .sheet(item: $activeSheet) { sheet in
            ZStack(alignment: .bottom) {
                sheetContent(for: sheet)

                if let toastMessage {
                    toastBanner(toastMessage)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 20)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .allowsHitTesting(false)
                        .zIndex(10)
                }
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
                onShowToast(summary)
            }
        }
        .onChange(of: passportBLE.lastReceivedAt) { _, _ in
            if let summary = passportBLE.lastEventSummary {
                onShowToast(summary)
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

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .addClip:
            AddClipSheet { url, sourceApp, note in
                syncManager.enqueueClip(url: url, sourceApp: sourceApp, note: note)
                let sourceName = EchoBeanTheme.sourceDisplayName(sourceApp)
                if !recorder.hasActiveSession && recorder.state == .idle && !passportBLE.isRemoteRecording {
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
                onShowToast("已收录\(sourceName)内容，正在整理")
            }

        case .wearableHub:
            WearableHubView(
                syncManager: syncManager,
                watchRelay: watchRelay,
                passportBLE: passportBLE,
                onShowToast: onShowToast
            )

        case .askEchoes(let query):
            AskEchoesMobileView(
                syncManager: syncManager,
                playbackController: playbackController,
                initialQuery: query,
                onShowToast: onShowToast
            )

        case .qrScanner:
            QRScannerView { code in
                handleScannedPairingCode(code)
            }
        }
    }

    private func presentSheet(_ target: ActiveSheet) {
        sheetSwapTask?.cancel()
        if activeSheet == nil {
            activeSheet = target
            return
        }
        if activeSheet == target {
            return
        }
        activeSheet = nil
        sheetSwapTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled else { return }
            activeSheet = target
        }
    }

    private func dismissActiveSheet() {
        sheetSwapTask?.cancel()
        activeSheet = nil
    }

    private func consumeExternalAction(_ action: ExternalNavigationRequest?) {
        guard let action else { return }
        externalAction = nil
        switch action {
        case .switchToRecord:
            dismissActiveSheet()
            selectedTab = .record
        case .openClipComposer:
            presentSheet(.addClip)
        case .openAsk(let query):
            presentSheet(.askEchoes(query: query))
        case .openTodaySummary:
            dismissActiveSheet()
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
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(EchoBeanTheme.teal.opacity(0.95), in: Capsule())
            .shadow(color: .black.opacity(0.16), radius: 8, y: 4)
    }

    private func handleScannedPairingCode(_ code: String) {
        do {
            let route = try URLSchemeParser.parse(code)
            if case .pair(let payload) = route {
                syncManager.applyPairing(payload)
                onShowToast("已配对电脑：\(payload.name)")
            } else {
                onShowToast("该二维码不是电脑配对码")
            }
        } catch {
            onShowToast("无法识别配对二维码")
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
            presentSheet(.addClip)
        }
    }
    #endif
}
