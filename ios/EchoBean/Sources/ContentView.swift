import EchoBeanCore
import SwiftUI
import UIKit

/// Two-zone one-handed Plaud / Apple Voice Memos layout for EchoBean (录音豆).
/// Top ~55%: reading & session workspace; Bottom ~45%: thumb comfort dock.
struct ContentView: View {
    enum DashboardTab: String, CaseIterable, Identifiable {
        case timeline = "本场/今日切片"
        case summary = "AI 复盘"

        var id: String { rawValue }
    }

    @ObservedObject var recorder: AudioRecorderManager
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController
    @Binding var toastMessage: String?

    @State private var selectedTab: DashboardTab = .timeline
    @State private var showSettings = false
    @State private var showQRScannerDirect = false
    @State private var showAddClipSheet = false
    @State private var showHighlightPrompt = false
    @State private var highlightNoteDraft = ""
    @State private var inspectedSegment: RemoteSegmentItem?
    @State private var pulseExpanded = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                EchoBeanTheme.canvasBackground.ignoresSafeArea()

                GeometryReader { proxy in
                    VStack(spacing: 10) {
                        topReadingWorkspace
                            .frame(height: max(260, proxy.size.height * 0.55))

                        ThumbComfortDock(
                            recorder: recorder,
                            syncManager: syncManager,
                            playbackController: playbackController,
                            pulseExpanded: pulseExpanded,
                            onSplitAndSend: {
                                handleSplitAndSend()
                            },
                            onStopSession: {
                                recorder.stopAndFinishSession()
                                showToast("已结束本场并送转剩余语音")
                            },
                            onQuickHighlight: {
                                triggerHighlight(note: "")
                            },
                            onPromptHighlight: {
                                showHighlightPrompt = true
                            },
                            onOneTapPasteLink: {
                                handleOneTapClipboardPaste()
                            },
                            onOpenManualClipSheet: {
                                showAddClipSheet = true
                            }
                        )
                        .frame(maxHeight: .infinity)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .padding(.bottom, 8)
                }

                if let toastMessage {
                    toastBanner(toastMessage)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .navigationBarHidden(true)
            .sheet(isPresented: $showSettings) {
                SettingsView(
                    syncManager: syncManager,
                    recorder: recorder,
                    onScannedPairingURL: { code in
                        handleScannedPairingCode(code)
                    }
                )
            }
            .sheet(isPresented: $showQRScannerDirect) {
                QRScannerView { code in
                    handleScannedPairingCode(code)
                }
            }
            .sheet(isPresented: $showAddClipSheet) {
                AddClipSheet { url, sourceApp, note in
                    syncManager.enqueueClip(url: url, sourceApp: sourceApp, note: note)
                    showToast("已保存\(EchoBeanTheme.sourceDisplayName(sourceApp))链接，正在同步")
                }
            }
            .sheet(item: $inspectedSegment) { segment in
                SegmentDetailSheet(
                    segment: segment,
                    syncManager: syncManager,
                    playbackController: playbackController
                )
            }
            .alert("标重点备注", isPresented: $showHighlightPrompt) {
                TextField("可选备注（如：关键结论、待办灵感）", text: $highlightNoteDraft)
                Button("标重点") {
                    triggerHighlight(note: highlightNoteDraft)
                    highlightNoteDraft = ""
                }
                Button("取消", role: .cancel) {
                    highlightNoteDraft = ""
                }
            } message: {
                Text("将立即标记当前语音片段并发送时间戳至 Mac。")
            }
            .onChange(of: recorder.state) { _, newState in
                updatePulseState(for: newState)
            }
            .onAppear {
                updatePulseState(for: recorder.state)
            }
        }
    }

    // MARK: - Top ~55% Reading & Status Workspace

    private var topReadingWorkspace: some View {
        VStack(alignment: .leading, spacing: 9) {
            headerSection
            connectionStatusCapsule
            sessionTagStrip
            segmentedWorkspaceSection
        }
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("录音豆")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .tracking(-0.3)

                Text("今日已省 \(EchoBeanTheme.formatChineseDuration(displayedSavedSilenceSec))")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.teal)
            }

            Spacer()

            if syncManager.totalPendingCount > 0 {
                Button {
                    syncManager.triggerSync()
                } label: {
                    HStack(spacing: 4) {
                        if syncManager.isSyncing {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.caption2.weight(.bold))
                        }
                        Text("\(syncManager.totalPendingCount)")
                            .font(.caption2.weight(.bold))
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(EchoBeanTheme.teal, in: Capsule())
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(syncManager.isSyncing)
                .accessibilityLabel("立即同步待传任务")
            }

            Button {
                showSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(EchoBeanTheme.cardBackground, in: Circle())
                    .overlay(Circle().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("连接与录音设置")
        }
    }

    private var connectionStatusCapsule: some View {
        HStack(spacing: 8) {
            Button {
                if case .unconfigured = syncManager.connectionState {
                    showQRScannerDirect = true
                } else {
                    showSettings = true
                }
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(connectionDotColor)
                        .frame(width: 8, height: 8)
                        .shadow(color: connectionDotColor.opacity(0.45), radius: 3)

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(syncManager.resolvedEndpointLabel)
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if let engine = syncManager.remoteAsrEngine, !engine.isEmpty,
                               syncManager.connectionState.isConnected {
                                Text(EchoBeanTheme.asrDisplayName(engine))
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(EchoBeanTheme.teal.opacity(0.14), in: Capsule())
                                    .foregroundStyle(EchoBeanTheme.teal)
                            }
                        }

                        Text(connectionSubtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                if syncManager.configuredHost.isEmpty {
                    showSettings = true
                } else {
                    Task {
                        let ok = await syncManager.checkHealthAndSyncIfReady()
                        showToast(ok ? "连接正常：\(syncManager.resolvedEndpointLabel)" : "暂未连上 Mac，录音仍离线缓存")
                    }
                }
            } label: {
                Text(syncManager.configuredHost.isEmpty ? "扫码配对" : "测连/设置")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(EchoBeanTheme.subtleSurface, in: Capsule())
                    .foregroundStyle(EchoBeanTheme.teal)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(EchoBeanTheme.cardBackground, in: Capsule())
        .overlay(
            Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private var connectionDotColor: Color {
        switch syncManager.connectionState {
        case .connected:
            return .green
        case .offline, .discovering, .connecting:
            return syncManager.configuredHost.isEmpty ? .gray : EchoBeanTheme.amber
        case .unconfigured:
            return .gray
        }
    }

    private var connectionSubtitle: String {
        switch syncManager.connectionState {
        case .connected(let macName, _, _):
            return "\(macName) · 实时同步"
        case .offline(let macName, _, _, let reason):
            return "\(macName) · 离线缓存 (\(reason))"
        case .connecting:
            return "正在连接 Mac…"
        case .discovering:
            return syncManager.configuredHost.isEmpty ? "正在扫描 _echobean._tcp" : "正在重连 Mac"
        case .unconfigured:
            return "点击扫码配对或自动发现 Mac"
        }
    }

    // MARK: - Horizontal Session Tag Chips + Counter

    private var sessionTagStrip: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(AudioRecorderManager.SessionTag.allCases) { tag in
                        let isSelected = recorder.currentSessionTag == tag
                        Button {
                            recorder.switchSessionTag(tag)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: tag.symbolName)
                                    .font(.system(size: 10, weight: .semibold))
                                Text(tag.rawValue)
                                    .font(.caption2.weight(.semibold))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                isSelected ? EchoBeanTheme.teal : EchoBeanTheme.cardBackground,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    isSelected ? EchoBeanTheme.teal : EchoBeanTheme.cardBorder,
                                    lineWidth: 1
                                )
                            )
                            .foregroundStyle(isSelected ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                    }

                    if recorder.hasActiveSession {
                        Button {
                            recorder.startNewSession()
                            showToast("已开启第 \(recorder.todaySessionCount) 场（\(recorder.currentSessionTag.rawValue)）")
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "plus")
                                    .font(.system(size: 10, weight: .bold))
                                Text("新开一场")
                                    .font(.caption2.weight(.semibold))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(EchoBeanTheme.amber.opacity(0.14), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.amber)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Text("今日已开 \(recorder.todaySessionCount) 场")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    // MARK: - Segmented Switcher & Scrollable Cards

    private var segmentedWorkspaceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("视图切换", selection: $selectedTab) {
                    ForEach(DashboardTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                if syncManager.connectionState.isConnected {
                    Button {
                        Task {
                            await syncManager.fetchRemoteDailyAndTasks()
                        }
                    } label: {
                        Group {
                            if syncManager.isFetchingDaily {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                        .frame(width: 30, height: 30)
                        .background(EchoBeanTheme.cardBackground, in: Circle())
                        .overlay(Circle().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("刷新今日记录")
                }
            }

            ScrollView(showsIndicators: false) {
                switch selectedTab {
                case .timeline:
                    timelineContent
                case .summary:
                    SummaryWorkspaceView(syncManager: syncManager)
                }
            }
            .refreshable {
                await syncManager.checkHealthAndSyncIfReady()
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var displayedSavedSilenceSec: TimeInterval {
        max(recorder.todaySavedSilenceSeconds, syncManager.remoteDailyStats?.savedSilenceSec ?? 0)
    }

    private var pendingLocalChunks: [ChunkQueueItem] {
        syncManager.recentAudioChunks.filter { $0.status != .uploaded }
    }

    private var pendingLocalClips: [ClipQueueItem] {
        syncManager.recentClips.filter { $0.status != .uploaded }
    }

    private var timelineContent: some View {
        VStack(spacing: 9) {
            if pendingLocalChunks.isEmpty && pendingLocalClips.isEmpty && syncManager.remoteTasks.isEmpty {
                emptyTimelineCard
            } else {
                ForEach(pendingLocalChunks) { chunk in
                    LocalChunkCardView(
                        chunk: chunk,
                        syncManager: syncManager,
                        playbackController: playbackController
                    )
                }

                ForEach(pendingLocalClips) { clip in
                    LocalClipCardView(clip: clip, syncManager: syncManager)
                }

                ForEach(syncManager.remoteTasks) { item in
                    RemoteSegmentCardView(
                        item: item,
                        syncManager: syncManager,
                        playbackController: playbackController,
                        onInspect: { inspectedSegment = item }
                    )
                }
            }
        }
        .padding(.bottom, 4)
    }

    private var emptyTimelineCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform.and.magnifyingglass")
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
            Text("今日暂无语音或视频切片")
                .font(.subheadline.weight(.semibold))
            Text("点击下方「开始录音」或「粘贴链接」；录音中可随时点击「切一片送转」实时出稿。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .padding(.horizontal, 16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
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

    private func updatePulseState(for state: AudioRecorderManager.RecordingState) {
        if state == .recording {
            pulseExpanded = false
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
                pulseExpanded = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                pulseExpanded = false
            }
        }
    }

    // MARK: - Actions

    private func handleSplitAndSend() {
        let committed = recorder.splitAndSendCurrentSegment()
        if committed {
            showToast("已切出一片送往 Mac 转写，继续录制中")
        } else {
            showToast("当前片段不足 0.4 秒，继续录制中")
        }
    }

    private func handleOneTapClipboardPaste() {
        guard let pasteText = UIPasteboard.general.string,
              !pasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast("剪贴板为空，可点击「手动输入」")
            return
        }
        if let payload = syncManager.enqueueShareText(pasteText) {
            let sourceName = EchoBeanTheme.sourceDisplayName(payload.sourceApp)
            let notePreview = payload.formattedNote.isEmpty ? "" : "：\(payload.formattedNote.prefix(18))"
            showToast("已提取\(sourceName)链接并发送\(notePreview)")
        } else {
            showToast("未识别到视频/网页链接，可点击「手动输入」")
        }
    }

    private func triggerHighlight(note: String) {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        if recorder.state == .recording {
            recorder.markCurrentChunkHighlight(note: note)
        }
        syncManager.enqueueHighlight(note: note)
        showToast(note.isEmpty ? "已标记重点" : "已标记重点：\(note)")
    }

    private func handleScannedPairingCode(_ code: String) {
        do {
            let route = try URLSchemeParser.parse(code)
            if case .pair(let payload) = route {
                syncManager.applyPairing(payload)
                showToast("已配对：\(payload.name)")
            } else {
                showToast("该二维码不是 Mac 配对码")
            }
        } catch {
            showToast("无法识别配对二维码")
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            toastMessage = text
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            withAnimation(.easeOut(duration: 0.25)) {
                if toastMessage == text {
                    toastMessage = nil
                }
            }
        }
    }
}
