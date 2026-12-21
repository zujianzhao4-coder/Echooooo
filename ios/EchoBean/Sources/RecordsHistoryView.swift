import EchoBeanCore
import SwiftUI

/// Tab 2 ("记录"): Apple Notes-clean searchable, filterable, date-grouped timeline of recordings & clips.
struct RecordsHistoryView: View {
    enum FilterKind: String, CaseIterable, Identifiable {
        case all = "全部"
        case audio = "录音"
        case highlights = "重点"
        case pending = "待同步"
        case clips = "剪藏"

        var id: String { rawValue }
    }

    enum DateBucket: String, CaseIterable, Identifiable {
        case today = "今天"
        case yesterday = "昨天"
        case earlier = "更早"

        var id: String { rawValue }
    }

    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController
    let onGoToRecordTab: () -> Void
    let onOpenManualClipSheet: () -> Void
    let onOpenAskEchoes: () -> Void
    let onShowToast: (String) -> Void

    @State private var searchText = ""
    @State private var selectedFilter: FilterKind = .all
    @State private var showSummaryExpanded = false
    @State private var selectedCalendarDate: Date? = nil
    @State private var draftCalendarDate: Date = Date()
    @State private var showCalendarSheet = false
    @State private var selectedDateDailyResponse: RemoteDailyResponse? = nil
    @State private var calendarFetchTask: Task<Void, Never>? = nil
    @State private var isLoadingSelectedDate = false
    @State private var hasProbableURLInPasteboard = false
    @State private var collapseSessions = true
    @State private var expandedSessionIds: Set<String> = []

    private static let isoDayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt
    }()

    private static let chineseDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "zh_Hans_CN")
        fmt.timeZone = .current
        fmt.dateFormat = "M月d日 · EEEE"
        return fmt
    }()

    private var allEntries: [RecordEntry] {
        let localAudio = syncManager.recentAudioChunks
            .filter { $0.status != .uploaded }
            .map { RecordEntry.localAudio($0) }

        let localClips = syncManager.recentClips
            .filter { $0.status != .uploaded }
            .map { RecordEntry.localClip($0) }

        let remoteSource = syncManager.remoteHistoryTasks.isEmpty
            ? syncManager.remoteTasks
            : syncManager.remoteHistoryTasks
        let remoteItems = remoteSource.map { RecordEntry.remote($0) }

        return (localAudio + localClips + remoteItems).sorted { $0.date > $1.date }
    }

    private var filteredEntries: [RecordEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return allEntries.filter { entry in
            if let selectedCalendarDate {
                if !Calendar.current.isDate(entry.date, inSameDayAs: selectedCalendarDate) {
                    return false
                }
            }

            switch selectedFilter {
            case .all:
                break
            case .audio:
                if !entry.isAudio { return false }
            case .highlights:
                if !entry.isHighlighted { return false }
            case .pending:
                if !entry.isPendingSync { return false }
            case .clips:
                if !entry.isClip { return false }
            }

            if query.isEmpty { return true }
            return searchableText(for: entry).contains(query)
        }
    }

    private var groupedEntries: [(bucket: DateBucket, items: [RecordEntry])] {
        let calendar = Calendar.current
        var todayItems: [RecordEntry] = []
        var yesterdayItems: [RecordEntry] = []
        var earlierItems: [RecordEntry] = []

        for item in filteredEntries {
            if calendar.isDateInToday(item.date) {
                todayItems.append(item)
            } else if calendar.isDateInYesterday(item.date) {
                yesterdayItems.append(item)
            } else {
                earlierItems.append(item)
            }
        }

        var sections: [(bucket: DateBucket, items: [RecordEntry])] = []
        if !todayItems.isEmpty { sections.append((.today, todayItems)) }
        if !yesterdayItems.isEmpty { sections.append((.yesterday, yesterdayItems)) }
        if !earlierItems.isEmpty { sections.append((.earlier, earlierItems)) }
        return sections
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    tierOneClipEntryCard
                    searchBar
                    filterPillsRow
                    if let selectedCalendarDate {
                        selectedCalendarDateBanner(selectedCalendarDate)
                    }

                    if allEntries.isEmpty && selectedCalendarDate == nil {
                        OnboardingCardView(onStartRecordingCTA: onGoToRecordTab)
                            .padding(.top, 6)
                    } else {
                        if selectedFilter == .all && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            dailySummarySection
                        }

                        if groupedEntries.isEmpty {
                            noMatchCard
                        } else if let selectedDate = selectedCalendarDate {
                            dateSectionView(
                                title: Self.chineseDateFormatter.string(from: selectedDate),
                                items: filteredEntries
                            )
                        } else {
                            ForEach(groupedEntries, id: \.bucket.id) { section in
                                dateSectionView(title: section.bucket.rawValue, items: section.items)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(EchoBeanTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle("记录")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            collapseSessions.toggle()
                        }
                    } label: {
                        Image(systemName: collapseSessions ? "rectangle.stack" : "list.bullet")
                            .foregroundStyle(collapseSessions ? EchoBeanTheme.teal : .primary)
                    }
                    .accessibilityLabel(collapseSessions ? "切换平铺切片" : "按场次折叠收纳")

                    Button {
                        draftCalendarDate = selectedCalendarDate ?? Date()
                        showCalendarSheet = true
                    } label: {
                        Image(systemName: selectedCalendarDate == nil ? "calendar" : "calendar.badge.checkmark")
                            .foregroundStyle(selectedCalendarDate == nil ? .primary : EchoBeanTheme.teal)
                    }
                    .accessibilityLabel("展开日历")

                    Button {
                        onOpenAskEchoes()
                    } label: {
                        Image(systemName: "sparkles")
                            .foregroundStyle(EchoBeanTheme.teal)
                    }
                    .accessibilityLabel("问问过去")

                    if syncManager.connectionState.isConnected {
                        Button {
                            if let selectedCalendarDate {
                                fetchCalendarDate(selectedCalendarDate)
                            } else {
                                Task {
                                    await syncManager.fetchRemoteDailyAndTasks(includePastDays: true)
                                }
                            }
                        } label: {
                            if syncManager.isFetchingDaily || isLoadingSelectedDate {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .accessibilityLabel("刷新记录")
                    }
                }
            }
            .sheet(isPresented: $showCalendarSheet) {
                calendarPickerSheet
            }
            .refreshable {
                await syncManager.checkHealthAndSyncIfReady()
                await syncManager.fetchRemoteDailyAndTasks(includePastDays: true)
                if let selectedDate = selectedCalendarDate {
                    let key = Self.isoDayFormatter.string(from: selectedDate)
                    let refreshed = await syncManager.fetchRemoteDaily(for: key)
                    if selectedCalendarDate.map({ Self.isoDayFormatter.string(from: $0) }) == key {
                        selectedDateDailyResponse = refreshed
                    }
                }
            }
            .onAppear {
                detectClipboardURLPattern()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                detectClipboardURLPattern()
            }
        }
    }

    // MARK: - Tier-1 Link Entry Card

    private var tierOneClipEntryCard: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(EchoBeanTheme.indigo.opacity(0.13))
                    .frame(width: 34, height: 34)
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(EchoBeanTheme.indigo)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text("粘贴链接收录")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)
                    if hasProbableURLInPasteboard {
                        Text("检测到链接")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(EchoBeanTheme.indigo.opacity(0.14), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.indigo)
                    }
                }
                Text("支持 B站、抖音、YouTube、小红书、播客与直链")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            PasteButton(payloadType: String.self) { items in
                guard let text = items.first?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    onShowToast("剪贴板暂无内容，可点右侧手输")
                    return
                }
                if let payload = syncManager.enqueueShareText(text) {
                    let name = EchoBeanTheme.sourceDisplayName(payload.sourceApp)
                    hasProbableURLInPasteboard = false
                    onShowToast("已收录\(name)内容，正在整理提炼")
                } else {
                    onShowToast("未识别到有效链接，请点右侧手输")
                }
            }
            .labelStyle(.titleOnly)
            .buttonBorderShape(.capsule)
            .tint(EchoBeanTheme.indigo)
            .controlSize(.small)

            Button {
                onOpenManualClipSheet()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.teal)
                    .frame(width: 30, height: 30)
                    .background(EchoBeanTheme.teal.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("手动输入链接")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    hasProbableURLInPasteboard ? EchoBeanTheme.indigo.opacity(0.32) : EchoBeanTheme.cardBorder,
                    lineWidth: 1
                )
        )
    }

    private func detectClipboardURLPattern() {
        UIPasteboard.general.detectPatterns(for: [.probableWebURL], inItemSet: nil) { result in
            let hasURL: Bool
            if case .success(let itemPatterns) = result {
                hasURL = itemPatterns.contains(where: { $0.contains(.probableWebURL) })
            } else {
                hasURL = false
            }
            Task { @MainActor in
                hasProbableURLInPasteboard = hasURL
            }
        }
    }

    // MARK: - Search & Filter Controls

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            TextField("搜索录音文字、视频标题或重点备注", text: $searchText)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private var filterPillsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(FilterKind.allCases) { filter in
                    let isSelected = selectedFilter == filter
                    let pendingBadgeCount = filter == .pending ? syncManager.totalPendingCount : 0
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedFilter = filter
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(filter.rawValue)
                                .font(.subheadline.weight(.semibold))
                            if pendingBadgeCount > 0 {
                                Text("\(pendingBadgeCount)")
                                    .font(.caption2.weight(.bold))
                                    .monospacedDigit()
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        isSelected ? Color.white.opacity(0.24) : EchoBeanTheme.amber.opacity(0.18),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(isSelected ? .white : EchoBeanTheme.amber)
                            }
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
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
            }
        }
    }

    // MARK: - Compact Daily Summary Banner

    @ViewBuilder
    private var dailySummarySection: some View {
        let structured = selectedDateDailyResponse?.summaryStructured ?? syncManager.remoteSummaryStructured
        let summaryMarkdown = selectedDateDailyResponse?.summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines) ?? syncManager.remoteSummaryMarkdown
        let sectionTitle = selectedCalendarDate.map { "\(Self.isoDayFormatter.string(from: $0)) 要点与待办" } ?? "今日要点与待办"
        let hasSummary = hasStructuredSummary(structured) || !summaryMarkdown.isEmpty

        Group {
            if hasSummary || (syncManager.connectionState.isConnected && !filteredEntries.isEmpty) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showSummaryExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "sparkles")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(EchoBeanTheme.teal)
                            Text(sectionTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)

                            if let todoCount = structured?.todos?.count, todoCount > 0 {
                                Text("\(todoCount) 项待办")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
                                    .foregroundStyle(EchoBeanTheme.teal)
                            }

                            Spacer()

                            if hasSummary {
                                Image(systemName: showSummaryExpanded ? "chevron.up" : "chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if syncManager.connectionState.isConnected {
                        Button {
                            Task {
                                let targetDateKey = selectedCalendarDate.map { Self.isoDayFormatter.string(from: $0) }
                                await syncManager.requestRemoteSummarize(date: targetDateKey)
                                if let targetDateKey {
                                    selectedDateDailyResponse = await syncManager.fetchRemoteDaily(for: targetDateKey)
                                }
                                showSummaryExpanded = true
                            }
                        } label: {
                            Group {
                                if syncManager.isGeneratingSummary {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Text(hasSummary ? "刷新" : "生成要点")
                                        .font(.caption.weight(.semibold))
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.teal)
                        }
                        .buttonStyle(.plain)
                        .disabled(syncManager.isGeneratingSummary)
                    }
                }

                if showSummaryExpanded && hasSummary {
                    if let structured, hasStructuredSummary(structured) {
                        if let overview = structured.overview, !overview.isEmpty {
                            Text(overview)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineSpacing(4)
                        }

                        if let points = structured.keyPoints, !points.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("核心要点")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(EchoBeanTheme.amber)
                                ForEach(points, id: \.self) { point in
                                    HStack(alignment: .top, spacing: 6) {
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

                        if let todos = structured.todos, !todos.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("待办事项")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(EchoBeanTheme.teal)
                                ForEach(todos) { todo in
                                    HStack(alignment: .top, spacing: 7) {
                                        Image(systemName: (todo.done ?? false) ? "checkmark.circle.fill" : "circle")
                                            .font(.subheadline)
                                            .foregroundStyle((todo.done ?? false) ? .green : .secondary)
                                        Text(todo.text)
                                            .font(.subheadline)
                                    }
                                }
                            }
                        }
                    } else if !summaryMarkdown.isEmpty {
                        Text(summaryMarkdown)
                            .font(.subheadline)
                            .lineSpacing(4)
                    }
                }
            }
            .padding(14)
            .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
            )
        }
        }
    }

    // MARK: - Date Sections & Cards

    private func selectedCalendarDateBanner(_ date: Date) -> some View {
        HStack(spacing: 8) {
            Button {
                draftCalendarDate = date
                showCalendarSheet = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "calendar")
                        .font(.caption.weight(.semibold))
                    Text(Self.chineseDateFormatter.string(from: date))
                        .font(.caption.weight(.bold))
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                }
                .foregroundStyle(EchoBeanTheme.teal)
            }
            .buttonStyle(.plain)

            if isLoadingSelectedDate {
                ProgressView()
                    .controlSize(.mini)
                    .tint(EchoBeanTheme.teal)
            }

            Spacer()

            Button("查看全部日期") {
                clearSelectedCalendarDate()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(EchoBeanTheme.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func clearSelectedCalendarDate() {
        calendarFetchTask?.cancel()
        calendarFetchTask = nil
        isLoadingSelectedDate = false
        selectedCalendarDate = nil
        selectedDateDailyResponse = nil
    }

    private func fetchCalendarDate(_ picked: Date) {
        calendarFetchTask?.cancel()
        selectedCalendarDate = picked
        selectedDateDailyResponse = nil
        let key = Self.isoDayFormatter.string(from: picked)
        isLoadingSelectedDate = true
        calendarFetchTask = Task {
            let response = await syncManager.fetchRemoteDaily(for: key)
            guard !Task.isCancelled else { return }
            if selectedCalendarDate.map({ Self.isoDayFormatter.string(from: $0) }) == key {
                selectedDateDailyResponse = response
                isLoadingSelectedDate = false
            }
        }
    }

    private var calendarPickerSheet: some View {
        NavigationStack {
            VStack(spacing: 16) {
                DatePicker(
                    "选择日期",
                    selection: $draftCalendarDate,
                    in: ...Date(),
                    displayedComponents: .date
                )
                .datePickerStyle(.graphical)
                .tint(EchoBeanTheme.teal)
                .padding(.horizontal, 8)

                HStack(spacing: 12) {
                    Button {
                        clearSelectedCalendarDate()
                        showCalendarSheet = false
                    } label: {
                        Text("显示全部记录")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        let picked = draftCalendarDate
                        showCalendarSheet = false
                        fetchCalendarDate(picked)
                    } label: {
                        Text("查看这一天")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(EchoBeanTheme.teal, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)

                Spacer()
            }
            .padding(.top, 8)
            .navigationTitle("日历选择日期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showCalendarSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func dateSectionView(title: String, items: [RecordEntry]) -> some View {
        let displayItems = buildDisplayItems(from: items)
        return VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.footnote.weight(.bold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
                .padding(.top, 4)

            ForEach(displayItems) { item in
                switch item {
                case .single(let entry):
                    NavigationLink {
                        RecordDetailView(
                            initialEntry: entry,
                            syncManager: syncManager,
                            playbackController: playbackController,
                            onShowToast: onShowToast
                        )
                    } label: {
                        RecordRowCard(entry: entry)
                    }
                    .buttonStyle(.plain)

                case .session(let sid, let entries):
                    let isExpanded = expandedSessionIds.contains(sid)
                    mobileSessionGroupCard(sessionId: sid, entries: entries, isExpanded: isExpanded)
                }
            }
        }
    }

    private enum HistoryDisplayItem: Identifiable {
        case single(RecordEntry)
        case session(id: String, entries: [RecordEntry])

        var id: String {
            switch self {
            case .single(let e): return "s_\(e.id)"
            case .session(let id, _): return "g_\(id)"
            }
        }

        var sortDate: Date {
            switch self {
            case .single(let e): return e.date
            case .session(_, let list): return list.map(\.date).max() ?? Date.distantPast
            }
        }
    }

    private func sessionKey(for entry: RecordEntry) -> String? {
        switch entry {
        case .remote(let item):
            let s = item.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return s.isEmpty ? nil : s
        case .localAudio(let chunk):
            let s = chunk.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return s.isEmpty ? nil : s
        case .localClip:
            return nil
        }
    }

    private func entryDuration(_ entry: RecordEntry) -> TimeInterval {
        switch entry {
        case .remote(let item): return max(0, item.durationSec ?? 0)
        case .localAudio(let chunk): return max(0, chunk.durationSec)
        case .localClip: return 0
        }
    }

    private func entryPreview(_ entry: RecordEntry) -> String {
        switch entry {
        case .remote(let item):
            let pol = item.polishedTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let raw = item.transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (!pol.isEmpty ? pol : raw).replacingOccurrences(of: "\n", with: " ")
        case .localAudio(let chunk):
            return chunk.highlightNote.isEmpty ? "待同步录音切片" : chunk.highlightNote
        case .localClip(let clip):
            return clip.note.isEmpty ? clip.url : clip.note
        }
    }

    private func buildDisplayItems(from items: [RecordEntry]) -> [HistoryDisplayItem] {
        guard collapseSessions else {
            return items.map { .single($0) }
        }
        var explicit: [String: [RecordEntry]] = [:]
        var looseAudio: [RecordEntry] = []
        var result: [HistoryDisplayItem] = []

        for e in items {
            if !e.isAudio {
                result.append(.single(e))
                continue
            }
            if let key = sessionKey(for: e) {
                explicit[key, default: []].append(e)
            } else {
                looseAudio.append(e)
            }
        }

        for (sid, bucket) in explicit {
            let ordered = bucket.sorted { $0.date < $1.date }
            if ordered.count == 1, let only = ordered.first {
                result.append(.single(only))
            } else {
                result.append(.session(id: sid, entries: ordered))
            }
        }

        let sortedLoose = looseAudio.sorted { $0.date < $1.date }
        var clusters: [[RecordEntry]] = []
        for e in sortedLoose {
            guard var last = clusters.last, let prev = last.last else {
                clusters.append([e])
                continue
            }
            let prevEnd = prev.date.addingTimeInterval(entryDuration(prev))
            let gap = e.date.timeIntervalSince(prevEnd)
            if gap >= -60 && gap <= 900 {
                last.append(e)
                clusters[clusters.count - 1] = last
            } else {
                clusters.append([e])
            }
        }
        for c in clusters {
            guard let first = c.first else { continue }
            if c.count == 1 {
                result.append(.single(first))
            } else {
                result.append(.session(id: "auto_\(first.id)", entries: c))
            }
        }
        return result.sorted { $0.sortDate > $1.sortDate }
    }

    private func mobileSessionGroupCard(sessionId: String, entries: [RecordEntry], isExpanded: Bool) -> some View {
        let firstDate = entries.first?.date ?? Date()
        let lastDate = entries.last?.date ?? Date()
        let startStr = EchoBeanTheme.formatLocalHHMM(firstDate)
        let endStr = EchoBeanTheme.formatLocalHHMM(lastDate)
        let totalSec = entries.reduce(0.0) { $0 + entryDuration($1) }
        let totalMin = max(1, Int((totalSec / 60.0).rounded()))
        let hlCount = entries.filter(\.isHighlighted).count
        let leadText = entries.lazy.map { entryPreview($0) }.first { !$0.isEmpty } ?? "共 \(entries.count) 个切片"

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    if isExpanded {
                        expandedSessionIds.remove(sessionId)
                    } else {
                        expandedSessionIds.insert(sessionId)
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(startStr == endStr ? startStr : "\(startStr)–\(endStr)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(EchoBeanTheme.teal)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
                        Text("\(totalMin) 分钟 · \(entries.count) 片")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if hlCount > 0 {
                            Text("★ \(hlCount)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    Text(leadText)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider()
                VStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                        NavigationLink {
                            RecordDetailView(
                                initialEntry: entry,
                                syncManager: syncManager,
                                playbackController: playbackController,
                                onShowToast: onShowToast
                            )
                        } label: {
                            HStack(spacing: 8) {
                                Text(EchoBeanTheme.formatLocalHHMM(entry.date))
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(EchoBeanTheme.teal)
                                    .frame(width: 36, alignment: .leading)
                                if entry.isHighlighted {
                                    Text("★").font(.caption2).foregroundStyle(.orange)
                                }
                                Text(entryPreview(entry).isEmpty ? "（无文本）" : entryPreview(entry))
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 7)
                        }
                        .buttonStyle(.plain)
                        if idx < entries.count - 1 {
                            Divider().opacity(0.5)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(EchoBeanTheme.teal.opacity(0.35), lineWidth: 1)
        )
    }

    private var noMatchCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("没有找到匹配的记录")
                .font(.subheadline.weight(.semibold))
            Button("清除筛选") {
                searchText = ""
                selectedFilter = .all
                clearSelectedCalendarDate()
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(EchoBeanTheme.subtleSurface, in: Capsule())
            .foregroundStyle(EchoBeanTheme.teal)
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    // MARK: - Helpers

    private func hasStructuredSummary(_ s: RemoteDailySummaryStructured?) -> Bool {
        guard let s else { return false }
        return !(s.overview ?? "").isEmpty
            || !(s.keyPoints ?? []).isEmpty
            || !(s.todos ?? []).isEmpty
    }

    private func searchableText(for entry: RecordEntry) -> String {
        switch entry {
        case .remote(let item):
            return [
                EchoBeanTheme.humanTitle(for: item),
                item.transcript ?? "",
                item.polishedTranscript ?? "",
                item.highlightNote ?? "",
                item.author ?? "",
                EchoBeanTheme.sourceDisplayName(item.platform ?? "")
            ]
            .joined(separator: " ")
            .lowercased()

        case .localAudio(let chunk):
            let badge = EchoBeanTheme.deviceDisplayBadge(chunk.deviceName, deviceType: chunk.deviceType)?.label ?? chunk.deviceName
            return [
                "录音",
                badge,
                EchoBeanTheme.formatLocalHHMM(chunk.recordedAt),
                chunk.highlightNote
            ]
            .joined(separator: " ")
            .lowercased()

        case .localClip(let clip):
            return [
                EchoBeanTheme.sourceDisplayName(clip.sourceApp),
                clip.note,
                clip.url
            ]
            .joined(separator: " ")
            .lowercased()
        }
    }
}

private struct RecordRowCard: View {
    let entry: RecordEntry

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            leadingIcon

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 6) {
                    Text(titleText)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(statusInfo.label)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(statusInfo.color.opacity(0.14), in: Capsule())
                        .foregroundStyle(statusInfo.color)
                }

                HStack(spacing: 6) {
                    Text(EchoBeanTheme.formatLocalHHMM(entry.date))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    if let metaPill = secondaryMetaText {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text(metaPill)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    if let deviceBadge = localDeviceBadge {
                        Label(deviceBadge.label, systemImage: deviceBadge.symbol)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(EchoBeanTheme.indigo.opacity(0.11), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.indigo)
                    }

                    if isHighlighted {
                        Label("重点", systemImage: "star.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.amber)
                    }
                }

                Text(previewText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if case .remote(let item) = entry, item.isProcessingActive {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(EchoBeanTheme.teal)
                            Text(item.displayStageLabel)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(EchoBeanTheme.teal)
                            Spacer()
                            if let pct = item.progressPct, pct > 0 {
                                Text("\(min(100, pct))%")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .foregroundStyle(EchoBeanTheme.teal)
                            }
                        }
                        if let pct = item.progressPct {
                            ProgressView(value: Double(min(100, max(5, pct))), total: 100.0)
                                .tint(EchoBeanTheme.teal)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(14)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private var leadingIcon: some View {
        let (symbol, tint): (String, Color) = {
            switch entry {
            case .remote(let item):
                switch item.kind.lowercased() {
                case "clip":
                    return (EchoBeanTheme.sourceSymbolName(item.platform ?? "web"), EchoBeanTheme.teal)
                case "highlight":
                    return ("star.fill", EchoBeanTheme.amber)
                default:
                    return ("waveform", EchoBeanTheme.teal)
                }
            case .localAudio:
                return ("waveform", EchoBeanTheme.amber)
            case .localClip(let clip):
                return (EchoBeanTheme.sourceSymbolName(clip.sourceApp), EchoBeanTheme.teal)
            }
        }()

        return Image(systemName: symbol)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 36, height: 36)
            .background(tint.opacity(0.12), in: Circle())
    }

    private var titleText: String {
        switch entry {
        case .remote(let item):
            return EchoBeanTheme.humanTitle(for: item)
        case .localAudio(let chunk):
            return "录音 · \(EchoBeanTheme.formatLocalHHMM(chunk.recordedAt))"
        case .localClip(let clip):
            let note = clip.note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty { return note }
            return "\(EchoBeanTheme.sourceDisplayName(clip.sourceApp))收藏 · \(EchoBeanTheme.formatLocalHHMM(clip.clippedAt))"
        }
    }

    private var secondaryMetaText: String? {
        switch entry {
        case .remote(let item):
            if item.kind.lowercased() == "clip" {
                let platform = EchoBeanTheme.sourceDisplayName(item.platform ?? "web")
                if let dur = item.durationSec, dur > 0 {
                    return "\(platform) · \(EchoBeanTheme.formatChineseDuration(dur))"
                }
                return platform
            }
            if let dur = item.durationSec, dur > 0 {
                return EchoBeanTheme.formatChineseDuration(dur)
            }
            return nil
        case .localAudio(let chunk):
            return EchoBeanTheme.formatChineseDuration(chunk.durationSec)
        case .localClip(let clip):
            return EchoBeanTheme.sourceDisplayName(clip.sourceApp)
        }
    }

    private var statusInfo: (label: String, color: Color) {
        switch entry {
        case .remote(let item):
            if item.isProcessingActive, !item.displayStageLabel.isEmpty {
                return (item.displayStageLabel, EchoBeanTheme.teal)
            }
            return EchoBeanTheme.plainRemoteStatus(item.status)
        case .localAudio(let chunk):
            return EchoBeanTheme.plainLocalStatus(chunk.status)
        case .localClip(let clip):
            return EchoBeanTheme.plainLocalStatus(clip.status)
        }
    }

    private var isHighlighted: Bool {
        entry.isHighlighted
    }

    private var localDeviceBadge: (label: String, symbol: String)? {
        guard case .localAudio(let chunk) = entry else { return nil }
        return EchoBeanTheme.deviceDisplayBadge(chunk.deviceName, deviceType: chunk.deviceType)
    }

    private var previewText: String {
        switch entry {
        case .remote(let item):
            let transcript = (item.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !transcript.isEmpty { return transcript }
            let note = (item.highlightNote ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty { return note }
            switch item.status.lowercased() {
            case "queued", "processing":
                return "正在整理文字内容…"
            case "error", "failed":
                return "点击查看并可重新整理文字"
            default:
                return "点击查看详情"
            }

        case .localAudio(let chunk):
            let note = chunk.highlightNote.trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty { return note }
            return chunk.status == .failed
                ? "暂未传到电脑，点击可重试同步"
                : "连上电脑后自动转为文字"

        case .localClip(let clip):
            return clip.status == .failed
                ? "暂未传到电脑，点击可重试同步"
                : "连上电脑后自动整理内容"
        }
    }
}
