import SwiftUI

enum TaskFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case audio = "录音"
    case clip = "视频与文章"
    case highlight = "高光"

    var id: String { rawValue }
}

struct LiveTasksView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var audioPlayer: AudioPlayerManager

    @State private var clipURL: String = ""
    @State private var clipNote: String = ""
    @State private var highlightNote: String = ""
    @State private var filter: TaskFilter = .all

    init(appState: AppState) {
        self.appState = appState
        self.audioPlayer = appState.audioPlayer
    }

    private var filteredTasks: [TaskItem] {
        appState.tasks.filter { item in
            switch filter {
            case .all: return true
            case .audio: return item.kind == "audio"
            case .clip: return item.kind == "clip"
            case .highlight: return item.isHighlight || item.kind == "highlight"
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
                            SegmentCardView(
                                task: task,
                                audioPlayer: audioPlayer,
                                isRetranscribing: appState.retranscribingIds.contains(task.id),
                                isDeleting: appState.deletingIds.contains(task.id),
                                isHighlighted: appState.isTaskHighlighted(task),
                                showDoneStatusPill: true,
                                onTogglePlay: { appState.toggleAudioPlayback(for: task) },
                                onSeek: { time in audioPlayer.seek(segmentId: task.id, to: time) },
                                onRetranscribe: { engine in
                                    Task { await appState.retranscribeSegment(task.id, engine: engine) }
                                },
                                onToggleHighlight: {
                                    appState.toggleHighlight(for: task)
                                },
                                onDelete: {
                                    Task { await appState.deleteSegment(task.id) }
                                },
                                onOpenURL: { appState.openURL($0) },
                                onCopyText: { text, label in appState.copyToClipboard(text, label: label) }
                            )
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
                    Label("快速收藏网页或视频", systemImage: "link.badge.plus")
                        .font(.headline)
                    Spacer()
                    HStack(spacing: 8) {
                        TextField("高光备注（可选）", text: $highlightNote)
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
                    TextField("粘贴抖音/小红书/B站/YouTube 分享文案或链接...", text: $clipURL)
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
                            Label("立即收藏", systemImage: "paperplane.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                    .disabled(appState.isSubmittingClip || clipURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let preview = ShareTextExtractor.extract(from: clipURL) {
                    HStack(spacing: 8) {
                        Text(preview.platform)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(EchoTheme.indigoAccent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(EchoTheme.indigoAccent.opacity(0.12))
                            .clipShape(Capsule())
                            .fixedSize(horizontal: true, vertical: false)

                        Text(preview.url)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if !preview.suggestedNote.isEmpty && clipNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("· 附注：\(preview.suggestedNote)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.035))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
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

            Toggle("自动刷新", isOn: $appState.livePollingEnabled)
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
            Text("还没有记录")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("用手机 Echooooo 录一段话，或在上方粘贴视频与文章链接，转写和整理结果会实时显示在这里。")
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
