import SwiftUI

struct SessionGroupCardView: View {
    let group: SessionGroup
    @ObservedObject var audioPlayer: AudioPlayerManager
    let isSelected: Bool
    let isSummarizing: Bool
    let isPolishing: Bool
    var isRetryingErrors: Bool = false
    let preferPolished: Bool
    let searchMatches: [GroupedSearchMatch]
    let mergeCandidates: [SessionGroup]

    let onOpenSession: (String?) -> Void
    let onOpenRead: (String?) -> Void
    let onPlayFrom: (String?) -> Void
    let onSummarize: () -> Void
    let onPolishSession: () -> Void
    let onPolishSegment: (String) -> Void
    var onRetryFailed: (() -> Void)? = nil
    var onRetranscribeSegment: ((String) -> Void)? = nil
    let onRename: (String) -> Void
    let onSplitAt: (String) -> Void
    let onMergeWith: (SessionGroup) -> Void
    let onCopyAllText: () -> Void
    let onAskAI: () -> Void

    @State private var isExpanded: Bool = false
    @State private var hoveredChapterTitle: String? = nil
    @State private var showRenamePopover: Bool = false
    @State private var renameDraft: String = ""

    private let chapterPalette: [Color] = [
        Color(red: 0.56, green: 0.80, blue: 0.76),
        Color(red: 0.67, green: 0.76, blue: 0.94),
        Color(red: 0.92, green: 0.80, blue: 0.57),
        Color(red: 0.82, green: 0.71, blue: 0.90),
        Color(red: 0.70, green: 0.84, blue: 0.68),
        Color(red: 0.93, green: 0.72, blue: 0.72)
    ]

    private var isPlayingThisSession: Bool {
        guard audioPlayer.isPlaying else { return false }
        if audioPlayer.queueSessionId == group.id { return true }
        if let pid = audioPlayer.playingSegmentId {
            return group.tasks.contains { $0.id == pid }
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            metaRow

            Text(group.displayTitle)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .contentShape(Rectangle())
                .onTapGesture { onOpenSession(nil) }

            Text(group.displaySummary)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .lineSpacing(2)
                .contentShape(Rectangle())
                .onTapGesture { onOpenSession(nil) }

            chapterAndHitStrip

            if !group.displayTopics.isEmpty {
                topicChipsRow
            }

            if !searchMatches.isEmpty {
                searchSnippetsSection
            }

            if isExpanded {
                compactSlicesList
            }

            footerRow
        }
        .padding(13)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(
                    isSelected ? DesignTokens.Colors.accent : DesignTokens.Colors.hairlineBorder,
                    lineWidth: isSelected ? 1.5 : 1
                )
        )
        .shadow(
            color: isSelected ? DesignTokens.Colors.accent.opacity(0.08) : Color.black.opacity(0.03),
            radius: isSelected ? 8 : 3,
            y: isSelected ? 2 : 1
        )
        .popover(isPresented: $showRenamePopover, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Text("重命名场次")
                    .font(.caption.weight(.semibold))
                TextField("输入会议或录音标题", text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                    .onSubmit { commitRename() }
                HStack {
                    Spacer()
                    Button("取消") { showRenamePopover = false }
                        .controlSize(.small)
                    Button("保存") { commitRename() }
                        .buttonStyle(.borderedProminent)
                        .tint(DesignTokens.Colors.accent)
                        .controlSize(.small)
                        .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12)
        }
    }

    private func commitRename() {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        showRenamePopover = false
        onRename(trimmed)
    }

    // MARK: - Subviews

    private var metaRow: some View {
        HStack(spacing: 5) {
            pillBadge(group.timeRangeLabel, fg: DesignTokens.Colors.accent, bg: DesignTokens.Colors.accent.opacity(0.11), bold: true)

            if let dev = group.primaryDeviceLabel {
                pillBadge(dev, fg: DesignTokens.Colors.indigo, bg: DesignTokens.Colors.indigo.opacity(0.10))
            }

            pillBadge("\(group.formattedDuration) · \(group.tasks.count) 片", fg: .secondary, bg: DesignTokens.Colors.subtleSurface)

            if group.highlightCount > 0 {
                pillBadge("★ \(group.highlightCount)", fg: DesignTokens.Colors.amber, bg: DesignTokens.Colors.amber.opacity(0.14), bold: true)
            }

            if group.polishedCount > 0 {
                pillBadge("已完善", fg: DesignTokens.Colors.accent, bg: DesignTokens.Colors.accent.opacity(0.08))
            }

            if group.errorCount > 0 {
                if isRetryingErrors {
                    HStack(spacing: 3) {
                        ProgressView().controlSize(.mini).scaleEffect(0.65)
                        Text("重试中")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(DesignTokens.Colors.coral)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(DesignTokens.Colors.coral.opacity(0.11))
                    .clipShape(Capsule())
                } else {
                    pillBadge(
                        "\(group.errorCount) 片失败",
                        fg: DesignTokens.Colors.coral,
                        bg: DesignTokens.Colors.coral.opacity(0.12),
                        bold: true
                    )
                    .help("有 \(group.errorCount) 个切片转写失败，点右侧菜单或进入详情可重试")
                }
            }

            if group.hasActiveProcessing {
                HStack(spacing: 3) {
                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                    Text("整理中")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(DesignTokens.Colors.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(DesignTokens.Colors.accent.opacity(0.09))
                .clipShape(Capsule())
            }

            Spacer(minLength: 4)

            if !searchMatches.isEmpty {
                Text("命中 \(searchMatches.count) 处")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(DesignTokens.Colors.accent)
                    .clipShape(Capsule())
            }

            Button {
                onPlayFrom(nil)
            } label: {
                Image(systemName: isPlayingThisSession ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(DesignTokens.Colors.accent)
            }
            .buttonStyle(.plain)
            .help(isPlayingThisSession ? "暂停播放" : "从头连播本场")

            Menu {
                Button("生成 / 刷新 AI 纪要") { onSummarize() }
                Button("AI 完善本场转写") { onPolishSession() }
                if group.errorCount > 0, let onRetryFailed {
                    Button("重试失败的 \(group.errorCount) 个切片") { onRetryFailed() }
                        .disabled(isRetryingErrors)
                }
                Divider()
                Button("重命名场次…") {
                    renameDraft = group.displayTitle
                    showRenamePopover = true
                }
                if !mergeCandidates.isEmpty {
                    Menu("合并到其他场次") {
                        ForEach(mergeCandidates) { other in
                            Button("\(other.timeRangeLabel) · \(other.displayTitle)") {
                                onMergeWith(other)
                            }
                        }
                    }
                }
                Divider()
                Button("复制整场全文") { onCopyAllText() }
                Button("针对本场问 AI") { onAskAI() }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private func pillBadge(_ text: String, fg: Color, bg: Color, bold: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: bold ? .semibold : .medium).monospacedDigit())
            .foregroundStyle(fg)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(bg)
            .clipShape(Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }

    private var chapterAndHitStrip: some View {
        let chapters = group.record?.chapters ?? []
        let totalSlices = max(1, group.tasks.count)

        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(group.startTime)
                Spacer()
                Text(hoveredChapterTitle ?? (chapters.isEmpty ? "点「生成纪要」自动分章" : "\(chapters.count) 个议题 · 点击色段跳播"))
                    .lineLimit(1)
                Spacer()
                Text(group.endTime)
            }
            .font(.system(size: 9.5).monospacedDigit())
            .foregroundStyle(.secondary)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    if chapters.isEmpty {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(DesignTokens.Colors.subtleSurface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 0.75)
                            )
                            .onTapGesture { onOpenRead(nil) }
                    } else {
                        let sumSlices = max(1, chapters.reduce(0) { $0 + max(1, $1.sliceCount) })
                        HStack(spacing: 1) {
                            ForEach(Array(chapters.enumerated()), id: \.element.id) { idx, ch in
                                let frac = CGFloat(max(1, ch.sliceCount)) / CGFloat(sumSlices)
                                Rectangle()
                                    .fill(chapterPalette[idx % chapterPalette.count].opacity(0.75))
                                    .frame(width: max(8, (geo.size.width - CGFloat(chapters.count - 1)) * frac))
                                    .contentShape(Rectangle())
                                    .onHover { hovering in
                                        hoveredChapterTitle = hovering ? "\(ch.startTime) \(ch.title)" : nil
                                    }
                                    .onTapGesture {
                                        onOpenRead(ch.startTaskId)
                                    }
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }

                    // Highlight dots
                    ForEach(Array(group.tasks.enumerated()), id: \.element.id) { idx, task in
                        if task.highlighted ?? (task.isHighlight || task.kind == "highlight") {
                            let ratio = totalSlices > 1 ? CGFloat(idx) / CGFloat(totalSlices - 1) : 0.5
                            Circle()
                                .fill(DesignTokens.Colors.amber)
                                .overlay(Circle().stroke(Color.white, lineWidth: 1))
                                .frame(width: 6, height: 6)
                                .position(x: max(4, min(geo.size.width - 4, geo.size.width * ratio)), y: geo.size.height / 2)
                                .allowsHitTesting(false)
                        }
                    }

                    // Search hit ticks
                    ForEach(searchMatches) { match in
                        let ratio = CGFloat(max(0, min(1, match.positionRatio)))
                        Rectangle()
                            .fill(DesignTokens.Colors.accent)
                            .frame(width: 3, height: geo.size.height)
                            .position(x: max(2, min(geo.size.width - 2, geo.size.width * ratio)), y: geo.size.height / 2)
                            .onTapGesture { onOpenRead(match.taskId) }
                    }
                }
            }
            .frame(height: 12)
        }
        .padding(.vertical, 2)
    }

    private var topicChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(Array(group.displayTopics.enumerated()), id: \.offset) { idx, topic in
                    Button {
                        let chapters = group.record?.chapters ?? []
                        let targetId = idx < chapters.count ? chapters[idx].startTaskId : nil
                        onOpenRead(targetId)
                    } label: {
                        Text("#\(topic)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.8))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(DesignTokens.Colors.subtleSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var searchSnippetsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            ForEach(searchMatches.prefix(3)) { match in
                Button {
                    onOpenRead(match.taskId)
                } label: {
                    HStack(alignment: .top, spacing: 6) {
                        Text(match.localHhmm)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(DesignTokens.Colors.accent)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(highlightedSnippet(match.snippet, term: match.matchedTerm))
                                .font(.system(size: 11))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if match.isBoundary || match.viaAlias != nil {
                                HStack(spacing: 4) {
                                    if let via = match.viaAlias {
                                        Text("词库 \(via)")
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(DesignTokens.Colors.indigo)
                                    }
                                    if match.isBoundary {
                                        Text("跨片命中")
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(DesignTokens.Colors.amber)
                                    }
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(DesignTokens.Colors.accent.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            if searchMatches.count > 3 {
                Button("查看本场其余 \(searchMatches.count - 3) 处命中 →") {
                    onOpenRead(searchMatches[3].taskId)
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(DesignTokens.Colors.accent)
                .buttonStyle(.plain)
                .padding(.top, 1)
            }
        }
    }

    private var compactSlicesList: some View {
        VStack(spacing: 0) {
            ForEach(Array(group.tasks.enumerated()), id: \.element.id) { idx, task in
                if idx > 0 {
                    let gap = SessionGrouper.silenceGapSeconds(between: group.tasks[idx - 1], and: task)
                    if gap >= 30 {
                        HStack(spacing: 6) {
                            Rectangle().fill(DesignTokens.Colors.hairlineBorder).frame(height: 0.75)
                            Text("静音跳过 \(SessionGrouper.formatDuration(gap))")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                                .fixedSize()
                            Rectangle().fill(DesignTokens.Colors.hairlineBorder).frame(height: 0.75)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(DesignTokens.Colors.subtleSurface.opacity(0.6))
                    }
                }

                let isPlayingRow = audioPlayer.playingSegmentId == task.id && audioPlayer.isPlaying
                let preview = task.effectiveTranscript(preferPolished: preferPolished)
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                HStack(spacing: 7) {
                    Button {
                        onPlayFrom(task.id)
                    } label: {
                        Image(systemName: isPlayingRow ? "pause.fill" : "play.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(DesignTokens.Colors.accent)
                            .frame(width: 14)
                    }
                    .buttonStyle(.plain)

                    Text(task.displayLocalTime)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .frame(width: 34, alignment: .leading)

                    if task.highlighted ?? (task.isHighlight || task.kind == "highlight") {
                        Text("★")
                            .font(.system(size: 10))
                            .foregroundStyle(DesignTokens.Colors.amber)
                    }

                    if task.isError {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9.5))
                            Text(task.cleanedError.map { "转写失败：\($0)" } ?? "转写失败")
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                        }
                        .foregroundStyle(DesignTokens.Colors.coral)
                    } else {
                        Text(preview.isEmpty ? "（无文本）" : preview)
                            .font(.system(size: 11.5))
                            .foregroundStyle(preview.isEmpty ? .secondary : .primary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if task.hasPolishedTranscript {
                        Image(systemName: "sparkles")
                            .font(.system(size: 9))
                            .foregroundStyle(DesignTokens.Colors.accent)
                            .help("已 AI 完善")
                    }

                    Text(SessionGrouper.formatDuration(task.durationSec ?? 0))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(isPlayingRow ? DesignTokens.Colors.accent.opacity(0.10) : Color.clear)
                .contentShape(Rectangle())
                .onTapGesture { onOpenRead(task.id) }
                .contextMenu {
                    Button("从这里连读并播放") {
                        onOpenRead(task.id)
                        onPlayFrom(task.id)
                    }
                    Button("AI 完善此切片") { onPolishSegment(task.id) }
                    if (task.hasAudio || task.isError), let onRetranscribeSegment {
                        Button("重新转写此切片") { onRetranscribeSegment(task.id) }
                    }
                    if idx > 0 {
                        Divider()
                        Button("从这里拆分成新场次") { onSplitAt(task.id) }
                    }
                }

                if idx < group.tasks.count - 1 {
                    Divider().opacity(0.5)
                }
            }
        }
        .background(DesignTokens.Colors.subtleSurface.opacity(0.35))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 0.75)
        )
    }

    private var footerRow: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(isExpanded ? "收起切片" : "展开 \(group.tasks.count) 片")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(DesignTokens.Colors.accent)
            }
            .buttonStyle(.plain)

            Spacer()

            if isSummarizing || isPolishing {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                    Text(isPolishing ? "完善中…" : "归纳中…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            } else if group.record?.usedLLM != true {
                Button {
                    onSummarize()
                } label: {
                    Label("生成纪要", systemImage: "sparkles")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DesignTokens.Colors.accent)
                }
                .buttonStyle(.plain)
            }

            Button {
                onOpenRead(nil)
            } label: {
                HStack(spacing: 3) {
                    Text("连读全文")
                    Image(systemName: "arrow.right")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 4)
        .overlay(
            Rectangle()
                .fill(DesignTokens.Colors.hairlineBorder)
                .frame(height: 0.75),
            alignment: .top
        )
    }

    private func highlightedSnippet(_ text: String, term: String) -> AttributedString {
        var attr = AttributedString(text)
        let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return attr }
        var searchStart = text.startIndex
        while let range = text.range(of: clean, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            if let attrRange = Range(range, in: attr) {
                attr[attrRange].backgroundColor = DesignTokens.Colors.amber.opacity(0.32)
                attr[attrRange].font = .system(size: 11, weight: .semibold)
            }
            searchStart = range.upperBound
        }
        return attr
    }
}
