import EchoBeanCore
import SwiftUI
import UIKit

private struct MobileAskStarterPrompt: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String
    let icon: String
    let tint: Color
}

private struct MobileAskTurn: Identifiable {
    let id = UUID()
    let question: String
    let response: MobileAskMemoryResponse
}

/// Mobile "问问过去" (Ask My Echoes) sheet:
/// - Connected to Mac: calls `POST /api/ask` with `include_obsidian: true` and multi-turn `history`.
/// - Offline away from Mac: gracefully searches local `SyncQueueStore` audio, highlights, clips, and cached transcripts.
struct AskEchoesMobileView: View {
    @Environment(\.dismiss) private var dismiss

    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController
    var initialQuery: String = ""
    let onShowToast: (String) -> Void

    @State private var question: String = ""
    @State private var didApplyInitialQuery: Bool = false
    @State private var selectedDays: Int = 90
    @State private var isAsking: Bool = false
    @State private var askTask: Task<Void, Never>? = nil
    @State private var turns: [MobileAskTurn] = []
    @State private var copiedTurnId: UUID? = nil
    @FocusState private var isInputFocused: Bool

    private let dayOptions: [(label: String, days: Int)] = [
        ("近 30 天", 30),
        ("近 90 天", 90),
        ("近 1 年", 365)
    ]

    private let starterPrompts: [MobileAskStarterPrompt] = [
        MobileAskStarterPrompt(
            title: "最近我标了哪些重点？",
            subtitle: "汇总星标录音与高光灵感时刻",
            icon: "star.fill",
            tint: EchoBeanTheme.amber
        ),
        MobileAskStarterPrompt(
            title: "帮我整理近期的待办事项",
            subtitle: "梳理对话与笔记里提到的行动项",
            icon: "checklist",
            tint: EchoBeanTheme.teal
        ),
        MobileAskStarterPrompt(
            title: "总结这周聊过的核心想法",
            subtitle: "跨录音与 Obsidian 笔记提炼脉络",
            icon: "lightbulb.fill",
            tint: EchoBeanTheme.indigo
        )
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                inputHeaderCard

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if turns.isEmpty && !isAsking {
                            starterSection
                        } else {
                            ForEach(Array(turns.enumerated()), id: \.element.id) { idx, turn in
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "person.fill")
                                            .font(.caption2)
                                            .foregroundStyle(EchoBeanTheme.teal)
                                        Text(turn.question)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(EchoBeanTheme.teal.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                                    answerCard(turn.response, turnId: turn.id)

                                    if idx == turns.count - 1 {
                                        if let followups = turn.response.suggestedFollowups, !followups.isEmpty, !isAsking {
                                            ScrollView(.horizontal, showsIndicators: false) {
                                                HStack(spacing: 7) {
                                                    ForEach(followups, id: \.self) { item in
                                                        Button(item) {
                                                            question = item
                                                            submitQuery()
                                                        }
                                                        .font(.caption.weight(.semibold))
                                                        .padding(.horizontal, 10)
                                                        .padding(.vertical, 6)
                                                        .background(EchoBeanTheme.indigo.opacity(0.12), in: Capsule())
                                                        .foregroundStyle(EchoBeanTheme.indigo)
                                                    }
                                                }
                                            }
                                        }
                                        citationsSection(turn.response.citations)
                                    }
                                }
                            }
                            if isAsking {
                                loadingCard
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
            }
            .background(EchoBeanTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle("问问过去")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                let trimmed = initialQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                if !didApplyInitialQuery && !trimmed.isEmpty {
                    didApplyInitialQuery = true
                    question = trimmed
                    submitQuery()
                }
            }
            .onChange(of: initialQuery) { _, newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                askTask?.cancel()
                askTask = nil
                isAsking = false
                didApplyInitialQuery = true
                question = trimmed
                submitQuery()
            }
            .onDisappear {
                askTask?.cancel()
                askTask = nil
                isAsking = false
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }
                if !turns.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("新对话") {
                            askTask?.cancel()
                            askTask = nil
                            isAsking = false
                            turns = []
                            question = ""
                            copiedTurnId = nil
                        }
                        .font(.subheadline.weight(.medium))
                        .disabled(isAsking)
                    }
                }
            }
        }
    }

    // MARK: - Top Query Input Header

    private var inputHeaderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.teal)

                TextField(turns.isEmpty ? "问问过去的自己或 Obsidian 笔记…" : "继续追问（支持多轮上下文）…", text: $question)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .focused($isInputFocused)
                    .onSubmit {
                        submitQuery()
                    }

                if !question.isEmpty && !isAsking {
                    Button {
                        question = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    submitQuery()
                } label: {
                    Group {
                        if isAsking {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.caption.weight(.bold))
                        }
                    }
                    .frame(width: 30, height: 30)
                    .background(EchoBeanTheme.teal, in: Circle())
                    .foregroundStyle(.white)
                    .opacity(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isAsking ? 0.45 : 1)
                }
                .buttonStyle(.plain)
                .disabled(isAsking || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
            )

            HStack(spacing: 8) {
                ForEach(dayOptions, id: \.days) { option in
                    let active = selectedDays == option.days
                    Button {
                        selectedDays = option.days
                        if let lastQ = turns.last?.question {
                            question = lastQ
                            turns.removeLast()
                            submitQuery()
                        }
                    } label: {
                        Text(option.label)
                            .font(.caption.weight(active ? .semibold : .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                active ? EchoBeanTheme.teal : EchoBeanTheme.cardBackground,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    active ? EchoBeanTheme.teal : EchoBeanTheme.cardBorder,
                                    lineWidth: 1
                                )
                            )
                            .foregroundStyle(active ? .white : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(isAsking)
                    .opacity(isAsking ? 0.55 : 1.0)
                }

                Spacer()

                HStack(spacing: 5) {
                    Circle()
                        .fill(syncManager.connectionState.isConnected ? Color.green : EchoBeanTheme.amber)
                        .frame(width: 7, height: 7)
                    Text(syncManager.connectionState.isConnected ? "Mac + Obsidian" : "手机离线检索")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(EchoBeanTheme.subtleSurface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(EchoBeanTheme.hairline)
                .frame(height: 1)
        }
    }

    // MARK: - Starter Prompts

    private var starterSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: syncManager.connectionState.isConnected ? "sparkles" : "iphone.gen3")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.teal)
                    Text(syncManager.connectionState.isConnected
                         ? "跨语音记忆与 Obsidian 笔记提问"
                         : "离线检索本机录音与重点笔记")
                        .font(.subheadline.weight(.bold))
                }

                Text(syncManager.connectionState.isConnected
                     ? "已连接 Mac，可直接向过去全部语音转写、每日总结和 Obsidian 笔记发问。"
                     : "未连 Mac 时，仍可即时搜索手机本地录音队列、重点备注与已缓存的文字记录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
            )

            Text("快捷提问")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            ForEach(starterPrompts) { prompt in
                Button {
                    question = prompt.title
                    submitQuery()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: prompt.icon)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(prompt.tint)
                            .frame(width: 34, height: 34)
                            .background(prompt.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(prompt.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(prompt.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Image(systemName: "arrow.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(13)
                    .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Loading & Answer

    private var loadingCard: some View {
        VStack(spacing: 10) {
            ProgressView()
                .tint(EchoBeanTheme.teal)
            Text(syncManager.connectionState.isConnected
                 ? "正在检索近 \(selectedDays) 天语音与 Obsidian 笔记…"
                 : "正在搜索手机本地录音与重点记录…")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private func answerCard(_ res: MobileAskMemoryResponse, turnId: UUID) -> some View {
        let isCopied = (copiedTurnId == turnId)
        let modeBadge: (text: String, color: Color) = {
            switch res.mode.lowercased() {
            case "llm":
                return ("Mac + Obsidian · AI", EchoBeanTheme.indigo)
            case "offline_local":
                return ("手机离线检索", EchoBeanTheme.amber)
            case "server_error":
                return ("Mac 服务端异常", EchoBeanTheme.coral)
            default:
                return ("Mac 本地检索 · ¥0", EchoBeanTheme.teal)
            }
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(modeBadge.color)
                Text("回声解答")
                    .font(.subheadline.weight(.bold))

                Text(modeBadge.text)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(modeBadge.color.opacity(0.14), in: Capsule())
                    .foregroundStyle(modeBadge.color)

                Spacer()

                Button {
                    UIPasteboard.general.string = res.answer
                    copiedTurnId = turnId
                    onShowToast("已复制回答")
                    Task {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        if copiedTurnId == turnId {
                            copiedTurnId = nil
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        Text(isCopied ? "已复制" : "复制")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.teal)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Text(res.answer)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineSpacing(5)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private func citationsSection(_ citations: [MobileAskCitationItem]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text("引用出处")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                if !citations.isEmpty {
                    Text("\(citations.count) 条")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
                        .foregroundStyle(EchoBeanTheme.teal)
                }
            }
            .padding(.leading, 4)

            if citations.isEmpty {
                Text("未找到匹配的片段，可尝试换个关键词或扩大时间范围。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                ForEach(citations) { citation in
                    if citation.isObsidian {
                        Button {
                            let textToCopy = citation.snippet.isEmpty ? citation.title : "\(citation.title)\n\(citation.snippet)"
                            UIPasteboard.general.string = textToCopy
                            onShowToast("已复制 Obsidian 引用摘要（可在 Mac 端直接打开笔记）")
                        } label: {
                            citationCard(citation)
                        }
                        .buttonStyle(.plain)
                    } else {
                        NavigationLink {
                            RecordDetailView(
                                initialEntry: resolveRecordEntry(for: citation),
                                syncManager: syncManager,
                                playbackController: playbackController,
                                onShowToast: onShowToast
                            )
                        } label: {
                            citationCard(citation)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func resolveRecordEntry(for citation: MobileAskCitationItem) -> RecordEntry {
        let tid = citation.taskId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tid.isEmpty {
            if let remote = syncManager.remoteHistoryTasks.first(where: { $0.id == tid })
                ?? syncManager.remoteTasks.first(where: { $0.id == tid }) {
                return .remote(remote)
            }
            if let audio = syncManager.recentAudioChunks.first(where: { $0.chunkId.uuidString == tid }) {
                return .localAudio(audio)
            }
            if let clip = syncManager.recentClips.first(where: { $0.clipId.uuidString == tid }) {
                return .localClip(clip)
            }
        }
        return .remote(
            RemoteSegmentItem(
                id: tid.isEmpty ? citation.id : tid,
                kind: citation.kind,
                status: "done",
                title: citation.title,
                localHHMM: citation.time.isEmpty ? nil : citation.time,
                sourceURL: nil,
                author: nil,
                platform: nil,
                transcript: citation.snippet,
                isHighlight: citation.kind.lowercased() == "highlight",
                createdAt: citation.date.isEmpty ? nil : "\(citation.date)T12:00:00Z"
            )
        )
    }

    private func citationCard(_ citation: MobileAskCitationItem) -> some View {
        let tint = citationTint(for: citation)

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: citation.kindIconName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(citation.time.isEmpty ? citation.date : "\(citation.date) · \(citation.time)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(tint)
                    Text(citation.kindDisplayLabel)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                Text(citation.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if !citation.snippet.isEmpty {
                    Text(citation.snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .lineSpacing(3)
                }
            }

            Image(systemName: citation.isObsidian ? "doc.on.doc" : "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
        .padding(13)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private func citationTint(for citation: MobileAskCitationItem) -> Color {
        if citation.isObsidian { return EchoBeanTheme.indigo }
        switch citation.kind.lowercased() {
        case "highlight": return EchoBeanTheme.amber
        case "clip", "summary": return EchoBeanTheme.indigo
        default: return EchoBeanTheme.teal
        }
    }

    // MARK: - Query Action

    private func submitQuery() {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAsking else { return }
        let historyPayload: [MobileChatMessage] = turns.flatMap { t in
            [
                MobileChatMessage(role: "user", content: t.question),
                MobileChatMessage(role: "assistant", content: t.response.answer)
            ]
        }
        question = ""
        isInputFocused = false
        isAsking = true
        copiedTurnId = nil

        askTask?.cancel()
        askTask = Task {
            let res = await syncManager.askMemories(
                question: trimmed,
                history: historyPayload,
                days: selectedDays,
                limit: 8,
                includeObsidian: true
            )
            guard !Task.isCancelled else { return }
            turns.append(MobileAskTurn(question: trimmed, response: res))
            isAsking = false
            askTask = nil
        }
    }
}
