import AppKit
import SwiftUI

enum EnvironmentPreflightDisplayMode {
    case onboarding
    case settings
    case sheet
}

/// Reusable Bright Apple Daylight / Warm Ceramic Liquid Glass local environment
/// detection & one-click deployment panel embedded in Onboarding, Settings, and the Setup Sheet.
struct EnvironmentPreflightSection: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var preflight: EnvironmentPreflightService
    let mode: EnvironmentPreflightDisplayMode

    @State private var showOptionalInOnboarding: Bool = false
    @State private var showDeployLogs: Bool = false

    init(appState: AppState, mode: EnvironmentPreflightDisplayMode) {
        self.appState = appState
        _preflight = ObservedObject(wrappedValue: appState.environmentPreflight)
        self.mode = mode
    }

    private var requiredItems: [EnvironmentComponentStatus] {
        preflight.mergedItems.filter(\.required)
    }

    private var optionalItems: [EnvironmentComponentStatus] {
        preflight.mergedItems.filter { !$0.required }
    }

    private var missingRequiredCount: Int {
        preflight.missingRequiredCount
    }

    private var hasDeployableMissingRequired: Bool {
        !preflight.deployableMissingRequiredItems.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: mode == .onboarding ? 12 : 14) {
            if mode == .settings {
                settingsHeaderRow
            }

            summaryAndHostCard

            if !requiredItems.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    sectionTitleRow(
                        title: "必需运行环境",
                        subtitle: missingRequiredCount == 0
                            ? "本地后台、麦克风权限、离线语音模型与 FFmpeg 均已就绪"
                            : "有 \(missingRequiredCount) 项核心依赖未就绪，可直接点击一键补齐或逐项部署"
                    )
                    VStack(spacing: 8) {
                        ForEach(requiredItems) { item in
                            componentRowCard(item)
                        }
                    }
                }
            }

            if !optionalItems.isEmpty {
                if mode == .onboarding {
                    onboardingOptionalDisclosure
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionTitleRow(
                            title: "可选工作台组件",
                            subtitle: "视频剪藏 (yt-dlp)、本机大模型 (Ollama)、Obsidian 目录与云盘同步 (rclone)"
                        )
                        VStack(spacing: 8) {
                            ForEach(optionalItems) { item in
                                componentRowCard(item)
                            }
                        }
                    }
                }
            }

            if !preflight.deployLogs.isEmpty {
                deployLogDrawer
            }
        }
        .environment(\.colorScheme, .light)
    }

    // MARK: - Settings Section Header

    private var settingsHeaderRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("本地环境检测与一键部署")
                .font(.headline)
                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)

            StatusPill(
                text: missingRequiredCount == 0 ? "环境已就绪" : "缺 \(missingRequiredCount) 项必需",
                color: missingRequiredCount == 0 ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.amber,
                icon: missingRequiredCount == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )

            Spacer(minLength: 6)

            Button {
                appState.showEnvironmentSetupSheet = true
            } label: {
                Label("独立面板", systemImage: "macwindow.on.rectangle")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                Task { await appState.refreshEnvironmentPreflight() }
            } label: {
                if preflight.isChecking {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("检测中…").font(.caption)
                    }
                } else {
                    Label("重新检测", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(preflight.isChecking)
        }
    }

    // MARK: - Summary + One-Click Batch CTA + Host Tooling Bar

    private var summaryAndHostCard: some View {
        let host = preflight.hostTooling
        let isAllReady = missingRequiredCount == 0

        return ceramicCard(
            borderColor: isAllReady
                ? DesignTokens.CeramicGlass.hairlineBorder
                : DesignTokens.CeramicGlass.amber.opacity(0.32)
        ) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .center, spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                (isAllReady ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.amber)
                                    .opacity(0.13)
                            )
                            .frame(width: 36, height: 36)
                        Image(systemName: isAllReady ? "checkmark.shield.fill" : "shippingbox.and.arrow.backward.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isAllReady ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.amber)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(isAllReady ? "本地工作台环境就绪" : "检测到 \(missingRequiredCount) 项必需环境待补齐")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)

                            if preflight.isChecking {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                        }

                        Text(
                            isAllReady
                                ? "离线语音转写、音频转码与录音权限均已通过检测。"
                                : "应用内直接下载模型与运行依赖，自动支持国内镜像加速。"
                        )
                        .font(.caption)
                        .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 7) {
                        if mode == .onboarding {
                            Button {
                                Task { await appState.refreshEnvironmentPreflight() }
                            } label: {
                                Label(preflight.isChecking ? "检测中" : "重新检测", systemImage: "arrow.clockwise")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(preflight.isChecking)
                        }

                        if hasDeployableMissingRequired || preflight.isDeployingMissingBatch {
                            Button {
                                showDeployLogs = true
                                Task { await appState.deployAllMissingEnvironment(includeOptional: false) }
                            } label: {
                                HStack(spacing: 5) {
                                    if preflight.isDeployingMissingBatch {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .tint(.white)
                                    } else {
                                        Image(systemName: "arrow.down.circle.fill")
                                            .font(.caption)
                                    }
                                    Text(preflight.isDeployingMissingBatch ? "正在补齐…" : "一键补齐缺失环境")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(DesignTokens.CeramicGlass.emeraldCTA)
                                .clipShape(Capsule(style: .continuous))
                                .shadow(color: DesignTokens.CeramicGlass.emerald.opacity(0.24), radius: 5, y: 2)
                            }
                            .buttonStyle(.plain)
                            .disabled(preflight.isDeployingMissingBatch || preflight.isChecking)
                        }
                    }
                }

                Divider()
                    .overlay(DesignTokens.CeramicGlass.subtleDivider)

                HStack(spacing: 7) {
                    hostBadge(
                        label: "\(host.arch) · \(host.macOSVersion.isEmpty ? "macOS" : host.macOSVersion)",
                        ready: true
                    )
                    hostBadge(
                        label: host.brewPath != nil ? "Homebrew" : "未装 Homebrew",
                        ready: host.brewPath != nil
                    )
                    hostBadge(
                        label: host.uvPath != nil ? "uv 可用" : (host.python3Path != nil ? "Python3" : "无 Python3"),
                        ready: host.uvPath != nil || host.python3Path != nil
                    )
                    if host.freeDiskGB > 0 {
                        hostBadge(
                            label: String(format: "磁盘 %.1f GB", host.freeDiskGB),
                            ready: host.freeDiskGB >= 1.0
                        )
                    }

                    Spacer(minLength: 4)

                    if appState.processManager.isBundledRuntimeAvailable {
                        StatusPill(text: "独立包", color: DesignTokens.CeramicGlass.emerald)
                    } else if appState.processManager.isUserDeployedRuntimeAvailable {
                        StatusPill(text: "已部署运行时", color: DesignTokens.CeramicGlass.emerald)
                    } else if mode != .onboarding {
                        Button("指定源码目录") {
                            appState.processManager.chooseRepoFolderViaPanel()
                            Task { await appState.refreshEnvironmentPreflight() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
        }
    }

    // MARK: - Component Row Card

    private func componentRowCard(_ item: EnvironmentComponentStatus) -> some View {
        let st = item.statusKind
        let isSenseVoiceDownloading = (item.id == "sensevoice_model")
            && ((appState.modelStatus?.downloading ?? false) || appState.isStartingModelDownload)
        let isDeploying = item.deployState.deploying
            || st == .deploying
            || preflight.activeDeployTarget == item.id
            || isSenseVoiceDownloading

        let effectiveProgress: Double = {
            if isSenseVoiceDownloading, let m = appState.modelStatus {
                return m.progressPct
            }
            return item.deployState.progressPct
        }()

        let effectiveProgressMessage: String = {
            if isSenseVoiceDownloading, let m = appState.modelStatus {
                let dlMB = Double(max(0, m.downloadedBytes)) / (1024.0 * 1024.0)
                let totBytes = m.totalBytes > 0 ? m.totalBytes : Int64(228.5 * 1024.0 * 1024.0)
                let totMB = Double(totBytes) / (1024.0 * 1024.0)
                let fileSuffix = m.currentFile.isEmpty ? "" : " · \(m.currentFile)"
                return String(format: "正在下载模型 %.1f / %.1f MB%@", dlMB, totMB, fileSuffix)
            }
            return item.deployState.message.isEmpty ? "正在部署 \(item.name)…" : item.deployState.message
        }()

        let tint: Color = {
            if isDeploying { return DesignTokens.CeramicGlass.emerald }
            switch st {
            case .ready: return DesignTokens.CeramicGlass.emerald
            case .deploying: return DesignTokens.CeramicGlass.emerald
            case .degraded: return DesignTokens.CeramicGlass.amber
            case .missing: return item.required ? DesignTokens.CeramicGlass.coral : DesignTokens.CeramicGlass.amber
            case .error: return DesignTokens.CeramicGlass.coral
            }
        }()

        let statusText: String = {
            if isDeploying { return "部署中" }
            switch st {
            case .ready: return "已就绪"
            case .deploying: return "部署中"
            case .degraded: return "待启动"
            case .missing: return item.id == "microphone_permission" ? "待授权" : (item.required ? "缺少必选" : "未安装")
            case .error: return item.id == "microphone_permission" ? "已拒绝" : "需修复"
            }
        }()

        let statusIcon: String = {
            if isDeploying { return "arrow.down.circle.fill" }
            if item.id == "microphone_permission" {
                return st == .ready ? "mic.fill" : "mic.slash.fill"
            }
            switch st {
            case .ready: return "checkmark.circle.fill"
            case .deploying: return "arrow.down.circle.fill"
            case .degraded: return "exclamationmark.circle.fill"
            case .missing, .error: return "exclamationmark.triangle.fill"
            }
        }()

        let automatedMethods = item.deployMethods.filter(\.automated)
        let primaryAutomated: EnvironmentDeployMethodSpec? = {
            if let rec = item.recommendedMethod,
               let matched = automatedMethods.first(where: { $0.method == rec }) {
                return matched
            }
            return automatedMethods.first
        }()
        let manualMethod = item.deployMethods.first(where: { !$0.automated })

        return ceramicCard(
            borderColor: isDeploying
                ? DesignTokens.CeramicGlass.emerald.opacity(0.35)
                : DesignTokens.CeramicGlass.hairlineBorder
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(tint.opacity(0.13))
                            .frame(width: 28, height: 28)
                        Image(systemName: statusIcon)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(tint)
                    }
                    .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(item.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                                .lineLimit(1)

                            StatusPill(text: statusText, color: tint)

                            if let ver = item.version, !ver.isEmpty {
                                Text(ver)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                                    .lineLimit(1)
                            }
                        }

                        Text(item.detail)
                            .font(.caption)
                            .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if let path = item.path, !path.isEmpty {
                            Text(EchoTheme.friendlyPathDisplay(path))
                                .font(.caption2.monospaced())
                                .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 8)

                    if st != .ready && !isDeploying {
                        HStack(spacing: 6) {
                            if let primary = primaryAutomated {
                                Button(shortActionLabel(for: item, spec: primary)) {
                                    showDeployLogs = true
                                    Task {
                                        if item.id == "sensevoice_model" {
                                            await appState.startSenseVoiceModelDownload(force: false)
                                        } else {
                                            await appState.deployEnvironmentComponent(
                                                componentId: item.id,
                                                method: primary.method
                                            )
                                        }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(item.required ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.indigo)
                                .controlSize(.small)
                                .help(primary.description.isEmpty ? primary.label : primary.description)
                            }

                            if automatedMethods.count > 1 {
                                Menu("更多") {
                                    ForEach(automatedMethods) { m in
                                        Button(m.label) {
                                            showDeployLogs = true
                                            Task {
                                                await appState.deployEnvironmentComponent(
                                                    componentId: item.id,
                                                    method: m.method
                                                )
                                            }
                                        }
                                    }
                                }
                                .menuStyle(.borderedButton)
                                .controlSize(.small)
                            }

                            if let manual = manualMethod, primaryAutomated == nil || mode != .onboarding {
                                if !manual.downloadURL.isEmpty, let url = URL(string: manual.downloadURL) {
                                    Button("官网下载") {
                                        NSWorkspace.shared.open(url)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                } else if !manual.command.isEmpty {
                                    Button("复制命令") {
                                        appState.copyToClipboard(manual.command, label: "\(item.name) 安装命令")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                }

                if isDeploying {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: min(max(effectiveProgress / 100.0, 0.04), 1.0))
                            .progressViewStyle(.linear)
                            .tint(DesignTokens.CeramicGlass.emerald)
                        HStack {
                            Text(effectiveProgressMessage)
                                .font(.caption2)
                                .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(Int(effectiveProgress.rounded()))%")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                        }
                    }
                    .padding(.top, 2)
                }

                if !isDeploying, !item.deployState.error.isEmpty, st != .ready {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(DesignTokens.CeramicGlass.coral)
                        Text(item.deployState.error)
                            .font(.caption2)
                            .foregroundStyle(DesignTokens.CeramicGlass.coral)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DesignTokens.CeramicGlass.coral.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
        }
    }

    // MARK: - Optional Disclosure (Onboarding) & Logs

    private var onboardingOptionalDisclosure: some View {
        let readyOptional = optionalItems.filter { $0.statusKind == .ready }.count
        return ExpandableSectionCard(
            "可选工作台扩展（yt-dlp / Ollama / Obsidian / rclone）",
            icon: "puzzlepiece.extension",
            badge: "\(readyOptional)/\(optionalItems.count) 已就绪",
            isExpanded: $showOptionalInOnboarding,
            isNested: true
        ) {
            VStack(spacing: 8) {
                ForEach(optionalItems) { item in
                    componentRowCard(item)
                }
            }
        }
    }

    private var deployLogDrawer: some View {
        ExpandableSectionCard(
            "部署与检测日志",
            icon: "terminal",
            badge: "\(preflight.deployLogs.count) 条",
            isExpanded: $showDeployLogs,
            isNested: true
        ) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(preflight.deployLogs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 110)
            .background(DesignTokens.CeramicGlass.recessedWell)
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous))
        }
    }

    // MARK: - Helpers

    private func shortActionLabel(for item: EnvironmentComponentStatus, spec: EnvironmentDeployMethodSpec) -> String {
        if item.id == "microphone_permission" {
            return spec.method == "open_privacy_settings" ? "前往授权" : "授权麦克风"
        }
        if item.id == "sensevoice_model" {
            return "下载模型"
        }
        if item.id == "obsidian_vault" {
            return "初始化目录"
        }
        if item.id == "local_llm" && spec.method == "start_service" {
            return "启动服务"
        }
        switch spec.actionType {
        case "in_app_download":
            return "下载部署"
        case "create_dir":
            return "创建目录"
        case "open_external":
            return "前往获取"
        default:
            return "直接部署"
        }
    }

    private func sectionTitleRow(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption.weight(.bold))
                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
        }
    }

    private func hostBadge(label: String, ready: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(ready ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.inkTertiary)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(ready ? DesignTokens.CeramicGlass.inkPrimary : DesignTokens.CeramicGlass.inkSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(DesignTokens.CeramicGlass.recessedWell)
        .clipShape(Capsule(style: .continuous))
    }

    private func ceramicCard<Content: View>(
        borderColor: Color = DesignTokens.CeramicGlass.hairlineBorder,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .fill(DesignTokens.CeramicGlass.elevatedCard)
                    .shadow(color: DesignTokens.CeramicGlass.contactShadow, radius: 5, y: 1.5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: DesignTokens.Layout.hairline)
            )
    }
}
