import SwiftUI

enum WorkbenchFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case audio = "语音"
    case clip = "视频"
    case highlight = "高光"

    var id: String { rawValue }
}

struct WorkbenchView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var audioPlayer: AudioPlayerManager

    @State private var selectedDateObj: Date = Date()
    @State private var searchText: String = ""
    @State private var activeFilter: WorkbenchFilter = .all
    @State private var todoToggleOverrides: [String: Bool] = [:]

    init(appState: AppState) {
        self.appState = appState
        self.audioPlayer = appState.audioPlayer
    }

    // MARK: - Derived Data

    private var allTasks: [TaskItem] {
        appState.workbenchTasks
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
            guard !query.isEmpty else { return true }

            let haystack = [
                task.title,
                task.transcript ?? "",
                task.highlightNote ?? "",
                task.author ?? "",
                task.displayPlatform,
                task.sourceURL ?? ""
            ]
            .joined(separator: " ")
            .lowercased()
            return haystack.contains(query)
        }
    }

    private var activeASRBadge: (label: String, ready: Bool) {
        let rawEngine = appState.health?.asrEngine ?? appState.config.asrEngine
        let ready = appState.health?.asrReady ?? false
        return (ASREngineCatalog.headerBadgeName(rawEngine), ready)
    }

    private var llmBadgeInfo: (text: String, color: Color, icon: String) {
        if let info = appState.lastSummarizeInfo, info.date == appState.selectedDate {
            let backend = (info.llmBackend ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = backend.lowercased()
            if !info.usedLLM || normalized.contains("offline") {
                return ("离线结构化", .orange, "doc.plaintext")
            }
            if normalized == "dsh" {
                return ("DeepSeek · dsh", EchoTheme.indigoAccent, "sparkles")
            }
            if normalized == "openai_compat" || normalized == "deepseek" || normalized == "deepseek_api" || normalized == "api" {
                return ("DeepSeek API", EchoTheme.tealAccent, "sparkles")
            }
            if !backend.isEmpty {
                return ("AI · \(backend)", EchoTheme.indigoAccent, "sparkles")
            }
        }
        switch appState.config.llmProvider {
        case "dsh": return ("DeepSeek · dsh", EchoTheme.indigoAccent, "sparkles")
        case "openai_compat": return ("DeepSeek API", EchoTheme.tealAccent, "sparkles")
        case "offline": return ("离线结构化", .orange, "doc.plaintext")
        default: return ("AI · 自动路由", EchoTheme.indigoAccent, "sparkles")
        }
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

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            minimalistHeaderBar
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
                .background(.bar)

            if let fallbackErr = llmFallbackError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("已触发引擎降级（当前：\(llmBadgeInfo.text)）：\(fallbackErr)")
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.10))
            }

            Divider()

            HSplitView {
                timelinePane
                    .frame(minWidth: 420, idealWidth: 490, maxWidth: .infinity, maxHeight: .infinity)

                summaryCanvasPane
                    .frame(minWidth: 420, idealWidth: 530, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            syncDatePickerFromAppState()
        }
        .onChange(of: appState.selectedDate) { _, _ in
            syncDatePickerFromAppState()
        }
    }

    // MARK: - Top Minimalist Header Bar

    private var minimalistHeaderBar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 9) {
                    PulsingStatusDot(isOnline: appState.processManager.runState.isRunning)

                    Text(EchoTheme.friendlyDateTitle(appState.selectedDate))
                        .font(.system(size: 18, weight: .bold, design: .rounded))

                    // Active High-Accuracy ASR Badge
                    HStack(spacing: 5) {
                        Image(systemName: "waveform.and.mic")
                            .font(.caption2.weight(.semibold))
                        Text(activeASRBadge.label)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(activeASRBadge.ready ? EchoTheme.tealAccent : .orange)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background((activeASRBadge.ready ? EchoTheme.tealAccent : Color.orange).opacity(0.12))
                    .clipShape(Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder((activeASRBadge.ready ? EchoTheme.tealAccent : Color.orange).opacity(0.25), lineWidth: 0.75)
                    )
                }

                // Today's stats pills
                HStack(spacing: 8) {
                    statMicroPill(
                        icon: "mic.fill",
                        text: "语音 \(stats.audioChunks) 条 · \(EchoTheme.formatSeconds(stats.speechSec))",
                        tint: EchoTheme.indigoAccent
                    )
                    statMicroPill(
                        icon: "bolt.fill",
                        text: "省静音 \(EchoTheme.formatSeconds(stats.savedSilenceSec))",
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

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if appState.selectedDate != EchoTheme.todayString() {
                    Button("回到今天") {
                        appState.selectedDate = EchoTheme.todayString()
                        Task { await appState.refreshAll() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                DatePicker(
                    "日期",
                    selection: $selectedDateObj,
                    displayedComponents: [.date]
                )
                .labelsHidden()
                .datePickerStyle(.compact)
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
                .disabled(appState.isLoadingRefresh)
                .help("刷新今日时间线与总结")

                Button {
                    Task { await appState.syncGDriveNow() }
                } label: {
                    if appState.isSyncingGDrive {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("同步中")
                        }
                    } else {
                        Label("同步云盘", systemImage: "icloud.and.arrow.up")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(appState.isSyncingGDrive)

                Button {
                    Task { await appState.summarizeToday() }
                } label: {
                    if appState.isSummarizing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("提炼中...")
                        }
                    } else {
                        Label("立即总结", systemImage: "sparkles")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(EchoTheme.indigoAccent)
                .disabled(appState.isSummarizing)
            }
        }
    }

    private func statMicroPill(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.045))
        .clipShape(Capsule(style: .continuous))
    }

    // MARK: - Left Column: Structured Timeline Card Stream

    private var timelinePane: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                // Search Bar
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("搜索转录正文、视频标题、高光备注...", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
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
                    ForEach(WorkbenchFilter.allCases) { filter in
                        filterPill(filter)
                    }
                    Spacer()
                    Text("\(filteredTasks.count) 条记录")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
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
                            SegmentCardView(
                                task: task,
                                audioPlayer: audioPlayer,
                                isRetranscribing: appState.retranscribingIds.contains(task.id),
                                isDeleting: appState.deletingIds.contains(task.id),
                                showDoneStatusPill: false,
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
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(isSelected ? Color.white.opacity(0.24) : Color.primary.opacity(0.08))
                        .clipShape(Capsule())
                }
            }
            .foregroundStyle(isSelected ? .white : .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? EchoTheme.indigoAccent : Color(nsColor: .controlBackgroundColor))
            .clipShape(Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(isSelected ? Color.clear : Color.primary.opacity(0.08), lineWidth: 0.75)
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

    private var timelineEmptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            ZStack {
                Circle()
                    .fill(EchoTheme.indigoAccent.opacity(0.08))
                    .frame(width: 64, height: 64)
                Image(systemName: searchText.isEmpty ? "waveform" : "magnifyingglass")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(EchoTheme.indigoAccent)
            }
            Text(searchText.isEmpty ? "今日时间线尚无记录" : "未找到匹配的录音或视频")
                .font(.headline)
            Text(searchText.isEmpty
                 ? "使用 iPhone 录音豆录制语音片段，或前往「实时任务流」投递视频链接，将实时呈现在这里。"
                 : "尝试更换搜索关键词或切换顶部分类筛选条件。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Right Column: Rich Visual Daily Summary Canvas

    private var summaryCanvasPane: some View {
        VStack(spacing: 0) {
            // Canvas Subheader
            HStack(spacing: 10) {
                Label("每日知识画布", systemImage: "sparkles")
                    .font(.system(size: 15, weight: .semibold))
                StatusPill(text: llmBadgeInfo.text, color: llmBadgeInfo.color, icon: llmBadgeInfo.icon)
                Spacer()
                if !resolvedSummary.isEmpty {
                    Text("\(resolvedSummary.keyPoints.count) 要点 · \(resolvedSummary.todos.count) 待办")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            Divider()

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

            Divider()

            // Bottom Subtle Toolbar
            bottomCanvasToolbar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
        }
        .background(Color(nsColor: .windowBackgroundColor))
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
                            .strokeBorder(Color.purple.opacity(0.14), lineWidth: 0.75)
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
                                .strokeBorder(EchoTheme.indigoAccent.opacity(0.20), lineWidth: 0.75)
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
            Text("尚未生成今日知识画布")
                .font(.headline)
            Text("点击右上角或下方「立即总结」，自动将今日语音碎片与视频笔记提炼为要点、待办与高光卡片。")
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
                        Text("总结生成中...")
                    }
                } else {
                    Label("立即生成今日知识总结", systemImage: "sparkles")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(EchoTheme.indigoAccent)
            .disabled(appState.isSummarizing)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bottomCanvasToolbar: some View {
        HStack(spacing: 10) {
            Button {
                let md = rawMarkdownForCopy
                if !md.isEmpty {
                    appState.copyToClipboard(md, label: "每日知识总结 Markdown")
                }
            } label: {
                Label("复制 Markdown", systemImage: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(rawMarkdownForCopy.isEmpty)

            Spacer()

            let obsidianTarget = appState.daily?.obsidianDailyPath ?? appState.health?.obsidianDir ?? appState.config.obsidianVaultDir
            Button {
                appState.openInFinder(obsidianTarget)
            } label: {
                Label("Obsidian 日记", systemImage: "book.closed")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(obsidianTarget)

            let notebookDir = appState.daily?.notebooklmDailyPath ?? appState.health?.notebooklmDir ?? appState.config.notebooklmDir
            Button {
                appState.openInFinder(notebookDir)
            } label: {
                Label("NotebookLM 目录", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(notebookDir)
        }
    }

    // MARK: - Helpers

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
