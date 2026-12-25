import EchoUpdater
import SwiftUI

/// Sleek, non-intrusive top-toolbar pill displayed when a verified update is available or ready.
struct ToolbarUpdatePill: View {
    @ObservedObject var updateManager: UpdateManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        if updateManager.shouldShowChromeBadge {
            Button {
                updateManager.openUpdateSheet()
            } label: {
                HStack(spacing: 6) {
                    ZStack {
                        if !reduceMotion && !updateManager.isReadyToInstall {
                            Circle()
                                .fill(DesignTokens.Colors.accent.opacity(0.32))
                                .frame(width: 11, height: 11)
                                .scaleEffect(pulse ? 1.45 : 0.78)
                                .opacity(pulse ? 0.0 : 0.85)
                                .animation(.easeOut(duration: 1.9).repeatForever(autoreverses: false), value: pulse)
                        }
                        Circle()
                            .fill(updateManager.isReadyToInstall ? DesignTokens.Colors.indigo : DesignTokens.Colors.accent)
                            .frame(width: 6.5, height: 6.5)
                    }
                    .frame(width: 11, height: 11)

                    Text(updateManager.chromeBadgeTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 11)
                .frame(height: DesignTokens.Layout.controlHeight)
                .background(
                    Capsule(style: .continuous)
                        .fill(DesignTokens.Colors.cardBackground)
                        .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 5, y: 1.5)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            (updateManager.isReadyToInstall ? DesignTokens.Colors.indigo : DesignTokens.Colors.accent).opacity(0.32),
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .help("查看 Echooooo 新版本详情并一键更新")
            .onAppear {
                if !reduceMotion {
                    pulse = true
                }
            }
        }
    }
}

/// Post-update "What's New" dismissible glass toast shown once after a completed OTA upgrade.
struct PostUpdateWhatsNewToast: View {
    let receipt: UpdateReceipt
    @Binding var showPopover: Bool
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(DesignTokens.Colors.accent.opacity(0.16))
                    .frame(width: 24, height: 24)
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.accent)
            }

            Button {
                showPopover.toggle()
            } label: {
                HStack(spacing: 6) {
                    Text("已更新至 Echooooo v\(receipt.toVersion)")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("查看本次亮点")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showPopover, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(EchoTheme.heroGradient)
                                .frame(width: 32, height: 32)
                            Image(systemName: "waveform")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(receipt.releaseTitle.isEmpty ? "已更新至 Echooooo v\(receipt.toVersion)" : receipt.releaseTitle)
                                .font(.subheadline.bold())
                            Text("v\(receipt.fromVersion) → v\(receipt.toVersion)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    if !receipt.highlights.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(Array(receipt.highlights.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .top, spacing: 7) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(DesignTokens.Colors.accent)
                                        .padding(.top, 2)
                                    Text(item)
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }

                    HStack {
                        Spacer()
                        Button("知道了") {
                            onDismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DesignTokens.Colors.accent)
                        .controlSize(.small)
                    }
                }
                .padding(16)
                .frame(width: 330)
            }

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.borderless)
            .help("关闭提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial)
        .clipShape(Capsule(style: .continuous))
        .shadow(
            color: DesignTokens.Elevation.toastShadowColor,
            radius: DesignTokens.Elevation.toastShadowRadius,
            y: DesignTokens.Elevation.toastShadowY
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(DesignTokens.Colors.accent.opacity(0.32), lineWidth: DesignTokens.Layout.hairline)
        )
    }
}

/// Apple-grade macOS Sequoia/Tahoe Update Sheet with cryptographic verification status,
/// smooth progress visualization, mirror failover telemetry, and recording-aware deferral.
struct UpdateSheetView: View {
    @ObservedObject var updateManager: UpdateManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerHero
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    mainBodyContent
                }
                .padding(22)
            }
            .frame(maxHeight: 330)

            Divider()
            footerActionBar
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
                .background(DesignTokens.Colors.subtleSurface.opacity(0.55))
        }
        .frame(width: 520)
        .background(DesignTokens.Colors.cardBackground)
    }

    // MARK: - Hero Header

    private var headerHero: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(EchoTheme.heroGradient)
                    .frame(width: 52, height: 52)
                    .shadow(color: DesignTokens.Colors.indigo.opacity(0.24), radius: 8, y: 3)
                Image(systemName: "waveform")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(headerTitle)
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let manifest = updateManager.activeManifest {
                        if manifest.critical {
                            StatusPill(text: "重要更新", color: DesignTokens.Colors.coral, icon: "exclamationmark.shield.fill")
                        } else if manifest.channel == .beta {
                            StatusPill(text: "Beta", color: DesignTokens.Colors.indigo)
                        }
                    }
                }

                if let manifest = updateManager.activeManifest {
                    HStack(spacing: 8) {
                        Text("v\(updateManager.currentShortVersion) → v\(manifest.version)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(DesignTokens.Colors.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(DesignTokens.Colors.accent.opacity(0.11))
                            .clipShape(Capsule())

                        Text(manifest.formattedSize)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)

                        Text(manifest.formattedPublishedDate)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("当前版本 \(updateManager.currentVersionDisplay)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("关闭")
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .background(EchoTheme.editorialWash)
    }

    private var headerTitle: String {
        switch updateManager.state {
        case .checking:
            return "正在检查 Echooooo 更新…"
        case .upToDate:
            return "当前已是最新版本"
        case .incompatibleOS(_, let version):
            return "发现新版本 v\(version)"
        case .available(let m),
             .downloading(let m, _),
             .verifying(let m),
             .readyToInstall(let m, _),
             .deferredForActivity(let m, _, _, _),
             .installing(let m):
            let trimmed = m.releaseTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Echooooo v\(m.version) 已发布" : trimmed
        case .error(_, let m):
            if let m {
                return "更新至 v\(m.version) 时遇到问题"
            }
            return "检查更新暂时不可用"
        case .idle:
            return "Echooooo 更新中心"
        }
    }

    // MARK: - Main Body

    @ViewBuilder
    private var mainBodyContent: some View {
        switch updateManager.state {
        case .checking:
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                VStack(alignment: .leading, spacing: 3) {
                    Text("正在安全连接更新镜像…")
                        .font(.subheadline.weight(.medium))
                    Text("所有更新清单均经过 Ed25519 数字签名离线校验")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 18)

        case .upToDate(let checkedAt, let feedNotPublished):
            HStack(spacing: 12) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(DesignTokens.Colors.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(feedNotPublished
                         ? "当前已是最新版本 v\(updateManager.currentShortVersion)，云端暂未发布更新包"
                         : "Echooooo \(updateManager.currentVersionDisplay) 已是最新")
                        .font(.subheadline.weight(.semibold))
                    Text("上次检查：\(checkedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 10)

        case .incompatibleOS(let required, let version):
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "laptopcomputer.trianglebadge.exclamationmark")
                    .font(.system(size: 24))
                    .foregroundStyle(DesignTokens.Colors.amber)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Echooooo v\(version) 需要 macOS \(required) 或更高版本")
                        .font(.subheadline.weight(.semibold))
                    Text("请先升级您的 macOS 系统，随后即可在应用内一键更新至最新版本。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.Colors.amber.opacity(0.09))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .available(let manifest):
            if updateManager.isRunningFromReadOnlyVolume {
                readOnlyVolumeNotice
            }
            highlightsCard(manifest)

        case .downloading(let manifest, let progress):
            downloadProgressCard(progress)
            highlightsCard(manifest)

        case .verifying(let manifest):
            verifyingSignatureCard
            highlightsCard(manifest)

        case .readyToInstall(let manifest, _):
            if updateManager.isRunningFromReadOnlyVolume {
                readOnlyVolumeNotice
            } else {
                readyToInstallCard(manifest)
            }
            highlightsCard(manifest)

        case .deferredForActivity(let manifest, _, let blocker, let autoPrompt):
            recordingDeferralCard(blocker: blocker, autoPrompt: autoPrompt)
            highlightsCard(manifest)

        case .installing(let manifest):
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                VStack(alignment: .leading, spacing: 3) {
                    Text("正在安全切换至 Echooooo v\(manifest.version)…")
                        .font(.subheadline.weight(.semibold))
                    Text("即将自动关闭并重新打开应用，您的录音与本地笔记均完整保留。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 14)

        case .error(let message, let manifest):
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 22))
                    .foregroundStyle(DesignTokens.Colors.coral)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("未能完成本次更新")
                        .font(.subheadline.weight(.semibold))
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.Colors.coral.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.coral.opacity(0.24), lineWidth: 1)
            )

            if let manifest {
                highlightsCard(manifest)
            }

        case .idle:
            Text("点击下方按钮立即检查可用更新。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private func highlightsCard(_ manifest: UpdateManifest) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.accent)
                Text("本次更新亮点")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Label("Ed25519 已签名", systemImage: "checkmark.shield.fill")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.accent)
            }

            if manifest.highlights.isEmpty {
                Text("包含稳定性优化与体验提升。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(manifest.highlights.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .top, spacing: 9) {
                            Circle()
                                .fill(DesignTokens.Colors.accent)
                                .frame(width: 5.5, height: 5.5)
                                .padding(.top, 6)
                            Text(line)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Colors.subtleSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
        )
    }

    private func downloadProgressCard(_ progress: UpdateProgress) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("正在下载更新包…")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(Int((progress.fractionCompleted * 100).rounded()))%")
                    .font(.subheadline.bold().monospacedDigit())
                    .foregroundStyle(DesignTokens.Colors.accent)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                    Capsule(style: .continuous)
                        .fill(EchoTheme.recordIdleGradient)
                        .frame(width: max(8, geo.size.width * progress.fractionCompleted))
                        .animation(.easeOut(duration: 0.2), value: progress.fractionCompleted)
                }
            }
            .frame(height: 8)

            HStack(spacing: 8) {
                Text(progress.formattedTransferred)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                if let speed = progress.formattedSpeed {
                    Text("· \(speed)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if let eta = progress.formattedETA {
                    Text("· \(eta)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if progress.didFailoverMirror, let host = progress.activeMirrorHost {
                    Text("已切换加速镜像 (\(host))")
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.Colors.accent)
                }
            }
        }
        .padding(14)
        .background(DesignTokens.Colors.accent.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DesignTokens.Colors.accent.opacity(0.22), lineWidth: 1)
        )
    }

    private var verifyingSignatureCard: some View {
        HStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("正在校验数字签名与安装包完整性…")
                    .font(.subheadline.weight(.semibold))
                Text("核验 SHA-256 摘要、Ed25519 公钥签名及应用代码签名")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(DesignTokens.Colors.indigo.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DesignTokens.Colors.indigo.opacity(0.22), lineWidth: 1)
        )
    }

    private func readyToInstallCard(_ manifest: UpdateManifest) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(DesignTokens.Colors.accent.opacity(0.15))
                    .frame(width: 34, height: 34)
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.accent)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Echooooo v\(manifest.version) 已下载并完成安全校验")
                    .font(.subheadline.weight(.semibold))
                Text("可立即平滑重启替换，或选择在退出应用时自动完成安装。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(DesignTokens.Colors.accent.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DesignTokens.Colors.accent.opacity(0.25), lineWidth: 1)
        )
    }

    private func recordingDeferralCard(blocker: UpdateActivityBlocker, autoPrompt: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "waveform.badge.exclamationmark")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.amber)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(blocker.bannerTitle)
                        .font(.subheadline.weight(.semibold))
                    Text(blocker.bannerSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if autoPrompt {
                HStack(spacing: 6) {
                    Image(systemName: "bell.badge.fill")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.accent)
                    Text("已开启结束后自动提醒安装")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DesignTokens.Colors.accent)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Colors.amber.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DesignTokens.Colors.amber.opacity(0.30), lineWidth: 1)
        )
    }

    private var readOnlyVolumeNotice: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "externaldrive.badge.checkmark")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.indigo)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("检测到当前正从只读磁盘映像运行")
                    .font(.subheadline.weight(.semibold))
                Text("点击「移至应用程序并更新」后，Echooooo 会直接将新版本安装到「应用程序」文件夹并从该位置启动。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Colors.indigo.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DesignTokens.Colors.indigo.opacity(0.22), lineWidth: 1)
        )
    }

    // MARK: - Footer Actions

    @ViewBuilder
    private var footerActionBar: some View {
        switch updateManager.state {
        case .available(let manifest):
            HStack(spacing: 10) {
                Button("跳过此版本") {
                    updateManager.skipVersion(manifest.version)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)

                Spacer()

                Button("稍后") {
                    dismiss()
                }
                .buttonStyle(.bordered)

                Button {
                    updateManager.startDownload(manifest: manifest)
                } label: {
                    Text(updateManager.isRunningFromReadOnlyVolume ? "移至「应用程序」并更新" : "下载并更新")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
            }

        case .downloading:
            HStack {
                Spacer()
                Button("取消下载") {
                    updateManager.cancelDownload()
                }
                .buttonStyle(.bordered)
            }

        case .verifying, .installing, .checking:
            HStack {
                Spacer()
                Button("隐藏窗口") {
                    dismiss()
                }
                .buttonStyle(.bordered)
            }

        case .readyToInstall(let manifest, _):
            HStack(spacing: 10) {
                Button("跳过此版本") {
                    updateManager.skipVersion(manifest.version)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)

                Spacer()

                Button("稍后") {
                    dismiss()
                }
                .buttonStyle(.bordered)

                Button("退出时安装") {
                    updateManager.scheduleInstallOnQuit()
                }
                .buttonStyle(.bordered)

                Button {
                    updateManager.installNow(moveToApplicationsIfReadOnly: true)
                } label: {
                    Text(updateManager.isRunningFromReadOnlyVolume ? "移至「应用程序」并更新" : "立即更新并重启")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
            }

        case .deferredForActivity:
            HStack(spacing: 10) {
                Button("稍后") {
                    dismiss()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("退出时自动安装") {
                    updateManager.scheduleInstallOnQuit()
                }
                .buttonStyle(.bordered)

                Button {
                    updateManager.setAutoPromptAfterActivity()
                } label: {
                    Text("结束后自动提醒安装")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
            }

        case .error(_, let manifest):
            HStack(spacing: 10) {
                Spacer()
                Button("稍后") {
                    dismiss()
                }
                .buttonStyle(.bordered)

                Button {
                    if let manifest {
                        updateManager.startDownload(manifest: manifest)
                    } else {
                        Task { await updateManager.checkForUpdates(userInitiated: true, presentSheetIfFound: true) }
                    }
                } label: {
                    Text("重试")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
            }

        case .upToDate, .incompatibleOS, .idle:
            HStack {
                Spacer()
                Button("好的") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
            }
        }
    }
}
