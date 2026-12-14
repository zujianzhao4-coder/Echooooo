import SwiftUI

enum WorkbenchFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case audio = "录音"
    case clip = "视频"
    case highlight = "高光"

    var id: String { rawValue }
}

enum WorkbenchCanvasMode: String, CaseIterable, Identifiable {
    case dailyReview = "今日工作复盘"
    case singleRead = "单条精读"

    var id: String { rawValue }
}

private enum WorkbenchFocusField: Hashable {
    case search
    case quickClip
}

struct WorkbenchView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var audioPlayer: AudioPlayerManager

    @State private var selectedDateObj: Date = Date()
    @State private var searchText: String = ""
    @State private var activeFilter: WorkbenchFilter = .all
    @State private var selectedSessionFilter: String? = nil
    @State private var todoToggleOverrides: [String: Bool] = [:]
    @State private var quickClipInput: String = ""
    @State private var canvasMode: WorkbenchCanvasMode = .dailyReview
    @State private var hasUserToggledMode: Bool = false
    @FocusState private var focusedField: WorkbenchFocusField?

    init(appState: AppState) {
        self.appState = appState
        self.audioPlayer = appState.audioPlayer
    }

    // MARK: - Derived Data

    private var allTasks: [TaskItem] {
        appState.workbenchTasks
    }

    private var availableSessionLabels: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for task in allTasks {
            if let label = task.displaySessionLabel, !seen.contains(label) {
                seen.insert(label)
                result.append(label)
            }
        }
        return result
    }

    private var filteredTasks: [TaskItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allTasks.filter { task in
            let matchesFilter: Bool = {
                switch activeFilter {
                case .all: return true
                case .audio: return task.kind == "audio"
                case .clip: return task.kind == "clip"
                case .highlight: return task.isHighlight || task.kind == "highlight"
                }
            }()
            guard matchesFilter else { return false }

            if let sessionFilter = selectedSessionFilter {
                guard task.displaySessionLabel == sessionFilter else { return false }
            }

            guard !query.isEmpty else { return true }

            let haystack = [
                task.title,
                task.transcript ?? "",
                task.highlightNote ?? "",
                task.author ?? "",
                task.platform ?? "",
                task.displayPlatform,
                task.displaySessionLabel ?? "",
                task.deviceType ?? "",
                task.displayDeviceType ?? "",
                task.sourceURL ?? ""
            ]
            .joined(separator: " ")
            .lowercased()
            return haystack.contains(query)
        }
    }

    private var effectiveSelectedTask: TaskItem? {
        if let selectedId = appState.selectedTaskId,
           let matched = allTasks.first(where: { $0.id == selectedId }) {
            return matched
        }
        return filteredTasks.first ?? allTasks.first
    }

    private var activeASRBadge: (label: String, ready: Bool) {
        let ready = appState.health?.asrReady ?? false
        return (ready ? "已就绪 · 自动转文字" : "准备中 · 自动转文字", ready)
    }

    private var isUsingLocalFallbackSummary: Bool {
        if let info = appState.lastSummarizeInfo, info.date == appState.selectedDate {
            let normalized = (info.llmBackend ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !info.usedLLM || normalized.contains("offline") {
                return true
            }
            if let err = info.llmError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
                return true
            }
            return false
        }
        return appState.config.llmProvider == "offline"
    }

    private var llmBadgeInfo: (text: String, color: Color, icon: String) {
        if isUsingLocalFallbackSummary {
            return ("本地整理", .orange, "doc.plaintext")
        }
        return ("智能整理", EchoTheme.indigoAccent, "sparkles")
    }

    private var llmFallbackError: String? {
        guard let info = appState.lastSummarizeInfo, info.date == appState.selectedDate,
              let err = info.llmError?.trimmingCharacters(in: .whitespacesAndNewlines),
              !err.isEmpty else {
            return nil
        }
        return err
    }

    private var resolvedSummary: SummaryStructured {
        if let structured = appState.daily?.summaryStructured, !structured.isEmpty {
            return structured
        }
        if let info = appState.lastSummarizeInfo,
           info.date == appState.selectedDate,
           let structured = info.summaryStructured,
           !structured.isEmpty {
            return structured
        }
        let rawMD = appState.daily?.summaryMarkdown ?? ""
        if !rawMD.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return SummaryMarkdownParser.parse(rawMD)
        }
        return SummaryStructured()
    }

    private var rawMarkdownForCopy: String {
        if let md = appState.daily?.summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines), !md.isEmpty {
            return md
        }
        if !resolvedSummary.isEmpty {
            return SummaryMarkdownParser.buildMarkdown(from: resolvedSummary, date: appState.selectedDate)
        }
        return ""
    }

    private var stats: DailyStats {
        appState.daily?.stats ?? .empty
    }

    private var shouldShowModelInitBanner: Bool {
        guard appState.health != nil,
              let status = appState.modelStatus,
              !status.sensevoiceReady else {
            return false
        }
        return (appState.health?.asrMode ?? "local").lowercased() == "local"
    }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            minimalistHeaderBar
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.bar)

            if shouldShowModelInitBanner, let modelStatus = appState.modelStatus {
                firstRunModelInitBanner(modelStatus)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                    .background(.bar)
            }

            if llmFallbackError != nil {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.orange)
                    Text("当前使用本地智能整理（未连在线大模型，可在设置中配置）")
                        .font(.caption)
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("前往设置") {
                        appState.selectedTab = .settings
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.10))
            }

            Divider()

            HSplitView {
                timelinePane
                    .frame(minWidth: 340, idealWidth: 440, maxWidth: .infinity, maxHeight: .infinity)

                summaryCanvasPane
                    .frame(minWidth: 340, idealWidth: 470, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background {
            Group {
                Button("") {
                    focusedField = .search
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("") {
                    focusedField = .quickClip
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            .labelsHidden()
            .frame(width: 0, height: 0)
            .opacity(0.001)
            .accessibilityHidden(true)
        }
        .onAppear {
            syncDatePickerFromAppState()
            applyAutoCanvasModeIfNeeded()
        }
        .onChange(of: appState.selectedDate) { _, _ in
            syncDatePickerFromAppState()
            selectedSessionFilter = nil
            hasUserToggledMode = false
            applyAutoCanvasModeIfNeeded()
        }
        .onChange(of: allTasks.count) { _, _ in
            if let s = selectedSessionFilter, !availableSessionLabels.contains(s) {
                selectedSessionFilter = nil
            }
            applyAutoCanvasModeIfNeeded()
        }
        .onChange(of: resolvedSummary.isEmpty) { _, _ in
            applyAutoCanvasModeIfNeeded()
        }
    }

    // MARK: - First-Run Model Auto-Init Banner

    private func firstRunModelInitBanner(_ status: ModelStatusResponse) -> some View {
        let isBusy = status.downloading || appState.isStartingModelDownload
        let clampedProgress = min(max(status.progressPct / 100.0, 0), 1)
        let totalBytes = status.totalBytes > 0 ? status.totalBytes : Int64(228 * 1024 * 1024)
        let cleanedError = ErrorMessageCleaner.clean(status.error)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(EchoTheme.indigoAccent.opacity(0.14))
                        .frame(width: 32, height: 32)
                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(EchoTheme.indigoAccent)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("首次准备本地免费语音模型 (~228 MB)")
                            .font(.subheadline.weight(.semibold))
                        if isBusy {
                            StatusPill(
                                text: String(format: "%.0f%%", status.progressPct),
                                color: EchoTheme.indigoAccent,
                                icon: "arrow.down"
                            )
                            .monospacedDigit()
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                    Text("下载一次到本地缓存目录（~/.cache/echobean/models/），即可离线 ¥0 免费高精度转写语音，不产生云端费用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)
            }

            if isBusy {
                VStack(alignment: .leading, spacing: 5) {
                    ProgressView(value: clampedProgress)
                        .progressViewStyle(.linear)
                        .tint(EchoTheme.indigoAccent)

                    HStack(spacing: 8) {
                        Text("\(formatMegabytes(status.downloadedBytes)) / \(formatMegabytes(totalBytes)) (\(Int(status.progressPct.rounded()))%)")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        if !status.currentFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("· \(status.currentFile)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                    }
                }
            }

            if !isBusy, let cleanedError, !cleanedError.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text(cleanedError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            FlowLayout(spacing: 8) {
                Button {
                    Task { await appState.startSenseVoiceModelDownload(force: false) }
                } label: {
                    if isBusy {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("正在下载并初始化...")
                                .lineLimit(1)
                        }
                    } else {
                        Label(
                            cleanedError != nil ? "重试下载并初始化（¥0 免费运行）" : "一键下载并初始化（¥0 免费运行）",
                            systemImage: "arrow.down.circle.fill"
                        )
                        .lineLimit(1)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(EchoTheme.indigoAccent)
                .controlSize(.regular)
                .frame(minHeight: 32)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(isBusy)

                Button {
                    appState.selectedTab = .settings
                } label: {
                    Label("改用云端接口免下载", systemImage: "cloud")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .frame(minHeight: 32)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(EchoTheme.indigoAccent.opacity(0.045))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(EchoTheme.indigoAccent.opacity(0.26), lineWidth: 1)
        )
    }

    private func formatMegabytes(_ bytes: Int64) -> String {
        let mb = max(0, Double(bytes)) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }

    // MARK: - Top Minimalist Header Bar

    private var minimalistHeaderBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 14) {
                headerTitleAndStatsBlock
                Spacer(minLength: 8)
                headerActionButtonsRow
                    .fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    headerTitleRow
                    Spacer(minLength: 8)
                    headerActionButtonsRow
                        .fixedSize(horizontal: true, vertical: false)
                }
                headerStatsRow
            }
        }
    }

    private var headerTitleAndStatsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            headerTitleRow
            headerStatsRow
        }
    }

    private var headerTitleRow: some View {
        HStack(spacing: 9) {
            PulsingStatusDot(isOnline: appState.processManager.runState.isRunning)

            Text(EchoTheme.friendlyDateTitle(appState.selectedDate))
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            // Active High-Accuracy ASR Badge
            HStack(spacing: 5) {
                Image(systemName: "waveform.and.mic")
                    .font(.caption2.weight(.semibold))
                Text(activeASRBadge.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(activeASRBadge.ready ? EchoTheme.tealAccent : .orange)
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .background((activeASRBadge.ready ? EchoTheme.tealAccent : Color.orange).opacity(0.12))
            .clipShape(Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder((activeASRBadge.ready ? EchoTheme.tealAccent : Color.orange).opacity(0.25), lineWidth: 1)
            )
        }
    }

    private var headerStatsRow: some View {
        FlowLayout(spacing: 6) {
            statMicroPill(
                icon: "mic.fill",
                text: "录音 \(stats.audioChunks) 条 · \(EchoTheme.formatSeconds(stats.speechSec))",
                tint: EchoTheme.indigoAccent
            )
            statMicroPill(
                icon: "bolt.fill",
                text: "省电跳过 \(EchoTheme.formatSeconds(stats.savedSilenceSec))",
                tint: EchoTheme.tealAccent
            )
            statMicroPill(
                icon: "play.rectangle.fill",
                text: "视频 \(stats.clipsCount)",
                tint: .purple
            )
            if stats.highlightsCount > 0 {
                statMicroPill(
                    icon: "star.fill",
                    text: "高光 \(stats.highlightsCount)",
                    tint: EchoTheme.amberHighlight
                )
            }
        }
    }

    private var headerActionButtonsRow: some View {
        HStack(spacing: 8) {
            if appState.selectedDate != EchoTheme.todayString() {
                Button("回到今天") {
                    appState.selectedDate = EchoTheme.todayString()
                    Task { await appState.refreshAll() }
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .frame(minHeight: 32)
                .fixedSize(horizontal: true, vertical: false)
            }

            DatePicker(
                "日期",
                selection: $selectedDateObj,
                displayedComponents: [.date]
            )
            .labelsHidden()
            .datePickerStyle(.compact)
            .frame(minHeight: 32)
            .onChange(of: selectedDateObj) { _, newValue in
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd"
                let str = f.string(from: newValue)
                if str != appState.selectedDate {
                    appState.selectedDate = str
                    Task { await appState.refreshAll() }
                }
            }

            Button {
                Task { await appState.refreshAll() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .frame(minWidth: 32, minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(appState.isLoadingRefresh)
            .help("刷新今日时间线与总结")

            Button {
                Task { await appState.syncGDriveNow() }
            } label: {
                if appState.isSyncingGDrive {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("同步中")
                            .lineLimit(1)
                    }
                } else {
                    Label("同步云盘", systemImage: "icloud.and.arrow.up")
                        .lineLimit(1)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(appState.isSyncingGDrive)

            Button {
                Task { await appState.summarizeToday() }
            } label: {
                if appState.isSummarizing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("提炼中...")
                            .lineLimit(1)
                    }
                } else {
                    Label("立即总结", systemImage: "sparkles")
                        .lineLimit(1)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(EchoTheme.indigoAccent)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(appState.isSummarizing)
        }
    }

    private func statMicroPill(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.045))
        .clipShape(Capsule(style: .continuous))
    }

    // MARK: - Left Column: Structured Timeline Card Stream

    private var timelinePane: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                quickClipStrip

                // Search Bar
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("搜索录音文字、视频标题、来源标签... (⌘K)", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .focused($focusedField, equals: .search)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )

                // Filter Pills
                HStack(spacing: 6) {
                    FlowLayout(spacing: 6) {
                        ForEach(WorkbenchFilter.allCases) { filter in
                            filterPill(filter)
                        }
                    }
                    Spacer(minLength: 4)
                    Text("\(filteredTasks.count) 条记录")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }

                // Session Pills (only shown when multiple distinct session labels exist)
                if availableSessionLabels.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            sessionFilterPill(label: nil, title: "全部时段")
                            ForEach(availableSessionLabels, id: \.self) { sessionLabel in
                                sessionFilterPill(label: sessionLabel, title: sessionLabel)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            if filteredTasks.isEmpty {
                timelineEmptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 11) {
                        ForEach(filteredTasks) { task in
                            let cardSelected = (appState.selectedTaskId == task.id)
                                || (canvasMode == .singleRead && effectiveSelectedTask?.id == task.id)
                            SegmentCardView(
                                task: task,
                                audioPlayer: audioPlayer,
                                isRetranscribing: appState.retranscribingIds.contains(task.id),
                                isDeleting: appState.deletingIds.contains(task.id),
                                showDoneStatusPill: false,
                                isSelected: cardSelected,
                                onSelect: {
                                    appState.selectedTaskId = task.id
                                },
                                onTogglePlay: { appState.toggleAudioPlayback(for: task) },
                                onSeek: { time in audioPlayer.seek(segmentId: task.id, to: time) },
                                onRetranscribe: { engine in
                                    Task { await appState.retranscribeSegment(task.id, engine: engine) }
                                },
                                onDelete: {
                                    Task { await appState.deleteSegment(task.id) }
                                },
                                onOpenURL: { appState.openURL($0) },
                                onCopyText: { text, label in appState.copyToClipboard(text, label: label) }
                            )
                        }
                    }
                    .padding(16)
                }
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.45))
    }

    private var quickClipStrip: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "link.badge.plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EchoTheme.indigoAccent)
                Text("快速剪藏与音频导入（支持拖入 .m4a/.mp3/.wav）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    quickClipTextField
                        .frame(minWidth: 210)
                    quickClipSubmitButton
                    quickClipPasteButton
                    quickClipImportButton
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        quickClipTextField
                        quickClipSubmitButton
                    }
                    FlowLayout(spacing: 6) {
                        quickClipPasteButton
                        quickClipImportButton
                    }
                }
            }

            if appState.isUploadingAudioFile {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.8)
                    Text(appState.uploadingFileProgressText ?? "正在上传并转写音频...")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(EchoTheme.indigoAccent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(EchoTheme.indigoAccent.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            } else if appState.hasActiveProcessingTasks {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                    Text("有录音或收藏正在后台转写处理，完成后将自动刷新结果")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(EchoTheme.tealAccent.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            if let preview = ShareTextExtractor.extract(from: quickClipInput) {
                HStack(spacing: 6) {
                    Text(preview.platform)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(EchoTheme.indigoAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(EchoTheme.indigoAccent.opacity(0.12))
                        .clipShape(Capsule())
                        .fixedSize(horizontal: true, vertical: false)

                    Text(preview.url)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if !preview.suggestedNote.isEmpty {
                        Text("· \(preview.suggestedNote)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(EchoTheme.indigoAccent.opacity(0.18), lineWidth: 1)
        )
    }

    private var quickClipTextField: some View {
        HStack(spacing: 6) {
            TextField("粘贴分享文案或视频链接，回车收录... (⌘N)", text: $quickClipInput)
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($focusedField, equals: .quickClip)
                .onSubmit { submitQuickClip() }

            if !quickClipInput.isEmpty {
                Button {
                    quickClipInput = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var quickClipSubmitButton: some View {
        if !quickClipInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button {
                submitQuickClip()
            } label: {
                if appState.isSubmittingClip {
                    ProgressView().controlSize(.small)
                } else {
                    Label("收录", systemImage: "paperplane.fill")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .frame(minHeight: 28)
            .tint(EchoTheme.indigoAccent)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(appState.isSubmittingClip)
        }
    }

    private var quickClipPasteButton: some View {
        Button {
            pasteAndSubmitQuickClip()
        } label: {
            Label("粘贴剪藏", systemImage: "doc.on.clipboard")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .frame(minHeight: 28)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(appState.isSubmittingClip)
        .help("读取剪贴板中的链接或分享文案并直接提交")
    }

    private var quickClipImportButton: some View {
        Button {
            Task { await appState.pickAndUploadAudioFiles() }
        } label: {
            if appState.isUploadingAudioFile {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text("上传中")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
            } else {
                Label("导入音频", systemImage: "tray.and.arrow.down")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .frame(minHeight: 28)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(appState.isUploadingAudioFile)
        .help("选择本地音频文件（或直接拖入窗口）自动转写")
    }

    private func sessionFilterPill(label: String?, title: String) -> some View {
        let isSelected = selectedSessionFilter == label
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                selectedSessionFilter = label
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: label == nil ? "tray.full" : "folder.fill")
                    .font(.system(size: 9))
                Text(title)
                    .font(.caption2.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isSelected ? EchoTheme.tealAccent : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(isSelected ? EchoTheme.tealAccent.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
            .clipShape(Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(isSelected ? EchoTheme.tealAccent.opacity(0.35) : Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func filterPill(_ filter: WorkbenchFilter) -> some View {
        let count = countForFilter(filter)
        let isSelected = activeFilter == filter
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                activeFilter = filter
            }
        } label: {
            HStack(spacing: 4) {
                Text(filter.rawValue)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(isSelected ? Color.white.opacity(0.24) : Color.primary.opacity(0.08))
                        .clipShape(Capsule())
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isSelected ? .white : .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? EchoTheme.indigoAccent : Color(nsColor: .controlBackgroundColor))
            .clipShape(Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(isSelected ? Color.clear : Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func countForFilter(_ filter: WorkbenchFilter) -> Int {
        switch filter {
        case .all: return allTasks.count
        case .audio: return allTasks.filter { $0.kind == "audio" }.count
        case .clip: return allTasks.filter { $0.kind == "clip" }.count
        case .highlight: return allTasks.filter { $0.isHighlight || $0.kind == "highlight" }.count
        }
    }

    @ViewBuilder
    private var timelineEmptyState: some View {
        if searchText.isEmpty {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 10) {
                            ZStack {
                                Circle()
                                    .fill(EchoTheme.indigoAccent.opacity(0.12))
                                    .frame(width: 40, height: 40)
                                Image(systemName: "waveform.circle.fill")
                                    .font(.system(size: 22))
                                    .foregroundStyle(EchoTheme.indigoAccent)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("欢迎使用录音豆 · 三步轻松上手")
                                    .font(.headline)
                                Text("今天还没有记录，按下面任意方式开始即可")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }

                        Divider()

                        onboardingStepRow(
                            badge: "①",
                            tint: EchoTheme.indigoAccent,
                            title: "硬件、文件夹或拖入音频直接录",
                            detail: "支持拖入音频文件、ESP32 / Plaud / 监听文件夹，或手机端录音回传"
                        )
                        onboardingStepRow(
                            badge: "②",
                            tint: .purple,
                            title: "顶部一贴就收视频/文章",
                            detail: "支持抖音、小红书、B 站、YouTube 分享文案与 Webhook 推送"
                        )
                        onboardingStepRow(
                            badge: "③",
                            tint: EchoTheme.tealAccent,
                            title: "右栏一键复盘导出",
                            detail: "自动提取待办事项，一键复制发飞书或同步到笔记与云盘"
                        )

                        Divider()

                        FlowLayout(spacing: 8) {
                            Button {
                                Task { await appState.pickAndUploadAudioFiles() }
                            } label: {
                                Label("导入本地音频", systemImage: "tray.and.arrow.down")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(EchoTheme.indigoAccent)
                            .controlSize(.small)
                            .fixedSize(horizontal: true, vertical: false)

                            Button {
                                appState.selectedTab = .hardware
                            } label: {
                                Label("接入硬件与监听目录", systemImage: "puzzlepiece.extension")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize(horizontal: true, vertical: false)

                            Button {
                                pasteAndSubmitQuickClip()
                            } label: {
                                Label("粘贴剪贴板链接", systemImage: "doc.on.clipboard")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize(horizontal: true, vertical: false)

                            Button {
                                appState.openSettingsPairing()
                            } label: {
                                Label("手机扫码配对", systemImage: "qrcode")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize(horizontal: true, vertical: false)

                            if activeFilter != .all && !allTasks.isEmpty {
                                Button("查看全部记录") {
                                    activeFilter = .all
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                    .padding(18)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(EchoTheme.indigoAccent.opacity(0.18), lineWidth: 1)
                    )
                }
                .padding(18)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                Spacer()
                ZStack {
                    Circle()
                        .fill(EchoTheme.indigoAccent.opacity(0.08))
                        .frame(width: 64, height: 64)
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(EchoTheme.indigoAccent)
                }
                Text("未找到匹配的录音或内容")
                    .font(.headline)
                Text("尝试更换搜索关键词或切换顶部分类筛选条件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func onboardingStepRow(badge: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Text(badge)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(tint.opacity(0.12))
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
            }
        }
    }

    // MARK: - Right Column: Rich Visual Work Canvas

    private var summaryCanvasPane: some View {
        VStack(spacing: 0) {
            // Canvas Subheader with Segmented Toggle
            HStack(spacing: 10) {
                Picker("工作画布", selection: Binding(
                    get: { canvasMode },
                    set: { newMode in
                        hasUserToggledMode = true
                        canvasMode = newMode
                    }
                )) {
                    ForEach(WorkbenchCanvasMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 230)

                if canvasMode == .dailyReview {
                    StatusPill(text: llmBadgeInfo.text, color: llmBadgeInfo.color, icon: llmBadgeInfo.icon)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Spacer(minLength: 4)

                if canvasMode == .dailyReview {
                    if !resolvedSummary.isEmpty {
                        Button {
                            copyFeishuReport()
                        } label: {
                            Label("复制发飞书", systemImage: "doc.on.doc.fill")
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(minHeight: 28)
                        .fixedSize(horizontal: true, vertical: false)
                        .tint(EchoTheme.indigoAccent)
                    }
                } else if let selected = effectiveSelectedTask {
                    Text(selected.displayLocalTime)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)

            Divider()

            if canvasMode == .singleRead {
                singleReadCanvas
            } else {
                dailyReviewCanvas
            }

            Divider()

            // Bottom Subtle Toolbar
            bottomCanvasToolbar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private var dailyReviewCanvas: some View {
        if resolvedSummary.isEmpty {
            summaryEmptyState
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !resolvedSummary.overview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !resolvedSummary.keyPoints.isEmpty {
                        overviewAndKeyPointsCard
                    }

                    if !resolvedSummary.todos.isEmpty {
                        actionItemsCard
                    }

                    if !resolvedSummary.videoCards.isEmpty {
                        videoKnowledgeSection
                    }

                    if !resolvedSummary.highlights.isEmpty {
                        highlightsCard
                    }

                    if !resolvedSummary.tags.isEmpty {
                        topicTagsCard
                    }
                }
                .padding(18)
            }
        }
    }

    private var overviewAndKeyPointsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "text.justify.left")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EchoTheme.indigoAccent)
                Text("概览与核心要点")
                    .font(.headline)
                Spacer()
            }

            let cleanOverview = SummaryMarkdownParser.stripInlineMarkdown(resolvedSummary.overview)
            if !cleanOverview.isEmpty {
                Text(cleanOverview)
                    .font(.system(size: 13.5))
                    .lineSpacing(5)
                    .foregroundStyle(.primary.opacity(0.92))
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(EchoTheme.indigoAccent.opacity(0.055))
                    )
            }

            if !resolvedSummary.keyPoints.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(resolvedSummary.keyPoints.enumerated()), id: \.offset) { idx, point in
                        let cleanPoint = SummaryMarkdownParser.stripInlineMarkdown(point)
                        if !cleanPoint.isEmpty {
                            HStack(alignment: .top, spacing: 10) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .foregroundStyle(EchoTheme.indigoAccent)
                                    .frame(width: 18, height: 18)
                                    .background(EchoTheme.indigoAccent.opacity(0.12))
                                    .clipShape(Circle())
                                    .padding(.top, 1)

                                Text(cleanPoint)
                                    .font(.system(size: 13.5))
                                    .lineSpacing(4)
                                    .foregroundStyle(.primary.opacity(0.92))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.075), lineWidth: 1)
        )
    }

    private var actionItemsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "checklist")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EchoTheme.tealAccent)
                Text("待办事项")
                    .font(.headline)
                Spacer()
                let doneCount = resolvedSummary.todos.enumerated().filter { idx, item in
                    isTodoChecked(index: idx, defaultDone: item.done)
                }.count
                Text("\(doneCount)/\(resolvedSummary.todos.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(resolvedSummary.todos.enumerated()), id: \.offset) { idx, item in
                    let checked = isTodoChecked(index: idx, defaultDone: item.done)
                    let cleanText = SummaryMarkdownParser.stripInlineMarkdown(item.text)
                    if !cleanText.isEmpty {
                        Button {
                            let key = todoOverrideKey(index: idx)
                            withAnimation(.easeInOut(duration: 0.14)) {
                                todoToggleOverrides[key] = !checked
                            }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 15))
                                    .foregroundStyle(checked ? EchoTheme.tealAccent : .secondary)
                                    .padding(.top, 1)

                                Text(cleanText)
                                    .font(.system(size: 13.5))
                                    .strikethrough(checked, color: .secondary)
                                    .foregroundStyle(checked ? .secondary : .primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(checked ? 0.02 : 0.035))
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.075), lineWidth: 1)
        )
    }

    private var videoKnowledgeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "play.square.stack.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.purple)
                Text("视频知识卡片")
                    .font(.headline)
                Spacer()
                Text("\(resolvedSummary.videoCards.count) 个")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 10) {
                ForEach(Array(resolvedSummary.videoCards.enumerated()), id: \.offset) { _, card in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 8) {
                            let plat = card.platform.isEmpty ? "视频" : ASREngineCatalog.platformDisplayName(card.platform)
                            Text(plat)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.purple)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Color.purple.opacity(0.11))
                                .clipShape(Capsule())

                            if !card.author.isEmpty {
                                Text(card.author)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if !card.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button {
                                    appState.openURL(card.url)
                                } label: {
                                    HStack(spacing: 3) {
                                        Text("查看原视频")
                                        Image(systemName: "arrow.up.right")
                                    }
                                    .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.link)
                            }
                        }

                        if !card.title.isEmpty {
                            Text(SummaryMarkdownParser.stripInlineMarkdown(card.title))
                                .font(.system(size: 13.5, weight: .semibold))
                                .textSelection(.enabled)
                        }

                        let cleanTakeaway = SummaryMarkdownParser.stripInlineMarkdown(card.takeaway)
                        if !cleanTakeaway.isEmpty {
                            Text(cleanTakeaway)
                                .font(.system(size: 13))
                                .lineSpacing(4)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.03))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.purple.opacity(0.16), lineWidth: 1)
                    )
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.075), lineWidth: 1)
        )
    }

    private var highlightsCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "star.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EchoTheme.amberHighlight)
                Text("高光灵感")
                    .font(.headline)
                Spacer()
            }

            VStack(spacing: 9) {
                ForEach(Array(resolvedSummary.highlights.enumerated()), id: \.offset) { _, hl in
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(EchoTheme.amberHighlight)
                            .frame(width: 3)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                if !hl.time.isEmpty {
                                    Text(hl.time)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(EchoTheme.amberHighlight)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(EchoTheme.amberHighlight.opacity(0.14))
                                        .clipShape(Capsule())
                                }
                                if !hl.note.isEmpty {
                                    Text(SummaryMarkdownParser.stripInlineMarkdown(hl.note))
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                }
                            }
                            let cleanTranscript = SummaryMarkdownParser.stripInlineMarkdown(hl.transcript)
                            if !cleanTranscript.isEmpty {
                                Text(cleanTranscript)
                                    .font(.system(size: 13))
                                    .lineSpacing(3.5)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(EchoTheme.amberHighlight.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(EchoTheme.amberHighlight.opacity(0.22), lineWidth: 1)
        )
    }

    private var topicTagsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "tag.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("主题标签")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            FlowLayout(spacing: 7) {
                ForEach(resolvedSummary.tags, id: \.self) { rawTag in
                    let cleanTag = rawTag.hasPrefix("#") ? rawTag : "#\(rawTag)"
                    Text(cleanTag)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(EchoTheme.indigoAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(EchoTheme.indigoAccent.opacity(0.10))
                        .clipShape(Capsule(style: .continuous))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(EchoTheme.indigoAccent.opacity(0.20), lineWidth: 1)
                        )
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.075), lineWidth: 1)
        )
    }

    private var summaryEmptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                Circle()
                    .fill(EchoTheme.indigoAccent.opacity(0.10))
                    .frame(width: 68, height: 68)
                Image(systemName: "sparkles")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(EchoTheme.indigoAccent)
            }
            Text("尚未整理今日内容")
                .font(.headline)
            Text("点击「立即总结」，自动将今日录音与收藏内容提炼为要点、待办与重点笔记。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)

            Button {
                Task { await appState.summarizeToday() }
            } label: {
                if appState.isSummarizing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在整理...")
                    }
                } else {
                    Label("立即总结今日内容", systemImage: "sparkles")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(EchoTheme.indigoAccent)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(appState.isSummarizing)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bottomCanvasToolbar: some View {
        let obsidianTarget = appState.daily?.obsidianDailyPath ?? appState.health?.obsidianDir ?? appState.config.obsidianVaultDir
        let notebookDir = appState.daily?.notebooklmDailyPath ?? appState.health?.notebooklmDir ?? appState.config.notebooklmDir

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                feishuCopyToolbarButton
                fullMarkdownCopyToolbarButton
                Spacer(minLength: 4)
                openNotesToolbarButton(obsidianTarget: obsidianTarget)
                exportNotebookLMToolbarButton(notebookDir: notebookDir)
            }

            FlowLayout(spacing: 8) {
                feishuCopyToolbarButton
                fullMarkdownCopyToolbarButton
                openNotesToolbarButton(obsidianTarget: obsidianTarget)
                exportNotebookLMToolbarButton(notebookDir: notebookDir)
            }
        }
    }

    private var feishuCopyToolbarButton: some View {
        Button {
            copyFeishuReport()
        } label: {
            Label("发飞书", systemImage: "text.badge.checkmark")
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .frame(minHeight: 32)
        .tint(EchoTheme.indigoAccent)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(resolvedSummary.isEmpty)
    }

    private var fullMarkdownCopyToolbarButton: some View {
        Button {
            let md = rawMarkdownForCopy
            if !md.isEmpty {
                appState.copyToClipboard(md, label: "全文笔记")
            }
        } label: {
            Label("复制全文", systemImage: "doc.on.doc")
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .frame(minHeight: 32)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(rawMarkdownForCopy.isEmpty)
    }

    private func openNotesToolbarButton(obsidianTarget: String) -> some View {
        Button {
            appState.openInFinder(obsidianTarget)
        } label: {
            Label("打开笔记", systemImage: "book.closed")
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .frame(minHeight: 32)
        .fixedSize(horizontal: true, vertical: false)
        .help("在访达中打开今日笔记文件")
    }

    private func exportNotebookLMToolbarButton(notebookDir: String) -> some View {
        Button {
            Task {
                await appState.exportNotebookLM(days: 7)
                let target = appState.lastExportInfo?.exportDir ?? notebookDir
                appState.openInFinder(target)
            }
        } label: {
            if appState.isExportingNotebookLM {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.small)
                    Text("导出中...")
                        .lineLimit(1)
                }
            } else {
                Label("导出学习包", systemImage: "square.and.arrow.up")
                    .lineLimit(1)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .frame(minHeight: 32)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(appState.isExportingNotebookLM)
        .help("一键导出近 7 天学习包并在访达中打开")
    }

    // MARK: - Single-Item Deep Read Canvas

    @ViewBuilder
    private var singleReadCanvas: some View {
        if let task = effectiveSelectedTask {
            let cleanText = SummaryMarkdownParser.stripInlineMarkdown(task.transcript ?? "")
            let paragraphs = SummaryMarkdownParser.paragraphizeTranscript(cleanText)
            let actionSentences = SummaryMarkdownParser.extractActionSentences(
                from: [task.highlightNote ?? "", cleanText].filter { !$0.isEmpty }.joined(separator: "\n")
            )
            let isRetranscribing = appState.retranscribingIds.contains(task.id)
            let isClip = task.kind == "clip"

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Header Metadata & Quick Actions
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Text(task.displayLocalTime)
                                .font(.system(size: 12, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(EchoTheme.indigoAccent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(EchoTheme.indigoAccent.opacity(0.11))
                                .clipShape(Capsule())
                                .fixedSize(horizontal: true, vertical: false)

                            Text(isClip ? task.displayPlatform : (task.kind == "highlight" ? "高光" : "录音"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isClip ? .purple : EchoTheme.tealAccent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background((isClip ? Color.purple : EchoTheme.tealAccent).opacity(0.11))
                                .clipShape(Capsule())
                                .fixedSize(horizontal: true, vertical: false)

                            if let dur = task.durationSec, dur > 0 {
                                Text(EchoTheme.formatCompactDuration(dur))
                                    .font(.system(size: 11, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.primary.opacity(0.05))
                                    .clipShape(Capsule())
                                    .fixedSize(horizontal: true, vertical: false)
                            }

                            if let sessionLabel = task.displaySessionLabel {
                                Label(sessionLabel, systemImage: "folder.fill")
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(EchoTheme.indigoAccent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(EchoTheme.indigoAccent.opacity(0.09))
                                    .clipShape(Capsule())
                            }

                            if let badge = task.sourceBadge {
                                let tint = EchoTheme.sourceColor(for: badge.tone)
                                Label(badge.label, systemImage: badge.icon)
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(tint)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(tint.opacity(0.11))
                                    .clipShape(Capsule())
                            }

                            Spacer(minLength: 4)
                        }

                        Text(SummaryMarkdownParser.stripInlineMarkdown(task.title))
                            .font(.system(size: 16, weight: .bold))
                            .textSelection(.enabled)

                        // Quick Actions Row
                        HStack(spacing: 8) {
                            if !cleanText.isEmpty {
                                Button {
                                    appState.copyToClipboard(cleanText, label: "全文笔记")
                                } label: {
                                    Label("复制全文笔记", systemImage: "doc.on.doc")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            if isClip {
                                Button {
                                    Task { await appState.retranscribeSegment(task.id, engine: nil) }
                                } label: {
                                    if isRetranscribing {
                                        HStack(spacing: 5) {
                                            ProgressView().controlSize(.small)
                                            Text("处理中...")
                                        }
                                    } else {
                                        Label("重试", systemImage: "arrow.triangle.2.circlepath")
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isRetranscribing)
                            } else if task.kind == "audio" || task.hasAudio {
                                Menu {
                                    Button("自动选择最佳引擎（推荐）") {
                                        Task { await appState.retranscribeSegment(task.id, engine: nil) }
                                    }
                                    Divider()
                                    Button("SenseVoiceSmall（极速高精度）") {
                                        Task { await appState.retranscribeSegment(task.id, engine: "sensevoice") }
                                    }
                                    Button("MLX Large-v3-Turbo（Apple 芯片）") {
                                        Task { await appState.retranscribeSegment(task.id, engine: "mlx-whisper") }
                                    }
                                    Button("Whisper Metal（本地通用）") {
                                        Task { await appState.retranscribeSegment(task.id, engine: "whisper-cli") }
                                    }
                                } label: {
                                    if isRetranscribing {
                                        HStack(spacing: 5) {
                                            ProgressView().controlSize(.small)
                                            Text("转写中...")
                                        }
                                    } else {
                                        Label("重新转写", systemImage: "arrow.triangle.2.circlepath")
                                    }
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()
                                .disabled(isRetranscribing)
                            }

                            if let urlStr = task.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !urlStr.isEmpty {
                                Button {
                                    appState.openURL(urlStr)
                                } label: {
                                    Label("打开原链接", systemImage: "arrow.up.right.square")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            Spacer()
                        }
                    }
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.075), lineWidth: 1)
                    )

                    // Large Inline Audio Player
                    if task.hasAudio {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label("原声回放", systemImage: "headphones")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(EchoTheme.indigoAccent)
                                Spacer()
                                if let saved = task.savedSilenceSec, saved >= 1 {
                                    Text("省电跳过 \(EchoTheme.formatCompactDuration(saved))")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(EchoTheme.tealAccent)
                                }
                            }
                            InlineAudioPlayerBar(
                                task: task,
                                audioPlayer: audioPlayer,
                                onTogglePlay: { appState.toggleAudioPlayback(for: task) },
                                onSeek: { time in audioPlayer.seek(segmentId: task.id, to: time) }
                            )
                        }
                        .padding(14)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.075), lineWidth: 1)
                        )
                    }

                    // Source URL & Author Card for Clips
                    if isClip,
                       let urlStr = task.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !urlStr.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Label("来源信息", systemImage: "link")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.purple)
                                if let author = task.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
                                    Text("作者：\(author)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            Button {
                                appState.openURL(urlStr)
                            } label: {
                                Text(urlStr)
                                    .font(.caption.monospaced())
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            .buttonStyle(.link)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.purple.opacity(0.18), lineWidth: 1)
                        )
                    }

                    // Highlight Note Callout
                    if let note = task.highlightNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "star.fill")
                                .foregroundStyle(EchoTheme.amberHighlight)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("高光备注")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(EchoTheme.amberHighlight)
                                Text(SummaryMarkdownParser.stripInlineMarkdown(note))
                                    .font(.system(size: 13.5, weight: .medium))
                                    .textSelection(.enabled)
                            }
                            Spacer()
                        }
                        .padding(14)
                        .background(EchoTheme.amberHighlight.opacity(0.09))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(EchoTheme.amberHighlight.opacity(0.25), lineWidth: 1)
                        )
                    }

                    // Clean Error Display
                    if let err = task.cleanedError {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .padding(.top, 2)
                            Text(err)
                                .font(.callout)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                            Spacer()
                            Button("重试") {
                                Task { await appState.retranscribeSegment(task.id, engine: nil) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isRetranscribing)
                        }
                        .padding(12)
                        .background(Color.red.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    // Full Paragraphized Transcript
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label("完整正文", systemImage: "doc.text")
                                .font(.headline)
                            Spacer()
                            if !cleanText.isEmpty {
                                Text("\(cleanText.count) 字")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if paragraphs.isEmpty {
                            Text(task.kind == "highlight" ? "此条为时间点高光标记，暂无关联语音文本。" : "当前片段暂无可展示的转录文本。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                        } else {
                            VStack(alignment: .leading, spacing: 11) {
                                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, para in
                                    Text(para)
                                        .font(.system(size: 14.5))
                                        .lineSpacing(6.5)
                                        .foregroundStyle(.primary.opacity(0.93))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.075), lineWidth: 1)
                    )

                    // Extracted Action Sentences
                    if !actionSentences.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("提取的待办与行动", systemImage: "checklist")
                                    .font(.headline)
                                    .foregroundStyle(EchoTheme.tealAccent)
                                Spacer()
                                Button {
                                    let joined = actionSentences.map { "- [ ] \($0)" }.joined(separator: "\n")
                                    appState.copyToClipboard(joined, label: "行动句清单")
                                } label: {
                                    Label("全部复制", systemImage: "doc.on.doc")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }

                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(actionSentences.enumerated()), id: \.offset) { _, sentence in
                                    HStack(alignment: .top, spacing: 9) {
                                        Image(systemName: "arrow.turn.down.right")
                                            .font(.caption)
                                            .foregroundStyle(EchoTheme.tealAccent)
                                            .padding(.top, 3)
                                        Text(sentence)
                                            .font(.system(size: 13.5))
                                            .lineSpacing(4)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Button {
                                            appState.copyToClipboard(sentence, label: "行动句")
                                        } label: {
                                            Image(systemName: "doc.on.doc")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .help("复制该句")
                                    }
                                    .padding(10)
                                    .background(EchoTheme.tealAccent.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                }
                            }
                        }
                        .padding(16)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(EchoTheme.tealAccent.opacity(0.22), lineWidth: 1)
                        )
                    }
                }
                .padding(18)
            }
        } else {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 36))
                    .foregroundStyle(.tertiary)
                Text("选择左侧任意记录开始精读")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text("点击左侧时间线中的录音或收藏卡片，即可在此查看完整正文、原声回放与待办提取。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Helpers

    private func submitQuickClip() {
        let raw = quickClipInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        Task {
            let ok = await appState.submitClip(url: raw, note: "")
            if ok {
                quickClipInput = ""
            }
        }
    }

    private func pasteAndSubmitQuickClip() {
        guard let pasted = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !pasted.isEmpty else {
            appState.showBanner("剪贴板为空，请先复制链接或分享文案", isError: true)
            return
        }
        quickClipInput = pasted
        Task {
            let ok = await appState.submitClip(url: pasted, note: "")
            if ok {
                quickClipInput = ""
            }
        }
    }

    private func copyFeishuReport() {
        guard !resolvedSummary.isEmpty else { return }
        let report = SummaryMarkdownParser.buildFeishuReport(
            from: resolvedSummary,
            date: appState.selectedDate,
            stats: stats
        )
        appState.copyToClipboard(report, label: "飞书汇报内容")
    }

    private func applyAutoCanvasModeIfNeeded() {
        guard !hasUserToggledMode else { return }
        if allTasks.count == 1 && resolvedSummary.isEmpty {
            canvasMode = .singleRead
            if appState.selectedTaskId == nil {
                appState.selectedTaskId = allTasks.first?.id
            }
        } else {
            canvasMode = .dailyReview
        }
    }

    private func todoOverrideKey(index: Int) -> String {
        "\(appState.selectedDate)#\(index)"
    }

    private func isTodoChecked(index: Int, defaultDone: Bool) -> Bool {
        todoToggleOverrides[todoOverrideKey(index: index)] ?? defaultDone
    }

    private func syncDatePickerFromAppState() {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        if let d = f.date(from: appState.selectedDate) {
            selectedDateObj = d
        }
    }
}
