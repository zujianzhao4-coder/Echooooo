import EchoUpdater
import SwiftUI

/// Dedicated Settings → 更新中心 card with silent-check toggles, channel selection,
/// custom mirror feed URL configuration, and honest iPhone / Apple Watch companion parity guidance.
struct UpdateSettingsSection: View {
    @ObservedObject var updateManager: UpdateManager
    let onCopyCompanionGuide: () -> Void

    @State private var showAdvancedMirror = false
    @State private var customFeedDraft = ""
    @State private var copiedCompanionGuide = false

    private var statusSummaryText: String {
        switch updateManager.state {
        case .checking:
            return "正在检查可用更新…"
        case .available(let m):
            return "发现新版本 v\(m.version)（\(m.formattedSize)）"
        case .downloading(let m, let p):
            let pct = Int((p.fractionCompleted * 100).rounded())
            return "正在下载 v\(m.version)（\(pct)%）"
        case .verifying(let m):
            return "正在校验 v\(m.version) 数字签名…"
        case .readyToInstall(let m, _):
            return "新版本 v\(m.version) 已就绪，可立即重启安装"
        case .deferredForActivity(let m, _, _, _):
            return "新版本 v\(m.version) 已就绪，将在录音/同步结束后安装"
        case .incompatibleOS(let req, let ver):
            return "发现 v\(ver)，需 macOS \(req) 或更高版本"
        case .upToDate(let date, let feedNotPublished):
            if feedNotPublished {
                return "当前已是最新版本 v\(updateManager.currentShortVersion)，云端暂未发布更新包 · 上次检查 \(Self.relativeTimeString(from: date))"
            }
            return "已是最新版本 · 上次检查 \(Self.relativeTimeString(from: date))"
        case .error(let msg, _):
            return msg
        case .installing(let m):
            return "正在安装 v\(m.version)…"
        case .idle:
            if let last = updateManager.lastCheckedAt {
                return "上次检查：\(Self.relativeTimeString(from: last))"
            }
            return "Ed25519 数字签名保护 · 多镜像自动容灾"
        }
    }

    private var primaryButtonTitle: String {
        switch updateManager.state {
        case .checking:
            return "检查中…"
        case .installing:
            return "安装中…"
        case .available:
            return "查看新版本"
        case .downloading, .verifying:
            return "查看进度"
        case .readyToInstall, .deferredForActivity:
            return "立即安装"
        case .error(_, .some):
            return "查看详情"
        default:
            return "立即检查更新"
        }
    }

    private var isPrimaryActionDisabled: Bool {
        switch updateManager.state {
        case .checking, .installing:
            return true
        default:
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("更新中心")
                    .font(.headline)
                Spacer()
                if let scheduled = updateManager.installOnQuitScheduledVersion {
                    StatusPill(text: "退出时安装 v\(scheduled)", color: DesignTokens.Colors.indigo, icon: "arrow.down.circle.fill")
                } else {
                    Text(updateManager.currentVersionDisplay)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                // Hero Status & Check Row
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                (updateManager.shouldShowChromeBadge ? DesignTokens.Colors.accent : DesignTokens.Colors.indigo)
                                    .opacity(0.13)
                            )
                            .frame(width: 36, height: 36)
                        Image(systemName: updateManager.shouldShowChromeBadge ? "arrow.down.app.fill" : "checkmark.seal.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(updateManager.shouldShowChromeBadge ? DesignTokens.Colors.accent : DesignTokens.Colors.indigo)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Echooooo macOS \(updateManager.currentVersionDisplay)")
                                .font(.subheadline.weight(.semibold))
                            Text(updateManager.channel.displayTitle)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DesignTokens.Colors.accent)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 1.5)
                                .background(DesignTokens.Colors.accent.opacity(0.11))
                                .clipShape(Capsule())
                        }
                        Text(statusSummaryText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 8)

                    Button {
                        if updateManager.activeManifest != nil {
                            updateManager.openUpdateSheet()
                        } else {
                            Task {
                                await updateManager.checkForUpdates(userInitiated: true, presentSheetIfFound: true)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if case .checking = updateManager.state {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(.white)
                            } else {
                                Image(systemName: updateManager.activeManifest != nil ? "arrow.down.circle.fill" : "arrow.triangle.2.circlepath")
                                    .font(.caption2)
                            }
                            Text(primaryButtonTitle)
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)
                    .controlSize(.small)
                    .disabled(isPrimaryActionDisabled)
                }
                .padding(16)

                Divider()
                    .padding(.horizontal, 16)

                // Toggles & Channel
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: $updateManager.autoCheckEnabled) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("自动检查更新")
                                .font(.subheadline)
                            Text("启动后静默检查并每 6 小时检测一次，不会打断录音，也不弹出阻塞窗口")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Toggle(isOn: $updateManager.autoDownloadEnabled) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("自动在后台下载更新")
                                .font(.subheadline)
                            Text("默认关闭以节省流量；开启后检测到新版本将在后台静默下载并完成签名校验")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("更新通道")
                                .font(.subheadline)
                            Text(updateManager.channel.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Picker("", selection: $updateManager.channel) {
                            ForEach(UpdateChannel.allCases) { ch in
                                Text(ch.displayTitle).tag(ch)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 220)
                    }
                }
                .padding(16)

                Divider()
                    .padding(.horizontal, 16)

                // Companion Mobile Version Parity Row
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "iphone.and.applewatch")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.indigo)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("iPhone 与 Apple Watch 伴侣端")
                                .font(.subheadline.weight(.medium))
                            Text("同步基线 v\(updateManager.currentShortVersion)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(DesignTokens.Colors.subtleSurface)
                                .clipShape(Capsule())
                        }
                        Text("受苹果 iOS 平台安全机制限制，iPhone 与手表端需通过 TestFlight 或 Xcode 数据线同步更新。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    Button(copiedCompanionGuide ? "已复制指引" : "复制同步指引") {
                        onCopyCompanionGuide()
                        copiedCompanionGuide = true
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            copiedCompanionGuide = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(16)

                Divider()
                    .padding(.horizontal, 16)

                // Collapsible Advanced Custom Feed / Mirror
                ExpandableSectionCard("高级：自定义更新源 / 镜像地址", icon: "network", isExpanded: $showAdvancedMirror, isNested: true) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("可选填入自托管 OSS / Cloudflare R2 / Vercel 加速镜像的 latest-mac.json 完整 HTTPS 地址；留空将自动使用官方 GitHub Releases 源与内置容灾策略。所有自定义源仍强制要求 Ed25519 签名验证。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 8) {
                            TextField("https://cdn.example.com/echooooo/latest-mac.json", text: $customFeedDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                .onSubmit {
                                    if updateManager.saveCustomFeedURL(customFeedDraft) {
                                        customFeedDraft = updateManager.customFeedURLString
                                    }
                                }

                            Button("保存") {
                                if updateManager.saveCustomFeedURL(customFeedDraft) {
                                    customFeedDraft = updateManager.customFeedURLString
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(DesignTokens.Colors.accent)
                            .controlSize(.small)

                            if !updateManager.customFeedURLString.isEmpty {
                                Button("恢复默认") {
                                    customFeedDraft = ""
                                    updateManager.resetCustomFeedURL()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
                .padding(12)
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
        .onAppear {
            customFeedDraft = updateManager.customFeedURLString
        }
    }

    private static func relativeTimeString(from date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
