import EchoBeanCore
import SwiftUI
import UIKit

/// Main Plaud / Apple Voice Memos inspired dashboard for EchoBean (录音豆).
struct ContentView: View {
    enum DashboardTab: String, CaseIterable, Identifiable {
        case timeline = "今日记录"
        case summary = "AI 总结"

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

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 16) {
                        headerSection
                        connectionStatusCapsule
                        acousticStudioCard
                        plaudControlsSection
                        segmentedWorkspaceSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 32)
                }
                .refreshable {
                    await syncManager.checkHealthAndSyncIfReady()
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
            .alert("高光打标备注", isPresented: $showHighlightPrompt) {
                TextField("可选备注（如：关键结论、待办灵感）", text: $highlightNoteDraft)
                Button("打标") {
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

    // MARK: - Header & Connection Capsule

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("录音豆")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .tracking(-0.4)
                Text("EchoBean · 智能静音过滤")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            NavigationLink {
                SyncQueueView(syncManager: syncManager, playbackController: playbackController)
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "tray.full")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(EchoBeanTheme.cardBackground, in: Circle())
                        .overlay(Circle().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1))

                    if syncManager.totalPendingCount > 0 {
                        Text("\(syncManager.totalPendingCount)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(EchoBeanTheme.amber, in: Capsule())
                            .offset(x: 4, y: -4)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("同步队列")

            Button {
                showSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .background(EchoBeanTheme.cardBackground, in: Circle())
                    .overlay(Circle().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("连接与录音设置")
        }
    }

    private var connectionStatusCapsule: some View {
        HStack(spacing: 10) {
            Button {
                if case .unconfigured = syncManager.connectionState {
                    showQRScannerDirect = true
                } else {
                    showSettings = true
                }
            } label: {
                HStack(spacing: 9) {
                    Circle()
                        .fill(connectionDotColor)
                        .frame(width: 8, height: 8)
                        .shadow(color: connectionDotColor.opacity(0.45), radius: 4)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(connectionPrimaryLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if case .connected(_, _, _) = syncManager.connectionState,
                               let engine = syncManager.remoteAsrEngine, !engine.isEmpty {
                                Text(EchoBeanTheme.asrDisplayName(engine))
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(EchoBeanTheme.teal.opacity(0.14), in: Capsule())
                                    .foregroundStyle(EchoBeanTheme.teal)
                            }
                        }

                        if let subtitle = connectionSecondaryLabel {
                            Text(subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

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
                        Text(syncManager.isSyncing ? "同步中" : "立即同步 (\(syncManager.totalPendingCount))")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(EchoBeanTheme.teal, in: Capsule())
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(syncManager.isSyncing)
            } else {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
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

    private var connectionPrimaryLabel: String {
        switch syncManager.connectionState {
        case .connected:
            return "已直连 Mac · 实时同步"
        case .offline, .connecting:
            return "离线录制中 · 回同 Wi-Fi 自动补传"
        case .discovering:
            return syncManager.configuredHost.isEmpty ? "未配对 Mac · 点击扫码连接" : "离线录制中 · 回同 Wi-Fi 自动补传"
        case .unconfigured:
            return "未配对 Mac · 点击扫码连接"
        }
    }

    private var connectionSecondaryLabel: String? {
        switch syncManager.connectionState {
        case .connected(let macName, _, _):
            return macName
        case .offline(let macName, _, _, _):
            return syncManager.totalPendingCount > 0
                ? "\(macName) · 待补传 \(syncManager.totalPendingCount) 项"
                : "\(macName) · 本地离线缓存就绪"
        case .connecting:
            return "正在尝试重连 \(syncManager.configuredName.isEmpty ? syncManager.configuredHost : syncManager.configuredName)"
        case .discovering:
            return syncManager.configuredHost.isEmpty ? "正在扫描局域网 _echobean._tcp 或扫码配对" : "正在重连局域网 Mac"
        case .unconfigured:
            return "支持局域网自动发现 / 二维码配对"
        }
    }

    // MARK: - Acoustic Studio Card

    private var acousticStudioCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                vadStatusBadge
                Spacer()
                HStack(spacing: 8) {
                    if recorder.state == .recording {
                        Text(String(format: "%.0f dBFS", recorder.currentDBFS))
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    if recorder.currentChunkDuration > 0 {
                        Text(EchoBeanTheme.formatDuration(recorder.currentChunkDuration))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(EchoBeanTheme.teal.opacity(0.14), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.teal)
                    }
                }
            }

            WaveformView(
                samples: recorder.waveformSamples,
                isRecording: recorder.state == .recording,
                isSpeechActive: recorder.isSpeechActive
            )
            .frame(height: 82)
            .padding(.vertical, 2)

            if recorder.currentChunkHighlighted {
                HStack(spacing: 6) {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(EchoBeanTheme.amber)
                    Text(recorder.currentHighlightNote.isEmpty ? "当前片段已标记高光" : "高光：\(recorder.currentHighlightNote)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(EchoBeanTheme.amber)
                }
            }

            if let error = recorder.lastErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(EchoBeanTheme.coral)
            }

            if let playError = playbackController.errorMessage {
                Text(playError)
                    .font(.caption)
                    .foregroundStyle(EchoBeanTheme.coral)
            }

            Divider()
                .overlay(EchoBeanTheme.hairline)

            HStack(spacing: 0) {
                compactMetricColumn(
                    title: "今日已省静音",
                    value: EchoBeanTheme.formatChineseDuration(displayedSavedSilenceSec),
                    detail: savedPercentageText,
                    accent: EchoBeanTheme.teal
                )

                Rectangle()
                    .fill(EchoBeanTheme.hairline)
                    .frame(width: 1, height: 38)
                    .padding(.horizontal, 12)

                compactMetricColumn(
                    title: "已录有效人声",
                    value: EchoBeanTheme.formatChineseDuration(displayedSpeechSec),
                    detail: "16kHz · 48kbps AAC",
                    accent: EchoBeanTheme.amber
                )
            }
        }
        .padding(18)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private var displayedSpeechSec: TimeInterval {
        max(recorder.todaySpeechSeconds, syncManager.remoteDailyStats?.speechSec ?? 0)
    }

    private var displayedSavedSilenceSec: TimeInterval {
        max(recorder.todaySavedSilenceSeconds, syncManager.remoteDailyStats?.savedSilenceSec ?? 0)
    }

    private func compactMetricColumn(
        title: String,
        value: String,
        detail: String,
        accent: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle()
                    .fill(accent)
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var vadStatusBadge: some View {
        let (title, icon, tint): (String, String, Color) = {
            switch recorder.state {
            case .idle:
                return ("准备就绪 · 点击录音", "mic", .secondary)
            case .pausedByUser:
                return ("已暂停拾音", "pause.circle.fill", .secondary)
            case .pausedByInterruption:
                return ("通话中断暂停 · 结束后恢复", "phone.fill", EchoBeanTheme.amber)
            case .recording:
                if recorder.isSpeechActive {
                    return ("检测到人声 · 正在录制", "waveform.circle.fill", EchoBeanTheme.teal)
                } else {
                    return ("静音过滤中 · 0.4s 预录守候", "ear.badge.checkmark", .secondary)
                }
            }
        }()

        return HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
            Text(title)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(0.12), in: Capsule())
        .foregroundStyle(tint)
    }

    private var savedPercentageText: String {
        let total = displayedSavedSilenceSec + displayedSpeechSec
        guard total > 1 else { return "自动剔除无效静音" }
        let ratio = Int((displayedSavedSilenceSec / total * 100).rounded())
        return "静音过滤率 \(ratio)%"
    }

    // MARK: - Plaud-Style Tactile Controls

    private var plaudControlsSection: some View {
        HStack(alignment: .center, spacing: 14) {
            // Highlight quick action
            VStack(spacing: 6) {
                Button {
                    triggerHighlight(note: "")
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 18, weight: .semibold))
                        Text("高光打标")
                            .font(.caption.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 66)
                    .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(EchoBeanTheme.amber.opacity(0.35), lineWidth: 1)
                    )
                    .foregroundStyle(EchoBeanTheme.amber)
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                        showHighlightPrompt = true
                    }
                )

                Button {
                    showHighlightPrompt = true
                } label: {
                    Text("带备注")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            // Central Plaud-style tactile Record / Pause button with breathing pulse ring
            VStack(spacing: 6) {
                Button {
                    let generator = UIImpactFeedbackGenerator(style: .medium)
                    generator.impactOccurred()
                    recorder.toggleRecording()
                } label: {
                    ZStack {
                        if recorder.state == .recording {
                            Circle()
                                .stroke(EchoBeanTheme.coral.opacity(pulseExpanded ? 0.10 : 0.36), lineWidth: 3)
                                .frame(width: 82, height: 82)
                                .scaleEffect(pulseExpanded ? 1.18 : 1.0)
                        }

                        Circle()
                            .fill(
                                recorder.state == .recording
                                    ? AnyShapeStyle(EchoBeanTheme.coral)
                                    : AnyShapeStyle(LinearGradient(
                                        colors: [EchoBeanTheme.teal, EchoBeanTheme.tealBright],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ))
                            )
                            .frame(width: 72, height: 72)
                            .shadow(
                                color: (recorder.state == .recording ? EchoBeanTheme.coral : EchoBeanTheme.teal).opacity(0.32),
                                radius: 14,
                                y: 6
                            )
                            .overlay(
                                Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 1.5)
                            )

                        Image(systemName: recorder.state == .recording ? "pause.fill" : "mic.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 92, height: 84)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(recorder.state == .recording ? "暂停录音" : "开始录音")

                Text(recorder.state == .recording ? "暂停录音" : "开始录音")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(recorder.state == .recording ? EchoBeanTheme.coral : .primary)
            }

            // Video / Web Clip quick action
            VStack(spacing: 6) {
                Button {
                    showAddClipSheet = true
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: "link.badge.plus")
                            .font(.system(size: 18, weight: .semibold))
                        Text("添加视频链接")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 66)
                    .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                    )
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)

                Text("自动识别剪贴板")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Segmented Timeline & AI Summary

    private var segmentedWorkspaceSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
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
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                        .frame(width: 34, height: 34)
                        .background(EchoBeanTheme.cardBackground, in: Circle())
                        .overlay(Circle().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("刷新今日记录")
                }
            }

            switch selectedTab {
            case .timeline:
                timelineContent
            case .summary:
                summaryContent
            }
        }
    }

    private var pendingLocalChunks: [ChunkQueueItem] {
        syncManager.recentAudioChunks.filter { $0.status != .uploaded }
    }

    private var pendingLocalClips: [ClipQueueItem] {
        syncManager.recentClips.filter { $0.status != .uploaded }
    }

    private var timelineContent: some View {
        VStack(spacing: 12) {
            if pendingLocalChunks.isEmpty && pendingLocalClips.isEmpty && syncManager.remoteTasks.isEmpty {
                emptyTimelineCard
            } else {
                ForEach(pendingLocalChunks) { chunk in
                    localChunkCard(chunk)
                }

                ForEach(pendingLocalClips) { clip in
                    localClipCard(clip)
                }

                ForEach(syncManager.remoteTasks) { item in
                    remoteSegmentCard(item)
                }
            }
        }
    }

    private var emptyTimelineCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.and.magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("今日暂无语音或视频记录")
                .font(.subheadline.weight(.semibold))
            Text("点击上方「开始录音」即可自动过滤静音并切片；连接 Mac 后将实时同步转写文本。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 20)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private func localChunkCard(_ chunk: ChunkQueueItem) -> some View {
        let localExists = FileManager.default.fileExists(
            atPath: chunk.fileURL(in: syncManager.audioDirectoryURL).path
        )
        let isPlaying = playbackController.isPlayingLocal(chunk.chunkId)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    playbackController.toggleLocalChunk(chunk, audioDirectory: syncManager.audioDirectoryURL)
                } label: {
                    Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(isPlaying ? EchoBeanTheme.coral : EchoBeanTheme.teal)
                }
                .buttonStyle(.plain)
                .disabled(!localExists)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(EchoBeanTheme.formatLocalHHMM(chunk.recordedAt))
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()

                        durationPill(chunk.durationSec)

                        if chunk.isHighlight {
                            highlightPill
                        }

                        Spacer()
                        queueStatusPill(chunk.status)
                    }

                    Text("本地切片 · 已省静音 \(EchoBeanTheme.formatChineseDuration(chunk.savedSilenceSec))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if playbackController.isActiveLocal(chunk.chunkId) && playbackController.duration > 0 {
                ProgressView(value: playbackController.progress(for: .localChunk(chunk.chunkId)))
                    .tint(EchoBeanTheme.teal)
            }

            if !chunk.highlightNote.isEmpty {
                Text("高光备注：\(chunk.highlightNote)")
                    .font(.caption)
                    .foregroundStyle(EchoBeanTheme.amber)
            }

            if let error = chunk.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(EchoBeanTheme.coral)
            }
        }
        .padding(14)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private func localClipCard(_ clip: ClipQueueItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: EchoBeanTheme.sourceSymbolName(clip.sourceApp))
                .font(.title3)
                .foregroundStyle(EchoBeanTheme.teal)
                .frame(width: 34, height: 34)
                .background(EchoBeanTheme.teal.opacity(0.12), in: Circle())

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(EchoBeanTheme.formatLocalHHMM(clip.clippedAt))
                        .font(.subheadline.weight(.bold))
                        .monospacedDigit()
                    Text(EchoBeanTheme.sourceDisplayName(clip.sourceApp))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(EchoBeanTheme.subtleSurface, in: Capsule())
                    Spacer()
                    queueStatusPill(clip.status)
                }
                Text(clip.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !clip.note.isEmpty {
                    Text(clip.note)
                        .font(.caption)
                }
            }
        }
        .padding(14)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private func remoteSegmentCard(_ item: RemoteSegmentItem) -> some View {
        let canPlayAudio = (item.hasAudio ?? false) || item.kind == "audio"
        let isPlaying = playbackController.isPlayingRemote(item.id)
        let isLoading = playbackController.isLoadingRemote(item.id)
        let timeText = remoteLocalTime(item)
        let transcriptText = (item.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                if canPlayAudio {
                    Button {
                        playbackController.toggleRemoteSegment(item, syncManager: syncManager)
                    } label: {
                        Group {
                            if isLoading {
                                ProgressView()
                                    .frame(width: 32, height: 32)
                            } else {
                                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 32))
                                    .foregroundStyle(isPlaying ? EchoBeanTheme.coral : EchoBeanTheme.teal)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                } else if item.kind == "clip" {
                    Image(systemName: EchoBeanTheme.sourceSymbolName(item.platform ?? "web"))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.teal)
                        .frame(width: 32, height: 32)
                        .background(EchoBeanTheme.teal.opacity(0.12), in: Circle())
                } else {
                    Image(systemName: "star.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.amber)
                        .frame(width: 32, height: 32)
                        .background(EchoBeanTheme.amber.opacity(0.14), in: Circle())
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(timeText)
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()

                        if let dur = item.durationSec, dur > 0 {
                            durationPill(dur)
                        }

                        if item.isHighlight == true || item.kind == "highlight" {
                            highlightPill
                        }

                        if let engine = item.asrEngine, !engine.isEmpty {
                            Text(EchoBeanTheme.asrDisplayName(engine))
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(EchoBeanTheme.subtleSurface, in: Capsule())
                                .foregroundStyle(.secondary)
                        }

                        Spacer()
                        remoteStatusBadge(item.status)
                    }

                    if item.kind == "clip", let title = item.title, !title.isEmpty {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                }
            }

            if playbackController.isActiveRemote(item.id) && playbackController.duration > 0 {
                ProgressView(value: playbackController.progress(for: .remoteSegment(item.id)))
                    .tint(EchoBeanTheme.teal)
            }

            if let note = item.highlightNote, !note.isEmpty {
                Text("高光备注：\(note)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(EchoBeanTheme.amber)
            }

            if !transcriptText.isEmpty {
                Text(transcriptText)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineSpacing(3)
                    .lineLimit(4)
            } else if item.status == "queued" || item.status == "processing" {
                Text("Mac 正在转写识别中…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let sourceURL = item.sourceURL, !sourceURL.isEmpty {
                Text(sourceURL)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(14)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            inspectedSegment = item
        }
    }

    // MARK: - AI Summary Tab

    private var summaryContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if syncManager.connectionState.isConnected {
                HStack {
                    Text("今日知识总结")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        Task {
                            await syncManager.requestRemoteSummarize()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if syncManager.isGeneratingSummary {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(.white)
                            } else {
                                Image(systemName: "sparkles")
                                    .font(.caption.weight(.semibold))
                            }
                            Text(syncManager.isGeneratingSummary ? "生成中…" : "生成 / 刷新总结")
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(EchoBeanTheme.teal, in: Capsule())
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(syncManager.isGeneratingSummary)
                }
            }

            if let structured = syncManager.remoteSummaryStructured,
               hasStructuredContent(structured) {
                if let overview = structured.overview, !overview.isEmpty {
                    summaryCard(title: "今日概览", icon: "doc.text.fill", accent: EchoBeanTheme.teal) {
                        Text(overview)
                            .font(.subheadline)
                            .lineSpacing(4)
                    }
                }

                if let points = structured.keyPoints, !points.isEmpty {
                    summaryCard(title: "核心要点", icon: "lightbulb.fill", accent: EchoBeanTheme.amber) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(points, id: \.self) { point in
                                HStack(alignment: .top, spacing: 8) {
                                    Text("•")
                                        .fontWeight(.bold)
                                        .foregroundStyle(EchoBeanTheme.teal)
                                    Text(point)
                                        .font(.subheadline)
                                        .lineSpacing(3)
                                }
                            }
                        }
                    }
                }

                if let todos = structured.todos, !todos.isEmpty {
                    summaryCard(title: "待办行动", icon: "checklist", accent: EchoBeanTheme.teal) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(todos) { todo in
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: (todo.done ?? false) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle((todo.done ?? false) ? .green : .secondary)
                                    Text(todo.text)
                                        .font(.subheadline)
                                }
                            }
                        }
                    }
                }

                if let highlights = structured.highlights, !highlights.isEmpty {
                    summaryCard(title: "高光时刻", icon: "star.fill", accent: EchoBeanTheme.amber) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(highlights) { hl in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(hl.time ?? "--:--") \(hl.note ?? "")".trimmingCharacters(in: .whitespaces))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(EchoBeanTheme.amber)
                                    if let transcript = hl.transcript, !transcript.isEmpty {
                                        Text(transcript)
                                            .font(.subheadline)
                                    }
                                }
                            }
                        }
                    }
                }

                if let tags = structured.tags, !tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(tags, id: \.self) { tag in
                                Text(tag)
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(EchoBeanTheme.subtleSurface, in: Capsule())
                            }
                        }
                    }
                }
            } else if !syncManager.remoteSummaryMarkdown.isEmpty {
                summaryCard(title: "今日 AI 总结", icon: "sparkles", accent: EchoBeanTheme.teal) {
                    Text(syncManager.remoteSummaryMarkdown)
                        .font(.subheadline)
                        .lineSpacing(4)
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text("尚无今日 AI 总结")
                        .font(.subheadline.weight(.semibold))
                    Text(syncManager.connectionState.isConnected
                         ? "点击右上角「生成 / 刷新总结」，即可汇总今日语音转写与视频笔记。"
                         : "连接 Mac 后将自动拉取每日结构化 AI 总结与待办事项。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .padding(.horizontal, 20)
                .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                )
            }
        }
    }

    private func summaryCard<Content: View>(
        title: String,
        icon: String,
        accent: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private func hasStructuredContent(_ s: RemoteDailySummaryStructured) -> Bool {
        !(s.overview ?? "").isEmpty
            || !(s.keyPoints ?? []).isEmpty
            || !(s.todos ?? []).isEmpty
            || !(s.highlights ?? []).isEmpty
    }

    // MARK: - Small UI Pills & Helpers

    private func durationPill(_ seconds: TimeInterval) -> some View {
        Text(EchoBeanTheme.formatChineseDuration(seconds))
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
            .foregroundStyle(EchoBeanTheme.teal)
    }

    private var highlightPill: some View {
        HStack(spacing: 3) {
            Image(systemName: "star.fill")
                .font(.system(size: 9))
            Text("高光")
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(EchoBeanTheme.amber.opacity(0.16), in: Capsule())
        .foregroundStyle(EchoBeanTheme.amber)
    }

    private func queueStatusPill(_ status: SyncItemStatus) -> some View {
        let (label, color): (String, Color) = {
            switch status {
            case .pending: return ("待同步", EchoBeanTheme.amber)
            case .uploading: return ("同步中", EchoBeanTheme.teal)
            case .uploaded: return ("已同步", .green)
            case .failed: return ("待重试", EchoBeanTheme.coral)
            }
        }()
        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private func remoteStatusBadge(_ status: String) -> some View {
        let (label, color): (String, Color) = {
            switch status.lowercased() {
            case "done": return ("已转写", .green)
            case "processing": return ("识别中", EchoBeanTheme.teal)
            case "queued": return ("排队中", EchoBeanTheme.amber)
            case "error", "failed": return ("失败", EchoBeanTheme.coral)
            default: return (status, .secondary)
            }
        }()
        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
            .foregroundStyle(color)
    }

    private func remoteLocalTime(_ item: RemoteSegmentItem) -> String {
        if let hhmm = item.localHHMM, !hhmm.isEmpty {
            return hhmm
        }
        if let createdAt = item.createdAt {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = parser.date(from: createdAt) {
                return EchoBeanTheme.formatLocalHHMM(date)
            }
            parser.formatOptions = [.withInternetDateTime]
            if let date = parser.date(from: createdAt) {
                return EchoBeanTheme.formatLocalHHMM(date)
            }
        }
        return "--:--"
    }

    private func toastBanner(_ message: String) -> some View {
        Text(message)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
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

    private func triggerHighlight(note: String) {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        if recorder.state == .recording && recorder.isSpeechActive {
            recorder.markCurrentChunkHighlight(note: note)
        }
        syncManager.enqueueHighlight(note: note)
        showToast(note.isEmpty ? "已添加高光打标" : "已添加高光打标：\(note)")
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

/// Detail sheet for inspecting full transcript text and playing a remote Mac segment.
private struct SegmentDetailSheet: View {
    @Environment(\.dismiss) private var dismiss

    let segment: RemoteSegmentItem
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if (segment.hasAudio ?? false) || segment.kind == "audio" {
                        HStack(spacing: 12) {
                            Button {
                                playbackController.toggleRemoteSegment(segment, syncManager: syncManager)
                            } label: {
                                HStack(spacing: 8) {
                                    if playbackController.isLoadingRemote(segment.id) {
                                        ProgressView()
                                            .controlSize(.small)
                                            .tint(.white)
                                    } else {
                                        Image(systemName: playbackController.isPlayingRemote(segment.id) ? "pause.fill" : "play.fill")
                                    }
                                    Text(playbackController.isPlayingRemote(segment.id) ? "暂停播放" : "播放原声")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(EchoBeanTheme.teal, in: Capsule())
                                .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)

                            if let dur = segment.durationSec, dur > 0 {
                                Text(EchoBeanTheme.formatChineseDuration(dur))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()
                        }
                    }

                    if let note = segment.highlightNote, !note.isEmpty {
                        Label("高光备注：\(note)", systemImage: "star.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(EchoBeanTheme.amber)
                    }

                    let text = (segment.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    Text(text.isEmpty ? "暂无转写内容" : text)
                        .font(.body)
                        .lineSpacing(5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(20)
            }
            .navigationTitle(segment.title ?? "记录详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
