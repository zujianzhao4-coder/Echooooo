import EchoBeanCore
import SwiftUI
import UIKit

enum RecordEntry: Identifiable {
    case remote(RemoteSegmentItem)
    case localAudio(ChunkQueueItem)
    case localClip(ClipQueueItem)

    var id: String {
        switch self {
        case .remote(let item): return "remote_\(item.id)"
        case .localAudio(let chunk): return "local_audio_\(chunk.chunkId.uuidString)"
        case .localClip(let clip): return "local_clip_\(clip.clipId.uuidString)"
        }
    }

    var date: Date {
        switch self {
        case .remote(let item):
            return EchoBeanTheme.parseISODate(item.createdAt) ?? Date()
        case .localAudio(let chunk):
            return chunk.recordedAt
        case .localClip(let clip):
            return clip.clippedAt
        }
    }

    var isClip: Bool {
        switch self {
        case .remote(let item): return item.kind.lowercased() == "clip"
        case .localAudio: return false
        case .localClip: return true
        }
    }

    var isAudio: Bool {
        switch self {
        case .remote(let item): return item.kind.lowercased() == "audio"
        case .localAudio: return true
        case .localClip: return false
        }
    }

    var isHighlighted: Bool {
        switch self {
        case .remote(let item):
            return item.effectiveHighlighted
        case .localAudio(let chunk):
            return chunk.isHighlight
        case .localClip:
            return false
        }
    }

    var isPendingSync: Bool {
        switch self {
        case .remote(let item):
            let s = item.status.lowercased()
            return s == "queued" || s == "processing" || s == "error" || s == "failed"
        case .localAudio(let chunk):
            return chunk.status != .uploaded
        case .localClip(let clip):
            return clip.status != .uploaded
        }
    }
}

/// Detail page pushed from Tab 2 ("记录") with native scrubbable audio player / link card,
/// key-points card, full transcript with one-tap copy, retranscribe, and delete.
struct RecordDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    let initialEntry: RecordEntry
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController
    let onShowToast: (String) -> Void

    @State private var copiedTranscript = false
    @State private var showRawTranscript = false
    @State private var isRetranscribing = false
    @State private var isDeleting = false
    @State private var showDeleteConfirm = false
    @State private var isScrubbing = false
    @State private var scrubTime: TimeInterval = 0
    @State private var isExportingAudio = false
    @State private var exportedShareFileURL: URL?

    // v1.6.0 AI Insights, Flashcards, Follow-Up Chat & Related Memories
    @State private var isGeneratingInsights = false
    @State private var activeFlashcardIndex = 0
    @State private var isFlashcardFlipped = false
    @State private var chatMessages: [MobileChatMessage] = []
    @State private var chatInput = ""
    @State private var isSendingChat = false
    @State private var chatError: String?
    @State private var suggestedFollowups: [String] = []
    @State private var relatedMemories: [MobileRelatedMemoryItem] = []
    @State private var isLoadingRelated = false
    @State private var isTogglingHighlight = false

    private let quickChatPrompts = ["提炼核心观点", "列出行动项", "写复盘笔记", "延伸思考"]

    private var liveEntry: RecordEntry {
        switch initialEntry {
        case .remote(let item):
            if let updated = syncManager.remoteHistoryTasks.first(where: { $0.id == item.id })
                ?? syncManager.remoteTasks.first(where: { $0.id == item.id }) {
                return .remote(updated)
            }
            return .remote(item)
        case .localAudio(let chunk):
            if let updated = syncManager.recentAudioChunks.first(where: { $0.chunkId == chunk.chunkId }) {
                return .localAudio(updated)
            }
            return .localAudio(chunk)
        case .localClip(let clip):
            if let updated = syncManager.recentClips.first(where: { $0.clipId == clip.clipId }) {
                return .localClip(updated)
            }
            return .localClip(clip)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerMetaCard

                if case .remote(let item) = liveEntry {
                    if let coverStr = item.coverUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !coverStr.isEmpty,
                       let coverURL = URL(string: coverStr),
                       coverURL.scheme?.hasPrefix("http") == true {
                        remoteCoverCard(coverURL)
                    }
                    if item.isProcessingActive {
                        remoteStageProgressCard(item)
                    }
                }

                if let playbackSource = activePlaybackSource, canPlayAudio {
                    audioPlayerCard(source: playbackSource)
                }

                if isClipEntry {
                    clipSourceCard
                }

                if case .remote(let item) = liveEntry, item.status.lowercased() == "done" {
                    mobileAIInsightsCard(for: item)
                }

                if let keyPointText, !keyPointText.isEmpty {
                    keyPointsCard(keyPointText)
                }

                fullTranscriptCard

                if case .remote(let item) = liveEntry, item.status.lowercased() == "done" {
                    mobilePerMemoryChatCard(for: item)
                    mobileRelatedMemoriesCard
                }

                actionButtonsSection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .task(id: relatedMemoriesTaskKey) {
            if case .remote(let item) = liveEntry,
               item.status.lowercased() == "done",
               syncManager.connectionState.isConnected {
                isLoadingRelated = true
                let items = await syncManager.fetchRelatedMemories(segmentId: item.id, limit: 5)
                if !Task.isCancelled {
                    relatedMemories = items
                    isLoadingRelated = false
                }
            } else {
                isLoadingRelated = false
            }
        }
        .background(EchoBeanTheme.canvasBackground.ignoresSafeArea())
        .navigationTitle(navigationTitleText)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                exportShareToolbarControl
            }
        }
        .sheet(isPresented: Binding(
            get: { exportedShareFileURL != nil },
            set: { if !$0 { exportedShareFileURL = nil } }
        )) {
            if let shareURL = exportedShareFileURL {
                ActivityShareSheet(items: [shareURL])
            }
        }
        .alert("确定删除这条记录？", isPresented: $showDeleteConfirm) {
            Button("删除", role: .destructive) {
                performDelete()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后无法恢复，电脑端对应内容也会同步移除。")
        }
    }

    // MARK: - Computed Properties

    private var navigationTitleText: String {
        switch liveEntry {
        case .remote(let item):
            return EchoBeanTheme.humanTitle(for: item)
        case .localAudio(let chunk):
            return "录音 · \(EchoBeanTheme.formatLocalHHMM(chunk.recordedAt))"
        case .localClip(let clip):
            return "\(EchoBeanTheme.sourceDisplayName(clip.sourceApp))收藏 · \(EchoBeanTheme.formatLocalHHMM(clip.clippedAt))"
        }
    }

    private var isClipEntry: Bool {
        liveEntry.isClip
    }

    private var canPlayAudio: Bool {
        switch liveEntry {
        case .remote(let item):
            return (item.hasAudio ?? false) || item.kind.lowercased() == "audio"
        case .localAudio(let chunk):
            return FileManager.default.fileExists(
                atPath: chunk.fileURL(in: syncManager.audioDirectoryURL).path
            )
        case .localClip:
            return false
        }
    }

    private var activePlaybackSource: AudioPlaybackController.ActiveSource? {
        switch liveEntry {
        case .remote(let item):
            return .remoteSegment(item.id)
        case .localAudio(let chunk):
            return .localChunk(chunk.chunkId)
        case .localClip:
            return nil
        }
    }

    private var expectedDuration: TimeInterval {
        switch liveEntry {
        case .remote(let item):
            return item.durationSec ?? 0
        case .localAudio(let chunk):
            return chunk.durationSec
        case .localClip:
            return 0
        }
    }

    private var statusBadgeInfo: (label: String, color: Color) {
        switch liveEntry {
        case .remote(let item):
            return EchoBeanTheme.plainRemoteStatus(item.status)
        case .localAudio(let chunk):
            return EchoBeanTheme.plainLocalStatus(chunk.status)
        case .localClip(let clip):
            return EchoBeanTheme.plainLocalStatus(clip.status)
        }
    }

    private var keyPointText: String? {
        switch liveEntry {
        case .remote(let item):
            let note = (item.highlightNote ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty { return note }
            if item.kind.lowercased() == "clip",
               let author = item.author?.trimmingCharacters(in: .whitespacesAndNewlines),
               !author.isEmpty {
                return "来源作者：\(author)"
            }
            return nil
        case .localAudio(let chunk):
            let note = chunk.highlightNote.trimmingCharacters(in: .whitespacesAndNewlines)
            return note.isEmpty ? nil : note
        case .localClip(let clip):
            let note = clip.note.trimmingCharacters(in: .whitespacesAndNewlines)
            return note.isEmpty ? nil : note
        }
    }

    private var relatedMemoriesTaskKey: String {
        let status: String
        if case .remote(let item) = liveEntry {
            status = item.status.lowercased()
        } else {
            status = "local"
        }
        return "\(liveEntry.id)|\(syncManager.connectionState.isConnected)|\(status)"
    }

    private var rawTranscriptText: String {
        switch liveEntry {
        case .remote(let item):
            return (item.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        case .localAudio, .localClip:
            return ""
        }
    }

    private var polishedTranscriptText: String {
        switch liveEntry {
        case .remote(let item):
            return (item.polishedTranscript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        case .localAudio, .localClip:
            return ""
        }
    }

    private var hasPolishedTranscriptVariant: Bool {
        !polishedTranscriptText.isEmpty && !rawTranscriptText.isEmpty && polishedTranscriptText != rawTranscriptText
    }

    private var fullTranscriptText: String {
        if !showRawTranscript && !polishedTranscriptText.isEmpty {
            return polishedTranscriptText
        }
        return rawTranscriptText.isEmpty ? polishedTranscriptText : rawTranscriptText
    }

    private var localAudioFileURLIfPresent: URL? {
        guard case .localAudio(let chunk) = liveEntry else { return nil }
        let url = chunk.fileURL(in: syncManager.audioDirectoryURL)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private var localDeviceBadge: (label: String, symbol: String)? {
        guard case .localAudio(let chunk) = liveEntry else { return nil }
        return EchoBeanTheme.deviceDisplayBadge(chunk.deviceName, deviceType: chunk.deviceType)
    }

    @ViewBuilder
    private var exportShareToolbarControl: some View {
        if let localURL = localAudioFileURLIfPresent {
            ShareLink(
                item: localURL,
                preview: SharePreview(navigationTitleText, image: Image(systemName: "waveform"))
            ) {
                Image(systemName: "square.and.arrow.up")
            }
            .accessibilityLabel("导出或分享本地音频")
        } else if case .remote(let item) = liveEntry, canPlayAudio {
            Button {
                exportRemoteAudio(item)
            } label: {
                if isExportingAudio {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "square.and.arrow.up")
                }
            }
            .disabled(isExportingAudio || !syncManager.connectionState.isConnected)
            .accessibilityLabel("导出或分享录音音频")
        } else if !fullTranscriptText.isEmpty {
            ShareLink(item: fullTranscriptText) {
                Image(systemName: "square.and.arrow.up")
            }
            .accessibilityLabel("分享文字内容")
        } else if case .localClip(let clip) = liveEntry, !clip.url.isEmpty {
            ShareLink(item: clip.url) {
                Image(systemName: "square.and.arrow.up")
            }
            .accessibilityLabel("分享收藏链接")
        }
    }

    // MARK: - Sections

    private var headerMetaCard: some View {
        HStack(spacing: 10) {
            Text(timeDetailLabel)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()

            if expectedDuration > 0 {
                Text(EchoBeanTheme.formatChineseDuration(expectedDuration))
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
                    .foregroundStyle(EchoBeanTheme.teal)
            }

            if let badge = localDeviceBadge {
                Label(badge.label, systemImage: badge.symbol)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(EchoBeanTheme.indigo.opacity(0.12), in: Capsule())
                    .foregroundStyle(EchoBeanTheme.indigo)
                    .lineLimit(1)
            }

            if case .remote(let item) = liveEntry, item.kind.lowercased() != "highlight" {
                Button {
                    toggleRemoteHighlight(item)
                } label: {
                    Label(isHighlighted ? "已标重点" : "标重点", systemImage: isHighlighted ? "star.fill" : "star")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            (isHighlighted ? EchoBeanTheme.amber : Color.secondary).opacity(0.15),
                            in: Capsule()
                        )
                        .foregroundStyle(isHighlighted ? EchoBeanTheme.amber : .secondary)
                }
                .buttonStyle(.plain)
                .disabled(isTogglingHighlight)
            } else if isHighlighted {
                Label("重点", systemImage: "star.fill")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(EchoBeanTheme.amber.opacity(0.16), in: Capsule())
                    .foregroundStyle(EchoBeanTheme.amber)
            }

            Spacer()

            let badge = statusBadgeInfo
            Text(badge.label)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(badge.color.opacity(0.14), in: Capsule())
                .foregroundStyle(badge.color)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private var timeDetailLabel: String {
        EchoBeanTheme.formatMonthDayTime(liveEntry.date)
    }

    private var isHighlighted: Bool {
        liveEntry.isHighlighted
    }

    // MARK: - v1.6.0 Cover, Live Stage, AI Insights, Per-Memory Chat & Related Memories

    private func remoteCoverCard(_ url: URL) -> some View {
        AsyncImage(url: url) { phase in
            if case .success(let image) = phase {
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity)
                    .frame(height: 170)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                    )
            }
        }
    }

    private func remoteStageProgressCard(_ item: RemoteSegmentItem) -> some View {
        let pct = min(100, max(5, item.progressPct ?? 25))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(EchoBeanTheme.teal)
                Text(item.displayStageLabel.isEmpty ? "正在整理与 AI 提炼…" : item.displayStageLabel)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(pct)%")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(EchoBeanTheme.teal)
            }
            ProgressView(value: Double(pct), total: 100.0)
                .tint(EchoBeanTheme.teal)
        }
        .padding(14)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(EchoBeanTheme.teal.opacity(0.28), lineWidth: 1)
        )
    }

    private func resolvedInsights(for item: RemoteSegmentItem) -> MobileSegmentInsights? {
        if let cached = syncManager.segmentInsightsCache[item.id], cached.isMeaningful {
            return cached
        }
        if let embedded = item.insights, embedded.isMeaningful {
            return embedded
        }
        return nil
    }

    private func mobileAIInsightsCard(for item: RemoteSegmentItem) -> some View {
        let insights = resolvedInsights(for: item)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("AI 深度洞察", systemImage: "sparkles")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(EchoBeanTheme.indigo)
                Spacer()
                Button {
                    guard !isGeneratingInsights else { return }
                    isGeneratingInsights = true
                    Task {
                        let result = await syncManager.fetchSegmentInsights(segmentId: item.id, force: insights != nil)
                        isGeneratingInsights = false
                        if result == nil {
                            onShowToast(syncManager.connectionState.isConnected ? "生成洞察失败，请稍后重试" : "请先连接电脑生成 AI 洞察")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isGeneratingInsights {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: insights == nil ? "sparkles" : "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                        }
                        Text(isGeneratingInsights ? "提炼中…" : (insights == nil ? "生成洞察" : "刷新"))
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(EchoBeanTheme.indigo.opacity(0.12), in: Capsule())
                    .foregroundStyle(EchoBeanTheme.indigo)
                }
                .buttonStyle(.plain)
                .disabled(isGeneratingInsights || !syncManager.connectionState.isConnected)
            }

            if let ins = insights, ins.isMeaningful {
                let oneLiner = ins.oneLiner.trimmingCharacters(in: .whitespacesAndNewlines)
                if !oneLiner.isEmpty {
                    Text(oneLiner)
                        .font(.subheadline.weight(.semibold))
                        .lineSpacing(4)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if !ins.keyPoints.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("核心要点")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        ForEach(Array(ins.keyPoints.enumerated()), id: \.offset) { idx, pt in
                            HStack(alignment: .top, spacing: 7) {
                                Text("\(idx + 1).")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(EchoBeanTheme.teal)
                                Text(pt)
                                    .font(.subheadline)
                                    .lineSpacing(3)
                            }
                        }
                    }
                }

                if !ins.goldenQuotes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("金句摘录")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        ForEach(Array(ins.goldenQuotes.enumerated()), id: \.offset) { _, quote in
                            HStack(alignment: .top, spacing: 8) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(EchoBeanTheme.amber)
                                    .frame(width: 3)
                                Text("“\(quote)”")
                                    .font(.subheadline)
                                    .italic()
                                    .lineSpacing(3)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(EchoBeanTheme.amber.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }

                if !ins.flashcards.isEmpty {
                    mobileFlashcardWidget(ins.flashcards)
                }
            } else {
                Text(syncManager.connectionState.isConnected
                     ? "点击右上角「生成洞察」，自动提炼一句话核心、要点、金句与互动记忆闪卡。"
                     : "连上同一 Wi-Fi 下的 Mac 后，可一键生成 AI 深度洞察与闪卡。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private func mobileFlashcardWidget(_ cards: [MobileMemoryFlashcard]) -> some View {
        let idx = min(max(0, activeFlashcardIndex), max(0, cards.count - 1))
        let card = cards[idx]
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("记忆闪卡（点卡片翻面）", systemImage: "rectangle.portrait.on.rectangle.portrait.angled.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(EchoBeanTheme.indigo)
                Spacer()
                if cards.count > 1 {
                    HStack(spacing: 8) {
                        Button {
                            activeFlashcardIndex = (idx - 1 + cards.count) % cards.count
                            isFlashcardFlipped = false
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.caption2.weight(.bold))
                        }
                        Text("\(idx + 1)/\(cards.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button {
                            activeFlashcardIndex = (idx + 1) % cards.count
                            isFlashcardFlipped = false
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.bold))
                        }
                    }
                }
            }

            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                    isFlashcardFlipped.toggle()
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(isFlashcardFlipped ? "背面 · 解答" : "正面 · 提问")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(isFlashcardFlipped ? EchoBeanTheme.teal : EchoBeanTheme.indigo)
                    Text(isFlashcardFlipped ? card.back : card.front)
                        .font(.subheadline.weight(isFlashcardFlipped ? .regular : .semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
                .background(
                    (isFlashcardFlipped ? EchoBeanTheme.teal.opacity(0.08) : EchoBeanTheme.subtleSurface),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func mobilePerMemoryChatCard(for item: RemoteSegmentItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("追问这条记忆", systemImage: "bubble.left.and.text.bubble.right.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(EchoBeanTheme.teal)
                Spacer()
                if !chatMessages.isEmpty {
                    Button("清空") {
                        chatMessages = []
                        suggestedFollowups = []
                        chatError = nil
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(quickChatPrompts, id: \.self) { prompt in
                        Button(prompt) {
                            sendSegmentChat(segmentId: item.id, question: prompt)
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(EchoBeanTheme.teal.opacity(0.11), in: Capsule())
                        .foregroundStyle(EchoBeanTheme.teal)
                        .disabled(isSendingChat || !syncManager.connectionState.isConnected)
                    }
                }
            }

            if !chatMessages.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(chatMessages) { msg in
                        let isUser = msg.role == "user"
                        HStack {
                            if isUser { Spacer(minLength: 28) }
                            Text(msg.content)
                                .font(.subheadline)
                                .lineSpacing(4)
                                .textSelection(.enabled)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .background(
                                    isUser ? EchoBeanTheme.teal.opacity(0.14) : EchoBeanTheme.subtleSurface,
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                            if !isUser { Spacer(minLength: 20) }
                        }
                    }
                }
            }

            if isSendingChat {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("AI 正在思考…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let chatError {
                Text(chatError)
                    .font(.caption)
                    .foregroundStyle(EchoBeanTheme.coral)
            }

            if !suggestedFollowups.isEmpty && !isSendingChat {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(suggestedFollowups, id: \.self) { follow in
                            Button(follow) {
                                sendSegmentChat(segmentId: item.id, question: follow)
                            }
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(EchoBeanTheme.indigo.opacity(0.11), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.indigo)
                            .disabled(isSendingChat || !syncManager.connectionState.isConnected)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                TextField(
                    syncManager.connectionState.isConnected ? "针对本条内容继续追问…" : "连接电脑后可继续追问…",
                    text: $chatInput
                )
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .disabled(isSendingChat || !syncManager.connectionState.isConnected)
                    .onSubmit {
                        let q = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !q.isEmpty, syncManager.connectionState.isConnected {
                            sendSegmentChat(segmentId: item.id, question: q)
                        }
                    }

                Button {
                    let q = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !q.isEmpty { sendSegmentChat(segmentId: item.id, question: q) }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(
                            chatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSendingChat || !syncManager.connectionState.isConnected
                                ? Color.secondary.opacity(0.35)
                                : EchoBeanTheme.teal
                        )
                }
                .buttonStyle(.plain)
                .disabled(chatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSendingChat || !syncManager.connectionState.isConnected)
            }
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var mobileRelatedMemoriesCard: some View {
        if isLoadingRelated || !relatedMemories.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("相关历史记忆", systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(EchoBeanTheme.indigo)
                    Spacer()
                    if isLoadingRelated {
                        ProgressView().controlSize(.mini)
                    }
                }

                ForEach(relatedMemories) { rel in
                    NavigationLink {
                        RecordDetailView(
                            initialEntry: resolveEntry(for: rel),
                            syncManager: syncManager,
                            playbackController: playbackController,
                            onShowToast: onShowToast
                        )
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(rel.date)
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(EchoBeanTheme.indigo)
                                    Text(rel.title)
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                if !rel.snippet.isEmpty {
                                    Text(rel.snippet)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(11)
                        .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
            )
        }
    }

    private func resolveEntry(for related: MobileRelatedMemoryItem) -> RecordEntry {
        if let matched = syncManager.remoteHistoryTasks.first(where: { $0.id == related.taskId })
            ?? syncManager.remoteTasks.first(where: { $0.id == related.taskId }) {
            return .remote(matched)
        }
        return .remote(
            RemoteSegmentItem(
                id: related.taskId,
                kind: related.kind,
                status: "done",
                title: related.title,
                localHHMM: nil,
                sourceURL: nil,
                author: nil,
                platform: related.platform,
                transcript: related.snippet,
                createdAt: "\(related.date)T12:00:00Z"
            )
        )
    }

    private func sendSegmentChat(segmentId: String, question rawQ: String) {
        let q = rawQ.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isSendingChat else { return }
        guard syncManager.connectionState.isConnected else {
            chatError = "请先连接电脑后再使用单条 AI 对话"
            return
        }
        let historySnapshot = chatMessages
        chatMessages.append(MobileChatMessage(role: "user", content: q))
        chatInput = ""
        chatError = nil
        isSendingChat = true

        Task {
            defer { isSendingChat = false }
            do {
                let res = try await syncManager.chatWithSegment(segmentId: segmentId, question: q, history: historySnapshot)
                chatMessages.append(MobileChatMessage(role: "assistant", content: res.answer))
                suggestedFollowups = res.suggestedFollowups
            } catch {
                chatError = error.localizedDescription
            }
        }
    }

    private func toggleRemoteHighlight(_ item: RemoteSegmentItem) {
        guard !isTogglingHighlight else { return }
        isTogglingHighlight = true
        let next = !item.effectiveHighlighted
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
        Task {
            let ok = await syncManager.setSegmentHighlight(segmentId: item.id, highlighted: next)
            isTogglingHighlight = false
            if ok {
                onShowToast(next ? "已标为重点并同步电脑" : "已取消重点标记")
            } else {
                onShowToast("同步重点状态失败，请检查电脑连接")
            }
        }
    }

    // MARK: - Scrubbable Native Audio Player

    private func audioPlayerCard(source: AudioPlaybackController.ActiveSource) -> some View {
        let isActive = playbackController.isActive(source)
        let isPlaying = playbackController.isPlaying(source)
        let isLoading = playbackController.isLoading(source)
        let total = isActive && playbackController.duration > 0 ? playbackController.duration : max(expectedDuration, 1)
        let current = isScrubbing ? scrubTime : (isActive ? playbackController.currentTime : 0)

        return VStack(spacing: 12) {
            HStack(spacing: 14) {
                Button {
                    togglePlayback()
                } label: {
                    ZStack {
                        Circle()
                            .fill(isPlaying ? EchoBeanTheme.coral : EchoBeanTheme.teal)
                            .frame(width: 48, height: 48)
                        if isLoading {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(x: isPlaying ? 0 : 1)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? "暂停播放" : "播放录音")

                VStack(spacing: 6) {
                    Slider(
                        value: Binding(
                            get: { min(current, total) },
                            set: { newValue in
                                scrubTime = newValue
                                if isActive {
                                    isScrubbing = true
                                }
                            }
                        ),
                        in: 0...max(total, 0.1),
                        onEditingChanged: { editing in
                            if editing {
                                if !isActive {
                                    togglePlayback()
                                }
                                isScrubbing = true
                            } else {
                                isScrubbing = false
                                playbackController.seek(to: scrubTime)
                            }
                        }
                    )
                    .tint(EchoBeanTheme.teal)

                    HStack {
                        Text(EchoBeanTheme.formatDuration(current))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(EchoBeanTheme.formatDuration(total))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if isActive {
                HStack(spacing: 24) {
                    Button {
                        playbackController.skip(by: -15)
                    } label: {
                        Label("快退 15 秒", systemImage: "gobackward.15")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        playbackController.skip(by: 15)
                    } label: {
                        Label("快进 15 秒", systemImage: "goforward.15")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if isActive, let playError = playbackController.errorMessage {
                Text(playError)
                    .font(.caption)
                    .foregroundStyle(EchoBeanTheme.coral)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    // MARK: - Source Platform & Tappable Link Card

    private var clipSourceCard: some View {
        let platform: String
        let titleText: String
        let rawURL: String
        let authorText: String?

        switch liveEntry {
        case .remote(let item):
            platform = item.platform ?? "web"
            titleText = EchoBeanTheme.humanTitle(for: item)
            rawURL = item.sourceURL ?? ""
            authorText = item.author
        case .localClip(let clip):
            platform = clip.sourceApp
            titleText = clip.note.isEmpty ? "\(EchoBeanTheme.sourceDisplayName(clip.sourceApp))收藏" : clip.note
            rawURL = clip.url
            authorText = nil
        case .localAudio:
            platform = "web"
            titleText = ""
            rawURL = ""
            authorText = nil
        }

        let destination = URL(string: rawURL)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: EchoBeanTheme.sourceSymbolName(platform))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.teal)
                    .frame(width: 34, height: 34)
                    .background(EchoBeanTheme.teal.opacity(0.12), in: Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(EchoBeanTheme.sourceDisplayName(platform))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.teal)

                    Text(titleText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }

                Spacer()
            }

            if let authorText, !authorText.isEmpty {
                Text("作者：\(authorText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let destination {
                Button {
                    openURL(destination)
                } label: {
                    HStack(spacing: 8) {
                        Text(rawURL)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer()

                        Label("打开原链接", systemImage: "arrow.up.right.square")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.teal)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    // MARK: - Key Points Card

    private func keyPointsCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("要点摘要", systemImage: "lightbulb.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(EchoBeanTheme.amber)

            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineSpacing(4)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    // MARK: - Full Transcript Card

    private var fullTranscriptCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("完整文字", systemImage: "doc.text")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(EchoBeanTheme.teal)

                if hasPolishedTranscriptVariant {
                    Button {
                        showRawTranscript.toggle()
                    } label: {
                        Text(showRawTranscript ? "查看润色稿" : "查看原稿")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(EchoBeanTheme.subtleSurface, in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                if !fullTranscriptText.isEmpty {
                    Button {
                        UIPasteboard.general.string = fullTranscriptText
                        let generator = UINotificationFeedbackGenerator()
                        generator.notificationOccurred(.success)
                        copiedTranscript = true
                        onShowToast("已复制全部文字")
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            copiedTranscript = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedTranscript ? "checkmark" : "doc.on.doc")
                            Text(copiedTranscript ? "已复制" : "一键复制")
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
                        .foregroundStyle(EchoBeanTheme.teal)
                    }
                    .buttonStyle(.plain)
                }
            }

            if fullTranscriptText.isEmpty {
                Text(emptyTranscriptHint)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            } else {
                Text(fullTranscriptText)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineSpacing(6)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private var emptyTranscriptHint: String {
        switch liveEntry {
        case .remote(let item):
            switch item.status.lowercased() {
            case "queued", "processing":
                return "正在整理文字内容，请稍等片刻…"
            case "error", "failed":
                return "这次整理没成功，可以点击下方「重新转写」再试一次。"
            default:
                return "暂无文字内容，可点击下方「重新转写」。"
            }
        case .localAudio:
            return "这段录音已保存在手机里，连上电脑后会自动转为文字。"
        case .localClip:
            return "这条收藏已保存在手机里，连上电脑后会自动提取文字。"
        }
    }

    // MARK: - Bottom Action Buttons

    private var actionButtonsSection: some View {
        VStack(spacing: 10) {
            if let localURL = localAudioFileURLIfPresent {
                ShareLink(
                    item: localURL,
                    preview: SharePreview(navigationTitleText, image: Image(systemName: "waveform"))
                ) {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up")
                        Text("导出 / 分享本地音频")
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(EchoBeanTheme.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(EchoBeanTheme.teal.opacity(0.28), lineWidth: 1)
                    )
                    .foregroundStyle(EchoBeanTheme.teal)
                }
            }

            HStack(spacing: 12) {
                if case .remote(let item) = liveEntry,
                   item.kind.lowercased() == "audio" || item.kind.lowercased() == "clip" {
                    Button {
                        performRetranscribe(item.id)
                    } label: {
                        HStack(spacing: 6) {
                            if isRetranscribing {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(isRetranscribing ? "处理中…" : "重新转写")
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                        )
                        .foregroundStyle(syncManager.connectionState.isConnected ? EchoBeanTheme.teal : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!syncManager.connectionState.isConnected || isRetranscribing)
                } else {
                    Button {
                        syncManager.triggerSync()
                        onShowToast("正在同步到电脑")
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text("立即同步")
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                        )
                        .foregroundStyle(EchoBeanTheme.teal)
                    }
                    .buttonStyle(.plain)
                }

                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    HStack(spacing: 6) {
                        if isDeleting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "trash")
                        }
                        Text("删除")
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(EchoBeanTheme.coral.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(EchoBeanTheme.coral.opacity(0.25), lineWidth: 1)
                    )
                    .foregroundStyle(EchoBeanTheme.coral)
                }
                .buttonStyle(.plain)
                .disabled(isDeleting)
            }
        }
        .padding(.top, 4)
    }

    // MARK: - Actions

    private func exportRemoteAudio(_ item: RemoteSegmentItem) {
        guard !isExportingAudio else { return }
        isExportingAudio = true
        Task {
            defer { isExportingAudio = false }
            do {
                let (data, ext) = try await syncManager.downloadSegmentAudioData(for: item)
                let exportDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("EchoBeanExports", isDirectory: true)
                try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
                Self.pruneStaleExportFiles(in: exportDir)
                let safeName = item.id.replacingOccurrences(of: "/", with: "_")
                let fileURL = exportDir.appendingPathComponent("echooooo_\(safeName).\(ext)")
                try data.write(to: fileURL, options: [.atomic])
                exportedShareFileURL = fileURL
            } catch {
                onShowToast("导出音频失败：\(error.localizedDescription)")
            }
        }
    }

    private static func pruneStaleExportFiles(in directory: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        var recent: [(url: URL, modified: Date)] = []
        for url in urls {
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mod < cutoff {
                try? fm.removeItem(at: url)
            } else {
                recent.append((url, mod))
            }
        }
        if recent.count > 5 {
            for old in recent.sorted(by: { $0.modified < $1.modified }).dropLast(5) {
                try? fm.removeItem(at: old.url)
            }
        }
    }

    private func togglePlayback() {
        switch liveEntry {
        case .remote(let item):
            playbackController.toggleRemoteSegment(item, syncManager: syncManager)
        case .localAudio(let chunk):
            playbackController.toggleLocalChunk(chunk, audioDirectory: syncManager.audioDirectoryURL)
        case .localClip:
            break
        }
    }

    private func performRetranscribe(_ id: String) {
        isRetranscribing = true
        Task {
            let ok = await syncManager.retranscribeSegment(id)
            isRetranscribing = false
            onShowToast(ok ? "已重新整理文字" : "请先连接电脑后再试")
        }
    }

    private func performDelete() {
        switch liveEntry {
        case .remote(let item):
            if playbackController.isActiveRemote(item.id) {
                playbackController.stop()
            }
            isDeleting = true
            Task {
                let ok = await syncManager.deleteRemoteSegment(item.id)
                isDeleting = false
                if ok {
                    onShowToast("已删除记录")
                    dismiss()
                } else {
                    onShowToast("删除失败，请检查电脑连接")
                }
            }

        case .localAudio(let chunk):
            if playbackController.isActiveLocal(chunk.chunkId) {
                playbackController.stop()
            }
            syncManager.removeAudioChunk(chunk.chunkId)
            onShowToast("已删除记录")
            dismiss()

        case .localClip(let clip):
            syncManager.removeClip(clip.clipId)
            onShowToast("已删除记录")
            dismiss()
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
