import AppKit
import SwiftUI

enum WorkbenchFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case audio = "录音"
    case clip = "视频"
    case highlight = "重点"

    var id: String { rawValue }
}

enum WorkbenchCanvasMode: String, CaseIterable, Identifiable {
    case dailyReview = "今日总结"
    case sessionRead = "场次详情"
    case singleRead = "单条详情"

    var id: String { rawValue }
}

private enum WorkbenchActiveSheet: String, Identifiable {
    case clip
    case askEchoes
    case glossary

    var id: String { rawValue }
}

struct WorkbenchView: View {
    @ObservedObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText: String = ""
    @State private var activeFilter: WorkbenchFilter = .all
    @State private var selectedSessionFilter: String? = nil
    @State private var canvasMode: WorkbenchCanvasMode = .dailyReview
    @Namespace private var filterPillNamespace
    @Namespace private var canvasModeNamespace
    @State private var hasUserToggledMode: Bool = false
    @State private var collapseSessions: Bool = true
    @State private var selectedSessionId: String? = nil
    @State private var sessionSubTab: SessionCanvasSubTab = .outline
    @State private var sessionFocusTaskId: String? = nil
    @State private var searchScopeAllHistory: Bool = false
    @State private var searchDebounceTask: Task<Void, Never>? = nil
    @State private var askScopedSessionId: String? = nil
    @State private var askScopedSessionTitle: String? = nil

    @State private var activeSheet: WorkbenchActiveSheet? = nil
    @State private var askSheetInitialQuestion: String? = nil
    @State private var showDateCalendarPopover: Bool = false
    @State private var pendingJumpTaskId: String? = nil
    @State private var pendingJumpIsSession: Bool = false
    @State private var clipSheetInput: String = ""
    @State private var clipSheetNote: String = ""
    @State private var keyMonitor: Any?

    @FocusState private var isOmniboxFocused: Bool

    init(appState: AppState) {
        self.appState = appState
    }

    // MARK: - Derived Data

    private var allTasks: [TaskItem] {
        appState.workbenchTasks.filter { task in
            if task.kind == "highlight" {
                let note = (task.highlightNote ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let text = (task.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if note.isEmpty && text.isEmpty {
                    return false
                }
            }
            return true
        }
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

    private var activeSearchQuery: String {
        guard ShareTextExtractor.extract(from: searchText) == nil else { return "" }
        return searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var baseFilteredTasks: [TaskItem] {
        allTasks.filter { task in
            let matchesFilter: Bool = {
                switch activeFilter {
                case .all: return true
                case .audio: return task.kind == "audio"
                case .clip: return task.kind == "clip"
                case .highlight: return appState.isTaskHighlighted(task)
                }
            }()
            guard matchesFilter else { return false }
            if let sessionFilter = selectedSessionFilter {
                guard task.displaySessionLabel == sessionFilter else { return false }
            }
            return true
        }
    }

    private var allTimelineEntries: [TimelineEntry] {
        SessionGrouper.buildEntries(
            from: baseFilteredTasks,
            recordsById: appState.sessionsById,
            gapMinutes: appState.config.sessionGapMinutes ?? 15,
            collapsed: collapseSessions
        )
    }

    private var allSessionGroups: [SessionGroup] {
        allTimelineEntries.compactMap { entry in
            if case .session(let g) = entry { return g }
            return nil
        }
    }

    private var activeSessionGroup: SessionGroup? {
        if let sid = selectedSessionId,
           let matched = allSessionGroups.first(where: { $0.id == sid }) {
            return matched
        }
        if let tid = appState.selectedTaskId,
           let matched = allSessionGroups.first(where: { g in g.tasks.contains { $0.id == tid } }) {
            return matched
        }
        return allSessionGroups.first
    }

    private var matchesBySessionId: [String: [GroupedSearchMatch]] {
        guard !activeSearchQuery.isEmpty else { return [:] }
        if let resp = appState.groupedSearchResponse,
           resp.query.caseInsensitiveCompare(activeSearchQuery) == .orderedSame,
           resp.scope == (searchScopeAllHistory ? "all" : "day") {
            var map: [String: [GroupedSearchMatch]] = [:]
            for g in resp.groups {
                map[g.sessionId] = g.matches
            }
            return map
        }
        // Instant local fallback while backend search debounces
        let q = activeSearchQuery.lowercased()
        var map: [String: [GroupedSearchMatch]] = [:]
        for g in allSessionGroups {
            let n = max(1, g.tasks.count)
            var hits: [GroupedSearchMatch] = []
            for (idx, t) in g.tasks.enumerated() {
                let text = t.effectiveTranscript(preferPolished: appState.preferPolishedTranscript)
                let raw = t.transcript ?? ""
                let hay = text.lowercased().contains(q) ? text : (raw.lowercased().contains(q) ? raw : "")
                if !hay.isEmpty {
                    let ratio = n > 1 ? Double(idx) / Double(n - 1) : 0
                    hits.append(
                        GroupedSearchMatch(
                            taskId: t.id,
                            localHhmm: t.displayLocalTime,
                            dateStr: appState.selectedDate,
                            snippet: String(hay.replacingOccurrences(of: "\n", with: " ").prefix(90)),
                            matchedTerm: activeSearchQuery,
                            viaAlias: nil,
                            sourceField: "local",
                            isBoundary: false,
                            seq: t.seq,
                            positionRatio: ratio
                        )
                    )
                }
            }
            if !hits.isEmpty { map[g.id] = hits }
        }
        return map
    }

    private var visibleTimelineEntries: [TimelineEntry] {
        let q = activeSearchQuery.lowercased()
        guard !q.isEmpty else { return allTimelineEntries }
        let matchMap = matchesBySessionId
        return allTimelineEntries.filter { entry in
            switch entry {
            case .session(let g):
                if !(matchMap[g.id]?.isEmpty ?? true) { return true }
                return g.displayTitle.lowercased().contains(q) || g.displaySummary.lowercased().contains(q)
            case .single(let task):
                if !(matchMap["single_\(task.id)"]?.isEmpty ?? true) { return true }
                let hay = [
                    task.title,
                    task.transcript ?? "",
                    task.polishedTranscript ?? "",
                    task.highlightNote ?? "",
                    task.author ?? "",
                    task.displayPlatform,
                    task.displaySessionLabel ?? "",
                    task.displayDeviceType ?? ""
                ].joined(separator: " ").lowercased()
                return hay.contains(q)
            }
        }
    }

    private var timelineCountLabel: String {
        if !collapseSessions {
            return "\(filteredTasks.count) 条"
        }
        let entries = visibleTimelineEntries
        let sCount = entries.filter { if case .session = $0 { return true }; return false }.count
        let singleCount = entries.count - sCount
        if sCount > 0 && singleCount > 0 {
            return "\(sCount) 场 · \(singleCount) 条"
        } else if sCount > 0 {
            return "\(sCount) 场 · \(filteredTasks.count) 片"
        }
        return "\(singleCount) 条"
    }

    private var filteredTasks: [TaskItem] {
        let query = activeSearchQuery.lowercased()
        guard !query.isEmpty else { return baseFilteredTasks }
        let matchTaskIds = Set(matchesBySessionId.values.flatMap { $0.map(\.taskId) })
        return baseFilteredTasks.filter { task in
            if matchTaskIds.contains(task.id) { return true }
            let haystack = [
                task.title,
                task.transcript ?? "",
                task.polishedTranscript ?? "",
                task.highlightNote ?? "",
                task.author ?? "",
                task.displayPlatform,
                task.displaySessionLabel ?? "",
                task.displayDeviceType ?? ""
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

    private var resolvedSummary: SummaryStructured {
        let raw: SummaryStructured
        if let structured = appState.daily?.summaryStructured, !structured.isEmpty {
            raw = structured
        } else if let info = appState.lastSummarizeInfo,
                  info.date == appState.selectedDate,
                  let structured = info.summaryStructured,
                  !structured.isEmpty {
            raw = structured
        } else {
            let rawMD = appState.daily?.summaryMarkdown ?? ""
            raw = rawMD.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? SummaryStructured()
                : SummaryMarkdownParser.parse(rawMD)
        }
        return SummaryMarkdownParser.sanitize(raw)
    }

    private var rawMarkdownForCopy: String {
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
            VStack(spacing: 10) {
                topHeaderBar
                AIOmniboxBar(
                    appState: appState,
                    clipboardMonitor: appState.clipboardMonitor,
                    queryText: $searchText,
                    isFocused: $isOmniboxFocused,
                    onOpenClipSheet: {
                        clipSheetInput = ""
                        clipSheetNote = ""
                        activeSheet = .clip
                    },
                    onSubmitURL: { rawURL in
                        Task {
                            let ok = await appState.submitClip(url: rawURL, note: "")
                            if ok {
                                searchText = ""
                            }
                        }
                    },
                    onAskAI: { q in
                        askSheetInitialQuestion = q.isEmpty ? nil : q
                        activeSheet = .askEchoes
                    }
                )
            }
            .padding(.horizontal, 22)
            .padding(.top, 14)
            .padding(.bottom, 12)
            .background(DesignTokens.Colors.windowBackground)

            if shouldShowModelInitBanner, let modelStatus = appState.modelStatus {
                firstRunModelInitBanner(modelStatus)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 12)
                    .background(DesignTokens.Colors.windowBackground)
            }

            Rectangle()
                .fill(DesignTokens.Colors.hairlineBorder)
                .frame(height: 1)

            HSplitView {
                timelinePane
                    .frame(minWidth: 350, idealWidth: 445, maxWidth: .infinity, maxHeight: .infinity)

                summaryCanvasPane
                    .frame(minWidth: 350, idealWidth: 475, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(DesignTokens.Colors.windowBackground)
        .background(
            ZStack {
                Button("") {
                    isOmniboxFocused = true
                }
                .keyboardShortcut("k", modifiers: .command)
                .labelsHidden()
                .frame(width: 0, height: 0)
                .opacity(0.001)
                .accessibilityHidden(true)

                Button("") {
                    askSheetInitialQuestion = nil
                    if canvasMode == .sessionRead, let g = activeSessionGroup {
                        askScopedSessionId = g.id
                        askScopedSessionTitle = g.displayTitle
                    } else {
                        askScopedSessionId = nil
                        askScopedSessionTitle = nil
                    }
                    activeSheet = .askEchoes
                }
                .keyboardShortcut("j", modifiers: .command)
                .labelsHidden()
                .frame(width: 0, height: 0)
                .opacity(0.001)
                .accessibilityHidden(true)
            }
        )
        .sheet(item: $activeSheet, onDismiss: {
            appState.showClipComposerSheet = false
            appState.showAskSheetFromOmnibox = false
            appState.showGlossarySheet = false
            askSheetInitialQuestion = nil
            askScopedSessionId = nil
            askScopedSessionTitle = nil
            appState.pendingAskQuestion = nil
        }) { sheet in
            switch sheet {
            case .clip:
                clipLinkSheet
            case .askEchoes:
                AskEchoesSheet(
                    appState: appState,
                    initialQuestion: askSheetInitialQuestion,
                    scopedSessionId: askScopedSessionId,
                    scopedSessionTitle: askScopedSessionTitle
                ) { citation in
                    jumpToCitation(citation)
                }
            case .glossary:
                GlossaryManagerSheet(appState: appState)
            }
        }
        .onChange(of: searchText) { _, _ in
            scheduleGroupedSearch()
        }
        .onChange(of: searchScopeAllHistory) { _, _ in
            scheduleGroupedSearch()
        }
        .onChange(of: appState.requestedSingleReadTaskId) { _, newTaskId in
            consumeRequestedSingleReadIfNeeded(newTaskId)
        }
        .onChange(of: appState.showAskSheetFromOmnibox) { _, shouldShow in
            if shouldShow {
                askSheetInitialQuestion = appState.pendingAskQuestion
                activeSheet = .askEchoes
            }
        }
        .onChange(of: appState.showClipComposerSheet) { _, shouldShow in
            if shouldShow {
                openClipComposerSheetWithClipboardPrefill()
            }
        }
        .onChange(of: appState.showGlossarySheet) { _, shouldShow in
            if shouldShow {
                activeSheet = .glossary
            }
        }
        .onAppear {
            applyAutoCanvasModeIfNeeded()
            installPasteKeyMonitor()
            appState.audioPlayer.onQueueAdvance = { nextId in
                sessionFocusTaskId = nextId
                appState.selectedTaskId = nextId
            }
            consumeRequestedSingleReadIfNeeded(appState.requestedSingleReadTaskId)
            if appState.showAskSheetFromOmnibox {
                askSheetInitialQuestion = appState.pendingAskQuestion
                activeSheet = .askEchoes
            } else if appState.showClipComposerSheet {
                openClipComposerSheetWithClipboardPrefill()
            } else if appState.showGlossarySheet {
                activeSheet = .glossary
            }
        }
        .onDisappear {
            removePasteKeyMonitor()
            searchDebounceTask?.cancel()
            searchDebounceTask = nil
            appState.audioPlayer.onQueueAdvance = nil
        }
        .onChange(of: appState.selectedDate) { _, _ in
            selectedSessionFilter = nil
            if let jumpTaskId = pendingJumpTaskId {
                let jumpAsSession = pendingJumpIsSession
                pendingJumpTaskId = nil
                pendingJumpIsSession = false
                appState.selectedTaskId = jumpTaskId
                hasUserToggledMode = true
                canvasMode = jumpAsSession ? .sessionRead : .singleRead
            } else if let requested = appState.requestedSingleReadTaskId, !requested.isEmpty {
                consumeRequestedSingleReadIfNeeded(requested)
            } else {
                pendingJumpIsSession = false
                hasUserToggledMode = false
                applyAutoCanvasModeIfNeeded()
            }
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

    // MARK: - Top Header Bar

    private var topHeaderBar: some View {
        HStack(alignment: .center, spacing: 14) {
            HStack(spacing: 10) {
                dateStepper
                AcousticHeatmapTriggerButton(appState: appState)

                if allTasks.count > 0 || stats.speechSec > 0 {
                    Text(headerStatsSummaryText)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 10)

            HStack(spacing: 8) {
                ToolbarUpdatePill(updateManager: appState.updateManager)
                primaryPasteLinkButton
                WorkbenchPrimaryRecordButton(appState: appState, audioRecorder: appState.audioRecorder)
                addImportMenuButton
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var primaryPasteLinkButton: some View {
        Button {
            if let detected = appState.clipboardMonitor.inspectCurrentClipboardAnyURL() {
                clipSheetInput = detected.rawText
                clipSheetNote = detected.suggestedNote
            } else {
                clipSheetInput = ""
                clipSheetNote = ""
            }
            activeSheet = .clip
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("粘贴链接")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(DesignTokens.Colors.indigo)
            .padding(.horizontal, 13)
            .frame(height: DesignTokens.Layout.controlHeight)
            .background(
                Capsule(style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground)
                    .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 5, y: 1.5)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(DesignTokens.Colors.indigo.opacity(0.28), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .help("粘贴视频、播客或网页链接并 AI 提炼 (\(appState.shortcutLabel(for: .quickClip)))")
    }

    private var dateStepper: some View {
        HStack(spacing: 2) {
            Button {
                appState.previousDay()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("前一天")
            .accessibilityLabel("前一天")

            Button {
                showDateCalendarPopover.toggle()
            } label: {
                HStack(spacing: 5) {
                    Text(EchoTheme.friendlyStepperDateTitle(appState.selectedDate))
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showDateCalendarPopover ? 180 : 0))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("点击展开日历选择日期")
            .popover(isPresented: $showDateCalendarPopover, arrowEdge: .bottom) {
                CalendarMonthPopoverView(appState: appState, isPresented: $showDateCalendarPopover)
            }

            Button {
                appState.nextDay()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(appState.isSelectedDateToday)
            .opacity(appState.isSelectedDateToday ? 0.3 : 1.0)
            .help("后一天")
            .accessibilityLabel("后一天")
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 5, y: 1.5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
        )
    }

    private var headerStatsSummaryText: String {
        var parts: [String] = ["\(allTasks.count) 条记录"]
        if stats.speechSec > 0 {
            parts.append(EchoTheme.formatDurationMMSS(stats.speechSec))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var addImportMenuButton: some View {
        Menu {
            Button {
                Task { await appState.pickAndUploadAudioFiles() }
            } label: {
                Label("导入音频文件", systemImage: "waveform.badge.plus")
            }

            Button {
                clipSheetInput = ""
                clipSheetNote = ""
                activeSheet = .clip
            } label: {
                Label("粘贴视频或文章链接", systemImage: "link.badge.plus")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 24, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .padding(.horizontal, 5)
        .frame(minWidth: 34, minHeight: 34)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 5, y: 1.5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
        )
        .help("导入音频文件或粘贴链接")
        .accessibilityLabel("导入或剪藏")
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
                        Text("首次准备本地离线语音模型 (~228 MB)")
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

                    Text("下载一次到本地，即可免费离线将语音转为文字，全程保护隐私。")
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
                            Text("正在准备离线语音模型...")
                                .lineLimit(1)
                        }
                    } else {
                        Label(
                            cleanedError != nil ? "重试准备离线模型" : "一键准备离线模型",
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
                    Label("改用云端增强", systemImage: "cloud")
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
                .fill(DesignTokens.Colors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(EchoTheme.indigoAccent.opacity(0.04))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(EchoTheme.indigoAccent.opacity(0.24), lineWidth: 1)
        )
    }

    private func formatMegabytes(_ bytes: Int64) -> String {
        let mb = max(0, Double(bytes)) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }

    // MARK: - Left Column: Timeline Card Stream

    private var timelinePane: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                // Filter Pills
                HStack(spacing: 6) {
                    FlowLayout(spacing: 6) {
                        ForEach(WorkbenchFilter.allCases) { filter in
                            filterPill(filter)
                        }
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 6) {
                        Button {
                            appState.showGlossarySheet = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "character.book.closed")
                                    .font(.system(size: 10))
                                if appState.pendingGlossaryCount > 0 {
                                    Text("\(appState.pendingGlossaryCount)")
                                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4)
                                        .background(DesignTokens.Colors.amber)
                                        .clipShape(Capsule())
                                }
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(DesignTokens.Colors.cardBackground)
                            .clipShape(Capsule())
                            .overlay(Capsule().strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                        .help("个人词库与语义学习")

                        Button {
                            withAnimation(.easeInOut(duration: 0.14)) {
                                collapseSessions.toggle()
                            }
                        } label: {
                            Label(collapseSessions ? "折叠" : "平铺", systemImage: collapseSessions ? "rectangle.stack" : "list.bullet")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(DesignTokens.Colors.cardBackground)
                                .clipShape(Capsule())
                                .overlay(Capsule().strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                        .help(collapseSessions ? "当前按场次收纳，点击切换平铺全部切片" : "点击按场次折叠收纳")

                        Text(timelineCountLabel)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }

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

                if !activeSearchQuery.isEmpty {
                    searchScopeBar
                }

                if appState.hasActiveProcessingTasks {
                    HStack(spacing: 7) {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                        Text("有内容正在自动整理中，完成后将自动显示")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(EchoTheme.tealAccent.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Rectangle()
                .fill(DesignTokens.Colors.hairlineBorder)
                .frame(height: 1)

            if searchScopeAllHistory && !activeSearchQuery.isEmpty {
                crossDaySearchResultsPane
            } else if visibleTimelineEntries.isEmpty {
                timelineEmptyStateWithAIFallback
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(visibleTimelineEntries) { entry in
                            switch entry {
                            case .session(let group):
                                let isSessSelected = (canvasMode == .sessionRead && activeSessionGroup?.id == group.id)
                                let mergeCands = allSessionGroups.filter { $0.id != group.id }
                                SessionGroupCardView(
                                    group: group,
                                    audioPlayer: appState.audioPlayer,
                                    isSelected: isSessSelected,
                                    isSummarizing: appState.summarizingSessionIds.contains(group.id),
                                    isPolishing: appState.polishingSessionIds.contains(group.id),
                                    isRetryingErrors: appState.retranscribingSessionIds.contains(group.id),
                                    preferPolished: appState.preferPolishedTranscript,
                                    searchMatches: matchesBySessionId[group.id] ?? [],
                                    mergeCandidates: mergeCands,
                                    onOpenSession: { focusId in
                                        selectedSessionId = group.id
                                        sessionFocusTaskId = focusId
                                        sessionSubTab = focusId != nil ? .read : .outline
                                        hasUserToggledMode = true
                                        canvasMode = .sessionRead
                                    },
                                    onOpenRead: { focusId in
                                        selectedSessionId = group.id
                                        sessionFocusTaskId = focusId ?? group.tasks.first?.id
                                        sessionSubTab = .read
                                        hasUserToggledMode = true
                                        canvasMode = .sessionRead
                                    },
                                    onPlayFrom: { startId in
                                        selectedSessionId = group.id
                                        if let startId {
                                            sessionFocusTaskId = startId
                                        } else if let activeId = appState.audioPlayer.playingSegmentId,
                                                  group.tasks.contains(where: { $0.id == activeId }) {
                                            sessionFocusTaskId = activeId
                                        } else {
                                            sessionFocusTaskId = group.tasks.first?.id
                                        }
                                        appState.playSessionQueue(group: group, startingAt: startId)
                                    },
                                    onSummarize: {
                                        selectedSessionId = group.id
                                        hasUserToggledMode = true
                                        canvasMode = .sessionRead
                                        Task { await appState.summarizeSession(group.id, force: true) }
                                    },
                                    onPolishSession: {
                                        Task { await appState.polishSession(group.id, force: false) }
                                    },
                                    onPolishSegment: { tid in
                                        Task { await appState.polishSegment(tid) }
                                    },
                                    onRetryFailed: {
                                        Task { await appState.retranscribeFailedInSession(group) }
                                    },
                                    onRetranscribeSegment: { tid in
                                        Task { await appState.retranscribeSegment(tid) }
                                    },
                                    onRename: { newTitle in
                                        Task { await appState.renameSession(group.id, title: newTitle) }
                                    },
                                    onSplitAt: { tid in
                                        Task { await appState.splitSession(group.id, atTaskId: tid) }
                                    },
                                    onMergeWith: { other in
                                        Task { await appState.mergeSessions([group.id, other.id]) }
                                    },
                                    onCopyAllText: {
                                        let combined = group.tasks.map { t in
                                            "[\(t.displayLocalTime)] \(t.effectiveTranscript(preferPolished: appState.preferPolishedTranscript))"
                                        }.joined(separator: "\n\n")
                                        appState.copyToClipboard(combined, label: "整场全文")
                                    },
                                    onAskAI: {
                                        askScopedSessionId = group.id
                                        askScopedSessionTitle = group.displayTitle
                                        askSheetInitialQuestion = nil
                                        activeSheet = .askEchoes
                                    }
                                )
                            case .single(let task):
                                let cardSelected = (appState.selectedTaskId == task.id)
                                    || (canvasMode == .singleRead && effectiveSelectedTask?.id == task.id)
                                SegmentCardView(
                                    task: task,
                                    audioPlayer: appState.audioPlayer,
                                    isRetranscribing: appState.retranscribingIds.contains(task.id),
                                    isDeleting: appState.deletingIds.contains(task.id),
                                    isHighlighted: appState.isTaskHighlighted(task),
                                    showDoneStatusPill: false,
                                    isSelected: cardSelected,
                                    preferPolished: appState.preferPolishedTranscript,
                                    onSelect: {
                                        if reduceMotion {
                                            appState.selectedTaskId = task.id
                                            hasUserToggledMode = true
                                            canvasMode = .singleRead
                                        } else {
                                            withAnimation(.easeInOut(duration: 0.16)) {
                                                appState.selectedTaskId = task.id
                                                hasUserToggledMode = true
                                                canvasMode = .singleRead
                                            }
                                        }
                                    },
                                    onTogglePlay: { appState.toggleAudioPlayback(for: task) },
                                    onSeek: { time in appState.audioPlayer.seek(segmentId: task.id, to: time) },
                                    onPlayAndSeek: { fraction in appState.playAndSeekAudio(for: task, fraction: fraction) },
                                    onRetranscribe: { engine in
                                        Task { await appState.retranscribeSegment(task.id, engine: engine) }
                                    },
                                    onToggleHighlight: {
                                        appState.toggleHighlight(for: task)
                                    },
                                    onDelete: {
                                        Task { await appState.deleteSegment(task.id) }
                                    },
                                    onOpenURL: { appState.openURL($0) },
                                    onCopyText: { text, label in appState.copyToClipboard(text, label: label) },
                                    onOpenVerify: { appState.openClipVerifyWindow(for: task.id) }
                                )
                                .contextMenu {
                                    if task.kind == "audio" {
                                        Button("AI 完善此条转写") {
                                            Task { await appState.polishSegment(task.id) }
                                        }
                                    }
                                }
                            }
                        }

                        if searchText.isEmpty {
                            timelineStudioFooter
                                .padding(.top, 8)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .background(DesignTokens.Colors.windowBackground)
    }

    private var timelineStudioFooter: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(DesignTokens.Colors.accent.opacity(0.11))
                        .frame(width: 30, height: 30)
                    Image(systemName: "waveform.badge.plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("随时投喂灵感与声音")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.86))
                    Text("拖入音频文件 · ⌘V 粘贴视频链接 · 或按 AI Passport 实体键开录")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Button {
                    Task { await appState.pickAndUploadAudioFiles() }
                } label: {
                    Label("导入音频", systemImage: "square.and.arrow.down")
                        .font(.caption2.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    clipSheetInput = ""
                    clipSheetNote = ""
                    activeSheet = .clip
                } label: {
                    Label("剪藏链接", systemImage: "link")
                        .font(.caption2.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    appState.selectedTab = .devices
                } label: {
                    Label("随身硬件", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.caption2.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()
            }
        }
        .padding(13)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.subtleSurface.opacity(0.85))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(
                    style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                )
                .foregroundStyle(DesignTokens.Colors.hairlineBorder.opacity(1.5))
        )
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
            .background(isSelected ? EchoTheme.tealAccent.opacity(0.12) : DesignTokens.Colors.cardBackground)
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
            if reduceMotion {
                activeFilter = filter
            } else {
                withAnimation(MotionTokens.pillSpring) {
                    activeFilter = filter
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(filter.rawValue)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(isSelected ? .white : (count > 0 ? .primary : .secondary))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(isSelected ? Color.white.opacity(0.24) : Color.primary.opacity(0.07))
                    .clipShape(Capsule())
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isSelected ? .white : .primary)
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(EchoTheme.recordIdleGradient)
                        .matchedGeometryEffect(id: "workbenchFilterPill", in: filterPillNamespace)
                } else {
                    Capsule(style: .continuous)
                        .fill(DesignTokens.Colors.cardBackground)
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
                        )
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func countForFilter(_ filter: WorkbenchFilter) -> Int {
        switch filter {
        case .all: return allTasks.count
        case .audio: return allTasks.filter { $0.kind == "audio" }.count
        case .clip: return allTasks.filter { $0.kind == "clip" }.count
        case .highlight: return allTasks.filter { appState.isTaskHighlighted($0) }.count
        }
    }

    @ViewBuilder
    private var timelineEmptyState: some View {
        if searchText.isEmpty {
            VStack(spacing: 14) {
                Spacer()
                if activeFilter == .all {
                    ZStack {
                        AcousticRippleRings(color: DesignTokens.Colors.accent, isActive: false, baseSize: 64)
                        EchoAssetImage(.studioEmptyWave, size: 74, cornerRadius: 18)
                    }
                } else {
                    ZStack {
                        Circle()
                            .fill(DesignTokens.Colors.accent.opacity(0.10))
                            .frame(width: 58, height: 58)
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(DesignTokens.Colors.accent)
                    }
                }

                Text(activeFilter == .all ? "这一天还没有记录" : "当前筛选下没有记录")
                    .font(.system(size: 15, weight: .bold, design: .rounded))

                Text(
                    activeFilter == .all
                        ? "点右上角「开始录音」、拖入音频文件、按 ⌘V 剪藏链接，或按下 AI Passport 随身开录。"
                        : "切换筛选条件或查看当天全部记录。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 270)

                HStack(spacing: 10) {
                    if activeFilter != .all && !allTasks.isEmpty {
                        Button("查看全部记录") {
                            activeFilter = .all
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DesignTokens.Colors.accent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    } else {
                        Button {
                            Task { await appState.pickAndUploadAudioFiles() }
                        } label: {
                            Label("导入音频", systemImage: "waveform.badge.plus")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            clipSheetInput = ""
                            clipSheetNote = ""
                            activeSheet = .clip
                        } label: {
                            Label("剪藏链接", systemImage: "link")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            appState.selectedTab = .devices
                        } label: {
                            Label("连接硬件", systemImage: "antenna.radiowaves.left.and.right")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.top, 2)
                Spacer()
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                Spacer()
                ZStack {
                    Circle()
                        .fill(EchoTheme.indigoAccent.opacity(0.08))
                        .frame(width: 58, height: 58)
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(EchoTheme.indigoAccent)
                }
                Text("未找到匹配的记录")
                    .font(.headline)
                Text("尝试更换关键词或清除搜索条件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Right Column: Reading & Summary Canvas

    private var summaryCanvasPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                // Custom Tactile Sliding Pill Mode Switcher
                HStack(spacing: 3) {
                    ForEach(WorkbenchCanvasMode.allCases) { mode in
                        let active = canvasMode == mode
                        Button {
                            hasUserToggledMode = true
                            if reduceMotion {
                                canvasMode = mode
                            } else {
                                withAnimation(MotionTokens.pillSpring) {
                                    canvasMode = mode
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: mode == .dailyReview ? "sparkles" : (mode == .sessionRead ? "rectangle.stack" : "doc.text"))
                                    .font(.system(size: 11, weight: .semibold))
                                Text(mode.rawValue)
                                    .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                            }
                            .foregroundStyle(active ? .primary : .secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5.5)
                            .background {
                                if active {
                                    Capsule(style: .continuous)
                                        .fill(DesignTokens.Colors.cardBackground)
                                        .shadow(
                                            color: DesignTokens.Elevation.cardShadowColor,
                                            radius: 4,
                                            y: 1
                                        )
                                        .overlay(
                                            Capsule(style: .continuous)
                                                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
                                        )
                                        .matchedGeometryEffect(id: "workbenchCanvasModePill", in: canvasModeNamespace)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(DesignTokens.Colors.subtleSurface)
                .clipShape(Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(DesignTokens.Colors.nestedBorder, lineWidth: 1)
                )

                Spacer(minLength: 4)

                if canvasMode == .singleRead, let selected = effectiveSelectedTask {
                    Button {
                        hasUserToggledMode = true
                        if reduceMotion {
                            canvasMode = .dailyReview
                        } else {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                                canvasMode = .dailyReview
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10, weight: .semibold))
                            Text("返回今日复盘")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(DesignTokens.Colors.accent.opacity(0.10))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)

                    Text(selected.displayLocalTime)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(DesignTokens.Colors.subtleSurface)
                        .clipShape(Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text(EchoTheme.friendlyStepperDateTitle(appState.selectedDate))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)

            Rectangle()
                .fill(DesignTokens.Colors.hairlineBorder)
                .frame(height: 1)

            if canvasMode == .sessionRead {
                if let group = activeSessionGroup {
                    SessionDetailCanvasView(
                        group: group,
                        appState: appState,
                        audioPlayer: appState.audioPlayer,
                        subTab: $sessionSubTab,
                        focusTaskId: $sessionFocusTaskId,
                        externalSearchQuery: activeSearchQuery,
                        onAskSessionAI: { q in
                            askScopedSessionId = group.id
                            askScopedSessionTitle = group.displayTitle
                            askSheetInitialQuestion = q
                            activeSheet = .askEchoes
                        },
                        onBackToDaily: {
                            hasUserToggledMode = true
                            canvasMode = .dailyReview
                        }
                    )
                    .id(group.id)
                } else {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "rectangle.stack")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary.opacity(0.6))
                        Text("当前没有多片场次")
                            .font(.headline)
                        Text("当同一次录音包含多个切片时，会自动收纳为一个场次，点击左侧卡片即可在这里连读与归纳。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 280)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if canvasMode == .singleRead {
                singleReadCanvas
            } else {
                dailyReviewCanvas
            }

            if canvasMode != .sessionRead {
                Rectangle()
                    .fill(DesignTokens.Colors.hairlineBorder)
                    .frame(height: 1)

                bottomCanvasToolbar
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(DesignTokens.Colors.windowBackground)
            }
        }
        .background(DesignTokens.Colors.windowBackground)
    }

    private var hasSummaryOverviewOrKeyPoints: Bool {
        !resolvedSummary.overview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !resolvedSummary.keyPoints.isEmpty
    }

    @ViewBuilder
    private var dailyReviewCanvas: some View {
        if resolvedSummary.isEmpty {
            summaryEmptyState
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if hasSummaryOverviewOrKeyPoints {
                        overviewAndKeyPointsCard
                    } else {
                        summaryRegenerateHeaderCard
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

    private var summaryRegenerateButton: some View {
        Button {
            Task { await appState.summarizeToday() }
        } label: {
            if appState.isSummarizing {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: "arrow.clockwise")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .buttonStyle(.plain)
        .disabled(appState.isSummarizing)
        .help("重新生成")
        .accessibilityLabel("重新生成")
    }

    private var summaryRegenerateHeaderCard: some View {
        HStack {
            Label("今日总结", systemImage: "text.justify.left")
                .font(.headline)
            Spacer()
            summaryRegenerateButton
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
        )
    }

    private var overviewAndKeyPointsCard: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(EchoTheme.heroGradient)
                        .frame(width: 28, height: 28)
                    Image(systemName: "sparkles")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("今日声纹总结")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                    Text("由本地引擎自动提炼 · 可一键同步 Obsidian")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                summaryRegenerateButton
            }

            // Glanceable Studio Metric Strip
            if stats.audioChunks > 0 || stats.clipsCount > 0 || stats.highlightsCount > 0 {
                HStack(spacing: 8) {
                    journalMetricTile(
                        icon: "waveform",
                        label: "录音片段",
                        value: "\(stats.audioChunks) 段",
                        tint: DesignTokens.Colors.accent
                    )
                    journalMetricTile(
                        icon: "clock.fill",
                        label: "有效时长",
                        value: EchoTheme.formatSeconds(stats.speechSec),
                        tint: DesignTokens.Colors.indigo
                    )
                    journalMetricTile(
                        icon: stats.clipsCount > 0 ? "play.rectangle.fill" : "star.fill",
                        label: stats.clipsCount > 0 ? "视频笔记" : "重点标记",
                        value: stats.clipsCount > 0 ? "\(stats.clipsCount) 个" : "\(stats.highlightsCount) 条",
                        tint: DesignTokens.Colors.amber
                    )
                }
            }

            let cleanOverview = resolvedSummary.overview.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanOverview.isEmpty {
                Text(cleanOverview)
                    .font(.system(size: 13.5))
                    .lineSpacing(5.5)
                    .foregroundStyle(.primary.opacity(0.92))
                    .textSelection(.enabled)
                    .padding(13)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(DesignTokens.Colors.subtleSurface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(DesignTokens.Colors.nestedBorder, lineWidth: 1)
                    )
            }

            if !resolvedSummary.keyPoints.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(resolvedSummary.keyPoints.enumerated()), id: \.offset) { idx, point in
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(idx + 1)")
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .foregroundStyle(DesignTokens.Colors.accent)
                                .frame(width: 20, height: 20)
                                .background(DesignTokens.Colors.accent.opacity(0.12))
                                .clipShape(Circle())
                                .padding(.top, 1)

                            Text(point)
                                .font(.system(size: 13.5))
                                .lineSpacing(4.5)
                                .foregroundStyle(.primary.opacity(0.92))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                        .fill(EchoTheme.editorialWash)
                )
                .shadow(
                    color: DesignTokens.Elevation.cardShadowColor,
                    radius: DesignTokens.Elevation.cardShadowRadius,
                    y: DesignTokens.Elevation.cardShadowY
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
        )
    }

    private func journalMetricTile(icon: String, label: String, value: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(tint.opacity(0.12))
                    .frame(width: 26, height: 26)
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(value)
                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(label)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DesignTokens.Colors.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DesignTokens.Colors.nestedBorder, lineWidth: 1)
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
                    isTodoChecked(index: idx, text: item.text, defaultDone: item.done)
                }.count
                Text("\(doneCount)/\(resolvedSummary.todos.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(resolvedSummary.todos.enumerated()), id: \.offset) { idx, item in
                    let checked = isTodoChecked(index: idx, text: item.text, defaultDone: item.done)
                    Button {
                        let key = todoOverrideKey(index: idx, text: item.text)
                        withAnimation(.easeInOut(duration: 0.14)) {
                            appState.toggleTodo(key: key, defaultDone: item.done)
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 15))
                                .foregroundStyle(checked ? EchoTheme.tealAccent : .secondary)
                                .padding(.top, 1)

                            Text(item.text)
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
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
        )
    }

    private var videoKnowledgeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "play.square.stack.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.purple)
                Text("视频与网页笔记")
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
                                        Text("打开原链接")
                                        Image(systemName: "arrow.up.right")
                                    }
                                    .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.link)
                            }
                        }

                        if !card.title.isEmpty {
                            Text(card.title)
                                .font(.system(size: 13.5, weight: .semibold))
                                .textSelection(.enabled)
                        }

                        if !card.takeaway.isEmpty {
                            Text(card.takeaway)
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
                            .strokeBorder(Color.purple.opacity(0.14), lineWidth: 1)
                    )
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
        )
    }

    private var highlightsCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "star.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EchoTheme.amberHighlight)
                Text("重点标记")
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
                                    Text(hl.note)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                }
                            }
                            if !hl.transcript.isEmpty && hl.transcript != hl.note {
                                Text(hl.transcript)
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
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(EchoTheme.amberHighlight.opacity(0.22), lineWidth: DesignTokens.Layout.hairline)
        )
    }

    private var topicTagsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "tag.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.accent)
                Text("主题标签")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary.opacity(0.85))
                Spacer()
                Text("点击按标签筛选")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            FlowLayout(spacing: 8) {
                ForEach(resolvedSummary.tags, id: \.self) { rawTag in
                    let bareTag = rawTag.hasPrefix("#") ? String(rawTag.dropFirst()) : rawTag
                    let cleanTag = "#\(bareTag)"
                    let isFiltered = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == bareTag.lowercased()

                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            searchText = isFiltered ? "" : bareTag
                        }
                    } label: {
                        Text(cleanTag)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(isFiltered ? .white : DesignTokens.Colors.accent)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(
                                        isFiltered
                                            ? AnyShapeStyle(EchoTheme.recordIdleGradient)
                                            : AnyShapeStyle(DesignTokens.Colors.accent.opacity(0.09))
                                    )
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(
                                        isFiltered ? Color.clear : DesignTokens.Colors.accent.opacity(0.22),
                                        lineWidth: 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .help(isFiltered ? "取消标签筛选" : "筛选含「\(bareTag)」的记录")
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .shadow(
                    color: DesignTokens.Elevation.cardShadowColor,
                    radius: DesignTokens.Elevation.cardShadowRadius,
                    y: DesignTokens.Elevation.cardShadowY
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
        )
    }

    private var summaryEmptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                Circle()
                    .fill(EchoTheme.indigoAccent.opacity(0.10))
                    .frame(width: 64, height: 64)
                Image(systemName: "sparkles")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(EchoTheme.indigoAccent)
            }
            Text("尚未生成今日总结")
                .font(.headline)
            Text("录完或收集好内容后，点击下方按钮即可提炼出要点与待办事项。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)

            Button {
                Task { await appState.summarizeToday() }
            } label: {
                if appState.isSummarizing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在生成...")
                    }
                } else {
                    Label("生成今日总结", systemImage: "sparkles")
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

    // MARK: - Bottom Action Bar (ONLY 复制 + 分享 / 导出 ▾)

    private var bottomCanvasToolbar: some View {
        let obsidianTarget = appState.daily?.obsidianDailyPath ?? appState.health?.obsidianDir ?? appState.config.obsidianVaultDir
        let notebookDir = appState.daily?.notebooklmDailyPath ?? appState.health?.notebooklmDir ?? appState.config.notebooklmDir
        let copyPayload: String = {
            if canvasMode == .singleRead, let task = effectiveSelectedTask {
                return SummaryMarkdownParser.stripInlineMarkdown(
                    task.effectiveTranscript(preferPolished: appState.preferPolishedTranscript)
                )
            }
            return rawMarkdownForCopy
        }()

        return HStack(spacing: 10) {
            Button {
                if !copyPayload.isEmpty {
                    appState.copyToClipboard(copyPayload, label: canvasMode == .singleRead ? "正文内容" : "今日总结")
                }
            } label: {
                Label("复制", systemImage: "doc.on.doc")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(copyPayload.isEmpty)

            Spacer(minLength: 8)

            Menu {
                Button {
                    copyFeishuReport()
                } label: {
                    Label("复制发飞书", systemImage: "text.badge.checkmark")
                }
                .disabled(resolvedSummary.isEmpty)

                Button {
                    appState.openInFinder(obsidianTarget)
                } label: {
                    Label("打开笔记目录", systemImage: "folder")
                }

                Button {
                    Task {
                        await appState.exportNotebookLM(days: 7)
                        let target = appState.lastExportInfo?.exportDir ?? notebookDir
                        appState.openInFinder(target)
                    }
                } label: {
                    Label("导出到 NotebookLM", systemImage: "square.and.arrow.up")
                }
                .disabled(appState.isExportingNotebookLM)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.and.arrow.up")
                    Text("分享 / 导出")
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                }
                .lineLimit(1)
            }
            .menuStyle(.borderedButton)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func emptyBodyMessage(for task: TaskItem) -> String {
        if task.kind == "highlight" { return "此条为时间点重点标记。" }
        if task.isAwaitingUserVerification { return "完成确认后会自动整理正文。" }
        if task.isProcessingActive { return "正在整理内容…" }
        return task.kind == "clip" ? "这条链接没有可读取的正文。" : "没有识别出文字内容。"
    }

    // MARK: - Single-Item Detail Canvas

    @ViewBuilder
    private var singleReadCanvas: some View {
        if let task = effectiveSelectedTask {
            let cleanText = SummaryMarkdownParser.stripInlineMarkdown(
                task.effectiveTranscript(preferPolished: appState.preferPolishedTranscript)
            )
            let paragraphs = SummaryMarkdownParser.paragraphizeTranscript(cleanText)
            let actionSentences = SummaryMarkdownParser.extractActionSentences(
                from: [task.highlightNote ?? "", cleanText].filter { !$0.isEmpty }.joined(separator: "\n")
            )
            let isRetranscribing = appState.retranscribingIds.contains(task.id)
            let isClip = task.kind == "clip"
            let isHighlighted = appState.isTaskHighlighted(task)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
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

                            Text(isClip ? task.displayPlatform : (task.kind == "highlight" ? "重点" : "录音"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isClip ? .purple : EchoTheme.tealAccent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background((isClip ? Color.purple : EchoTheme.tealAccent).opacity(0.11))
                                .clipShape(Capsule())
                                .fixedSize(horizontal: true, vertical: false)

                            if let dur = task.durationSec, dur > 0 {
                                Text(EchoTheme.formatDurationMMSS(dur))
                                    .font(.system(size: 11, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.primary.opacity(0.05))
                                    .clipShape(Capsule())
                                    .fixedSize(horizontal: true, vertical: false)
                            }

                            if let textBadge = task.textSourceBadgeLabel {
                                Text(textBadge)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.primary.opacity(0.06))
                                    .clipShape(Capsule())
                                    .fixedSize(horizontal: true, vertical: false)
                            }

                            if let badge = task.sourceBadge, !(isClip && task.displayPlatform == badge.label) {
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

                            if task.kind != "highlight" {
                                Button {
                                    appState.toggleHighlight(for: task)
                                } label: {
                                    Label(isHighlighted ? "已标重点" : "标为重点", systemImage: isHighlighted ? "star.fill" : "star")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .tint(isHighlighted ? EchoTheme.amberHighlight : nil)
                                .controlSize(.small)
                            }
                        }

                        Text(SummaryMarkdownParser.stripInlineMarkdown(task.title))
                            .font(.system(size: 16, weight: .bold))
                            .textSelection(.enabled)

                        HStack(spacing: 8) {
                            if isClip, let urlStr = task.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !urlStr.isEmpty {
                                Button {
                                    appState.openURL(urlStr)
                                } label: {
                                    Label("打开原链接", systemImage: "arrow.up.right.square")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            if task.status.lowercased() == "error" || task.status.lowercased() == "failed" {
                                Button {
                                    Task { await appState.retranscribeSegment(task.id, engine: nil) }
                                } label: {
                                    if isRetranscribing {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("重试", systemImage: "arrow.triangle.2.circlepath")
                                    }
                                }
                                .buttonStyle(.bordered)
                                .tint(.red)
                                .controlSize(.small)
                                .disabled(isRetranscribing)
                            } else if task.kind == "audio" || task.hasAudio {
                                Button {
                                    Task { await appState.retranscribeSegment(task.id, engine: nil) }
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
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isRetranscribing)
                            }

                            Spacer()
                        }
                    }
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                            .fill(DesignTokens.Colors.cardBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                            .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
                    )

                    if task.hasAudio {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("原声回放", systemImage: "headphones")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(EchoTheme.indigoAccent)
                            InlineAudioPlayerBar(
                                task: task,
                                audioPlayer: appState.audioPlayer,
                                onTogglePlay: { appState.toggleAudioPlayback(for: task) },
                                onSeek: { time in appState.audioPlayer.seek(segmentId: task.id, to: time) },
                                onPlayAndSeek: { fraction in appState.playAndSeekAudio(for: task, fraction: fraction) }
                            )
                        }
                        .padding(14)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                                .fill(DesignTokens.Colors.cardBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
                        )
                    }

                    MemoryAIWorkspaceCard(
                        task: task,
                        appState: appState
                    ) { related in
                        appState.selectDate(related.date, taskId: related.taskId, openSingleRead: true)
                    }

                    if let note = task.highlightNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "star.fill")
                                .foregroundStyle(EchoTheme.amberHighlight)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("重点备注")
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

                    if isClip, task.isAwaitingUserVerification, !(task.status.lowercased() == "done") {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.shield")
                                .foregroundStyle(DesignTokens.Colors.accent)
                            Text("需要完成一次确认，通过后会自动继续")
                                .font(.callout)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("打开确认窗口") {
                                appState.openClipVerifyWindow(for: task.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(12)
                        .background(DesignTokens.Colors.accent.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if let err = task.cleanedError, !task.isAwaitingUserVerification {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .padding(.top, 2)
                            Text(err)
                                .font(.callout)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                            Spacer()
                        }
                        .padding(12)
                        .background(Color.red.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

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
                            Text(emptyBodyMessage(for: task))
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
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                            .fill(DesignTokens.Colors.cardBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                            .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
                    )

                    if !actionSentences.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("提取的待办事项", systemImage: "checklist")
                                    .font(.headline)
                                    .foregroundStyle(EchoTheme.tealAccent)
                                Spacer()
                                Button {
                                    let joined = actionSentences.map { "- [ ] \($0)" }.joined(separator: "\n")
                                    appState.copyToClipboard(joined, label: "待办事项")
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
                                    }
                                    .padding(10)
                                    .background(EchoTheme.tealAccent.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                }
                            }
                        }
                        .padding(16)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                                .fill(DesignTokens.Colors.cardBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                                .strokeBorder(EchoTheme.tealAccent.opacity(0.20), lineWidth: DesignTokens.Layout.hairline)
                        )
                    }
                }
                .padding(18)
            }
        } else {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 34))
                    .foregroundStyle(.tertiary)
                Text("选择左侧任意记录查看详情")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text("点击左侧时间线中的录音或收藏卡片，即可查看完整正文与原声回放。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Paste Link Sheet

    private var clipLinkSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("粘贴视频或文章链接")
                    .font(.headline)
                Spacer()
                Button("取消") {
                    activeSheet = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }

            Text("支持抖音、小红书、B站、YouTube 或任意网页链接，会自动提取文字摘要。")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("粘贴链接或分享文案...", text: $clipSheetInput)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submitClipSheet() }

            if let preview = ShareTextExtractor.extract(from: clipSheetInput) {
                HStack(spacing: 6) {
                    Text(preview.platform)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(EchoTheme.indigoAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(EchoTheme.indigoAccent.opacity(0.12))
                        .clipShape(Capsule())
                    if !preview.suggestedNote.isEmpty {
                        Text(preview.suggestedNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("已识别有效链接")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            TextField("备注（可选）", text: $clipSheetNote)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submitClipSheet() }

            HStack {
                Button("读取剪贴板") {
                    if let str = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
                        clipSheetInput = str
                    }
                }
                .buttonStyle(.bordered)

                Spacer()

                Button {
                    submitClipSheet()
                } label: {
                    if appState.isSubmittingClip {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("加入整理")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(EchoTheme.indigoAccent)
                .disabled(appState.isSubmittingClip || clipSheetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    // MARK: - Helpers & Keyboard Monitors

    private func submitClipSheet() {
        let raw = clipSheetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = clipSheetNote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        Task {
            let ok = await appState.submitClip(url: raw, note: note)
            if ok {
                clipSheetInput = ""
                clipSheetNote = ""
                activeSheet = nil
            }
        }
    }

    private func openClipComposerSheetWithClipboardPrefill() {
        if let detected = appState.clipboardMonitor.inspectCurrentClipboardAnyURL() {
            clipSheetInput = detected.rawText
            clipSheetNote = detected.suggestedNote
        } else {
            clipSheetInput = ""
            clipSheetNote = ""
        }
        activeSheet = .clip
    }

    private func consumeRequestedSingleReadIfNeeded(_ taskId: String?) {
        guard let taskId, !taskId.isEmpty else { return }
        appState.selectedTaskId = taskId
        hasUserToggledMode = true
        canvasMode = .singleRead
        appState.requestedSingleReadTaskId = nil
    }

    private func installPasteKeyMonitor() {
        removePasteKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] event in
            if event.window is NSPanel
                || NSApp.keyWindow is NSPanel
                || event.window?.isSheet == true
                || event.window?.sheetParent != nil
                || NSApp.keyWindow?.isSheet == true
                || NSApp.keyWindow?.sheetParent != nil {
                return event
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "v" else {
                return event
            }
            guard appState.selectedTab == .records,
                  activeSheet == nil,
                  !appState.showOnboardingSheet,
                  !appState.showEnvironmentSetupSheet,
                  !appState.showGlossarySheet,
                  !appState.updateManager.isUpdateSheetPresented,
                  appState.hardwareDiscovery.autoPromptDevice == nil else {
                return event
            }
            if NSApp.keyWindow?.firstResponder is NSTextView {
                return event
            }
            guard let pasted = NSPasteboard.general.string(forType: .string)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !pasted.isEmpty,
                  ShareTextExtractor.extract(from: pasted) != nil else {
                return event
            }
            Task { @MainActor in
                _ = await appState.submitClip(url: pasted, note: "")
            }
            return nil
        }
    }

    private func removePasteKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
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

    private func scheduleGroupedSearch() {
        searchDebounceTask?.cancel()
        let q = activeSearchQuery
        guard !q.isEmpty else {
            appState.groupedSearchResponse = nil
            return
        }
        let scope = searchScopeAllHistory ? "all" : "day"
        searchDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            await appState.searchGrouped(query: q, scope: scope)
        }
    }

    private var searchScopeBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                Button {
                    searchScopeAllHistory = false
                } label: {
                    Text("今天")
                        .font(.system(size: 10.5, weight: !searchScopeAllHistory ? .semibold : .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(!searchScopeAllHistory ? DesignTokens.Colors.accent : Color.clear)
                        .foregroundStyle(!searchScopeAllHistory ? .white : .secondary)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    searchScopeAllHistory = true
                } label: {
                    Text("全部历史")
                        .font(.system(size: 10.5, weight: searchScopeAllHistory ? .semibold : .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(searchScopeAllHistory ? DesignTokens.Colors.accent : Color.clear)
                        .foregroundStyle(searchScopeAllHistory ? .white : .secondary)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(2)
            .background(DesignTokens.Colors.subtleSurface)
            .clipShape(Capsule())

            if let resp = appState.groupedSearchResponse,
               resp.query.caseInsensitiveCompare(activeSearchQuery) == .orderedSame {
                if !resp.expandedTerms.isEmpty {
                    let labels = resp.expandedTerms.prefix(2).map(\.viaAlias).joined(separator: "、")
                    Text("含词库：\(labels)")
                        .font(.system(size: 10))
                        .foregroundStyle(DesignTokens.Colors.indigo)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("\(resp.totalHits) 处命中")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                Spacer()
                if appState.isSearchingGrouped {
                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                }
            }
        }
    }

    @ViewBuilder
    private var timelineEmptyStateWithAIFallback: some View {
        if !activeSearchQuery.isEmpty {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 26))
                    .foregroundStyle(.secondary.opacity(0.6))
                Text("未精确命中「\(activeSearchQuery)」")
                    .font(.headline)
                Text("如果是语音听写错别字或谐音（如 giub / GitHub），可以改用 AI 语义查找，或切换「全部历史」并把词条加入个人词库。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
                HStack(spacing: 8) {
                    Button {
                        askSheetInitialQuestion = "帮我找一下关于「\(activeSearchQuery)」的讨论（注意语音同音或英文听写错词）"
                        askScopedSessionId = nil
                        askScopedSessionTitle = nil
                        activeSheet = .askEchoes
                    } label: {
                        Label("AI 语义查找", systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)
                    .controlSize(.small)

                    if !searchScopeAllHistory {
                        Button("搜全部历史") {
                            searchScopeAllHistory = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button("清除") {
                        searchText = ""
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            timelineEmptyState
        }
    }

    @ViewBuilder
    private var crossDaySearchResultsPane: some View {
        let groups = appState.groupedSearchResponse?.groups ?? []
        if appState.isSearchingGrouped && groups.isEmpty {
            VStack {
                Spacer()
                ProgressView("正在跨天检索…")
                    .font(.caption)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if groups.isEmpty {
            timelineEmptyStateWithAIFallback
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(groups) { g in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text(g.dateStr)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(DesignTokens.Colors.accent.opacity(0.11))
                                    .clipShape(Capsule())
                                Text(g.startTime == g.endTime ? g.startTime : "\(g.startTime)–\(g.endTime)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("命中 \(g.hitCount) 处")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(DesignTokens.Colors.accent)
                                    .clipShape(Capsule())
                            }
                            Text(g.title)
                                .font(.system(size: 13.5, weight: .bold))
                                .lineLimit(2)
                            ForEach(g.matches.prefix(3)) { m in
                                Button {
                                    jumpToCrossDayMatch(group: g, match: m)
                                } label: {
                                    HStack(alignment: .top, spacing: 6) {
                                        Text(m.localHhmm)
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(DesignTokens.Colors.accent)
                                        Text(m.snippet)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(6)
                                    .background(DesignTokens.Colors.subtleSurface.opacity(0.6))
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(12)
                        .background(DesignTokens.Colors.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
                        )
                    }
                }
                .padding(16)
            }
        }
    }

    private func jumpToCrossDayMatch(group: GroupedSearchGroup, match: GroupedSearchMatch) {
        let targetDate = match.dateStr.isEmpty ? group.dateStr : match.dateStr
        selectedSessionId = group.isSingle ? nil : group.sessionId
        sessionFocusTaskId = match.taskId
        sessionSubTab = .read
        searchScopeAllHistory = false
        if targetDate == appState.selectedDate {
            appState.selectedTaskId = match.taskId
            hasUserToggledMode = true
            canvasMode = group.isSingle ? .singleRead : .sessionRead
        } else if !targetDate.isEmpty {
            pendingJumpTaskId = match.taskId
            pendingJumpIsSession = !group.isSingle
            appState.selectDate(targetDate, taskId: match.taskId)
        }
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

    private func jumpToCitation(_ citation: AskCitationItem) {
        if citation.isObsidian {
            AskEchoesSheet.openObsidianCitation(citation)
            return
        }

        let targetDate = citation.date.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetTaskId = citation.taskId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetDate.isEmpty else { return }

        if targetDate == appState.selectedDate {
            if !targetTaskId.isEmpty {
                appState.selectedTaskId = targetTaskId
                hasUserToggledMode = true
                canvasMode = .singleRead
            } else {
                hasUserToggledMode = true
                canvasMode = .dailyReview
            }
            Task { await appState.refreshAll() }
            return
        }

        if !targetTaskId.isEmpty {
            pendingJumpTaskId = targetTaskId
            pendingJumpIsSession = false
            appState.selectDate(targetDate, taskId: targetTaskId)
        } else {
            pendingJumpTaskId = nil
            pendingJumpIsSession = false
            appState.selectDate(targetDate)
        }
    }

    private func todoOverrideKey(index: Int, text: String) -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? "\(appState.selectedDate)#\(index)" : clean
    }

    private func isTodoChecked(index: Int, text: String, defaultDone: Bool) -> Bool {
        appState.isTodoCompleted(key: todoOverrideKey(index: index, text: text), defaultDone: defaultDone)
    }
}

/// Isolated recording button leaf view so 11Hz audio metering ticks only re-render this button,
/// never the full 2,900-line WorkbenchView. Also surfaces paused state clearly.
private struct WorkbenchPrimaryRecordButton: View {
    @ObservedObject var appState: AppState
    @ObservedObject var audioRecorder: MacAudioRecorder
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var recordingPulse: Bool = false

    var body: some View {
        Group {
            if appState.isUploadingRecording {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("转写中...")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .frame(height: DesignTokens.Layout.controlHeight)
                .background(EchoTheme.recordIdleGradient.opacity(0.75))
                .clipShape(Capsule(style: .continuous))
            } else if audioRecorder.isRecording {
                HStack(spacing: 6) {
                    Button {
                        appState.toggleRecordingPause()
                    } label: {
                        Image(systemName: audioRecorder.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(audioRecorder.isPaused ? DesignTokens.Colors.amber : .primary)
                            .frame(width: 28, height: DesignTokens.Layout.controlHeight)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(DesignTokens.Colors.cardBackground)
                                    .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 4, y: 1)
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(
                                        audioRecorder.isPaused
                                            ? DesignTokens.Colors.amber.opacity(0.45)
                                            : DesignTokens.Colors.hairlineBorder,
                                        lineWidth: 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .help(audioRecorder.isPaused ? "继续录音" : "暂停录音")

                    Button {
                        Task { await appState.toggleRecording() }
                    } label: {
                        HStack(spacing: 8) {
                            ZStack {
                                if !reduceMotion && !audioRecorder.isPaused {
                                    Circle()
                                        .fill(Color.white.opacity(0.35))
                                        .frame(width: 14, height: 14)
                                        .scaleEffect(recordingPulse ? 1.5 : 0.85)
                                        .opacity(recordingPulse ? 0.12 : 0.68)
                                }
                                Circle()
                                    .fill(Color.white)
                                    .frame(width: 7, height: 7)
                            }
                            .frame(width: 14, height: 14)

                            if !reduceMotion && !audioRecorder.isPaused {
                                RecordingMicroWaveformBars(level: audioRecorder.currentLevel)
                            }

                            Text(audioRecorder.isPaused ? "已暂停 · 结束" : "停止并转写")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)

                            Text(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds))
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Color.white.opacity(0.22))
                                .clipShape(Capsule())
                        }
                        .padding(.horizontal, 14)
                        .frame(height: DesignTokens.Layout.controlHeight)
                        .background(
                            audioRecorder.isPaused
                                ? LinearGradient(
                                    colors: [DesignTokens.Colors.amber, Color(red: 0.88, green: 0.52, blue: 0.14)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                                : EchoTheme.recordActiveGradient
                        )
                        .clipShape(Capsule(style: .continuous))
                        .shadow(
                            color: (audioRecorder.isPaused ? DesignTokens.Colors.amber : DesignTokens.Colors.coral).opacity(0.34),
                            radius: 10,
                            y: 3
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                Button {
                    Task { await appState.toggleRecording() }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("开始录音")
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 15)
                    .frame(height: DesignTokens.Layout.controlHeight)
                    .background(EchoTheme.recordIdleGradient)
                    .clipShape(Capsule(style: .continuous))
                    .shadow(color: DesignTokens.Colors.accent.opacity(0.28), radius: 9, y: 3)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help("开始 / 停止录音 (\(appState.shortcutLabel(for: .toggleRecording)))")
            }
        }
        .animation(
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85),
            value: audioRecorder.isRecording
        )
        .onAppear {
            syncPulse(recording: audioRecorder.isRecording && !audioRecorder.isPaused)
        }
        .onChange(of: audioRecorder.isRecording) { _, recording in
            syncPulse(recording: recording && !audioRecorder.isPaused)
        }
        .onChange(of: audioRecorder.isPaused) { _, paused in
            syncPulse(recording: audioRecorder.isRecording && !paused)
        }
    }

    private func syncPulse(recording: Bool) {
        if recording && !reduceMotion {
            recordingPulse = false
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                recordingPulse = true
            }
        } else {
            recordingPulse = false
        }
    }
}
