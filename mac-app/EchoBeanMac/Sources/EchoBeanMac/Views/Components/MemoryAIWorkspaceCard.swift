import SwiftUI

/// AI-Native Single-Item Detail modules for `WorkbenchView.singleReadCanvas`:
/// 1. Cover Thumbnail + Live 6-Stage Processing Progress Banner
/// 2. Structured AI Insights Card (one-liner, key points, golden quotes, action items, tags, flippable flashcards)
/// 3. Per-Memory Multi-Turn AI Follow-Up Chat
/// 4. Related Historical Memories
struct MemoryAIWorkspaceCard: View {
    let task: TaskItem
    @ObservedObject var appState: AppState
    let onJumpToRelated: (RelatedMemoryItem) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Flashcard state
    @State private var activeFlashcardIndex: Int = 0
    @State private var isFlashcardFlipped: Bool = false

    // Per-memory chat state
    @State private var chatMessages: [ChatHistoryMessage] = []
    @State private var chatInput: String = ""
    @State private var isSendingChat: Bool = false
    @State private var chatError: String? = nil
    @State private var chatModeLabel: String? = nil
    @State private var suggestedFollowups: [String] = []

    // Related memories state
    @State private var relatedMemories: [RelatedMemoryItem] = []
    @State private var isLoadingRelated: Bool = false

    private let quickChatPrompts: [String] = [
        "提炼核心观点",
        "列出行动项",
        "写一段复盘笔记",
        "延伸思考"
    ]

    private let pipelineStages: [(key: String, label: String)] = [
        ("queued", "排队"),
        ("resolving_url", "解析"),
        ("fetching_metadata", "封面"),
        ("extracting_audio", "音轨"),
        ("transcribing", "转写"),
        ("generating_insights", "洞察")
    ]

    private var insights: SegmentInsights? {
        appState.insightsForTask(task)
    }

    private var isGeneratingInsights: Bool {
        appState.generatingInsightsIds.contains(task.id)
    }

    private var isDone: Bool {
        let s = task.status.lowercased()
        return s == "done" || s == "completed"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 1. Cover Thumbnail (when available)
            if let coverStr = task.coverUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
               !coverStr.isEmpty,
               let coverURL = URL(string: coverStr),
               coverURL.scheme?.hasPrefix("http") == true {
                coverThumbnailCard(coverURL)
            }

            // 2. Live 6-Stage Processing Progress Banner
            if task.isProcessingActive {
                liveStageProgressBanner
            }

            // 3. Structured AI Insights Card
            if isDone {
                insightsSectionCard
                perMemoryChatCard
                relatedMemoriesSection
            }
        }
        .onChange(of: task.id) { _, _ in
            resetPerTaskState()
        }
        .task(id: "\(task.id)_\(task.status)") {
            guard isDone else {
                relatedMemories = []
                return
            }
            isLoadingRelated = true
            let items = await appState.fetchRelatedMemories(for: task.id, limit: 5)
            if !Task.isCancelled {
                relatedMemories = items
                isLoadingRelated = false
            }
        }
    }

    // MARK: - 1. Cover Thumbnail

    private func coverThumbnailCard(_ url: URL) -> some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity)
                    .frame(height: 168)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                            .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
                    )
            case .empty:
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .fill(DesignTokens.Colors.subtleSurface)
                    .frame(height: 120)
                    .overlay {
                        ProgressView().controlSize(.small)
                    }
            case .failure:
                EmptyView()
            @unknown default:
                EmptyView()
            }
        }
    }

    // MARK: - 2. Live 6-Stage Pipeline Banner

    private var liveStageProgressBanner: some View {
        let currentStageKey = (task.stage ?? task.status).lowercased()
        let activeIdx = resolvedStageIndex(for: currentStageKey)
        let pct = min(100, max(5, task.progressPct ?? ((activeIdx + 1) * 16)))

        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(DesignTokens.Colors.accent)
                Text(task.displayStageLabel.isEmpty ? "正在整理与 AI 提炼..." : task.displayStageLabel)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text("\(pct)%")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(DesignTokens.Colors.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(DesignTokens.Colors.accent.opacity(0.12))
                    .clipShape(Capsule())
            }

            ProgressView(value: Double(pct), total: 100.0)
                .progressViewStyle(.linear)
                .tint(DesignTokens.Colors.accent)

            HStack(spacing: 6) {
                ForEach(Array(pipelineStages.enumerated()), id: \.offset) { idx, st in
                    let completed = idx < activeIdx
                    let current = idx == activeIdx
                    HStack(spacing: 3) {
                        Image(systemName: completed ? "checkmark.circle.fill" : (current ? "record.circle" : "circle"))
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(st.label)
                            .font(.system(size: 10.5, weight: current ? .semibold : .medium))
                    }
                    .foregroundStyle(completed || current ? DesignTokens.Colors.accent : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(current ? DesignTokens.Colors.accent.opacity(0.12) : Color.clear)
                    )
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                        .fill(EchoTheme.editorialWash)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.accent.opacity(0.28), lineWidth: 1)
        )
    }

    private func resolvedStageIndex(for stage: String) -> Int {
        switch stage {
        case "queued", "pending": return 0
        case "resolving_url": return 1
        case "fetching_metadata": return 2
        case "extracting_audio": return 3
        case "transcribing", "processing", "running": return 4
        case "generating_insights", "exporting": return 5
        default: return 1
        }
    }

    // MARK: - 3. Structured AI Insights Card

    private var insightsSectionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(EchoTheme.heroGradient)
                        .frame(width: 26, height: 26)
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text("AI 深度洞察")
                        .font(.system(size: 14.5, weight: .bold, design: .rounded))
                    if let mode = insights?.mode, !mode.isEmpty {
                        Text(mode.lowercased() == "llm" ? "AI 结构化提炼" : "本地极速提炼")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    Task {
                        _ = await appState.generateSegmentInsights(task.id, force: insights != nil)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isGeneratingInsights {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: insights == nil ? "sparkles" : "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                        }
                        Text(isGeneratingInsights ? "提炼中..." : (insights == nil ? "生成 AI 洞察" : "刷新洞察"))
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(insights == nil ? .white : DesignTokens.Colors.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(insights == nil ? AnyShapeStyle(EchoTheme.recordIdleGradient) : AnyShapeStyle(DesignTokens.Colors.accent.opacity(0.11)))
                    )
                }
                .buttonStyle(.plain)
                .disabled(isGeneratingInsights)
            }

            if let ins = insights, ins.isMeaningful {
                // One-liner hero summary
                let oneLiner = ins.oneLiner.trimmingCharacters(in: .whitespacesAndNewlines)
                if !oneLiner.isEmpty {
                    Text(oneLiner)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineSpacing(4.5)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(DesignTokens.Colors.subtleSurface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(DesignTokens.Colors.accent.opacity(0.20), lineWidth: 1)
                        )
                }

                // Key points
                if !ins.keyPoints.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("核心要点")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(Array(ins.keyPoints.enumerated()), id: \.offset) { idx, pt in
                            HStack(alignment: .top, spacing: 8) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                    .frame(width: 18, height: 18)
                                    .background(DesignTokens.Colors.accent.opacity(0.12))
                                    .clipShape(Circle())
                                    .padding(.top, 1)
                                Text(pt)
                                    .font(.system(size: 13))
                                    .lineSpacing(4)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }

                // Golden Quotes
                if !ins.goldenQuotes.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("金句摘录")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(Array(ins.goldenQuotes.enumerated()), id: \.offset) { _, quote in
                            HStack(alignment: .top, spacing: 9) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(DesignTokens.Colors.amber)
                                    .frame(width: 3)
                                Text("“\(quote)”")
                                    .font(.system(size: 13, weight: .medium))
                                    .italic()
                                    .lineSpacing(4)
                                    .foregroundStyle(.primary.opacity(0.92))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    appState.copyToClipboard(quote, label: "金句")
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("复制金句")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(DesignTokens.Colors.amber.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                    }
                }

                // Action Items
                if !ins.actionItems.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text("可执行行动项")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("复制全部") {
                                let md = ins.actionItems.map { "- [ ] \($0)" }.joined(separator: "\n")
                                appState.copyToClipboard(md, label: "行动项")
                            }
                            .buttonStyle(.link)
                            .font(.caption2)
                        }
                        ForEach(Array(ins.actionItems.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .top, spacing: 7) {
                                Image(systemName: "checkmark.square")
                                    .font(.caption)
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                    .padding(.top, 2)
                                Text(item)
                                    .font(.system(size: 13))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }

                // Interactive Flippable Flashcards
                if !ins.flashcards.isEmpty {
                    flashcardsWidget(ins.flashcards)
                }

                // Tags
                if !ins.tags.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(ins.tags, id: \.self) { raw in
                            let tag = raw.hasPrefix("#") ? raw : "#\(raw)"
                            Text(tag)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(DesignTokens.Colors.indigo)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(DesignTokens.Colors.indigo.opacity(0.10))
                                .clipShape(Capsule())
                        }
                    }
                }
            } else {
                Text("点击右上角「生成 AI 洞察」，自动提炼一句话核心、关键观点、金句摘录、行动项与互动记忆闪卡。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                        .fill(EchoTheme.editorialWash)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
        )
    }

    private func flashcardsWidget(_ cards: [MemoryFlashcard]) -> some View {
        let safeIndex = min(max(0, activeFlashcardIndex), max(0, cards.count - 1))
        let card = cards[safeIndex]

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("记忆闪卡（点击翻面）", systemImage: "rectangle.portrait.on.rectangle.portrait.angled.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.indigo)
                Spacer()
                if cards.count > 1 {
                    HStack(spacing: 6) {
                        Button {
                            activeFlashcardIndex = (safeIndex - 1 + cards.count) % cards.count
                            isFlashcardFlipped = false
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.caption2.weight(.semibold))
                                .frame(width: 22, height: 22)
                                .background(DesignTokens.Colors.subtleSurface)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)

                        Text("\(safeIndex + 1)/\(cards.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Button {
                            activeFlashcardIndex = (safeIndex + 1) % cards.count
                            isFlashcardFlipped = false
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .frame(width: 22, height: 22)
                                .background(DesignTokens.Colors.subtleSurface)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Button {
                if reduceMotion {
                    isFlashcardFlipped.toggle()
                } else {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                        isFlashcardFlipped.toggle()
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(isFlashcardFlipped ? "背面 · 核心解答" : "正面 · 自测提问")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(isFlashcardFlipped ? DesignTokens.Colors.accent : DesignTokens.Colors.indigo)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background((isFlashcardFlipped ? DesignTokens.Colors.accent : DesignTokens.Colors.indigo).opacity(0.12))
                            .clipShape(Capsule())
                        Spacer()
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Text(isFlashcardFlipped ? card.back : card.front)
                        .font(.system(size: 13.5, weight: isFlashcardFlipped ? .regular : .semibold))
                        .lineSpacing(4.5)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(13)
                .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(isFlashcardFlipped ? DesignTokens.Colors.accent.opacity(0.06) : DesignTokens.Colors.subtleSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                            isFlashcardFlipped ? DesignTokens.Colors.accent.opacity(0.32) : DesignTokens.Colors.indigo.opacity(0.24),
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 4. Per-Memory AI Follow-Up Chat

    private var perMemoryChatCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.text.bubble.right.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.accent)
                Text("与这条记忆对话")
                    .font(.headline)
                if let mode = chatModeLabel, !mode.isEmpty {
                    StatusPill(
                        text: mode.lowercased() == "llm" ? "AI 对话" : "本地检索",
                        color: mode.lowercased() == "llm" ? DesignTokens.Colors.indigo : DesignTokens.Colors.accent
                    )
                }
                Spacer()
                if !chatMessages.isEmpty {
                    Button("清空") {
                        chatMessages = []
                        suggestedFollowups = []
                        chatError = nil
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }

            // Quick starter pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickChatPrompts, id: \.self) { prompt in
                        Button {
                            sendChatMessage(prompt)
                        } label: {
                            Text(prompt)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DesignTokens.Colors.accent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4.5)
                                .background(DesignTokens.Colors.accent.opacity(0.09))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isSendingChat)
                    }
                }
            }

            // Message Thread
            if !chatMessages.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(chatMessages) { msg in
                        let isUser = msg.role == "user"
                        HStack {
                            if isUser { Spacer(minLength: 36) }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(msg.content)
                                    .font(.system(size: 13))
                                    .lineSpacing(4)
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                                if !isUser {
                                    HStack {
                                        Spacer()
                                        Button {
                                            appState.copyToClipboard(msg.content, label: "AI 回复")
                                        } label: {
                                            Label("复制", systemImage: "doc.on.doc")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isUser ? DesignTokens.Colors.accent.opacity(0.13) : DesignTokens.Colors.subtleSurface)
                            )
                            if !isUser { Spacer(minLength: 24) }
                        }
                    }
                }
            }

            if isSendingChat {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("正在结合本条内容与关联记忆思考…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let err = chatError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            // Suggested Follow-Ups
            if !suggestedFollowups.isEmpty && !isSendingChat {
                FlowLayout(spacing: 6) {
                    ForEach(suggestedFollowups, id: \.self) { followUp in
                        Button {
                            sendChatMessage(followUp)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.turn.down.right")
                                    .font(.system(size: 9.5))
                                Text(followUp)
                                    .font(.caption2.weight(.medium))
                            }
                            .foregroundStyle(DesignTokens.Colors.indigo)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(DesignTokens.Colors.indigo.opacity(0.09))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Input Row
            HStack(spacing: 8) {
                TextField("针对这条内容追问（如：帮我提炼成发群里的 3 点结论）…", text: $chatInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(DesignTokens.Colors.subtleSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .onSubmit {
                        let q = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !q.isEmpty { sendChatMessage(q) }
                    }

                Button {
                    let q = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !q.isEmpty { sendChatMessage(q) }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(
                            chatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSendingChat
                                ? Color.secondary.opacity(0.4)
                                : DesignTokens.Colors.accent
                        )
                }
                .buttonStyle(.plain)
                .disabled(chatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSendingChat)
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

    // MARK: - 5. Related Historical Memories

    @ViewBuilder
    private var relatedMemoriesSection: some View {
        if isLoadingRelated || !relatedMemories.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.indigo)
                    Text("相关历史记忆")
                        .font(.headline)
                    Spacer()
                    if isLoadingRelated {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("\(relatedMemories.count) 条关联")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(spacing: 8) {
                    ForEach(relatedMemories) { item in
                        Button {
                            onJumpToRelated(item)
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(item.date)
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(DesignTokens.Colors.indigo)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(DesignTokens.Colors.indigo.opacity(0.10))
                                            .clipShape(Capsule())

                                        if let plat = item.platform, !plat.isEmpty {
                                            Text(ASREngineCatalog.platformDisplayName(plat))
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.secondary)
                                        }

                                        Text(item.title)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                    }

                                    if !item.snippet.isEmpty {
                                        Text(item.snippet)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }

                                    if !item.sharedTerms.isEmpty {
                                        HStack(spacing: 4) {
                                            ForEach(item.sharedTerms.prefix(4), id: \.self) { term in
                                                Text(term)
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(DesignTokens.Colors.accent)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1.5)
                                                    .background(DesignTokens.Colors.accent.opacity(0.08))
                                                    .clipShape(Capsule())
                                            }
                                        }
                                    }
                                }
                                Spacer(minLength: 6)
                                Image(systemName: "arrow.up.right.circle")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(10)
                            .background(DesignTokens.Colors.subtleSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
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
    }

    // MARK: - Helpers

    private func sendChatMessage(_ rawQuestion: String) {
        let q = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isSendingChat else { return }

        let targetTaskId = task.id
        let historySnapshot = chatMessages
        chatMessages.append(ChatHistoryMessage(role: "user", content: q))
        chatInput = ""
        chatError = nil
        isSendingChat = true

        Task {
            defer {
                if task.id == targetTaskId {
                    isSendingChat = false
                }
            }
            do {
                let res = try await appState.chatWithSegment(targetTaskId, question: q, history: historySnapshot)
                guard task.id == targetTaskId else { return }
                chatModeLabel = res.mode
                chatMessages.append(ChatHistoryMessage(role: "assistant", content: res.answer))
                suggestedFollowups = res.suggestedFollowups
            } catch {
                guard task.id == targetTaskId else { return }
                chatError = error.localizedDescription
            }
        }
    }

    private func resetPerTaskState() {
        activeFlashcardIndex = 0
        isFlashcardFlipped = false
        chatMessages = []
        chatInput = ""
        chatError = nil
        chatModeLabel = nil
        suggestedFollowups = []
        isSendingChat = false
    }
}
