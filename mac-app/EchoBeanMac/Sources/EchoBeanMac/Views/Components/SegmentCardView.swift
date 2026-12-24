import SwiftUI

struct SegmentCardView: View {
    let task: TaskItem
    @ObservedObject var audioPlayer: AudioPlayerManager
    let isRetranscribing: Bool
    let isDeleting: Bool
    let isHighlighted: Bool
    var showDoneStatusPill: Bool = false
    var isSelected: Bool = false
    var preferPolished: Bool = true
    var onSelect: (() -> Void)? = nil
    let onTogglePlay: () -> Void
    let onSeek: (TimeInterval) -> Void
    var onPlayAndSeek: ((Double) -> Void)? = nil
    let onRetranscribe: (String?) -> Void
    let onToggleHighlight: () -> Void
    let onDelete: () -> Void
    let onOpenURL: (String) -> Void
    let onCopyText: (String, String) -> Void
    var onOpenVerify: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showDeleteConfirm = false
    @State private var isExpanded = false
    @State private var isHovered = false
    @State private var hoveredAction: String? = nil

    private var isDone: Bool {
        let s = task.status.lowercased()
        return s == "done" || s == "completed"
    }

    private var isErrorStatus: Bool {
        let s = task.status.lowercased()
        return s == "error" || s == "failed"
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
        case "error", "failed": return "处理失败"
        default: return task.status
        }
    }

    private var platformColor: Color {
        switch task.displayPlatform {
        case "YouTube": return .red
        case "Bilibili", "B站": return Color(red: 0.95, green: 0.36, blue: 0.55)
        case "小红书": return Color(red: 0.95, green: 0.22, blue: 0.30)
        case "抖音": return .purple
        case "小宇宙播客", "播客": return DesignTokens.Colors.indigo
        case "音视频直链": return DesignTokens.Colors.accent
        case "快捷推送": return .purple
        case "X": return .primary
        default: return task.kind == "clip" ? .purple : EchoTheme.tealAccent
        }
    }

    private var cleanHighlightNote: String {
        SummaryMarkdownParser.stripInlineMarkdown(task.highlightNote ?? "")
    }

    private var cleanTranscript: String {
        SummaryMarkdownParser.stripInlineMarkdown(task.effectiveTranscript(preferPolished: preferPolished))
    }

    private var cleanClipURL: String? {
        guard let raw = task.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private var shouldShowSourceBadge: Bool {
        guard let badge = task.sourceBadge else { return false }
        if task.kind == "clip" && task.displayPlatform == badge.label {
            return false
        }
        return true
    }

    private var hasSecondaryMeta: Bool {
        task.displaySessionLabel != nil || !isDone || showDoneStatusPill
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            topMetadataRow

            if !cleanHighlightNote.isEmpty {
                HStack(alignment: .center, spacing: 8) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(EchoTheme.amberHighlight)
                        .frame(width: 3)
                        .padding(.vertical, 2)
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(EchoTheme.amberHighlight)
                    Text(cleanHighlightNote)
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
                    onSeek: onSeek,
                    onPlayAndSeek: onPlayAndSeek
                )
            }

            if task.kind == "clip" {
                clipHeaderBlock
            }

            if task.kind == "clip", task.isAwaitingUserVerification, !isDone {
                verificationBanner
            }

            if !(task.kind == "highlight" && cleanTranscript == cleanHighlightNote) {
                transcriptBlock
            }

            if let err = task.cleanedError, !task.isAwaitingUserVerification {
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
        .padding(15)
        .padding(.leading, isSelected ? 4 : 0)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                        .fill(
                            isSelected
                                ? DesignTokens.Colors.accent.opacity(0.032)
                                : (isHovered ? Color.primary.opacity(0.012) : Color.clear)
                        )
                )
                .shadow(
                    color: isSelected
                        ? DesignTokens.Elevation.selectedShadowColor
                        : DesignTokens.Elevation.cardShadowColor,
                    radius: isSelected ? DesignTokens.Elevation.selectedShadowRadius : DesignTokens.Elevation.cardShadowRadius,
                    y: isSelected ? DesignTokens.Elevation.selectedShadowY : DesignTokens.Elevation.cardShadowY
                )
        )
        .overlay(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(EchoTheme.recordIdleGradient)
                    .frame(width: 3.5)
                    .padding(.vertical, 12)
                    .padding(.leading, 4)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? DesignTokens.Colors.accent.opacity(0.34)
                        : (isHighlighted
                            ? DesignTokens.Colors.amber.opacity(0.34)
                            : (isHovered ? DesignTokens.Colors.hoverBorder : DesignTokens.Colors.hairlineBorder)),
                    lineWidth: isSelected ? 1.2 : DesignTokens.Layout.hairline
                )
        )
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isSelected)
        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        .onTapGesture {
            if reduceMotion {
                onSelect?()
            } else {
                withAnimation(.easeInOut(duration: 0.16)) {
                    onSelect?()
                }
            }
        }
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isHovered = hovering
                }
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
            Text("将同时移除本地录音缓存并同步更新今日总结，此操作不可撤销。")
        }
    }

    private var topMetadataRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                FlowLayout(spacing: 6) {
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
                        Text(task.kind == "clip" ? task.displayPlatform : (task.kind == "highlight" ? "重点" : "录音"))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(task.kind == "highlight" ? EchoTheme.amberHighlight : platformColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((task.kind == "highlight" ? EchoTheme.amberHighlight : platformColor).opacity(0.11))
                    .clipShape(Capsule(style: .continuous))

                    // Friendly source badge (never .local)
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
                        .background(tint.opacity(0.10))
                        .clipShape(Capsule(style: .continuous))
                    }

                    // Duration formatted cleanly as mm:ss
                    if let dur = task.durationSec, dur > 0 {
                        Text(EchoTheme.formatDurationMMSS(dur))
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

                    // At most ONE clean "重点" indicator (skip if kind == "highlight" already rendered it)
                    if task.kind != "highlight" && isHighlighted {
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9))
                            Text("重点")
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

                HStack(spacing: 4) {
                    // Only error cards show a prominent "重试" button
                    if isErrorStatus {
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
                                        .font(.caption2.weight(.semibold))
                                        .lineLimit(1)
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.red)
                                .padding(.horizontal, 8)
                                .frame(height: 24)
                                .background(Color.red.opacity(0.11))
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help("重试处理该记录")
                        }
                    } else if isRetranscribing || isDeleting {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                            .frame(width: 24, height: 24)
                    }

                    if !cleanTranscript.isEmpty {
                        Button {
                            onCopyText(cleanTranscript, "记录内容")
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

                    Menu {
                        if task.kind == "clip" {
                            Button {
                                onRetranscribe(nil)
                            } label: {
                                Label("重新整理内容", systemImage: "arrow.triangle.2.circlepath")
                            }
                            if let urlStr = cleanClipURL {
                                Button {
                                    onOpenURL(urlStr)
                                } label: {
                                    Label("打开原链接", systemImage: "arrow.up.right.square")
                                }
                            }
                        } else if task.kind == "audio" || task.hasAudio {
                            Button {
                                onRetranscribe(nil)
                            } label: {
                                Label("重新转写", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }

                        if task.kind != "highlight" {
                            Button {
                                onToggleHighlight()
                            } label: {
                                Label(isHighlighted ? "取消重点" : "标为重点", systemImage: isHighlighted ? "star.slash" : "star.fill")
                            }
                        }

                        Divider()

                        Button(role: .destructive) {
                            showDeleteConfirm = true
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(hoveredAction == "more" ? .primary : .secondary)
                            .frame(width: 24, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(hoveredAction == "more" ? Color.primary.opacity(0.08) : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .onHover { hoveredAction = $0 ? "more" : (hoveredAction == "more" ? nil : hoveredAction) }
                    .help("更多操作")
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

                    if !isDone || showDoneStatusPill {
                        StatusPill(
                            text: task.isProcessingActive ? task.displayStageLabel : statusLabel,
                            color: statusColor,
                            isSpinning: task.isProcessingActive
                        )
                        .fixedSize(horizontal: true, vertical: false)

                        if task.isProcessingActive, let pct = task.progressPct, pct > 0 {
                            Text("\(min(100, pct))%")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(DesignTokens.Colors.accent)
                        }
                    }

                    Spacer(minLength: 0)
                }

                if task.isProcessingActive, let pct = task.progressPct {
                    ProgressView(value: Double(min(100, max(5, pct))), total: 100.0)
                        .progressViewStyle(.linear)
                        .tint(DesignTokens.Colors.accent)
                }
            }
        }
    }

    @ViewBuilder
    private var clipHeaderBlock: some View {
        HStack(alignment: .top, spacing: 10) {
            if let coverStr = task.coverUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
               !coverStr.isEmpty,
               let coverURL = URL(string: coverStr),
               coverURL.scheme?.hasPrefix("http") == true {
                AsyncImage(url: coverURL) { phase in
                    if case .success(let img) = phase {
                        img
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 68, height: 46)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(SummaryMarkdownParser.stripInlineMarkdown(task.title))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    if let author = task.author?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !author.isEmpty,
                       author != "未知作者" {
                        Label(author, systemImage: "person")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let badge = task.textSourceBadgeLabel {
                        Text(badge)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06))
                            .clipShape(Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    if let urlStr = cleanClipURL {
                        Button {
                            onOpenURL(urlStr)
                        } label: {
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("打开原链接")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var verificationBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.shield")
                .font(.caption)
                .foregroundStyle(DesignTokens.Colors.accent)
            Text("需要完成一次确认，通过后会自动继续")
                .font(.caption)
                .foregroundStyle(.primary.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("打开确认窗口") {
                onOpenVerify?()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(DesignTokens.Colors.accent.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private var transcriptBlock: some View {
        if !cleanTranscript.isEmpty {
            let needsCollapse = cleanTranscript.count > 240
            VStack(alignment: .leading, spacing: 6) {
                Text(cleanTranscript)
                    .font(.system(size: 13.5))
                    .lineSpacing(4.5)
                    .foregroundStyle(.primary.opacity(0.92))
                    .lineLimit(needsCollapse && !isExpanded ? (task.kind == "clip" ? 3 : 5) : nil)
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
                    Text(task.kind == "clip" ? "未能解析内容，可点击「重试」重新获取" : "未能识别出文字，可点击「重试」再试一次")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if task.isAwaitingUserVerification {
                    EmptyView()
                } else if !isDone {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                    Text(task.kind == "clip" ? "正在获取并整理内容..." : "正在转为文字...")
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
