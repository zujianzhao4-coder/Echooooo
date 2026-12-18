import AppKit
import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var audioRecorder: MacAudioRecorder
    @ObservedObject var clipboardMonitor: ClipboardLinkMonitor
    @ObservedObject var updateManager: UpdateManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Lazily refreshed once on popover appear (never polled inside `body`).
    @State private var popoverClipboardClip: DetectedClipboardLink?
    @State private var justMarkedHighlight: Bool = false

    init(appState: AppState) {
        self.appState = appState
        self.audioRecorder = appState.audioRecorder
        self.clipboardMonitor = appState.clipboardMonitor
        self.updateManager = appState.updateManager
    }

    private var stats: DailyStats {
        appState.daily?.stats ?? .empty
    }

    private var activeClipboardClip: DetectedClipboardLink? {
        clipboardMonitor.detectedClip ?? popoverClipboardClip
    }

    private var isEngineOnline: Bool {
        appState.processManager.runState.isRunning || appState.health != nil
    }

    private var engineStatusLabel: String {
        if isEngineOnline {
            return "本地引擎就绪"
        }
        if case .starting = appState.processManager.runState {
            return "服务启动中..."
        }
        return "服务离线"
    }

    private var asrModePillText: String {
        let mode = (appState.health?.asrMode ?? appState.config.asrMode).lowercased()
        return mode == "local" ? "本地 · ¥0" : "云端增强"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // Studio Header + Health Pill
            headerSection

            // Subtle Verified Update Badge Row (zero modal interruption)
            if updateManager.shouldShowChromeBadge {
                updateAvailableBannerRow
            }

            // Primary Gradient Record / Stop Card (+ inline Highlight while recording)
            primaryRecordCard

            // Smart Clipboard Quick-Clip Banner / Action (zero pasteboard polling in body)
            smartClipboardSection

            // Today Compact Studio Metrics
            todayStatsStrip

            // Quick Actions
            VStack(spacing: 5) {
                studioActionRow(
                    title: "问问过去的自己",
                    icon: "sparkles",
                    iconColor: DesignTokens.Colors.accent,
                    shortcut: "⌘⇧K"
                ) {
                    appState.openAskMemoryFromGlobalTrigger()
                }

                studioActionRow(
                    title: "桌面悬浮小组件",
                    icon: appState.isFloatingHUDVisible ? "pip.exit" : "pip.enter",
                    iconColor: appState.isFloatingHUDVisible ? DesignTokens.Colors.accent : .secondary,
                    badge: appState.isFloatingHUDVisible ? "悬浮中" : nil,
                    badgeColor: DesignTokens.Colors.accent,
                    shortcut: "⌘⇧E"
                ) {
                    appState.toggleFloatingHUD()
                }

                studioActionRow(
                    title: "打开主面板",
                    icon: "macwindow",
                    iconColor: .primary
                ) {
                    openMainWindow()
                }

                studioActionRow(
                    title: appState.isSummarizing ? "正在生成今日总结..." : "生成今日总结",
                    icon: "wand.and.stars",
                    iconColor: DesignTokens.Colors.indigo,
                    disabled: appState.isSummarizing
                ) {
                    Task { await appState.summarizeToday() }
                }

                studioActionRow(
                    title: "打开学习包目录",
                    icon: "folder",
                    iconColor: .secondary
                ) {
                    let dir = appState.health?.notebooklmDir ?? appState.config.notebooklmDir
                    appState.openInFinder(dir)
                }
            }

            // Compact Global Shortcut Legend
            shortcutLegendStrip

            Divider()

            // Footer: Quit
            Button(role: .destructive) {
                appState.shutdown()
                NSApplication.shared.terminate(nil)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "power")
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(width: 16)
                    Text("退出 Echooooo")
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(Color.primary.opacity(0.025))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(14)
        .frame(width: 308)
        .onAppear {
            appState.registerMainWindowOpener {
                openWindow(id: "main")
            }
            clipboardMonitor.refreshIfNeeded()
            popoverClipboardClip = clipboardMonitor.inspectCurrentClipboardAnyURL()
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(EchoTheme.heroGradient)
                    .frame(width: 34, height: 34)
                    .shadow(color: DesignTokens.Colors.indigo.opacity(0.22), radius: 5, y: 2)
                Image(systemName: "waveform")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Echooooo")
                        .font(.system(size: 14.5, weight: .bold, design: .rounded))
                    Text(asrModePillText)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(DesignTokens.Colors.accent.opacity(0.11))
                        .clipShape(Capsule())
                }

                HStack(spacing: 4) {
                    PulsingStatusDot(
                        isOnline: isEngineOnline,
                        onlineColor: DesignTokens.Colors.accent
                    )
                    Text(engineStatusLabel)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(isEngineOnline ? .secondary : DesignTokens.Colors.amber)
                }
            }

            Spacer(minLength: 4)

            if !isEngineOnline {
                Button("启动") {
                    Task {
                        await appState.processManager.restartBackend()
                        await appState.refreshAll(loadConfig: true)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
    }

    // MARK: - Gradient Primary Record / Stop Card

    @ViewBuilder
    private var primaryRecordCard: some View {
        if appState.isUploadingRecording {
            HStack(spacing: 9) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                VStack(alignment: .leading, spacing: 1) {
                    Text("正在转写刚才的录音...")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("完成后将自动写入今日工作台")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.82))
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(EchoTheme.recordIdleGradient.opacity(0.84))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if audioRecorder.isRecording {
            HStack(spacing: 8) {
                Button {
                    Task { await appState.toggleRecording() }
                } label: {
                    HStack(spacing: 9) {
                        ZStack {
                            Circle()
                                .fill(Color.white.opacity(0.24))
                                .frame(width: 24, height: 24)
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(Color.white)
                                .frame(width: 9, height: 9)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("停止并转写")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white)
                                if !reduceMotion {
                                    RecordingMicroWaveformBars(level: audioRecorder.currentLevel, color: .white)
                                }
                            }
                            Text(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds))
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.92))
                        }

                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .background(EchoTheme.recordActiveGradient)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: DesignTokens.Colors.coral.opacity(0.28), radius: 8, y: 2.5)
                }
                .buttonStyle(.plain)

                Button {
                    triggerHighlightTap()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: justMarkedHighlight ? "checkmark" : "star.fill")
                            .font(.system(size: 13, weight: .bold))
                        Text(justMarkedHighlight ? "已标" : "重点")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(justMarkedHighlight ? DesignTokens.Colors.accent : DesignTokens.Colors.amber)
                    .frame(width: 50, height: 50)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(
                                justMarkedHighlight
                                    ? DesignTokens.Colors.accent.opacity(0.14)
                                    : DesignTokens.Colors.amber.opacity(0.14)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                (justMarkedHighlight ? DesignTokens.Colors.accent : DesignTokens.Colors.amber).opacity(0.32),
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .help("在录音中标记一个重点高光 ★")
            }
        } else {
            Button {
                Task { await appState.toggleRecording() }
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.18))
                            .frame(width: 30, height: 30)
                        Image(systemName: "mic.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text("开始语音记录")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(.white)
                        Text("本地静音降噪 · 自动转写整理")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.80))
                    }

                    Spacer(minLength: 4)

                    Text("⌘⇧R")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(EchoTheme.recordIdleGradient)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: DesignTokens.Colors.accent.opacity(0.24), radius: 8, y: 2.5)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Smart Clipboard Quick-Clip Banner

    @ViewBuilder
    private var smartClipboardSection: some View {
        if let clip = activeClipboardClip {
            Button {
                let raw = clip.rawText
                let note = clip.suggestedNote
                clipboardMonitor.markConsumed(clip.url)
                popoverClipboardClip = nil
                Task {
                    _ = await appState.submitClip(url: raw, note: note)
                }
            } label: {
                HStack(spacing: 9) {
                    ZStack {
                        Circle()
                            .fill(DesignTokens.Colors.indigo.opacity(0.16))
                            .frame(width: 26, height: 26)
                        if appState.isSubmittingClip {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "link.badge.plus")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(DesignTokens.Colors.indigo)
                        }
                    }

                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 5) {
                            Text("检测到 \(clip.platformLabel) 链接")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        Text(clip.suggestedNote.isEmpty ? "点击一键收录并 AI 提炼要点" : clip.suggestedNote)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 4)

                    Text("提炼")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 3.5)
                        .background(DesignTokens.Colors.indigo)
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DesignTokens.Colors.indigo.opacity(0.085))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.indigo.opacity(0.28), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(appState.isSubmittingClip)
        } else {
            studioActionRow(
                title: appState.isSubmittingClip ? "正在提交链接..." : "剪贴板链接提炼",
                icon: "link.badge.plus",
                iconColor: DesignTokens.Colors.indigo,
                shortcut: "⌘⇧V",
                disabled: appState.isSubmittingClip
            ) {
                Task {
                    let ok = await appState.quickClipFromClipboardOrOpenComposer()
                    if ok {
                        popoverClipboardClip = nil
                    }
                }
            }
        }
    }

    // MARK: - Today Stats & Action Rows

    private var todayStatsStrip: some View {
        HStack(spacing: 8) {
            miniStat("录音", "\(stats.audioChunks)")
            miniStat("时长", EchoTheme.formatDurationMMSS(stats.speechSec))
            miniStat("收藏", "\(stats.clipsCount)")
            miniStat("重点", "\(stats.highlightsCount)")
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
        .background(DesignTokens.Colors.subtleSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
        )
    }

    private func miniStat(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(.primary)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func studioActionRow(
        title: String,
        icon: String,
        iconColor: Color,
        badge: String? = nil,
        badgeColor: Color = DesignTokens.Colors.accent,
        shortcut: String? = nil,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .frame(width: 17)

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let badge {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.12))
                        .clipShape(Capsule())
                }

                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(DesignTokens.Colors.subtleSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1.0)
        .background(Color.primary.opacity(0.032))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var shortcutLegendStrip: some View {
        HStack(spacing: 0) {
            Text("全局快捷键 · ⌘⇧R 录音 · ⌘⇧V 剪藏 · ⌘⇧K 问AI · ⌘⇧E 悬浮窗")
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 2)
    }

    private func triggerHighlightTap() {
        justMarkedHighlight = true
        Task {
            await appState.markHighlight(note: "")
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            justMarkedHighlight = false
        }
    }

    private func openMainWindow() {
        appState.bringMainWindowToFront()
    }

    private var updateAvailableBannerRow: some View {
        Button {
            updateManager.openUpdateSheet()
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(DesignTokens.Colors.accent.opacity(0.16))
                        .frame(width: 24, height: 24)
                    Image(systemName: updateManager.isReadyToInstall ? "checkmark.seal.fill" : "arrow.down.circle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                }

                Text(updateManager.menuBarBadgeTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(DesignTokens.Colors.accent.opacity(0.085))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.accent.opacity(0.28), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
