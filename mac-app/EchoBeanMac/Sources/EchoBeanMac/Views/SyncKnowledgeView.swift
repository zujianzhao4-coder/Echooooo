import AppKit
import SwiftUI

struct SyncKnowledgeView: View {
    @ObservedObject var appState: AppState

    @State private var gdriveEnabled: Bool = true
    @State private var gdriveMode: String = "auto"
    @State private var gdriveDesktopDir: String = ""
    @State private var gdriveRcloneRemote: String = ""
    @State private var gdriveRemoteFolder: String = "EchoBean"
    @State private var didSyncGDriveDraft = false
    @State private var showGDriveAdvanced = false
    @State private var showGDriveGuide = false

    private let gdriveModes: [(id: String, label: String)] = [
        ("auto", "自动选择最佳方式"),
        ("desktop", "仅电脑桌面同步盘"),
        ("rclone", "仅命令行远程网盘 (rclone)"),
        ("disabled", "关闭同步")
    ]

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

    private var detectedGDriveDesktopDirs: [String] {
        let fromStatus = appState.gdriveStatus?.desktopDirs ?? []
        let fromHealth = detectedCloudDirs.filter { $0.localizedCaseInsensitiveContains("GoogleDrive") }
        return (fromStatus + fromHealth).reduce(into: [String]()) { acc, item in
            if !item.isEmpty && !acc.contains(item) { acc.append(item) }
        }
    }

    private var effectiveGDriveDirToOpen: String? {
        let trimmed = gdriveDesktopDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return detectedGDriveDesktopDirs.first
    }

    private var detectedRcloneRemotes: [String] {
        appState.gdriveStatus?.rcloneRemotes ?? []
    }

    private var noGDriveChannelAvailable: Bool {
        guard let status = appState.gdriveStatus else { return true }
        return !status.desktopAvailable && !status.rcloneAvailable
    }

    private var isGDriveConfigDirty: Bool {
        let cfg = appState.config
        return gdriveEnabled != (cfg.gdriveEnabled ?? true)
            || gdriveMode != (cfg.gdriveMode ?? "auto")
            || gdriveDesktopDir != (cfg.gdriveDesktopDir ?? "")
            || gdriveRcloneRemote != (cfg.gdriveRcloneRemote ?? "")
            || gdriveRemoteFolder != (cfg.gdriveRemoteFolder ?? "EchoBean")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerBar

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)],
                    alignment: .leading,
                    spacing: 16
                ) {
                    obsidianCard
                    googleDriveCard
                    notebookLMCard
                    customSyncDirsCard
                }
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { syncGDriveDraftFromConfig() }
        .onChange(of: appState.config) { _, _ in
            if !didSyncGDriveDraft {
                syncGDriveDraftFromConfig()
            }
        }
    }

    // MARK: - Top Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("知识沉淀")
                    .font(.title2.bold())
                Text("多目标导出与云盘同步矩阵 · Obsidian 笔记库、Google Drive、NotebookLM 与自定义同步盘")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button {
                Task { await appState.refreshGDriveStatus() }
            } label: {
                if appState.isRefreshingGDrive {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("检测中...")
                            .lineLimit(1)
                    }
                } else {
                    Label("检测云盘通道", systemImage: "antenna.radiowaves.left.and.right")
                        .lineLimit(1)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(appState.isRefreshingGDrive)
        }
    }

    // MARK: - Card 1: Obsidian Local Vault

    private var obsidianCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "books.vertical.fill")
                        .font(.headline)
                        .foregroundStyle(EchoTheme.indigoAccent)
                    Text("Obsidian 本地库")
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    StatusPill(
                        text: obsidianPath.isEmpty ? "未配置" : "实时写入",
                        color: obsidianPath.isEmpty ? .orange : .green
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }

                Text("每天的录音全文、视频知识卡片与 AI 每日复盘会自动写成轻量 Markdown 笔记，方便在 Obsidian 中检索与关联。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)

                pathBox(obsidianPath, label: "当前笔记目录")

                Spacer(minLength: 0)

                FlowLayout(spacing: 8) {
                    Button {
                        appState.openInFinder(obsidianPath)
                    } label: {
                        Label("打开目录", systemImage: "folder")
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)

                    Button {
                        appState.copyToClipboard(obsidianPath, label: "Obsidian 目录路径")
                    } label: {
                        Label("复制路径", systemImage: "doc.on.doc")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(obsidianPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Card 2: Google Drive Dual-Mode

    private var googleDriveCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "externaldrive.badge.icloud")
                        .font(.headline)
                        .foregroundStyle(.blue)
                    Text("Google Drive 双模云盘")
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    gdriveChannelStatusPills
                        .fixedSize(horizontal: true, vertical: false)
                }

                HStack(spacing: 10) {
                    Toggle("开启云盘同步", isOn: $gdriveEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .onChange(of: gdriveEnabled) { _, enabled in
                            if !enabled {
                                gdriveMode = "disabled"
                            } else if gdriveMode == "disabled" {
                                gdriveMode = "auto"
                            }
                        }

                    Spacer(minLength: 4)

                    Text("目标文件夹：\(gdriveRemoteFolder)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let activeDir = effectiveGDriveDirToOpen {
                    pathBox(activeDir, label: "桌面云盘挂载路径")
                } else if !gdriveRcloneRemote.isEmpty {
                    pathBox(gdriveRcloneRemote, label: "rclone 远程网盘")
                } else {
                    Text("支持桌面版 Google Drive 自动识别或命令行 rclone 远端同步。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.orange.opacity(0.20), lineWidth: 1)
                        )
                }

                DisclosureGroup("目录选择与 rclone 高级配置", isExpanded: $showGDriveAdvanced) {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("电脑云盘目录")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                if !detectedGDriveDesktopDirs.isEmpty {
                                    Picker("", selection: $gdriveDesktopDir) {
                                        Text("自动选择检测到的云盘目录").tag("")
                                        ForEach(detectedGDriveDesktopDirs, id: \.self) { dir in
                                            Text(dir).tag(dir)
                                        }
                                        if !gdriveDesktopDir.isEmpty && !detectedGDriveDesktopDirs.contains(gdriveDesktopDir) {
                                            Text("自定义：\(gdriveDesktopDir)").tag(gdriveDesktopDir)
                                        }
                                    }
                                    .labelsHidden()
                                } else {
                                    TextField("留空或手动选择文件夹", text: $gdriveDesktopDir)
                                        .textFieldStyle(.roundedBorder)
                                }

                                Button("选择...") {
                                    chooseGDriveDesktopDir()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("云端目标文件夹")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            TextField("EchoBean", text: $gdriveRemoteFolder)
                                .textFieldStyle(.roundedBorder)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("同步通道模式")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Picker("", selection: $gdriveMode) {
                                ForEach(gdriveModes, id: \.id) { mode in
                                    Text(mode.label).tag(mode.id)
                                }
                            }
                            .labelsHidden()
                            .onChange(of: gdriveMode) { _, newMode in
                                gdriveEnabled = (newMode != "disabled")
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("rclone 远程网盘名")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                if !detectedRcloneRemotes.isEmpty {
                                    Picker("", selection: $gdriveRcloneRemote) {
                                        Text("自动匹配").tag("")
                                        ForEach(detectedRcloneRemotes, id: \.self) { remote in
                                            Text(remote).tag(remote)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(width: 130)
                                }
                                TextField("如 gdrive-main:", text: $gdriveRcloneRemote)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }

                        if noGDriveChannelAvailable {
                            DisclosureGroup("安装与授权指引", isExpanded: $showGDriveGuide) {
                                gdriveSetupGuideContent
                                    .padding(.top, 6)
                            }
                            .font(.caption.weight(.medium))
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

                if let syncInfo = appState.lastGDriveSyncInfo {
                    gdriveSyncResultBanner(syncInfo)
                }

                Spacer(minLength: 0)

                FlowLayout(spacing: 8) {
                    Button {
                        Task { await saveAndSyncGDrive() }
                    } label: {
                        if appState.isSyncingGDrive {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.small)
                                Text("同步中...")
                                    .lineLimit(1)
                            }
                        } else {
                            Label("立即同步", systemImage: "icloud.and.arrow.up.fill")
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(appState.isSyncingGDrive || appState.isSavingConfig || !gdriveEnabled || gdriveMode == "disabled")

                    Button {
                        Task { await saveGDriveConfig() }
                    } label: {
                        Label(isGDriveConfigDirty ? "保存配置*" : "保存配置", systemImage: "checkmark.circle")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(appState.isSavingConfig)

                    if let dir = effectiveGDriveDirToOpen {
                        Button {
                            appState.openInFinder(dir)
                        } label: {
                            Label("打开目录", systemImage: "folder")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .frame(minHeight: 32)
                        .fixedSize(horizontal: true, vertical: false)
                    } else {
                        Button {
                            appState.openURL("https://www.google.com/drive/download/")
                        } label: {
                            Label("下载桌面端", systemImage: "arrow.down.circle")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .frame(minHeight: 32)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Card 3: NotebookLM Learning Pack

    private var notebookLMCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "doc.zipper")
                        .font(.headline)
                        .foregroundStyle(EchoTheme.tealAccent)
                    Text("NotebookLM 学习包")
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    StatusPill(text: "可直接导入", color: EchoTheme.tealAccent)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Text("将近 7 天的录音全文、视频知识与每日复盘整合打包为结构化资料文件，拖拽进 NotebookLM 即可生成播客与问答。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)

                pathBox(notebookLMPath, label: "导出目标目录")

                if let exportInfo = appState.lastExportInfo {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("最近导出 \(exportInfo.files.count) 个文件")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EchoTheme.tealAccent)
                        ForEach(exportInfo.files.prefix(3), id: \.self) { file in
                            Text("• \(file)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(EchoTheme.tealAccent.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                Spacer(minLength: 0)

                FlowLayout(spacing: 8) {
                    Button {
                        Task { await appState.exportNotebookLM(days: 7) }
                    } label: {
                        if appState.isExportingNotebookLM {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.small)
                                Text("导出中...")
                                    .lineLimit(1)
                            }
                        } else {
                            Label("导出近 7 天", systemImage: "square.and.arrow.up")
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.tealAccent)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(appState.isExportingNotebookLM)

                    Button {
                        appState.openInFinder(notebookLMPath)
                    } label: {
                        Label("打开目录", systemImage: "folder")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)

                    Button {
                        appState.openURL("https://notebooklm.google.com/")
                    } label: {
                        Label("打开网页", systemImage: "safari")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Card 4: Custom Sync Directories

    private var customSyncDirsCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "icloud.and.arrow.up")
                        .font(.headline)
                        .foregroundStyle(.purple)
                    Text("自定义同步目录")
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    StatusPill(
                        text: "已启用 \(activeSyncDirs.count) 个",
                        color: activeSyncDirs.isEmpty ? .secondary : .green
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }

                Text("可绑定 iCloud Drive、Dropbox、坚果云或移动硬盘目录，每次整理每日笔记时同步备份。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)

                if !detectedCloudDirs.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("自动发现的云盘目录")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(detectedCloudDirs.prefix(3), id: \.self) { dir in
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.icloud.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                                Text(dir)
                                    .font(.caption2.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                if !activeSyncDirs.contains(dir) {
                                    Button("启用") {
                                        var updated = appState.config
                                        updated.syncDirs.append(dir)
                                        Task { await appState.saveConfig(updated, newAPIKey: nil) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .fixedSize(horizontal: true, vertical: false)
                                } else {
                                    Text("已启用")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.green)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.035))
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                }

                if activeSyncDirs.isEmpty {
                    Text("尚未添加自定义同步目录，点击下方「添加目录」选择电脑文件夹。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.035))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    VStack(spacing: 6) {
                        ForEach(activeSyncDirs, id: \.self) { dir in
                            HStack(spacing: 8) {
                                Image(systemName: "folder.fill")
                                    .font(.caption)
                                    .foregroundStyle(EchoTheme.tealAccent)
                                Text(dir)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                Spacer(minLength: 4)
                                Button {
                                    appState.openInFinder(dir)
                                } label: {
                                    Image(systemName: "arrow.up.forward.square")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help("在访达中打开")

                                Button(role: .destructive) {
                                    Task { await appState.removeSyncDir(dir) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help("移除此同步目录")
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.035))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }

                Spacer(minLength: 0)

                FlowLayout(spacing: 8) {
                    Button {
                        Task { await appState.addSyncDirViaPanel() }
                    } label: {
                        Label("添加目录", systemImage: "folder.badge.plus")
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
                    .controlSize(.regular)
                    .frame(minHeight: 32)
                    .fixedSize(horizontal: true, vertical: false)

                    if let firstDir = activeSyncDirs.first {
                        Button {
                            appState.openInFinder(firstDir)
                        } label: {
                            Label("打开目录", systemImage: "folder")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .frame(minHeight: 32)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Helpers

    private func pathBox(_ path: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            Text(path.isEmpty ? "尚未配置" : path)
                .font(.caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    @ViewBuilder
    private var gdriveChannelStatusPills: some View {
        if let status = appState.gdriveStatus {
            if !status.desktopAvailable && !status.rcloneAvailable {
                StatusPill(text: "未连接", color: .orange, icon: "exclamationmark.triangle.fill")
            } else if status.desktopAvailable && status.rcloneAvailable {
                StatusPill(text: "双通道就绪", color: .green, icon: "checkmark.icloud.fill")
            } else if status.desktopAvailable {
                StatusPill(text: "桌面盘就绪", color: .green, icon: "checkmark.icloud.fill")
            } else {
                StatusPill(text: "rclone 就绪", color: EchoTheme.tealAccent, icon: "cloud.fill")
            }
        } else {
            StatusPill(text: "未检测", color: .secondary, icon: "icloud.slash")
        }
    }

    private var gdriveSetupGuideContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let hint = appState.gdriveStatus?.setupHint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.primary)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
            }
            Text("通道 A：安装并登录 Google Drive Desktop，云盘会自动挂载在 ~/Library/CloudStorage/GoogleDrive-*。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("通道 B：brew install rclone 后执行 rclone config 新建 drive 远端完成 OAuth 授权。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func gdriveSyncResultBanner(_ syncInfo: GDriveSyncResponse) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: syncInfo.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(syncInfo.ok ? .green : .red)
                Text(syncInfo.ok
                     ? "同步成功（\(syncInfo.syncedFiles.count) 个文件）"
                     : "同步未完全成功")
                    .font(.caption.weight(.medium))
            }
            if let err = syncInfo.errors.first {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((syncInfo.ok ? Color.green : Color.red).opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder((syncInfo.ok ? Color.green : Color.red).opacity(0.22), lineWidth: 1)
        )
    }

    private func syncGDriveDraftFromConfig() {
        let cfg = appState.config
        gdriveEnabled = cfg.gdriveEnabled ?? true
        gdriveMode = cfg.gdriveMode ?? "auto"
        gdriveDesktopDir = cfg.gdriveDesktopDir ?? ""
        gdriveRcloneRemote = cfg.gdriveRcloneRemote ?? ""
        let folder = cfg.gdriveRemoteFolder ?? "EchoBean"
        gdriveRemoteFolder = folder.isEmpty ? "EchoBean" : folder
        didSyncGDriveDraft = true
    }

    private func buildUpdatedGDriveConfig() -> BackendConfig {
        var updated = appState.config
        updated.gdriveEnabled = gdriveEnabled
        updated.gdriveMode = gdriveMode
        updated.gdriveDesktopDir = gdriveDesktopDir.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.gdriveRcloneRemote = gdriveRcloneRemote.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = gdriveRemoteFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.gdriveRemoteFolder = folder.isEmpty ? "EchoBean" : folder
        return updated
    }

    private func saveGDriveConfig() async {
        let updated = buildUpdatedGDriveConfig()
        await appState.saveConfig(updated, newAPIKey: nil)
        syncGDriveDraftFromConfig()
    }

    private func saveAndSyncGDrive() async {
        if isGDriveConfigDirty {
            let updated = buildUpdatedGDriveConfig()
            await appState.saveConfig(updated, newAPIKey: nil)
            syncGDriveDraftFromConfig()
        }
        let requestedMode = gdriveMode == "disabled" ? nil : gdriveMode
        await appState.syncGDriveNow(mode: requestedMode)
    }

    private func chooseGDriveDesktopDir() {
        let panel = NSOpenPanel()
        panel.title = "选择 Google Drive 本地同步目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            gdriveDesktopDir = url.path
        }
    }
}
