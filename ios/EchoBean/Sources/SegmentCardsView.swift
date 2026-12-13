import EchoBeanCore
import SwiftUI

/// Interactive cards for local pending chunks/clips, remote Mac segments (with audio playback & error retry),
/// and the AI summary workspace.
struct LocalChunkCardView: View {
    let chunk: ChunkQueueItem
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController

    var body: some View {
        let localExists = FileManager.default.fileExists(
            atPath: chunk.fileURL(in: syncManager.audioDirectoryURL).path
        )
        let isPlaying = playbackController.isPlayingLocal(chunk.chunkId)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    playbackController.toggleLocalChunk(chunk, audioDirectory: syncManager.audioDirectoryURL)
                } label: {
                    Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(isPlaying ? EchoBeanTheme.coral : EchoBeanTheme.teal)
                }
                .buttonStyle(.plain)
                .disabled(!localExists)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(EchoBeanTheme.formatLocalHHMM(chunk.recordedAt))
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()

                        EchoBeanBadges.durationPill(chunk.durationSec)

                        if let label = chunk.sessionLabel, !label.isEmpty {
                            EchoBeanBadges.sessionPill(label)
                        }

                        if chunk.isHighlight {
                            EchoBeanBadges.highlightPill
                        }

                        Spacer()
                        EchoBeanBadges.queueStatusPill(chunk.status)
                    }

                    Text(chunk.forceTranscribe == true
                         ? "手动切片 · 强制送转"
                         : "本地切片 · 已省静音 \(EchoBeanTheme.formatChineseDuration(chunk.savedSilenceSec))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if playbackController.isActiveLocal(chunk.chunkId) && playbackController.duration > 0 {
                ProgressView(value: playbackController.progress(for: .localChunk(chunk.chunkId)))
                    .tint(EchoBeanTheme.teal)
            }

            if !chunk.highlightNote.isEmpty {
                Text("重点备注：\(chunk.highlightNote)")
                    .font(.caption)
                    .foregroundStyle(EchoBeanTheme.amber)
            }

            if let error = chunk.lastError, !error.isEmpty {
                HStack(spacing: 8) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(EchoBeanTheme.coral)
                        .lineLimit(2)
                    Spacer()
                    Button("重试") {
                        syncManager.triggerSync()
                    }
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(EchoBeanTheme.coral.opacity(0.14), in: Capsule())
                    .foregroundStyle(EchoBeanTheme.coral)
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }
}

struct LocalClipCardView: View {
    let clip: ClipQueueItem
    @ObservedObject var syncManager: BonjourSyncManager

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: EchoBeanTheme.sourceSymbolName(clip.sourceApp))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(EchoBeanTheme.teal)
                    .frame(width: 32, height: 32)
                    .background(EchoBeanTheme.teal.opacity(0.12), in: Circle())

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(EchoBeanTheme.formatLocalHHMM(clip.clippedAt))
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()
                        Text(EchoBeanTheme.sourceDisplayName(clip.sourceApp))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(EchoBeanTheme.subtleSurface, in: Capsule())
                        Spacer()
                        EchoBeanBadges.queueStatusPill(clip.status)
                    }
                    Text(clip.url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if !clip.note.isEmpty {
                        Text(clip.note)
                            .font(.caption)
                            .lineLimit(2)
                    }
                }
            }

            if let error = clip.lastError, !error.isEmpty {
                HStack(spacing: 8) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(EchoBeanTheme.coral)
                        .lineLimit(2)
                    Spacer()
                    Button("重试") {
                        syncManager.triggerSync()
                    }
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(EchoBeanTheme.coral.opacity(0.14), in: Capsule())
                    .foregroundStyle(EchoBeanTheme.coral)
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }
}

struct RemoteSegmentCardView: View {
    let item: RemoteSegmentItem
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController
    let onInspect: () -> Void

    var body: some View {
        let canPlayAudio = (item.hasAudio ?? false) || item.kind == "audio"
        let isPlaying = playbackController.isPlayingRemote(item.id)
        let isLoading = playbackController.isLoadingRemote(item.id)
        let timeText = EchoBeanBadges.remoteLocalTime(item)
        let transcriptText = (item.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let errorText = (item.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                if canPlayAudio {
                    Button {
                        playbackController.toggleRemoteSegment(item, syncManager: syncManager)
                    } label: {
                        if isLoading {
                            ProgressView()
                                .frame(width: 30, height: 30)
                        } else {
                            Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 30))
                                .foregroundStyle(isPlaying ? EchoBeanTheme.coral : EchoBeanTheme.teal)
                        }
                    }
                    .buttonStyle(.plain)
                } else if item.kind == "clip" {
                    Image(systemName: EchoBeanTheme.sourceSymbolName(item.platform ?? "web"))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.teal)
                        .frame(width: 30, height: 30)
                        .background(EchoBeanTheme.teal.opacity(0.12), in: Circle())
                } else {
                    Image(systemName: "star.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.amber)
                        .frame(width: 30, height: 30)
                        .background(EchoBeanTheme.amber.opacity(0.14), in: Circle())
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(timeText)
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()

                        if let dur = item.durationSec, dur > 0 {
                            EchoBeanBadges.durationPill(dur)
                        }

                        if let label = item.sessionLabel, !label.isEmpty {
                            EchoBeanBadges.sessionPill(label)
                        }

                        if item.isHighlight == true || item.kind == "highlight" {
                            EchoBeanBadges.highlightPill
                        }

                        if let engine = item.asrEngine, !engine.isEmpty {
                            Text(EchoBeanTheme.asrDisplayName(engine))
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(EchoBeanTheme.subtleSurface, in: Capsule())
                                .foregroundStyle(.secondary)
                        }

                        Spacer()
                        EchoBeanBadges.remoteStatusBadge(item.status)
                    }

                    if item.kind == "clip", let title = item.title, !title.isEmpty {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                }
            }

            if playbackController.isActiveRemote(item.id) && playbackController.duration > 0 {
                ProgressView(value: playbackController.progress(for: .remoteSegment(item.id)))
                    .tint(EchoBeanTheme.teal)
            }

            if let note = item.highlightNote, !note.isEmpty {
                Text("重点备注：\(note)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(EchoBeanTheme.amber)
            }

            if !errorText.isEmpty || item.status.lowercased() == "error" || item.status.lowercased() == "failed" {
                HStack(spacing: 8) {
                    Label(errorText.isEmpty ? "转写处理失败" : errorText, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(EchoBeanTheme.coral)
                        .lineLimit(2)
                    Spacer()
                    if canPlayAudio && syncManager.connectionState.isConnected {
                        Button("重试转写") {
                            Task {
                                await syncManager.retranscribeSegment(item.id)
                            }
                        }
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(EchoBeanTheme.coral.opacity(0.14), in: Capsule())
                        .foregroundStyle(EchoBeanTheme.coral)
                        .buttonStyle(.plain)
                    }
                }
            }

            if !transcriptText.isEmpty {
                Text(transcriptText)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineSpacing(3)
                    .lineLimit(4)
            } else if item.status == "queued" || item.status == "processing" {
                Text("Mac 正在转写识别中…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let sourceURL = item.sourceURL, !sourceURL.isEmpty {
                Text(sourceURL)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            onInspect()
        }
    }
}

struct SummaryWorkspaceView: View {
    @ObservedObject var syncManager: BonjourSyncManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if syncManager.connectionState.isConnected {
                HStack {
                    Text("今日 AI 复盘")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        Task {
                            await syncManager.requestRemoteSummarize()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if syncManager.isGeneratingSummary {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(.white)
                            } else {
                                Image(systemName: "sparkles")
                                    .font(.caption2.weight(.semibold))
                            }
                            Text(syncManager.isGeneratingSummary ? "生成中…" : "生成 / 刷新复盘")
                                .font(.caption2.weight(.semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(EchoBeanTheme.teal, in: Capsule())
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(syncManager.isGeneratingSummary)
                }
            }

            if let structured = syncManager.remoteSummaryStructured,
               hasStructuredContent(structured) {
                if let overview = structured.overview, !overview.isEmpty {
                    summaryCard(title: "今日概览", icon: "doc.text.fill", accent: EchoBeanTheme.teal) {
                        Text(overview)
                            .font(.subheadline)
                            .lineSpacing(4)
                    }
                }

                if let points = structured.keyPoints, !points.isEmpty {
                    summaryCard(title: "核心要点", icon: "lightbulb.fill", accent: EchoBeanTheme.amber) {
                        VStack(alignment: .leading, spacing: 6) {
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
                }

                if let todos = structured.todos, !todos.isEmpty {
                    summaryCard(title: "待办行动", icon: "checklist", accent: EchoBeanTheme.teal) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(todos) { todo in
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: (todo.done ?? false) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle((todo.done ?? false) ? .green : .secondary)
                                    Text(todo.text)
                                        .font(.subheadline)
                                }
                            }
                        }
                    }
                }

                if let highlights = structured.highlights, !highlights.isEmpty {
                    summaryCard(title: "高光时刻", icon: "star.fill", accent: EchoBeanTheme.amber) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(highlights) { hl in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(hl.time ?? "--:--") \(hl.note ?? "")".trimmingCharacters(in: .whitespaces))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(EchoBeanTheme.amber)
                                    if let transcript = hl.transcript, !transcript.isEmpty {
                                        Text(transcript)
                                            .font(.subheadline)
                                    }
                                }
                            }
                        }
                    }
                }

                if let tags = structured.tags, !tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(tags, id: \.self) { tag in
                                Text(tag)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(EchoBeanTheme.subtleSurface, in: Capsule())
                            }
                        }
                    }
                }
            } else if !syncManager.remoteSummaryMarkdown.isEmpty {
                summaryCard(title: "今日 AI 复盘", icon: "sparkles", accent: EchoBeanTheme.teal) {
                    Text(syncManager.remoteSummaryMarkdown)
                        .font(.subheadline)
                        .lineSpacing(4)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                    Text("尚无今日 AI 复盘")
                        .font(.subheadline.weight(.semibold))
                    Text(syncManager.connectionState.isConnected
                         ? "点击右上角「生成 / 刷新复盘」，即可汇总今日语音转写与视频笔记。"
                         : "连接 Mac 后将自动拉取每日结构化 AI 复盘与待办事项。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
                .padding(.horizontal, 16)
                .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                )
            }
        }
    }

    private func summaryCard<Content: View>(
        title: String,
        icon: String,
        accent: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private func hasStructuredContent(_ s: RemoteDailySummaryStructured) -> Bool {
        !(s.overview ?? "").isEmpty
            || !(s.keyPoints ?? []).isEmpty
            || !(s.todos ?? []).isEmpty
            || !(s.highlights ?? []).isEmpty
    }
}

struct SegmentDetailSheet: View {
    @Environment(\.dismiss) private var dismiss

    let segment: RemoteSegmentItem
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if (segment.hasAudio ?? false) || segment.kind == "audio" {
                        HStack(spacing: 12) {
                            Button {
                                playbackController.toggleRemoteSegment(segment, syncManager: syncManager)
                            } label: {
                                HStack(spacing: 8) {
                                    if playbackController.isLoadingRemote(segment.id) {
                                        ProgressView()
                                            .controlSize(.small)
                                            .tint(.white)
                                    } else {
                                        Image(systemName: playbackController.isPlayingRemote(segment.id) ? "pause.fill" : "play.fill")
                                    }
                                    Text(playbackController.isPlayingRemote(segment.id) ? "暂停播放" : "播放原声")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(EchoBeanTheme.teal, in: Capsule())
                                .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)

                            if let dur = segment.durationSec, dur > 0 {
                                Text(EchoBeanTheme.formatChineseDuration(dur))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if syncManager.connectionState.isConnected {
                                Button("重新转写") {
                                    Task {
                                        await syncManager.retranscribeSegment(segment.id)
                                    }
                                }
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(EchoBeanTheme.subtleSurface, in: Capsule())
                            }
                        }
                    }

                    if let note = segment.highlightNote, !note.isEmpty {
                        Label("重点备注：\(note)", systemImage: "star.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(EchoBeanTheme.amber)
                    }

                    if let err = segment.error, !err.isEmpty {
                        Label("错误信息：\(err)", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(EchoBeanTheme.coral)
                    }

                    let text = (segment.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    Text(text.isEmpty ? "暂无转写内容" : text)
                        .font(.body)
                        .lineSpacing(5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(20)
            }
            .navigationTitle(segment.title ?? "记录详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

enum EchoBeanBadges {
    static func durationPill(_ seconds: TimeInterval) -> some View {
        Text(EchoBeanTheme.formatChineseDuration(seconds))
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
            .foregroundStyle(EchoBeanTheme.teal)
    }

    static func sessionPill(_ label: String) -> some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(EchoBeanTheme.subtleSurface, in: Capsule())
            .foregroundStyle(.secondary)
    }

    static var highlightPill: some View {
        HStack(spacing: 3) {
            Image(systemName: "star.fill")
                .font(.system(size: 9))
            Text("重点")
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(EchoBeanTheme.amber.opacity(0.16), in: Capsule())
        .foregroundStyle(EchoBeanTheme.amber)
    }

    static func queueStatusPill(_ status: SyncItemStatus) -> some View {
        let (label, color): (String, Color) = {
            switch status {
            case .pending: return ("待同步", EchoBeanTheme.amber)
            case .uploading: return ("同步中", EchoBeanTheme.teal)
            case .uploaded: return ("已同步", .green)
            case .failed: return ("待重试", EchoBeanTheme.coral)
            }
        }()
        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    static func remoteStatusBadge(_ status: String) -> some View {
        let (label, color): (String, Color) = {
            switch status.lowercased() {
            case "done": return ("已转写", .green)
            case "processing": return ("识别中", EchoBeanTheme.teal)
            case "queued": return ("排队中", EchoBeanTheme.amber)
            case "error", "failed": return ("失败", EchoBeanTheme.coral)
            default: return (status, .secondary)
            }
        }()
        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
            .foregroundStyle(color)
    }

    static func remoteLocalTime(_ item: RemoteSegmentItem) -> String {
        if let hhmm = item.localHHMM, !hhmm.isEmpty {
            return hhmm
        }
        if let createdAt = item.createdAt {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = parser.date(from: createdAt) {
                return EchoBeanTheme.formatLocalHHMM(date)
            }
            parser.formatOptions = [.withInternetDateTime]
            if let date = parser.date(from: createdAt) {
                return EchoBeanTheme.formatLocalHHMM(date)
            }
        }
        return "--:--"
    }
}
