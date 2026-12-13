import SwiftUI

enum TaskFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case audio = "语音切片"
    case clip = "视频收录"
    case highlight = "高光标记"

    var id: String { rawValue }
}

struct LiveTasksView: View {
    @ObservedObject var appState: AppState

    @State private var clipURL: String = ""
    @State private var clipNote: String = ""
    @State private var highlightNote: String = ""
    @State private var filter: TaskFilter = .all

    private var filteredTasks: [TaskItem] {
        appState.tasks.filter { item in
            switch filter {
            case .all: return true
            case .audio: return item.kind == "audio"
            case .clip: return item.kind == "clip"
            case .highlight: return item.isHighlight
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            quickCaptureBar
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 12)

            filterBar
                .padding(.horizontal, 24)
                .padding(.bottom, 12)

            Divider()

            if filteredTasks.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(filteredTasks) { task in
                            TaskRowCard(task: task, onOpenURL: { appState.openURL($0) })
                        }
                    }
                    .padding(24)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var quickCaptureBar: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("提交视频 / 网页链接到录音豆", systemImage: "link.badge.plus")
                        .font(.headline)
                    Spacer()
                    HStack(spacing: 8) {
                        TextField("快速高光备注（可选）", text: $highlightNote)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 170)
                        Button {
                            let note = highlightNote
                            highlightNote = ""
                            Task { await appState.submitHighlight(note: note) }
                        } label: {
                            Label("记一条高光", systemImage: "star.fill")
                        }
                        .buttonStyle(.bordered)
                        .tint(EchoTheme.amberHighlight)
                    }
                }

                HStack(spacing: 10) {
                    TextField("粘贴 YouTube / Bilibili / 小红书 / 抖音 链接...", text: $clipURL)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { submitClipAction() }

                    TextField("补充备注（可选）", text: $clipNote)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 200)
                        .onSubmit { submitClipAction() }

                    Button {
                        submitClipAction()
                    } label: {
                        if appState.isSubmittingClip {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 72)
                        } else {
                            Label("立即收录", systemImage: "paperplane.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                    .disabled(appState.isSubmittingClip || clipURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 12) {
            Picker("筛选", selection: $filter) {
                ForEach(TaskFilter.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 340)

            Spacer()

            Text("日期：\(appState.selectedDate)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

            Toggle("实时轮询 (3s)", isOn: $appState.livePollingEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)

            Button {
                Task { await appState.refreshAll() }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "waveform.and.magnifyingglass")
                .font(.system(size: 44))
                .foregroundStyle(.tertiary)
            Text("暂无符合条件的任务记录")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("从 iPhone 录音或直接在上方提交视频链接后，实时处理进度与转录结果将在此展示。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func submitClipAction() {
        let url = clipURL
        let note = clipNote
        Task {
            let ok = await appState.submitClip(url: url, note: note)
            if ok {
                clipURL = ""
                clipNote = ""
            }
        }
    }
}

private struct TaskRowCard: View {
    let task: TaskItem
    let onOpenURL: (String) -> Void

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
        case "processing", "running": return "处理中"
        case "queued", "pending": return "排队中"
        case "error", "failed": return "失败"
        default: return task.status
        }
    }

    var body: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: task.kind == "clip" ? "play.rectangle.fill" : "waveform")
                        .font(.title3)
                        .foregroundStyle(task.kind == "clip" ? .purple : EchoTheme.tealAccent)
                        .frame(width: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(task.title)
                                .font(.headline)
                                .lineLimit(1)

                            if task.isHighlight {
                                StatusPill(text: "高光", color: EchoTheme.amberHighlight, icon: "star.fill")
                            }
                        }

                        HStack(spacing: 10) {
                            Text(task.kind == "clip" ? task.inferredPlatform : "语音切片")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)

                            if let author = task.author, !author.isEmpty {
                                Text("· \(author)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let dur = task.durationSec {
                                Text("· 时长 \(EchoTheme.formatSeconds(dur))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let saved = task.savedSilenceSec, saved > 0 {
                                Text("· 省去静音 \(EchoTheme.formatSeconds(saved))")
                                    .font(.caption)
                                    .foregroundStyle(EchoTheme.tealAccent)
                            }
                            if let created = task.createdAt, !created.isEmpty {
                                Text("· \(created)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }

                    Spacer()

                    StatusPill(text: statusLabel, color: statusColor)
                }

                if let note = task.highlightNote, !note.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "highlighter")
                            .font(.caption)
                            .foregroundStyle(EchoTheme.amberHighlight)
                        Text("备注：\(note)")
                            .font(.callout)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(EchoTheme.amberHighlight.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                if let urlStr = task.sourceURL, !urlStr.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "link")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            onOpenURL(urlStr)
                        } label: {
                            Text(urlStr)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .buttonStyle(.link)
                    }
                }

                if let transcript = task.transcript, !transcript.isEmpty {
                    Text(transcript)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .lineLimit(5)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.035))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                if let error = task.error, !error.isEmpty {
                    Text("错误信息：\(error)")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }
}
