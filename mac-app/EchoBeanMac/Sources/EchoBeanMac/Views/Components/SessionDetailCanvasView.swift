import SwiftUI

enum SessionCanvasSubTab: String, CaseIterable, Identifiable {
    case outline = "纪要大纲"
    case read = "连读全文"
    case highlights = "仅看重点"

    var id: String { rawValue }
}

struct SessionDetailCanvasView: View {
    let group: SessionGroup
    @ObservedObject var appState: AppState
    @ObservedObject var audioPlayer: AudioPlayerManager
    @Binding var subTab: SessionCanvasSubTab
    @Binding var focusTaskId: String?
    let externalSearchQuery: String
    let onAskSessionAI: (String?) -> Void
    let onBackToDaily: () -> Void

    @State private var showFindBar: Bool = false
    @State private var findQuery: String = ""
    @State private var onlyMatchingSlices: Bool = false
    @State private var activeMatchIndex: Int = 0
    @State private var editingTask: TaskItem? = nil
    @State private var editDraftText: String = ""
    @State private var learnAlias: String = ""
    @State private var learnCanonical: String = ""
    @State private var isSavingEdit: Bool = false
    @FocusState private var isFindFocused: Bool

    private let chapterAccentColors: [Color] = [
        DesignTokens.Colors.accent,
        DesignTokens.Colors.indigo,
        DesignTokens.Colors.amber,
        Color.purple,
        Color.green,
        Color.pink
    ]

    private var effectiveFindTerm: String {
        let local = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !local.isEmpty { return local }
        return externalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matchingTaskIds: [String] {
        let q = effectiveFindTerm.lowercased()
        guard !q.isEmpty else { return [] }
        return group.tasks.compactMap { t in
            let hay = [
                t.effectiveTranscript(preferPolished: appState.preferPolishedTranscript),
                t.transcript ?? "",
                t.highlightNote ?? ""
            ].joined(separator: " ").lowercased()
            return hay.contains(q) ? t.id : nil
        }
    }

    private var displayedReadTasks: [TaskItem] {
        var list = group.tasks
        if subTab == .highlights {
            list = list.filter { appState.isTaskHighlighted($0) }
        }
        if onlyMatchingSlices, !effectiveFindTerm.isEmpty {
            let hitSet = Set(matchingTaskIds)
            list = list.filter { hitSet.contains($0.id) }
        }
        return list
    }

    private var isSummarizing: Bool {
        appState.summarizingSessionIds.contains(group.id)
    }

    private var isPolishing: Bool {
        appState.polishingSessionIds.contains(group.id)
    }

    private var currentPlayingIndex: Int {
        if let pid = audioPlayer.playingSegmentId,
           let idx = group.tasks.firstIndex(where: { $0.id == pid }) {
            return idx
        }
        if let fid = focusTaskId,
           let idx = group.tasks.firstIndex(where: { $0.id == fid }) {
            return idx
        }
        return 0
    }

    private var elapsedSessionSec: Double {
        let idx = currentPlayingIndex
        let prior = group.tasks.prefix(idx).reduce(0.0) { $0 + max(0, $1.durationSec ?? 0) }
        if idx < group.tasks.count, audioPlayer.playingSegmentId == group.tasks[idx].id {
            return prior + max(0, audioPlayer.currentTime)
        }
        return prior
    }

    var body: some View {
        VStack(spacing: 0) {
            actionToolbar
            Divider()

            if group.errorCount > 0 {
                failedSlicesBanner
                Divider()
            }

            if appState.pendingGlossaryCount > 0 {
                pendingGlossaryBanner
                Divider()
            }

            if showFindBar {
                findBar
                Divider()
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if subTab == .outline {
                            outlineContent
                        } else {
                            continuousReadContent
                        }
                    }
                    .padding(18)
                }
                .background(DesignTokens.Colors.cardBackground)
                .onAppear {
                    if let fid = focusTaskId, !fid.isEmpty {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                proxy.scrollTo(fid, anchor: .center)
                            }
                        }
                    }
                }
                .onChange(of: focusTaskId) { _, newId in
                    guard let newId, !newId.isEmpty else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(newId, anchor: .center)
                    }
                }
                .onChange(of: subTab) { _, _ in
                    if let fid = focusTaskId, !fid.isEmpty {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                proxy.scrollTo(fid, anchor: .center)
                            }
                        }
                    }
                }
            }

            Divider()
            unifiedPlayerBar
        }
        .background(
            Button("") {
                showFindBar.toggle()
                if showFindBar {
                    if subTab == .outline { subTab = .read }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        isFindFocused = true
                    }
                }
            }
            .keyboardShortcut("f", modifiers: .command)
            .labelsHidden()
            .frame(width: 0, height: 0)
            .opacity(0.001)
            .accessibilityHidden(true)
        )
        .sheet(item: $editingTask) { task in
            editTranscriptSheet(task)
        }
        .task {
            if appState.glossaryTerms.isEmpty {
                await appState.loadGlossary()
            }
        }
    }

    // MARK: - Toolbar

    private var actionToolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(SessionCanvasSubTab.allCases) { tab in
                    let active = subTab == tab
                    let label = tab == .highlights ? "仅看重点 (\(group.highlightCount))" : tab.rawValue
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            subTab = tab
                        }
                    } label: {
                        Text(label)
                            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? .primary : .secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4.5)
                            .background(active ? DesignTokens.Colors.cardBackground : Color.clear)
                            .clipShape(Capsule())
                            .shadow(color: active ? Color.black.opacity(0.06) : .clear, radius: 2, y: 1)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2.5)
            .background(DesignTokens.Colors.subtleSurface)
            .clipShape(Capsule())

            Spacer(minLength: 4)

            if subTab != .outline {
                Button {
                    appState.preferPolishedTranscript.toggle()
                } label: {
                    Text(appState.preferPolishedTranscript ? "AI 完善版" : "原始逐字稿")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(appState.preferPolishedTranscript ? DesignTokens.Colors.accent : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(appState.preferPolishedTranscript ? DesignTokens.Colors.accent.opacity(0.11) : DesignTokens.Colors.subtleSurface)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("在原始 ASR 文本与 AI 完善版之间切换（原稿始终保留）")
            }

            Button {
                showFindBar.toggle()
                if showFindBar {
                    if subTab == .outline { subTab = .read }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { isFindFocused = true }
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(showFindBar ? DesignTokens.Colors.accent : .secondary)
                    .padding(5)
                    .background(showFindBar ? DesignTokens.Colors.accent.opacity(0.11) : Color.clear)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("场次内查找 (⌘F)")

            Button {
                appState.showGlossarySheet = true
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "character.book.closed")
                        .font(.system(size: 11))
                    Text("词库")
                        .font(.system(size: 11, weight: .medium))
                    if appState.pendingGlossaryCount > 0 {
                        Text("\(appState.pendingGlossaryCount)")
                            .font(.system(size: 9, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(DesignTokens.Colors.amber)
                            .clipShape(Capsule())
                    }
                }
                .foregroundStyle(.primary.opacity(0.85))
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(DesignTokens.Colors.subtleSurface)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("管理个人词库与日常学习词条")

            Button {
                Task { await appState.polishSession(group.id, force: false) }
            } label: {
                HStack(spacing: 4) {
                    if isPolishing {
                        ProgressView().controlSize(.mini).scaleEffect(0.65)
                    } else {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 10.5))
                    }
                    Text(isPolishing ? "完善中…" : "AI 完善")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(DesignTokens.Colors.accent)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(DesignTokens.Colors.accent.opacity(0.11))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isPolishing)
            .help("先转录后可选完善：用 LLM 去口癖、纠错并提炼专有名词（保留原稿）")

            Button {
                onAskSessionAI(nil)
            } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(DesignTokens.Colors.accent)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("针对本场录音问 AI (⌘J)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(DesignTokens.Colors.windowBackground.opacity(0.7))
    }

    private var failedSlicesBanner: some View {
        let isRetrying = appState.retranscribingSessionIds.contains(group.id)
        return HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(DesignTokens.Colors.coral)
            Text("本场有 \(group.errorCount) 个切片转写失败，恢复环境后可批量重试转写。")
                .font(.caption)
                .foregroundStyle(.primary.opacity(0.88))
                .lineLimit(1)
            Spacer()
            if isRetrying {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                    Text("重试中…")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.coral)
                }
            } else {
                Button("重试失败切片") {
                    Task { await appState.retranscribeFailedInSession(group) }
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.coral)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(DesignTokens.Colors.coral.opacity(0.10))
    }

    private var pendingGlossaryBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lightbulb.fill")
                .font(.caption)
                .foregroundStyle(DesignTokens.Colors.amber)
            Text("AI 在精修与归纳中发现了 \(appState.pendingGlossaryCount) 个专有名词建议，采纳后以后转写与搜索更准。")
                .font(.caption)
                .foregroundStyle(.primary.opacity(0.88))
                .lineLimit(1)
            Spacer()
            Button("查看并采纳") {
                appState.showGlossarySheet = true
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.amber)
            .controlSize(.mini)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(DesignTokens.Colors.amber.opacity(0.10))
    }

    private var findBar: some View {
        let hits = matchingTaskIds
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("在当前场次中查找…", text: $findQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isFindFocused)
                .onSubmit { stepMatch(1) }

            if !effectiveFindTerm.isEmpty {
                Text(hits.isEmpty ? "0 命中" : "\(min(activeMatchIndex + 1, hits.count)) / \(hits.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }

            Button { stepMatch(-1) } label: {
                Image(systemName: "chevron.up").font(.caption2)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(hits.isEmpty)

            Button { stepMatch(1) } label: {
                Image(systemName: "chevron.down").font(.caption2)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(hits.isEmpty)

            Toggle("仅看命中", isOn: $onlyMatchingSlices)
                .toggleStyle(.checkbox)
                .controlSize(.mini)
                .font(.caption2)

            Button {
                findQuery = ""
                onlyMatchingSlices = false
                showFindBar = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(DesignTokens.Colors.subtleSurface.opacity(0.8))
    }

    private func stepMatch(_ delta: Int) {
        let hits = matchingTaskIds
        guard !hits.isEmpty else { return }
        activeMatchIndex = (activeMatchIndex + delta + hits.count) % hits.count
        focusTaskId = hits[activeMatchIndex]
        if subTab == .outline { subTab = .read }
    }

    // MARK: - Outline Tab

    private var outlineContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(group.displayTitle)
                        .font(.system(size: 18, weight: .bold))
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        Task { await appState.summarizeSession(group.id, force: true) }
                    } label: {
                        HStack(spacing: 4) {
                            if isSummarizing {
                                ProgressView().controlSize(.mini).scaleEffect(0.7)
                            } else {
                                Image(systemName: "sparkles")
                                    .font(.caption2)
                            }
                            Text(group.record?.usedLLM == true ? "刷新纪要" : "生成 AI 纪要")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isSummarizing)
                }

                HStack(spacing: 8) {
                    Text(group.timeRangeLabel)
                    Text("·")
                    Text("\(group.formattedDuration)（\(group.tasks.count) 片）")
                    if group.polishedCount > 0 {
                        Text("·")
                        Text("已完善 \(group.polishedCount)/\(group.tasks.count)")
                            .foregroundStyle(DesignTokens.Colors.accent)
                    }
                    if group.savedSilenceSec >= 30 {
                        Text("·")
                        Text("已省静音 \(SessionGrouper.formatDuration(group.savedSilenceSec))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            // Summary callout
            VStack(alignment: .leading, spacing: 6) {
                Text("核心摘要")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.accent)
                Text(group.displaySummary)
                    .font(.system(size: 13))
                    .lineSpacing(4)
                    .textSelection(.enabled)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.Colors.accent.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.accent.opacity(0.18), lineWidth: 1)
            )

            // Chapters
            let chapters = group.record?.chapters ?? []
            if chapters.isEmpty {
                VStack(spacing: 10) {
                    Text("尚未生成本场议题章节")
                        .font(.subheadline.weight(.semibold))
                    Text("点击下方按钮把 \(group.tasks.count) 个切片自动归纳为议题章节、要点和待办，并顺便提取专有名词。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    HStack(spacing: 10) {
                        Button {
                            Task { await appState.summarizeSession(group.id, force: true) }
                        } label: {
                            Label("生成本场 AI 纪要", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DesignTokens.Colors.accent)
                        .disabled(isSummarizing)

                        Button("直接连读全文") {
                            subTab = .read
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
                .background(DesignTokens.Colors.subtleSurface.opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    Text("议题章节（点击跳转原文与音频）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ForEach(Array(chapters.enumerated()), id: \.element.id) { idx, ch in
                        let accent = chapterAccentColors[idx % chapterAccentColors.count]
                        Button {
                            focusTaskId = ch.startTaskId
                            subTab = .read
                            appState.playSessionQueue(group: group, startingAt: ch.startTaskId)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(ch.title)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("\(ch.startTime)–\(ch.endTime) · \(ch.sliceCount) 片")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                ForEach(Array(ch.bullets.enumerated()), id: \.offset) { _, b in
                                    HStack(alignment: .top, spacing: 6) {
                                        Text("•")
                                            .foregroundStyle(accent)
                                        Text(b)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.primary.opacity(0.86))
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                            }
                            .padding(11)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(DesignTokens.Colors.windowBackground)
                            .overlay(
                                Rectangle()
                                    .fill(accent)
                                    .frame(width: 3),
                                alignment: .leading
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Todos
            let todos = group.record?.todos ?? []
            if !todos.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Text("本场待办（\(todos.count)）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(todos) { todo in
                        let checked = group.record?.todoStates[todo.text] ?? todo.done
                        Button {
                            Task { await appState.toggleSessionTodo(group.id, todoText: todo.text, done: !checked) }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(checked ? DesignTokens.Colors.accent : .secondary)
                                Text(todo.text)
                                    .font(.system(size: 12.5))
                                    .strikethrough(checked)
                                    .foregroundStyle(checked ? .secondary : .primary)
                                Spacer()
                            }
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(12)
                .background(DesignTokens.Colors.subtleSurface.opacity(0.4))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    // MARK: - Continuous Read Tab

    private var continuousReadContent: some View {
        let items = displayedReadTasks
        return VStack(alignment: .leading, spacing: 4) {
            Text(
                subTab == .highlights
                    ? "仅显示标星片段（\(items.count) / \(group.tasks.count)），点击段落跳播"
                    : "已按顺序拼为连续全文 · 左侧时间戳为原切片边界 · 右键可单段精修、修订学习或拆分场次"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.bottom, 6)

            if items.isEmpty {
                Text(subTab == .highlights ? "本场还没有标星重点片段。" : "没有匹配当前查找词的片段。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, task in
                    if subTab == .read && !onlyMatchingSlices && idx > 0 {
                        let gap = SessionGrouper.silenceGapSeconds(between: items[idx - 1], and: task)
                        if gap >= 30 {
                            HStack(spacing: 8) {
                                Rectangle().fill(DesignTokens.Colors.hairlineBorder).frame(height: 1)
                                Text("静音跳过 \(SessionGrouper.formatDuration(gap))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                                Rectangle().fill(DesignTokens.Colors.hairlineBorder).frame(height: 1)
                            }
                            .padding(.vertical, 6)
                        }
                    }

                    let isPlayingRow = audioPlayer.playingSegmentId == task.id && audioPlayer.isPlaying
                    let isFocused = focusTaskId == task.id || audioPlayer.playingSegmentId == task.id
                    let isPolishingRow = appState.polishingSegmentIds.contains(task.id)
                    let displayText = task.effectiveTranscript(preferPolished: appState.preferPolishedTranscript)
                        .trimmingCharacters(in: .whitespacesAndNewlines)

                    HStack(alignment: .top, spacing: 12) {
                        Button {
                            focusTaskId = task.id
                            appState.playSessionQueue(group: group, startingAt: task.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 3) {
                                    Text(task.displayLocalTime)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(isPlayingRow ? DesignTokens.Colors.accent : .secondary)
                                    if appState.isTaskHighlighted(task) {
                                        Text("★")
                                            .font(.system(size: 10))
                                            .foregroundStyle(DesignTokens.Colors.amber)
                                    }
                                }
                                if isPlayingRow {
                                    Label("播放中", systemImage: "waveform")
                                        .font(.system(size: 9))
                                        .foregroundStyle(DesignTokens.Colors.accent)
                                } else if isPolishingRow {
                                    ProgressView().controlSize(.mini).scaleEffect(0.6)
                                }
                            }
                            .frame(width: 52, alignment: .leading)
                            .padding(.top, 2)
                        }
                        .buttonStyle(.plain)

                        VStack(alignment: .leading, spacing: 4) {
                            if task.isError && displayText.isEmpty {
                                HStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(DesignTokens.Colors.coral)
                                    Text(task.cleanedError.map { "转写失败：\($0)" } ?? "该切片转写失败")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(DesignTokens.Colors.coral)
                                        .lineLimit(2)
                                    Spacer(minLength: 4)
                                    if appState.retranscribingIds.contains(task.id) {
                                        ProgressView().controlSize(.mini).scaleEffect(0.7)
                                    } else if task.hasAudio {
                                        Button("重试转写") {
                                            Task { await appState.retranscribeSegment(task.id) }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Text(highlightedText(displayText.isEmpty ? "（无转写文本）" : displayText, term: effectiveFindTerm))
                                    .font(.system(size: 13.5))
                                    .lineSpacing(5)
                                    .foregroundStyle(displayText.isEmpty ? .secondary : .primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            if let note = task.highlightNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                                Text("备注：\(note)")
                                    .font(.caption)
                                    .foregroundStyle(DesignTokens.Colors.amber)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(DesignTokens.Colors.amber.opacity(0.10))
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }

                            if appState.preferPolishedTranscript && task.hasPolishedTranscript {
                                Text("AI 完善\(task.polishModel.map { $0.isEmpty ? "" : " · \($0)" } ?? "")")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(DesignTokens.Colors.accent.opacity(0.8))
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isFocused ? DesignTokens.Colors.accent.opacity(0.09) : Color.clear)
                    )
                    .id(task.id)
                    .contextMenu {
                        Button("从这里连播") {
                            focusTaskId = task.id
                            appState.playSessionQueue(group: group, startingAt: task.id)
                        }
                        Button("AI 完善此段") {
                            Task { await appState.polishSegment(task.id) }
                        }
                        if task.hasAudio || task.isError {
                            Button("重新转写此段") {
                                Task { await appState.retranscribeSegment(task.id) }
                            }
                        }
                        Button("编辑文本并教给词库…") {
                            editDraftText = displayText
                            learnAlias = ""
                            learnCanonical = ""
                            editingTask = task
                        }
                        Button(appState.isTaskHighlighted(task) ? "取消重点" : "标为重点") {
                            appState.toggleHighlight(for: task)
                        }
                        if let fullIdx = group.tasks.firstIndex(where: { $0.id == task.id }), fullIdx > 0 {
                            Divider()
                            Button("从这里拆分成新场次") {
                                Task { await appState.splitSession(group.id, atTaskId: task.id) }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Unified Player Bar

    private var unifiedPlayerBar: some View {
        let total = max(1, group.totalDurationSec)
        let idx = min(currentPlayingIndex, max(0, group.tasks.count - 1))
        let currentTask = group.tasks.isEmpty ? nil : group.tasks[idx]
        let isPlayingSession = audioPlayer.isPlaying && currentTask.map { audioPlayer.playingSegmentId == $0.id } == true
        let progress = min(1.0, max(0.0, elapsedSessionSec / total))

        return HStack(spacing: 10) {
            Button {
                guard idx > 0 else { return }
                let prev = group.tasks[idx - 1]
                focusTaskId = prev.id
                appState.playSessionQueue(group: group, startingAt: prev.id)
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(idx > 0 ? Color.primary : Color.secondary.opacity(0.4))
            .disabled(idx == 0)

            Button {
                appState.playSessionQueue(group: group, startingAt: currentTask?.id)
            } label: {
                Image(systemName: isPlayingSession ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(DesignTokens.Colors.accent)
            }
            .buttonStyle(.plain)

            Button {
                guard idx + 1 < group.tasks.count else { return }
                let next = group.tasks[idx + 1]
                focusTaskId = next.id
                appState.playSessionQueue(group: group, startingAt: next.id)
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(idx + 1 < group.tasks.count ? Color.primary : Color.secondary.opacity(0.4))
            .disabled(idx + 1 >= group.tasks.count)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(
                        currentTask.map { "当前片段 \($0.displayLocalTime)（第 \(idx + 1) / \(group.tasks.count) 片 · 自动续播）" }
                            ?? "暂无片段"
                    )
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    Spacer()
                    Text("\(SessionGrouper.formatDuration(elapsedSessionSec)) / \(group.formattedDuration)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(DesignTokens.Colors.hairlineBorder)
                        Capsule()
                            .fill(DesignTokens.Colors.accent)
                            .frame(width: max(4, geo.size.width * CGFloat(progress)))
                    }
                }
                .frame(height: 5)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(DesignTokens.Colors.windowBackground)
    }

    // MARK: - Edit & Teach Glossary Sheet

    private func editTranscriptSheet(_ task: TaskItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("修订片段文本（\(task.displayLocalTime)）")
                .font(.headline)
            Text("修订会保存为完善版，原始语音转写始终保留。可选填一组「错词 → 正确词」教给个人词库。")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $editDraftText)
                .font(.system(size: 13))
                .frame(height: 150)
                .padding(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
                )

            HStack(spacing: 8) {
                TextField("原文误写（可选，如 giub）", text: $learnAlias)
                    .textFieldStyle(.roundedBorder)
                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("正确写法（可选，如 GitHub）", text: $learnCanonical)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Spacer()
                Button("取消") { editingTask = nil }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSavingEdit)
                Button(isSavingEdit ? "保存中…" : "保存") {
                    let text = editDraftText
                    let alias = learnAlias.trimmingCharacters(in: .whitespacesAndNewlines)
                    let canon = learnCanonical.trimmingCharacters(in: .whitespacesAndNewlines)
                    isSavingEdit = true
                    Task {
                        let ok = await appState.saveEditedTranscript(
                            segmentId: task.id,
                            polishedText: text,
                            learnAlias: alias.isEmpty ? nil : alias,
                            learnCanonical: canon.isEmpty ? nil : canon
                        )
                        isSavingEdit = false
                        if ok {
                            editingTask = nil
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
                .disabled(isSavingEdit)
            }
        }
        .padding(18)
        .frame(width: 500)
    }

    private func highlightedText(_ text: String, term: String) -> AttributedString {
        var attr = AttributedString(text)
        let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return attr }
        var start = text.startIndex
        while let range = text.range(of: clean, options: [.caseInsensitive], range: start..<text.endIndex) {
            if let attrRange = Range(range, in: attr) {
                attr[attrRange].backgroundColor = DesignTokens.Colors.amber.opacity(0.35)
            }
            start = range.upperBound
        }
        return attr
    }
}
