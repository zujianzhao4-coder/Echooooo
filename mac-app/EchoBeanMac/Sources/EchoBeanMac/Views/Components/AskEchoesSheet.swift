import AppKit
import SwiftUI

private struct AskStarterPrompt: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String
    let icon: String
    let color: Color
}

private struct AskConversationTurn: Identifiable {
    let id = UUID()
    let question: String
    let response: AskMemoryResponse
}

struct AskEchoesSheet: View {
    @ObservedObject var appState: AppState
    var initialQuestion: String? = nil
    var scopedSessionId: String? = nil
    var scopedSessionTitle: String? = nil
    let onSelectCitation: (AskCitationItem) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var question: String = ""
    @State private var selectedDays: Int = 90
    @State private var includeObsidian: Bool = true
    @State private var isAsking: Bool = false
    @State private var turns: [AskConversationTurn] = []
    @State private var errorMessage: String?
    @State private var copiedTurnId: UUID? = nil
    @State private var hoveredCitationId: String?
    @State private var didAutoSubmitInitial: Bool = false
    @State private var askTask: Task<Void, Never>? = nil
    @FocusState private var isInputFocused: Bool

    private var latestResponse: AskMemoryResponse? {
        turns.last?.response
    }

    private let starterPrompts: [AskStarterPrompt] = [
        AskStarterPrompt(
            title: "最近我标了哪些重点？",
            subtitle: "跨天汇总星标片段与高光灵感",
            icon: "star.fill",
            color: DesignTokens.Colors.amber
        ),
        AskStarterPrompt(
            title: "帮我整理近期的待办事项",
            subtitle: "梳理对话与笔记里提到的任务与跟进项",
            icon: "checklist",
            color: DesignTokens.Colors.accent
        ),
        AskStarterPrompt(
            title: "结合 Obsidian 笔记，梳理近期核心想法",
            subtitle: "融合语音记忆与 Obsidian 知识库提炼主题脉络",
            icon: "book.closed.fill",
            color: DesignTokens.Colors.indigo
        )
    ]

    private let dayOptions: [(label: String, days: Int)] = [
        ("近 30 天", 30),
        ("近 90 天", 90),
        ("近 1 年", 365)
    ]

    var body: some View {
        VStack(spacing: 0) {
            spotlightInputHeader

            if let scopeTitle = scopedSessionTitle, scopedSessionId != nil {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack.fill")
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.Colors.accent)
                    Text("仅在当前场次内检索：\(scopeTitle)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                .background(DesignTokens.Colors.accent.opacity(0.09))
            }

            Rectangle()
                .fill(DesignTokens.Colors.hairlineBorder)
                .frame(height: 1)

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if turns.isEmpty && !isAsking && errorMessage == nil {
                            starterPromptsSection
                        } else {
                            ForEach(Array(turns.enumerated()), id: \.element.id) { idx, turn in
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 7) {
                                        Image(systemName: "person.fill")
                                            .font(.caption2)
                                            .foregroundStyle(DesignTokens.Colors.accent)
                                        Text(turn.question)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .textSelection(.enabled)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(DesignTokens.Colors.accent.opacity(0.09))
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                                    answerCard(turn.response, turnId: turn.id)

                                    if idx == turns.count - 1 {
                                        if let followups = turn.response.suggestedFollowups, !followups.isEmpty, !isAsking {
                                            suggestedFollowupsStrip(followups)
                                        }
                                        citationsSection(turn.response.citations)
                                    }
                                }
                                .id(turn.id)
                            }

                            if isAsking {
                                loadingStateCard
                                    .id("ask-loading-anchor")
                            }
                            if let errorMessage {
                                errorStateCard(errorMessage)
                                    .id("ask-error-anchor")
                            }
                        }
                    }
                    .padding(20)
                }
                .onChange(of: turns.count) { _, _ in
                    if let lastId = turns.last?.id {
                        withAnimation(.easeOut(duration: 0.2)) {
                            scrollProxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: isAsking) { _, asking in
                    if asking {
                        withAnimation(.easeOut(duration: 0.2)) {
                            scrollProxy.scrollTo("ask-loading-anchor", anchor: .bottom)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DesignTokens.Colors.windowBackground)

            Rectangle()
                .fill(DesignTokens.Colors.hairlineBorder)
                .frame(height: 1)

            footerBar
        }
        .frame(width: 670, height: 580)
        .background(DesignTokens.Colors.windowBackground)
        .onAppear {
            if !didAutoSubmitInitial,
               let preset = initialQuestion?.trimmingCharacters(in: .whitespacesAndNewlines),
               !preset.isEmpty {
                didAutoSubmitInitial = true
                submitQuery(queryOverride: preset)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                isInputFocused = true
            }
        }
        .onDisappear {
            askTask?.cancel()
            askTask = nil
        }
    }

    // MARK: - Top Spotlight Input Bar

    private var spotlightInputHeader: some View {
        VStack(spacing: 10) {
            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(EchoTheme.heroGradient)
                        .frame(width: 32, height: 32)
                        .shadow(color: DesignTokens.Colors.accent.opacity(0.24), radius: 5, y: 1.5)
                    Image(systemName: "sparkles")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }

                TextField(turns.isEmpty ? "问问过去的自己：项目进展、某次讨论、关键词…" : "继续追问（支持多轮上下文）…", text: $question)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .medium))
                    .focused($isInputFocused)
                    .onSubmit {
                        submitQuery()
                    }

                if (!question.isEmpty || !turns.isEmpty) && !isAsking {
                    Button {
                        question = ""
                        turns = []
                        errorMessage = nil
                        isInputFocused = true
                    } label: {
                        Image(systemName: turns.isEmpty ? "xmark.circle.fill" : "arrow.counterclockwise.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(turns.isEmpty ? "清空输入" : "开启新对话")
                }

                Button {
                    submitQuery()
                } label: {
                    HStack(spacing: 5) {
                        if isAsking {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 11.5, weight: .bold))
                        }
                        Text(isAsking ? "检索中" : "提问")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .frame(height: 30)
                    .background(EchoTheme.recordIdleGradient)
                    .clipShape(Capsule(style: .continuous))
                    .opacity(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isAsking ? 0.45 : 1.0)
                }
                .buttonStyle(.plain)
                .disabled(isAsking || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(DesignTokens.Colors.subtleSurface)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("关闭 (Esc)")
            }

            HStack(spacing: 8) {
                Text("检索范围")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(dayOptions, id: \.days) { option in
                    let active = selectedDays == option.days
                    Button {
                        selectedDays = option.days
                        if let lastQ = turns.last?.question {
                            turns.removeLast()
                            submitQuery(queryOverride: lastQ)
                        }
                    } label: {
                        Text(option.label)
                            .font(.caption.weight(active ? .semibold : .medium))
                            .foregroundStyle(active ? DesignTokens.Colors.accent : .secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(active ? DesignTokens.Colors.accent.opacity(0.12) : DesignTokens.Colors.subtleSurface)
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(active ? DesignTokens.Colors.accent.opacity(0.28) : DesignTokens.Colors.nestedBorder, lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(isAsking)
                }

                Rectangle()
                    .fill(DesignTokens.Colors.nestedBorder)
                    .frame(width: 1, height: 12)

                Button {
                    includeObsidian.toggle()
                    if let lastQ = turns.last?.question {
                        turns.removeLast()
                        submitQuery(queryOverride: lastQ)
                    }
                } label: {
                    HStack(spacing: 4.5) {
                        Image(systemName: "book.closed.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text("联合检索 Obsidian")
                            .font(.caption.weight(includeObsidian ? .semibold : .medium))
                        if includeObsidian {
                            Circle()
                                .fill(DesignTokens.Colors.indigo)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .foregroundStyle(includeObsidian ? DesignTokens.Colors.indigo : .secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(includeObsidian ? DesignTokens.Colors.indigo.opacity(0.13) : DesignTokens.Colors.subtleSurface)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                includeObsidian ? DesignTokens.Colors.indigo.opacity(0.32) : DesignTokens.Colors.nestedBorder,
                                lineWidth: 0.75
                            )
                    )
                }
                .buttonStyle(.plain)
                .disabled(isAsking)
                .help(includeObsidian ? "已开启 Obsidian 知识库联合检索，点击关闭" : "点击开启 Obsidian 知识库联合检索")

                Spacer(minLength: 6)

                Text("Ask My Echoes · ⌘J")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(DesignTokens.Colors.cardBackground)
    }

    // MARK: - Starter Prompts (Empty State)

    private var starterPromptsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text("跨天检索声纹记忆与 Obsidian 笔记")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                Text("同时搜索历史语音转写、重点标记、每日总结与本地 Obsidian 知识库；无需云端 API 也可 ¥0 离线作答，配置模型后自动启用 AI 提炼。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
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
                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
            )

            Text("快捷灵感提问")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 2)

            VStack(spacing: 9) {
                ForEach(starterPrompts) { prompt in
                    Button {
                        question = prompt.title
                        submitQuery()
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(prompt.color.opacity(0.13))
                                    .frame(width: 34, height: 34)
                                Image(systemName: prompt.icon)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(prompt.color)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(prompt.title)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                                Text(prompt.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer(minLength: 8)

                            Image(systemName: "arrow.right")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(DesignTokens.Colors.cardBackground)
                                .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 6, y: 1.5)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Loading & Error States

    private var loadingStateCard: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
                .tint(DesignTokens.Colors.accent)
            Text(includeObsidian ? "正在联查近 \(selectedDays) 天语音记忆与 Obsidian 笔记…" : "正在翻阅近 \(selectedDays) 天的本地声纹与每日总结…")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
            Text(includeObsidian ? "匹配时间线、高光标记与本地 Markdown 笔记出处" : "匹配时间线、高光标记与关键词出处")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
        )
    }

    private func errorStateCard(_ message: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16))
                .foregroundStyle(DesignTokens.Colors.coral)

            VStack(alignment: .leading, spacing: 3) {
                Text("暂时无法完成检索")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button("重试") {
                submitQuery()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.coral.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.coral.opacity(0.24), lineWidth: 1)
        )
    }

    // MARK: - Answer Card

    private func answerCard(_ res: AskMemoryResponse, turnId: UUID) -> some View {
        let isLLM = res.mode.lowercased() == "llm"
        let isCopied = copiedTurnId == turnId

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isLLM ? "sparkles" : "waveform.and.magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isLLM ? DesignTokens.Colors.indigo : DesignTokens.Colors.accent)

                Text("回声解答")
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)

                StatusPill(
                    text: isLLM ? "AI 提炼" : "本地检索 · ¥0",
                    color: isLLM ? DesignTokens.Colors.indigo : DesignTokens.Colors.accent,
                    icon: isLLM ? "sparkles" : "bolt.shield.fill"
                )

                if let obsMatched = res.obsidianMatched, obsMatched > 0 {
                    StatusPill(
                        text: "Obsidian +\(obsMatched)",
                        color: DesignTokens.Colors.indigo,
                        icon: "book.closed.fill"
                    )
                }

                Spacer(minLength: 8)

                Button {
                    appState.copyToClipboard(res.answer, label: "回声解答")
                    copiedTurnId = turnId
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        if copiedTurnId == turnId {
                            copiedTurnId = nil
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                        Text(isCopied ? "已复制" : "复制")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(isCopied ? DesignTokens.Colors.accent : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(DesignTokens.Colors.subtleSurface)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(EchoTheme.editorialWash)

            Rectangle()
                .fill(DesignTokens.Colors.nestedBorder)
                .frame(height: 1)

            Text(res.answer)
                .font(.system(size: 13.5))
                .lineSpacing(5)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 9, y: 2)
        )
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
        )
    }

    // MARK: - Citations List

    private func citationsSection(_ citations: [AskCitationItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("引用出处")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !citations.isEmpty {
                    Text("\(citations.count) 条")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(DesignTokens.Colors.accent.opacity(0.11))
                        .clipShape(Capsule())
                }
                Spacer(minLength: 4)
                if !citations.isEmpty {
                    Text(citations.contains(where: \.isObsidian) ? "点击跳转原文或打开 Obsidian 笔记" : "点击跳转对应日期与原文")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if citations.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("没有匹配的历史片段，试试换个关键词或切换到「近 1 年」。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DesignTokens.Colors.subtleSurface)
                )
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(citations) { citation in
                        citationCard(citation)
                    }
                }
            }
        }
    }

    private func citationCard(_ citation: AskCitationItem) -> some View {
        let isHovered = hoveredCitationId == citation.id
        let toneColor = citationAccentColor(for: citation.kind)

        return Button {
            onSelectCitation(citation)
            if !citation.isObsidian {
                dismiss()
            }
        } label: {
            HStack(alignment: .top, spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(toneColor.opacity(0.13))
                        .frame(width: 30, height: 30)
                    Image(systemName: citation.kindIconName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(toneColor)
                }
                .padding(.top, 1)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if citation.isObsidian {
                            HStack(spacing: 3.5) {
                                Image(systemName: "book.closed.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text("Obsidian 笔记")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .foregroundStyle(toneColor)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 2)
                            .background(toneColor.opacity(0.12))
                            .clipShape(Capsule())

                            Text(citation.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Spacer(minLength: 4)

                            if !citation.date.isEmpty {
                                Text(citation.date)
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text(citation.time.isEmpty || citation.time == "每日总结" ? citation.date : "\(citation.date) · \(citation.time)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(toneColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(toneColor.opacity(0.10))
                                .clipShape(Capsule())

                            Text(citation.kindDisplayLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)

                            Text(citation.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Spacer(minLength: 4)
                        }
                    }

                    if !citation.snippet.isEmpty {
                        Text(citation.snippet)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                VStack {
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.right.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(isHovered ? toneColor : Color.secondary.opacity(0.45))
                    Spacer(minLength: 0)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground)
                    .shadow(
                        color: isHovered ? DesignTokens.Elevation.selectedShadowColor : DesignTokens.Elevation.cardShadowColor,
                        radius: isHovered ? 9 : 5,
                        y: isHovered ? 2.5 : 1.5
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        isHovered ? (citation.isObsidian ? toneColor.opacity(0.42) : DesignTokens.Colors.hoverBorder) : DesignTokens.Colors.hairlineBorder,
                        lineWidth: 1
                    )
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
        }
        .buttonStyle(.plain)
        .help(citation.isObsidian ? "在 Obsidian 中打开此笔记（未安装时在访达中定位）" : "跳转至该日期与记录")
        .onHover { hovering in
            if hovering {
                hoveredCitationId = citation.id
            } else if hoveredCitationId == citation.id {
                hoveredCitationId = nil
            }
        }
    }

    private func citationAccentColor(for kind: String) -> Color {
        switch kind.lowercased() {
        case "highlight": return DesignTokens.Colors.amber
        case "clip": return DesignTokens.Colors.indigo
        case "summary": return DesignTokens.Colors.indigo
        case "obsidian": return DesignTokens.Colors.indigo
        default: return DesignTokens.Colors.accent
        }
    }

    static func openObsidianCitation(_ citation: AskCitationItem) {
        let rawURL = (citation.obsidianURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPath = (citation.sourcePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if !rawURL.isEmpty,
           let url = URL(string: rawURL),
           NSWorkspace.shared.urlForApplication(toOpen: url) != nil,
           NSWorkspace.shared.open(url) {
            return
        }

        if !rawPath.isEmpty {
            let fileURL = URL(fileURLWithPath: rawPath)
            if FileManager.default.fileExists(atPath: rawPath) {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                return
            }
        }

        if !rawURL.isEmpty, let url = URL(string: rawURL) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Footer Bar

    private var footerBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.Colors.accent)
                Text("本地隐私检索")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Text("↵ 提问 · Esc 关闭")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .background(DesignTokens.Colors.subtleSurface)
    }

    // MARK: - Suggested Follow-Ups & Action

    private func suggestedFollowupsStrip(_ followups: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("继续追问")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            FlowLayout(spacing: 6) {
                ForEach(followups, id: \.self) { item in
                    Button {
                        question = item
                        submitQuery()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.system(size: 9.5))
                            Text(item)
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(DesignTokens.Colors.indigo)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(DesignTokens.Colors.indigo.opacity(0.10))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func submitQuery(queryOverride: String? = nil) {
        let isUsingDraft = (queryOverride == nil)
        let raw = queryOverride ?? question
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAsking else { return }

        let historyPayload: [ChatHistoryMessage] = turns.flatMap { turn in
            [
                ChatHistoryMessage(role: "user", content: turn.question),
                ChatHistoryMessage(role: "assistant", content: turn.response.answer)
            ]
        }

        if isUsingDraft {
            question = ""
        }
        isAsking = true
        errorMessage = nil

        askTask?.cancel()
        askTask = Task {
            defer {
                isAsking = false
                askTask = nil
            }
            do {
                let res = try await appState.askMemories(
                    question: trimmed,
                    history: historyPayload,
                    days: selectedDays,
                    limit: 8,
                    includeObsidian: scopedSessionId == nil ? includeObsidian : false,
                    sessionId: scopedSessionId
                )
                guard !Task.isCancelled else { return }
                turns.append(AskConversationTurn(question: trimmed, response: res))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
                if isUsingDraft && question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    question = trimmed
                }
            }
        }
    }
}
