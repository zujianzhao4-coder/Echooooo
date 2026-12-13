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
    @State private var showGDriveGuidePopover = false
    @State private var showGDriveGuideDisclosure = false
    @State private var showAdvancedSyncOptions = false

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
            VStack(alignment: .leading, spacing: 18) {
                Text("笔记与云盘同步")
                    .font(.title2.bold())

                googleDriveSyncCard
                obsidianCard
                cloudSyncCard
                notebookLMCard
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

    // MARK: - Google Drive Cloud Sync Card

    private var googleDriveSyncCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Label("Google Drive 云盘同步", systemImage: "externaldrive.badge.icloud")
                        .font(.headline)

                    gdriveChannelStatusPills

                    Spacer()

                    Button {
                        Task { await appState.refreshGDriveStatus() }
                    } label: {
                        if appState.isRefreshingGDrive {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("检测中...")
                            }
                        } else {
                            Label("检测云盘", systemImage: "antenna.radiowaves.left.and.right")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isRefreshingGDrive)
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                    GridRow {
                        Text("自动同步").foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Toggle("开启云盘同步", isOn: $gdriveEnabled)
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .onChange(of: gdriveEnabled) { _, enabled in
                                    if !enabled {
                                        gdriveMode = "disabled"
                                    } else if gdriveMode == "disabled" {
                                        gdriveMode = "auto"
                                    }
                                }
                            Text("每日笔记与学习包可一键同步到云端")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    GridRow {
                        Text("电脑云盘目录").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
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
                                    TextField("未检测到桌面云盘，可留空或手动选择文件夹", text: $gdriveDesktopDir)
                                        .textFieldStyle(.roundedBorder)
                                }

                                Button("选择目录...") {
                                    chooseGDriveDesktopDir()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            if !gdriveDesktopDir.isEmpty {
                                Text(gdriveDesktopDir)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }

                    GridRow {
                        Text("云端目标文件夹").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("EchoBean", text: $gdriveRemoteFolder)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 220)
                            Text("每日笔记与学习包将存放在云盘的这个文件夹下")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.callout)

                DisclosureGroup("高级同步方式（多通道 / 远程网盘配置）", isExpanded: $showAdvancedSyncOptions) {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                        GridRow {
                            Text("同步方式").foregroundStyle(.secondary)
                            Picker("", selection: $gdriveMode) {
                                ForEach(gdriveModes, id: \.id) { mode in
                                    Text(mode.label).tag(mode.id)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 250)
                            .onChange(of: gdriveMode) { _, newMode in
                                gdriveEnabled = (newMode != "disabled")
                            }
                        }

                        GridRow {
                            Text("远程网盘名 (rclone)").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                if !detectedRcloneRemotes.isEmpty {
                                    Picker("", selection: $gdriveRcloneRemote) {
                                        Text("自动匹配 / 未指定").tag("")
                                        ForEach(detectedRcloneRemotes, id: \.self) { remote in
                                            Text(remote).tag(remote)
                                        }
                                        if !gdriveRcloneRemote.isEmpty && !detectedRcloneRemotes.contains(gdriveRcloneRemote) {
                                            Text(gdriveRcloneRemote).tag(gdriveRcloneRemote)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(width: 210)
                                }

                                TextField("输入或微调 remote 名称（如 gdrive-main:）", text: $gdriveRcloneRemote)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                    .font(.callout)
                    .padding(.top, 8)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button {
                        Task { await saveAndSyncGDrive() }
                    } label: {
                        if appState.isSyncingGDrive {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("同步中...")
                            }
                        } else {
                            Label("立即同步到 Google Drive", systemImage: "icloud.and.arrow.up.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.indigoAccent)
                    .disabled(appState.isSyncingGDrive || appState.isSavingConfig || !gdriveEnabled || gdriveMode == "disabled")

                    Button {
                        Task { await saveGDriveConfig() }
                    } label: {
                        if appState.isSavingConfig {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(isGDriveConfigDirty ? "保存云盘配置*" : "保存云盘配置", systemImage: "checkmark.circle")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(appState.isSavingConfig)

                    Spacer()

                    if noGDriveChannelAvailable {
                        Button {
                            showGDriveGuidePopover.toggle()
                        } label: {
                            Label("配置 / 授权指引", systemImage: "questionmark.circle.fill")
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)
                        .popover(isPresented: $showGDriveGuidePopover, arrowEdge: .bottom) {
                            gdriveSetupGuideContent
                                .frame(width: 440)
                                .padding(16)
                        }
                    }
                }

                if noGDriveChannelAvailable {
                    DisclosureGroup("配置 / 授权指引（当前未检测到可用 Google Drive 通道）", isExpanded: $showGDriveGuideDisclosure) {
                        gdriveSetupGuideContent
                            .padding(.top, 8)
                    }
                    .font(.callout.weight(.medium))
                    .padding(12)
                    .background(Color.orange.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                if let syncInfo = appState.lastGDriveSyncInfo {
                    gdriveSyncResultBanner(syncInfo)
                }
            }
        }
    }

    @ViewBuilder
    private var gdriveChannelStatusPills: some View {
        if let status = appState.gdriveStatus {
            if !status.desktopAvailable && !status.rcloneAvailable {
                StatusPill(text: "未连接", color: .orange, icon: "exclamationmark.triangle.fill")
            } else {
                if status.desktopAvailable {
                    StatusPill(text: "电脑云盘已连接", color: .green, icon: "checkmark.icloud.fill")
                }
                if status.rcloneAvailable {
                    StatusPill(text: "远程网盘已连接", color: EchoTheme.tealAccent, icon: "cloud.fill")
                }
            }
        } else {
            StatusPill(text: "未连接", color: .secondary, icon: "icloud.slash")
        }
    }

    private var gdriveSetupGuideContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let hint = appState.gdriveStatus?.setupHint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("通道 A：Google Drive 桌面同步盘（推荐）")
                    .font(.caption.weight(.semibold))
                Text("安装并登录 Google Drive for Desktop 后，云盘会自动挂载在 ~/Library/CloudStorage/GoogleDrive-*。点击「检测通道」即可自动识别。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("前往下载 Google Drive Desktop") {
                    appState.openURL("https://www.google.com/drive/download/")
                }
                .buttonStyle(.link)
                .font(.caption)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("通道 B：rclone 命令行远端授权")
                    .font(.caption.weight(.semibold))
                Text("1. 安装 rclone：brew install rclone\n2. 运行 rclone config 新建 type = drive 的远端（如 gdrive-main）并完成浏览器 OAuth 授权。\n3. 回到本页点击「检测通道」，选择对应 remote 后即可一键同步。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func gdriveSyncResultBanner(_ syncInfo: GDriveSyncResponse) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: syncInfo.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(syncInfo.ok ? .green : .red)
                Text(syncInfo.ok
                     ? "同步成功（共同步 \(syncInfo.syncedFiles.count) 个文件）"
                     : "同步未完全成功")
                    .font(.callout.weight(.medium))
                Spacer()
            }

            if !syncInfo.syncedFiles.isEmpty {
                ForEach(syncInfo.syncedFiles.prefix(8), id: \.self) { file in
                    Text("• \(file)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if syncInfo.syncedFiles.count > 8 {
                    Text("... 以及另外 \(syncInfo.syncedFiles.count - 8) 个文件")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if !syncInfo.errors.isEmpty {
                ForEach(syncInfo.errors, id: \.self) { err in
                    Text("错误：\(err)")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((syncInfo.ok ? Color.green : Color.red).opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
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

    private var obsidianCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("本地笔记目录（Obsidian）", systemImage: "books.vertical.fill")
                        .font(.headline)
                    Spacer()
                    Button {
                        appState.openInFinder(obsidianPath)
                    } label: {
                        Label("打开笔记目录", systemImage: "folder")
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

                Text("每天的录音全文、收藏视频与每日总结都会自动保存成轻量的 Markdown 笔记，方便在 Obsidian 或其他笔记软件中直接查看和关联。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var cloudSyncCard: some View {
        EchoCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("其他同步文件夹（iCloud / Dropbox / 坚果云等）", systemImage: "icloud.and.arrow.up")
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
                    Text("自动检测到的电脑云盘目录")
                        .font(.subheadline.weight(.medium))

                    if detectedCloudDirs.isEmpty {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "externaldrive.badge.icloud")
                                .font(.title2)
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 6) {
                                Text("暂未检测到已登录的 Google Drive 电脑版")
                                    .font(.callout.weight(.medium))
                                Text("安装并登录 Google Drive 电脑版后，会自动同步每日笔记与学习包；也可以直接点击下方「手动选择同步目录」绑定 iCloud、坚果云或任意文件夹。")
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
                    Label("学习资料包（NotebookLM）", systemImage: "doc.zipper")
                        .font(.headline)
                    Spacer()
                    StatusPill(text: "可直接导入 NotebookLM", color: EchoTheme.tealAccent)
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
                            Label("一键导出近 7 天学习包", systemImage: "square.and.arrow.up")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(EchoTheme.tealAccent)
                    .disabled(appState.isExportingNotebookLM)

                    Button {
                        appState.openInFinder(notebookLMPath)
                    } label: {
                        Label("打开学习包目录", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        appState.openURL("https://notebooklm.google.com/")
                    } label: {
                        Label("打开 NotebookLM 网页", systemImage: "safari")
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
