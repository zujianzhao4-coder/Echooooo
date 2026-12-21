import AppKit
import SwiftUI

struct SyncKnowledgeView: View {
    @ObservedObject var appState: AppState

    @State private var gdriveEnabled: Bool = true
    @State private var gdriveMode: String = "auto"
    @State private var gdriveDesktopDir: String = ""
    @State private var gdriveRcloneRemote: String = ""
    @State private var gdriveRemoteFolder: String = "Echooooo"
    @State private var didSyncGDriveDraft = false
    @State private var isHydratingGDriveDraft = false
    @State private var gdriveSaveDebounceTask: Task<Void, Never>?
    @State private var hasUnsavedGDriveDraft = false

    @State private var showAdvancedSync = false
    @State private var showSavedIndicator = false
    @State private var savedFadeTask: Task<Void, Never>?

    private let gdriveModes: [(id: String, label: String)] = [
        ("auto", "自动选择"),
        ("desktop", "仅本地云盘挂载目录"),
        ("rclone", "仅 rclone 远端"),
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

    private var isGDriveActive: Bool {
        gdriveEnabled && gdriveMode != "disabled"
    }

    private var hasGDriveChannel: Bool {
        if let status = appState.gdriveStatus {
            return status.desktopAvailable || status.rcloneAvailable
        }
        return effectiveGDriveDirToOpen != nil || !gdriveRcloneRemote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var normalizedBoundGDrivePaths: Set<String> {
        var set = Set<String>()
        if let dir = effectiveGDriveDirToOpen {
            set.insert(normalizePath(dir))
        }
        for dir in detectedGDriveDesktopDirs {
            set.insert(normalizePath(dir))
        }
        return set
    }

    private var filteredCustomSyncDirs: [String] {
        let raw = !appState.config.syncDirs.isEmpty ? appState.config.syncDirs : (appState.health?.syncDirs ?? [])
        let bound = normalizedBoundGDrivePaths
        return raw.filter { dir in
            let norm = normalizePath(dir)
            if bound.contains(norm) { return false }
            if norm.lowercased().contains("googledrive-") { return false }
            return true
        }
    }

    private var detectedRcloneRemotes: [String] {
        appState.gdriveStatus?.rcloneRemotes ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                headerBar
                autoSyncSection
                FeishuSyncCard(appState: appState)
                notebookLMSection
                advancedSyncDisclosure
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Colors.windowBackground)
        .onAppear {
            syncGDriveDraftFromConfig()
        }
        .onDisappear {
            gdriveSaveDebounceTask?.cancel()
            gdriveSaveDebounceTask = nil
            if hasUnsavedGDriveDraft {
                hasUnsavedGDriveDraft = false
                Task { await saveGDriveConfigAuto() }
            }
        }
        .onChange(of: appState.config) { _, _ in
            if !didSyncGDriveDraft {
                syncGDriveDraftFromConfig()
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("同步")
                    .font(.title2.bold())
                Text("自动将每日笔记与转写内容备份到您的本地知识库和云端硬盘")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if showSavedIndicator {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                    Text("已保存")
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.green)
                .transition(.opacity)
            }
        }
    }

    // MARK: - Section 1: 自动同步

    private var autoSyncSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("自动同步")
                .font(.headline)

            VStack(spacing: 0) {
                // Row 1: Obsidian
                obsidianRow
                    .padding(16)

                Divider()
                    .padding(.horizontal, 16)

                // Row 2: Google Drive
                googleDriveRow
                    .padding(16)

                Divider()
                    .padding(.horizontal, 16)

                // Row 3: 自定义文件夹
                customFoldersRow
                    .padding(16)
            }
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: DesignTokens.Layout.hairline)
            )
        }
    }

    private var obsidianRow: some View {
        HStack(alignment: .center, spacing: 14) {
            EchoAssetImage(.ecosystemObsidian, size: 38, cornerRadius: 9)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Obsidian")
                        .font(.subheadline.weight(.semibold))
                    StatusPill(
                        text: appState.obsidianEnabled ? "已开启" : "未开启",
                        color: appState.obsidianEnabled ? .green : .secondary
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }

                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(EchoTheme.friendlyPathDisplay(obsidianPath))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Button("更改位置") {
                chooseObsidianLocation()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)

            Toggle("", isOn: Binding(
                get: { appState.obsidianEnabled },
                set: { newValue in
                    let previous = appState.obsidianEnabled
                    appState.obsidianEnabled = newValue
                    Task {
                        let ok = await appState.updateConfigPatch(obsidianEnabled: newValue)
                        if ok {
                            flashSavedBadge()
                        } else {
                            appState.obsidianEnabled = previous
                        }
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
    }

    private var googleDriveRow: some View {
        HStack(alignment: .center, spacing: 14) {
            EchoAssetImage(.ecosystemGdrive, size: 38, cornerRadius: 9)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Google Drive")
                        .font(.subheadline.weight(.semibold))
                    gdriveStatusPill
                        .fixedSize(horizontal: true, vertical: false)
                }

                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(gdriveFriendlyLocationText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Button("更改位置") {
                chooseGDriveDesktopDir()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)

            Toggle("", isOn: Binding(
                get: { isGDriveActive },
                set: { newValue in
                    gdriveEnabled = newValue
                    if !newValue {
                        gdriveMode = "disabled"
                    } else if gdriveMode == "disabled" {
                        gdriveMode = "auto"
                    }
                    Task { await saveGDriveConfigAuto() }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
    }

    private var gdriveFriendlyLocationText: String {
        if let dir = effectiveGDriveDirToOpen {
            return EchoTheme.friendlyPathDisplay(dir)
        }
        if !gdriveRcloneRemote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "远程云盘目录"
        }
        let folder = gdriveRemoteFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        return "Google 云端硬盘 / \(folder.isEmpty ? "Echooooo" : folder)"
    }

    @ViewBuilder
    private var gdriveStatusPill: some View {
        if appState.isSyncingGDrive {
            StatusPill(text: "同步中...", color: DesignTokens.Colors.accent, isSpinning: true)
        } else if !isGDriveActive {
            StatusPill(text: "未开启", color: .secondary)
        } else if hasGDriveChannel {
            StatusPill(text: "已开启", color: .green)
        } else {
            StatusPill(text: "待绑定目录", color: .orange)
        }
    }

    private var customFoldersRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.purple.opacity(0.11))
                        .frame(width: 38, height: 38)
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.purple)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("自定义文件夹")
                        .font(.subheadline.weight(.semibold))
                    Text("可同步备份到 iCloud 云盘、Dropbox 或本地硬盘目录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Button {
                    Task {
                        await appState.addSyncDirViaPanel()
                        flashSavedBadge()
                    }
                } label: {
                    Label("添加文件夹", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }

            if filteredCustomSyncDirs.isEmpty {
                Text("暂未添加自定义文件夹")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 52)
            } else {
                VStack(spacing: 8) {
                    ForEach(filteredCustomSyncDirs, id: \.self) { dir in
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill")
                                .font(.caption)
                                .foregroundStyle(EchoTheme.tealAccent)
                            Text(EchoTheme.friendlyPathDisplay(dir))
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            Button {
                                appState.openInFinder(dir)
                            } label: {
                                Image(systemName: "arrow.up.forward.square")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("在访达中打开")

                            Button(role: .destructive) {
                                Task {
                                    await appState.removeSyncDir(dir)
                                    flashSavedBadge()
                                }
                            } label: {
                                Image(systemName: "minus.circle")
                                    .font(.caption)
                                    .foregroundStyle(.red.opacity(0.85))
                            }
                            .buttonStyle(.borderless)
                            .help("移除")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.primary.opacity(0.035))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(.leading, 52)
            }
        }
    }

    // MARK: - Section 2: 导出到 NotebookLM

    private var notebookLMSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("导出到 NotebookLM")
                .font(.headline)

            EchoCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 14) {
                        EchoAssetImage(.ecosystemNotebooklm, size: 38, cornerRadius: 9)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("整合近 7 天录音与笔记资料")
                                .font(.subheadline.weight(.semibold))
                            Text("一键打包为适合导入 NotebookLM 的整洁文稿，方便生成播客与问答")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 8)
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task {
                                await appState.exportNotebookLM(days: 7)
                            }
                        } label: {
                            if appState.isExportingNotebookLM {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("导出中...")
                                }
                            } else {
                                Label("导出近 7 天", systemImage: "square.and.arrow.up")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(EchoTheme.tealAccent)
                        .controlSize(.regular)
                        .frame(minHeight: 32)
                        .disabled(appState.isExportingNotebookLM)

                        Button {
                            appState.openURL("https://notebooklm.google.com/")
                        } label: {
                            Text("前往 NotebookLM ↗")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .frame(minHeight: 32)

                        Spacer()

                        if appState.lastExportInfo != nil {
                            Button("打开导出目录") {
                                let target = appState.lastExportInfo?.exportDir ?? notebookLMPath
                                appState.openInFinder(target)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Bottom Collapsed Advanced Sync Disclosure

    private var advancedSyncDisclosure: some View {
        ExpandableSectionCard("高级同步选项", icon: "gearshape.2", isExpanded: $showAdvancedSync) {
            VStack(alignment: .leading, spacing: 14) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                    GridRow {
                        Text("云盘目标子目录")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Echooooo", text: $gdriveRemoteFolder)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: gdriveRemoteFolder) { _, _ in
                                scheduleGDriveDebouncedSave()
                            }
                            .onSubmit {
                                gdriveSaveDebounceTask?.cancel()
                                Task { await saveGDriveConfigAuto() }
                            }
                    }

                    GridRow {
                        Text("同步通道偏好")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("", selection: $gdriveMode) {
                            ForEach(gdriveModes, id: \.id) { mode in
                                Text(mode.label).tag(mode.id)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: gdriveMode) { _, newMode in
                            guard !isHydratingGDriveDraft else { return }
                            gdriveEnabled = (newMode != "disabled")
                            Task { await saveGDriveConfigAuto() }
                        }
                    }

                    GridRow {
                        Text("rclone 远端名称")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            if !detectedRcloneRemotes.isEmpty {
                                Picker("", selection: Binding(
                                    get: { detectedRcloneRemotes.contains(gdriveRcloneRemote) ? gdriveRcloneRemote : "" },
                                    set: { newVal in
                                        gdriveRcloneRemote = newVal
                                        gdriveSaveDebounceTask?.cancel()
                                        Task { await saveGDriveConfigAuto() }
                                    }
                                )) {
                                    Text("自动匹配").tag("")
                                    ForEach(detectedRcloneRemotes, id: \.self) { remote in
                                        Text(remote).tag(remote)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 140)
                            }
                            TextField("例如 gdrive:", text: $gdriveRcloneRemote)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: gdriveRcloneRemote) { _, _ in
                                    scheduleGDriveDebouncedSave()
                                }
                                .onSubmit {
                                    gdriveSaveDebounceTask?.cancel()
                                    Task { await saveGDriveConfigAuto() }
                                }
                        }
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        let requestedMode = gdriveMode == "disabled" ? nil : gdriveMode
                        Task { await appState.syncGDriveNow(mode: requestedMode) }
                    } label: {
                        if appState.isSyncingGDrive {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("同步中...")
                            }
                        } else {
                            Text("立即同步 Google Drive")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isSyncingGDrive || !isGDriveActive)

                    Button("刷新云盘状态") {
                        Task { await appState.refreshGDriveStatus() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isRefreshingGDrive)
                }
            }
        }
    }

    // MARK: - Helpers

    private func normalizePath(_ raw: String) -> String {
        ((raw as NSString).expandingTildeInPath as NSString).standardizingPath
    }

    private func chooseObsidianLocation() {
        let panel = NSOpenPanel()
        panel.title = "选择 Obsidian 笔记文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task {
            let ok = await appState.updateConfigPatch(obsidianVaultDir: url.path, obsidianEnabled: true)
            if ok {
                flashSavedBadge()
            }
        }
    }

    private func chooseGDriveDesktopDir() {
        let panel = NSOpenPanel()
        panel.title = "选择 Google Drive 本地文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        gdriveDesktopDir = url.path
        gdriveEnabled = true
        if gdriveMode == "disabled" {
            gdriveMode = "auto"
        }
        Task { await saveGDriveConfigAuto() }
    }

    private func syncGDriveDraftFromConfig() {
        isHydratingGDriveDraft = true
        let cfg = appState.config
        gdriveEnabled = cfg.gdriveEnabled ?? true
        gdriveMode = cfg.gdriveMode ?? "auto"
        gdriveDesktopDir = cfg.gdriveDesktopDir ?? ""
        gdriveRcloneRemote = cfg.gdriveRcloneRemote ?? ""
        let rawFolder = (cfg.gdriveRemoteFolder ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        gdriveRemoteFolder = (rawFolder.isEmpty || rawFolder == "EchoBean") ? "Echooooo" : rawFolder
        if appState.hasLoadedInitialConfig {
            didSyncGDriveDraft = true
        }
        Task { @MainActor in
            isHydratingGDriveDraft = false
        }
    }

    private func scheduleGDriveDebouncedSave() {
        guard !isHydratingGDriveDraft else { return }
        hasUnsavedGDriveDraft = true
        gdriveSaveDebounceTask?.cancel()
        gdriveSaveDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            await saveGDriveConfigAuto()
        }
    }

    private func saveGDriveConfigAuto() async {
        hasUnsavedGDriveDraft = false
        var patch = ConfigPatchPayload()
        patch.gdriveEnabled = gdriveEnabled
        patch.gdriveMode = gdriveMode
        patch.gdriveDesktopDir = gdriveDesktopDir.trimmingCharacters(in: .whitespacesAndNewlines)
        patch.gdriveRcloneRemote = gdriveRcloneRemote.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = gdriveRemoteFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        patch.gdriveRemoteFolder = (folder.isEmpty || folder == "EchoBean") ? "Echooooo" : folder
        let ok = await appState.patchSettingsConfig(patch, showToast: false)
        if ok {
            flashSavedBadge()
        }
    }

    private func flashSavedBadge() {
        withAnimation(.easeInOut(duration: 0.15)) {
            showSavedIndicator = true
        }
        savedFadeTask?.cancel()
        savedFadeTask = Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                showSavedIndicator = false
            }
        }
    }
}
