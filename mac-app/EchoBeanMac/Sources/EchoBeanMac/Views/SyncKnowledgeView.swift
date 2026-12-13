import SwiftUI

struct SyncKnowledgeView: View {
    @ObservedObject var appState: AppState

    private var obsidianPath: String {
        let h = appState.health?.obsidianDir ?? ""
        if !h.isEmpty { return h }
        return appState.config.obsidianVaultDir
    }

    private var notebookLMPath: String {
        let h = appState.health?.notebooklmDir ?? ""
        if !h.isEmpty { return h }
        return appState.config.notebooklmDir
    }

    private var detectedCloudDirs: [String] {
        appState.health?.cloudDirsDetected ?? []
    }

    private var activeSyncDirs: [String] {
        let fromConfig = appState.config.syncDirs
        if !fromConfig.isEmpty { return fromConfig }
        return appState.health?.syncDirs ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("知识库与云端同步")
                    .font(.title2.bold())

                obsidianCard
                cloudSyncCard
                notebookLMCard
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var obsidianCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Obsidian Vault 目标目录", systemImage: "books.vertical.fill")
                        .font(.headline)
                    Spacer()
                    Button {
                        appState.openInFinder(obsidianPath)
                    } label: {
                        Label("在 Finder 中打开", systemImage: "folder")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                }

                Text(obsidianPath)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                Text("每日语音全文、视频笔记与 AI 总结均会以轻量 Markdown（<20KB）写入此 Vault，零阻塞直接被 Obsidian 索引与双链引用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var cloudSyncCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("Google Drive / CloudStorage 与自定义同步目录", systemImage: "icloud.and.arrow.up")
                        .font(.headline)
                    Spacer()
                    Button {
                        Task { await appState.addSyncDirViaPanel() }
                    } label: {
                        Label("添加同步目录...", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                }

                // Auto-detected Google Drive / CloudStorage
                VStack(alignment: .leading, spacing: 8) {
                    Text("自动检测到的云盘目录 (`~/Library/CloudStorage`)")
                        .font(.subheadline.weight(.medium))

                    if detectedCloudDirs.isEmpty {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "externaldrive.badge.icloud")
                                .font(.title2)
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 6) {
                                Text("暂未检测到本地 Google Drive 桌面端目录")
                                    .font(.callout.weight(.medium))
                                Text("安装并登录 Google Drive for Desktop 后，系统会自动识别 ~/Library/CloudStorage/GoogleDrive-* 并实时镜像每日笔记与 NotebookLM 来源包。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 10) {
                                    Button("前往下载 Google Drive Desktop") {
                                        appState.openURL("https://www.google.com/drive/download/")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.orange)
                                    .controlSize(.small)

                                    Button("手动选择同步目录...") {
                                        Task { await appState.addSyncDirViaPanel() }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    } else {
                        ForEach(detectedCloudDirs, id: \.self) { dir in
                            HStack {
                                Image(systemName: "checkmark.icloud.fill")
                                    .foregroundStyle(.green)
                                Text(dir)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                if !activeSyncDirs.contains(dir) {
                                    Button("启用同步") {
                                        var updated = appState.config
                                        updated.syncDirs.append(dir)
                                        Task { await appState.saveConfig(updated, newAPIKey: nil) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                } else {
                                    StatusPill(text: "已启用", color: .green)
                                }
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.035))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                Divider()

                // Custom active sync_dirs
                VStack(alignment: .leading, spacing: 8) {
                    Text("已配置同步目标 (\(activeSyncDirs.count))")
                        .font(.subheadline.weight(.medium))

                    if activeSyncDirs.isEmpty {
                        Text("尚未添加自定义同步目录，点击右上角「添加同步目录...」可绑定 iCloud / Dropbox / 坚果云或移动硬盘。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(activeSyncDirs, id: \.self) { dir in
                            HStack {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(EchoTheme.tealAccent)
                                Text(dir)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                Spacer()
                                Button {
                                    appState.openInFinder(dir)
                                } label: {
                                    Image(systemName: "arrow.up.forward.square")
                                }
                                .buttonStyle(.borderless)
                                .help("在 Finder 中打开")

                                Button(role: .destructive) {
                                    Task { await appState.removeSyncDir(dir) }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help("移除此同步目录")
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.035))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
    }

    private var notebookLMCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("NotebookLM 专属来源包", systemImage: "doc.zipper")
                        .font(.headline)
                    Spacer()
                    StatusPill(text: "Google NotebookLM 适配", color: EchoTheme.tealAccent)
                }

                Text(notebookLMPath)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                HStack(spacing: 12) {
                    Button {
                        Task { await appState.exportNotebookLM(days: 7) }
                    } label: {
                        if appState.isExportingNotebookLM {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("正在导出...")
                            }
                        } else {
                            Label("导出本周来源包", systemImage: "square.and.arrow.up")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.tealAccent)
                    .disabled(appState.isExportingNotebookLM)

                    Button {
                        appState.openInFinder(notebookLMPath)
                    } label: {
                        Label("打开来源包目录", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        appState.openURL("https://notebooklm.google.com/")
                    } label: {
                        Label("一键跳转 NotebookLM", systemImage: "safari")
                    }
                    .buttonStyle(.bordered)
                }

                if let exportInfo = appState.lastExportInfo {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("最近导出目录：\(exportInfo.exportDir)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        ForEach(exportInfo.files, id: \.self) { file in
                            Text("• \(file)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(EchoTheme.tealAccent.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }
}
