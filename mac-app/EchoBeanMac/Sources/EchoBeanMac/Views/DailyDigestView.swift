import SwiftUI

struct DailyDigestView: View {
    @ObservedObject var appState: AppState
    @State private var selectedDateObj: Date = Date()

    private var llmBadgeText: String {
        if let info = appState.lastSummarizeInfo {
            return info.usedLLM ? "DeepSeek V4.1 Flash (\(info.llmBackend))" : "离线结构化总结 (\(info.llmBackend))"
        }
        let provider = appState.config.llmProvider
        if provider == "dsh" { return "DeepSeek V4.1 Flash (dsh)" }
        if provider == "offline" { return "离线结构化模式" }
        return "AI 引擎：\(provider)"
    }

    private var llmBadgeColor: Color {
        if let info = appState.lastSummarizeInfo {
            return info.usedLLM ? EchoTheme.indigoAccent : .orange
        }
        return appState.config.llmProvider == "offline" ? .orange : EchoTheme.indigoAccent
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
                .padding(.horizontal, 24)
                .padding(.vertical, 16)

            Divider()

            HSplitView {
                paneCard(
                    title: "今日完整转录文本",
                    icon: "text.alignleft",
                    text: appState.daily?.transcriptMarkdown ?? "",
                    emptyHint: "今日暂无转录内容，开始录音或收录视频链接后将自动汇总于此。",
                    pathHint: appState.daily?.obsidianDailyPath
                )
                .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)

                paneCard(
                    title: "AI 每日知识总结",
                    icon: "sparkles",
                    text: appState.daily?.summaryMarkdown ?? "",
                    emptyHint: "点击右上角「立即总结」，自动提炼今日核心观点、行动项与高光灵感。",
                    pathHint: appState.daily?.notebooklmDailyPath
                )
                .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var headerBar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("今日全文与 AI 知识总结")
                    .font(.title3.bold())
                HStack(spacing: 10) {
                    StatusPill(text: llmBadgeText, color: llmBadgeColor, icon: "sparkles")
                    if let d = appState.daily {
                        Text("语音 \(d.stats.audioChunks) 条 · 视频 \(d.stats.clipsCount) 条 · 高光 \(d.stats.highlightsCount) 条")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            DatePicker(
                "日期",
                selection: $selectedDateObj,
                displayedComponents: [.date]
            )
            .labelsHidden()
            .onChange(of: selectedDateObj) { _, newValue in
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd"
                appState.selectedDate = f.string(from: newValue)
                Task { await appState.refreshAll() }
            }

            Button {
                Task { await appState.summarizeToday() }
            } label: {
                if appState.isSummarizing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("总结生成中...")
                    }
                } else {
                    Label("立即总结", systemImage: "sparkles")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(EchoTheme.indigoAccent)
            .disabled(appState.isSummarizing)
        }
    }

    private func paneCard(
        title: String,
        icon: String,
        text: String,
        emptyHint: String,
        pathHint: String?
    ) -> some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(title, systemImage: icon)
                        .font(.headline)
                    Spacer()
                    if !text.isEmpty {
                        Text("\(text.count) 字")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Button {
                            appState.copyToClipboard(text, label: title)
                        } label: {
                            Label("复制", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Divider()

                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: icon)
                            .font(.system(size: 34))
                            .foregroundStyle(.tertiary)
                        Text(emptyHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 280)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        Text(text)
                            .font(.system(.body, design: .default))
                            .lineSpacing(5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                if let pathHint, !pathHint.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(pathHint)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("定位") {
                            appState.openInFinder(pathHint)
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                    }
                }
            }
        }
        .padding(4)
    }
}
