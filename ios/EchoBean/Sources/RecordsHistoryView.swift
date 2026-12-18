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
    @State private var hasProbableURLInPasteboard = false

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
                            Task {
                                if let selectedCalendarDate {
                                    let key = Self.isoDayFormatter.string(from: selectedCalendarDate)
                                    selectedDateDailyResponse = await syncManager.fetchRemoteDaily(for: key)
                                } else {
                                    await syncManager.fetchRemoteDailyAndTasks(includePastDays: true)
                                }
                            }
                        } label: {
                            if syncManager.isFetchingDaily {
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
        UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { result in
            DispatchQueue.main.async {
                if case .success(let patterns) = result, patterns.contains(.probableWebURL) {
                    hasProbableURLInPasteboard = true
                } else {
                    hasProbableURLInPasteboard = false
                }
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

        return Group {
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

            Spacer()

            Button("查看全部日期") {
                selectedCalendarDate = nil
                selectedDateDailyResponse = nil
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(EchoBeanTheme.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
                        selectedCalendarDate = nil
                        selectedDateDailyResponse = nil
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
                        selectedCalendarDate = picked
                        showCalendarSheet = false
                        let key = Self.isoDayFormatter.string(from: picked)
                        Task {
                            selectedDateDailyResponse = await syncManager.fetchRemoteDaily(for: key)
                        }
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
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.footnote.weight(.bold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
                .padding(.top, 4)

            ForEach(items) { entry in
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
            }
        }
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
