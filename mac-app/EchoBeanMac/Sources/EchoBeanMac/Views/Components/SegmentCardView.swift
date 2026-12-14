import SwiftUI

struct SegmentCardView: View {
    let task: TaskItem
    @ObservedObject var audioPlayer: AudioPlayerManager
    let isRetranscribing: Bool
    let isDeleting: Bool
    var showDoneStatusPill: Bool = false
    var isSelected: Bool = false
    var onSelect: (() -> Void)? = nil
    let onTogglePlay: () -> Void
    let onSeek: (TimeInterval) -> Void
    let onRetranscribe: (String?) -> Void
    let onDelete: () -> Void
    let onOpenURL: (String) -> Void
    let onCopyText: (String, String) -> Void

    @State private var showDeleteConfirm = false
    @State private var isExpanded = false
    @State private var isHovered = false
    @State private var hoveredAction: String? = nil

    private var isDone: Bool {
        let s = task.status.lowercased()
        return s == "done" || s == "completed"
    }

    private var statusColor: Color {
        switch task.status.lowercased() {
        case "done", "completed": return .green
        case "processing", "running": return .blue
        case "queued", "pending": return .orange
        case "error", "failed": return .red
        default: return .secondary
        }
    }

    private var statusLabel: String {
        switch task.status.lowercased() {
        case "done", "completed": return "已完成"
        case "processing", "running": return "转写中"
        case "queued", "pending": return "排队中"
        case "error", "failed": return "待重试"
        default: return task.status
        }
    }

    private var platformColor: Color {
        switch task.displayPlatform {
        case "YouTube": return .red
        case "Bilibili", "B站": return Color(red: 0.95, green: 0.36, blue: 0.55)
        case "小红书": return Color(red: 0.95, green: 0.22, blue: 0.30)
        case "抖音": return .purple
        case "Webhook": return .purple
        case "X": return .primary
        default: return task.kind == "clip" ? .purple : EchoTheme.tealAccent
        }
    }

    private var isErrorStatus: Bool {
        let s = task.status.lowercased()
        return s == "error" || s == "failed"
    }

    private var cleanTranscript: String {
        SummaryMarkdownParser.stripInlineMarkdown(task.transcript ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            topMetadataRow

            if let note = task.highlightNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                HStack(alignment: .center, spacing: 8) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(EchoTheme.amberHighlight)
                        .frame(width: 3)
                        .padding(.vertical, 2)
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(EchoTheme.amberHighlight)
                    Text(SummaryMarkdownParser.stripInlineMarkdown(note))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(EchoTheme.amberHighlight.opacity(0.09))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(EchoTheme.amberHighlight.opacity(0.22), lineWidth: 1)
                )
            }

            if task.hasAudio {
                InlineAudioPlayerBar(
                    task: task,
                    audioPlayer: audioPlayer,
                    onTogglePlay: onTogglePlay,
                    onSeek: onSeek
                )
            }

            if task.kind == "clip" {
                clipHeaderBlock
            }

            transcriptBlock

            if let err = task.cleanedError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .padding(.top, 1)
                    Text(err)
                        .font(.caption)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundStyle(.red)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(isSelected ? EchoTheme.indigoAccent.opacity(0.045) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? EchoTheme.indigoAccent
                        : (task.isHighlight
                            ? EchoTheme.amberHighlight.opacity(0.35)
                            : (isHovered ? EchoTheme.indigoAccent.opacity(0.24) : Color.primary.opacity(0.07))),
                    lineWidth: isSelected ? 1.75 : 1
                )
        )
        .shadow(
            color: isSelected ? EchoTheme.indigoAccent.opacity(0.14) : .black.opacity(isHovered ? 0.06 : 0.025),
            radius: isSelected ? 8 : (isHovered ? 8 : 3),
            y: 2
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            onSelect?()
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
        .confirmationDialog(
            "确认删除这条记录？",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("确认删除", role: .destructive) {
                onDelete()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将同时移除本地录音缓存并同步更新今日笔记，此操作不可撤销。")
        }
    }

    private var hasSecondaryMeta: Bool {
        let savedOk = (task.savedSilenceSec ?? 0) >= 1
        let sessionOk = task.displaySessionLabel != nil
        return sessionOk || savedOk || !isDone || showDoneStatusPill
    }

    private var shouldShowSourceBadge: Bool {
        guard let badge = task.sourceBadge else { return false }
        if task.kind == "clip" && task.displayPlatform == badge.label {
            return false
        }
        return true
    }

    private var topMetadataRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                FlowLayout(spacing: 6) {
                    // Local time badge
                    Text(task.displayLocalTime)
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(EchoTheme.indigoAccent)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(EchoTheme.indigoAccent.opacity(0.11))
                        .clipShape(Capsule(style: .continuous))

                    // Kind / Platform pill
                    HStack(spacing: 4) {
                        Image(systemName: task.kind == "clip" ? "play.rectangle.fill" : (task.kind == "highlight" ? "star.fill" : "waveform"))
                            .font(.caption2)
                        Text(task.kind == "clip" ? task.displayPlatform : (task.kind == "highlight" ? "高光" : "录音"))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(platformColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(platformColor.opacity(0.10))
                    .clipShape(Capsule(style: .continuous))

                    // Color-coded Source Badge (ESP32 / Omi / Plaud / 监听文件夹 / 本地拖入 / Webhook / iPhone)
                    if shouldShowSourceBadge, let badge = task.sourceBadge {
                        let tint = EchoTheme.sourceColor(for: badge.tone)
                        HStack(spacing: 3.5) {
                            Image(systemName: badge.icon)
                                .font(.system(size: 10, weight: .semibold))
                            Text(badge.label)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(tint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(tint.opacity(0.11))
                        .clipShape(Capsule(style: .continuous))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(tint.opacity(0.24), lineWidth: 1)
                        )
                    }

                    // Duration capsule
                    if let dur = task.durationSec, dur > 0 {
                        Text(EchoTheme.formatCompactDuration(dur))
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(Capsule(style: .continuous))
                    }

                    // Highlight star badge
                    if task.isHighlight {
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9))
                            Text("高光")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(EchoTheme.amberHighlight)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(EchoTheme.amberHighlight.opacity(0.14))
                        .clipShape(Capsule(style: .continuous))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Subtle hover/inline actions
                HStack(spacing: 4) {
                    if !cleanTranscript.isEmpty {
                        Button {
                            onCopyText(cleanTranscript, "录音文字")
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(hoveredAction == "copy" ? .primary : .secondary)
                                .frame(width: 24, height: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(hoveredAction == "copy" ? Color.primary.opacity(0.08) : Color.clear)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hoveredAction = $0 ? "copy" : (hoveredAction == "copy" ? nil : hoveredAction) }
                        .help("复制文字")
                    }

                    if task.kind == "clip" {
                        if isRetranscribing {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.75)
                                .frame(width: 24, height: 24)
                        } else {
                            Button {
                                onRetranscribe(nil)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.caption2)
                                    Text("重试")
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(isErrorStatus ? Color.red : (hoveredAction == "retry" ? Color.primary : Color.secondary))
                                .padding(.horizontal, 7)
                                .frame(height: 24)
                                .background(isErrorStatus ? Color.red.opacity(0.10) : Color.primary.opacity(hoveredAction == "retry" ? 0.09 : 0.05))
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .onHover { hoveredAction = $0 ? "retry" : (hoveredAction == "retry" ? nil : hoveredAction) }
                            .help("重试解析该链接")
                            .accessibilityLabel("重试解析")
                        }
                    } else if task.kind == "audio" || task.hasAudio {
                        if isRetranscribing {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.75)
                                .frame(width: 24, height: 24)
                        } else {
                            Menu {
                                Button("自动选择最佳引擎（推荐）") { onRetranscribe(nil) }
                                Divider()
                                Button("SenseVoiceSmall（极速高精度）") { onRetranscribe("sensevoice") }
                                Button("MLX Large-v3-Turbo（Apple 芯片）") { onRetranscribe("mlx-whisper") }
                                Button("Whisper Metal（本地通用）") { onRetranscribe("whisper-cli") }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.caption2)
                                    Text("重新转写")
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(hoveredAction == "retranscribe" ? .primary : .secondary)
                                .padding(.horizontal, 7)
                                .frame(height: 24)
                                .background(Color.primary.opacity(hoveredAction == "retranscribe" ? 0.09 : 0.05))
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .onHover { hoveredAction = $0 ? "retranscribe" : (hoveredAction == "retranscribe" ? nil : hoveredAction) }
                            .help("选择转写方式并重新识别")
                        }
                    }

                    if isDeleting {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                            .frame(width: 24, height: 24)
                    } else {
                        Button {
                            showDeleteConfirm = true
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle((hoveredAction == "delete" || isHovered) ? .red.opacity(0.9) : .secondary.opacity(0.7))
                                .frame(width: 24, height: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(hoveredAction == "delete" ? Color.red.opacity(0.10) : Color.clear)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hoveredAction = $0 ? "delete" : (hoveredAction == "delete" ? nil : hoveredAction) }
                        .help("删除此记录")
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            if hasSecondaryMeta {
                HStack(spacing: 6) {
                    if let sessionLabel = task.displaySessionLabel {
                        HStack(spacing: 3) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 9))
                            Text(sessionLabel)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(EchoTheme.indigoAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(EchoTheme.indigoAccent.opacity(0.09))
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }

                    if let saved = task.savedSilenceSec, saved >= 1 {
                        Text("省电跳过 \(EchoTheme.formatCompactDuration(saved))")
                            .font(.caption2.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(EchoTheme.tealAccent)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    if !isDone || showDoneStatusPill {
                        StatusPill(text: statusLabel, color: statusColor)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Spacer(minLength: 0)
                }
            }
        }
    }

    @ViewBuilder
    private var clipHeaderBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(SummaryMarkdownParser.stripInlineMarkdown(task.title))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)

            HStack(spacing: 10) {
                if let author = task.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
                    Label(author, systemImage: "person.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let urlStr = task.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !urlStr.isEmpty {
                    Button {
                        onOpenURL(urlStr)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption2)
                            Text(urlStr)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .buttonStyle(.link)
                }
            }
        }
    }

    @ViewBuilder
    private var transcriptBlock: some View {
        if !cleanTranscript.isEmpty {
            let needsCollapse = cleanTranscript.count > 260
            VStack(alignment: .leading, spacing: 6) {
                Text(cleanTranscript)
                    .font(.system(size: 13.5))
                    .lineSpacing(4.5)
                    .foregroundStyle(.primary.opacity(0.92))
                    .lineLimit(needsCollapse && !isExpanded ? 5 : nil)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if needsCollapse {
                    Button(isExpanded ? "收起全文" : "展开全文（\(cleanTranscript.count) 字）") {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isExpanded.toggle()
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
        } else if task.kind != "highlight" {
            HStack(spacing: 6) {
                if isErrorStatus {
                    Image(systemName: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text(task.kind == "clip" ? "未能解析内容，可点击「重试」重新获取" : "未能识别出文字，可点击「重新转写」再试一次")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !isDone {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                    Text(task.kind == "clip" ? "正在获取并整理视频/网页内容..." : "正在处理音频并转成文字...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(task.kind == "clip" ? "（暂无正文或字幕内容）" : "（这段录音没有检测到说话内容）")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}
