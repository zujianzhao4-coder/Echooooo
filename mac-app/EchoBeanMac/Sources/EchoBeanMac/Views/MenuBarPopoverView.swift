import AppKit
import SwiftUI

/// Flagship bright Apple Daylight Ceramic Liquid Glass MenuBar Workbench.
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
    @State private var hoveredRow: String? = nil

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
            return "服务启动中…"
        }
        return "服务离线"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 1. Studio Header + SenseVoice Local Badge
            headerSection

            // 2. Multi-Device Online Strip (Mac / iPhone / Watch / AI Passport / Plaud)
            deviceOnlineStrip

            // 3. Verified Update Banner (zero modal interruption)
            if updateManager.shouldShowChromeBadge {
                updateAvailableBannerRow
            }

            // 4. Hardware Sync Live Receipt (if active)
            if let hwToast = appState.islandHardwareToast {
                hardwareSyncBannerRow(hwToast)
            }

            // 5. Primary Luminous Ceramic Record / Pause / ★ 重点 / Stop Card
            primaryRecordCard

            // 6. Smart Clipboard Quick-Clip / Live Pipeline Progress Section
            smartClipboardSection

            // 7. Today Compact Studio Metrics Card
            todayStatsStrip

            // 8. Streamlined Quick Actions
            VStack(spacing: 5) {
                studioActionRow(
                    id: "ask",
                    title: "问问过去的自己",
                    icon: "sparkles",
                    iconColor: DesignTokens.CeramicGlass.emerald,
                    shortcut: appState.globalHotkeysEnabled ? appState.shortcutLabel(for: .askMemory) : nil,
                    emphasized: true
                ) {
                    appState.openAskMemoryFromGlobalTrigger()
                }

                floatingIslandControlRow

                studioActionRow(
                    id: "main",
                    title: "打开主工作台",
                    icon: "macwindow",
                    iconColor: DesignTokens.CeramicGlass.inkPrimary
                ) {
                    openMainWindow()
                }

                studioActionRow(
                    id: "summarize",
                    title: appState.isSummarizing ? "正在生成今日总结…" : "生成今日总结",
                    icon: "wand.and.stars",
                    iconColor: DesignTokens.CeramicGlass.indigo,
                    disabled: appState.isSummarizing
                ) {
                    Task { await appState.summarizeToday() }
                }

                studioActionRow(
                    id: "vault",
                    title: appState.obsidianEnabled ? "打开 Obsidian 笔记目录" : "打开学习包目录",
                    icon: appState.obsidianEnabled ? "book.closed.fill" : "folder",
                    iconColor: DesignTokens.CeramicGlass.inkSecondary
                ) {
                    let dir = appState.obsidianEnabled
                        ? (appState.health?.obsidianDir.isEmpty == false ? appState.health!.obsidianDir : appState.config.obsidianVaultDir)
                        : (appState.health?.notebooklmDir ?? appState.config.notebooklmDir)
                    appState.openInFinder(dir)
                }
            }

            // 9. Compact Shortcut Legend
            shortcutLegendStrip

            Rectangle()
                .fill(DesignTokens.CeramicGlass.subtleDivider)
                .frame(height: 0.75)

            // 10. Clean Quit Row (route through NSApp.terminate so applicationShouldTerminate recording guard always runs)
            Button(role: .destructive) {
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
                .foregroundStyle(hoveredRow == "quit" ? DesignTokens.CeramicGlass.coral : DesignTokens.CeramicGlass.inkSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(hoveredRow == "quit" ? DesignTokens.CeramicGlass.coral.opacity(0.08) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { setHover("quit", $0) }
        }
        .padding(14)
        .frame(width: 320)
        .background(
            ZStack {
                DesignTokens.CeramicGlass.popoverCanvas
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.75),
                        DesignTokens.CeramicGlass.popoverCanvas
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        )
        .preferredColorScheme(.light)
        .environment(\.colorScheme, .light)
        .animation(reduceMotion ? nil : DesignTokens.CeramicGlass.islandSpring, value: audioRecorder.isRecording)
        .animation(reduceMotion ? nil : DesignTokens.CeramicGlass.microSpring, value: audioRecorder.isPaused)
        .animation(reduceMotion ? nil : DesignTokens.CeramicGlass.microSpring, value: appState.islandClipActivity?.statusHeadline)
        .onAppear {
            appState.registerMainWindowOpener {
                openWindow(id: "main")
            }
            clipboardMonitor.refreshIfNeeded()
            popoverClipboardClip = clipboardMonitor.inspectPopoverClipboardCandidate()
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(DesignTokens.CeramicGlass.emeraldCTA)
                    .frame(width: 34, height: 34)
                    .shadow(color: DesignTokens.CeramicGlass.emerald.opacity(0.24), radius: 6, y: 2)
                Image(systemName: "waveform")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text("Echooooo")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)

                    Text(appState.asrIslandBadgeText)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(DesignTokens.CeramicGlass.emerald.opacity(0.11))
                        .clipShape(Capsule(style: .continuous))
                }

                HStack(spacing: 4) {
                    PulsingStatusDot(
                        isOnline: isEngineOnline,
                        onlineColor: DesignTokens.CeramicGlass.emerald
                    )
                    Text(engineStatusLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isEngineOnline ? DesignTokens.CeramicGlass.inkSecondary : DesignTokens.CeramicGlass.amber)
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
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.CeramicGlass.emerald)
                .controlSize(.mini)
            }
        }
    }

    // MARK: - Device Online Pill Strip (Mac / iPhone / Watch / AI Passport / Plaud)

    private var deviceOnlineStrip: some View {
        let pills = appState.connectedDevicePills
        let hasExternal = pills.count > 1

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(pills) { pill in
                    Button {
                        appState.bringMainWindowToFront()
                        appState.selectedTab = .devices
                    } label: {
                        HStack(spacing: 4.5) {
                            Circle()
                                .fill(DesignTokens.CeramicGlass.emerald)
                                .frame(width: 5.5, height: 5.5)
                            Image(systemName: pill.icon)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                            Text(pill.name)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                            if let detail = pill.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                            }
                        }
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 4.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(DesignTokens.CeramicGlass.elevatedCard)
                                .shadow(color: DesignTokens.CeramicGlass.contactShadow, radius: 2, y: 1)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(
                                    pill.isPrimaryMac
                                        ? DesignTokens.CeramicGlass.hairlineBorder
                                        : DesignTokens.CeramicGlass.emerald.opacity(0.28),
                                    lineWidth: 0.85
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .help("点击打开多设备连接中心")
                }

                // Subtle ecosystem quick-add pill
                Button {
                    appState.bringMainWindowToFront()
                    appState.selectedTab = .devices
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "plus")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(hasExternal ? "设备" : "iPhone · Watch · Passport · Plaud")
                            .font(.system(size: 9.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(DesignTokens.CeramicGlass.pillFill)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(DesignTokens.CeramicGlass.hairlineBorder, lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .help("管理 iPhone / Apple Watch / AI Passport / Plaud 多端接入")
            }
            .padding(.vertical, 1)
        }
    }

    // MARK: - Hardware Sync Live Receipt Row

    private func hardwareSyncBannerRow(_ toast: IslandHardwareSyncToast) -> some View {
        HStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(DesignTokens.CeramicGlass.emerald.opacity(0.13))
                    .frame(width: 24, height: 24)
                Image(systemName: toast.deviceIcon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesignTokens.CeramicGlass.emerald)
            }

            Button {
                appState.openIslandTaskInWorkbench(taskId: nil)
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(toast.headline)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                        .lineLimit(1)
                    Text(toast.isSyncing ? "\(toast.transportLabel)同步中…" : "\(toast.transportLabel)同步完成 · 点击查看")
                        .font(.system(size: 10))
                        .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                appState.dismissIslandHardwareToast()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(DesignTokens.CeramicGlass.elevatedCard)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(DesignTokens.CeramicGlass.emerald.opacity(0.06))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(DesignTokens.CeramicGlass.emerald.opacity(0.28), lineWidth: 1)
        )
    }

    // MARK: - Primary Record / Pause / Highlight / Stop Card

    @ViewBuilder
    private var primaryRecordCard: some View {
        if appState.isUploadingRecording {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.22))
                        .frame(width: 28, height: 28)
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                }
                let isCloudASR = (appState.health?.asrMode ?? appState.config.asrMode).lowercased() == "cloud"
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(isCloudASR ? "云端 ASR 正在转写…" : "SenseVoice 正在本地转写…")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("完成后将自动写入 \(appState.primaryDestinationLabel)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.86))
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(DesignTokens.CeramicGlass.recordReadyCTA)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .shadow(color: DesignTokens.CeramicGlass.emerald.opacity(0.22), radius: 8, y: 2.5)
        } else if audioRecorder.isRecording {
            let isPaused = audioRecorder.isPaused
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    // Live waveform + status + monospaced timer
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            PulsingStatusDot(
                                isOnline: !isPaused,
                                onlineColor: DesignTokens.CeramicGlass.coral
                            )
                            Text(isPaused ? "录音已暂停" : "正在语音收录")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(isPaused ? DesignTokens.CeramicGlass.amber : DesignTokens.CeramicGlass.coral)

                            Spacer(minLength: 4)

                            IslandAcousticWaveform(
                                level: audioRecorder.currentLevel,
                                isPaused: isPaused,
                                activeColor: DesignTokens.CeramicGlass.coral,
                                pausedColor: DesignTokens.CeramicGlass.amber,
                                barWidth: 2.4,
                                spacing: 2.2,
                                maxHeight: 15
                            )
                        }

                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds))
                                .font(.system(size: 20, weight: .bold, design: .monospaced))
                                .monospacedDigit()
                                .contentTransition(.numericText())
                                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)

                            Text(appState.asrIslandBadgeText)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(DesignTokens.CeramicGlass.emerald.opacity(0.10))
                                .clipShape(Capsule(style: .continuous))
                        }
                    }
                }

                // Tactile 3-Button Recording Control Bar: ★ 标重点 / 暂停 / 停止并转写
                HStack(spacing: 6) {
                    Button {
                        triggerHighlightTap()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: justMarkedHighlight ? "checkmark" : "star.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text(justMarkedHighlight ? "已标" : "标重点")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundStyle(justMarkedHighlight ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.amber)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(
                                    justMarkedHighlight
                                        ? DesignTokens.CeramicGlass.emerald.opacity(0.13)
                                        : DesignTokens.CeramicGlass.amber.opacity(0.12)
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(
                                    (justMarkedHighlight ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.amber).opacity(0.28),
                                    lineWidth: 0.85
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .help("在录音中标记此刻为重点高光 ★")

                    Button {
                        appState.toggleRecordingPause()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 10.5, weight: .bold))
                            Text(isPaused ? "继续" : "暂停")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundStyle(isPaused ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.inkPrimary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(
                                    isPaused
                                        ? DesignTokens.CeramicGlass.emerald.opacity(0.12)
                                        : DesignTokens.CeramicGlass.recessedWell
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(
                                    isPaused
                                        ? DesignTokens.CeramicGlass.emerald.opacity(0.28)
                                        : DesignTokens.CeramicGlass.hairlineBorder,
                                    lineWidth: 0.85
                                )
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task { await appState.toggleRecording() }
                    } label: {
                        HStack(spacing: 4.5) {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Color.white)
                                .frame(width: 8, height: 8)
                            Text("停止")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(DesignTokens.CeramicGlass.coralStopCTA)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .shadow(color: DesignTokens.CeramicGlass.coral.opacity(0.24), radius: 5, y: 1.5)
                    }
                    .buttonStyle(.plain)
                    .help("停止录音并本地转写 (\(appState.shortcutLabel(for: .toggleRecording)))")
                }
            }
            .padding(11)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(DesignTokens.CeramicGlass.elevatedCard)
                    .shadow(color: (isPaused ? DesignTokens.CeramicGlass.amber : DesignTokens.CeramicGlass.coral).opacity(0.12), radius: 10, y: 3)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(
                        (isPaused ? DesignTokens.CeramicGlass.amber : DesignTokens.CeramicGlass.coral).opacity(0.30),
                        lineWidth: 1.1
                    )
            )
        } else {
            Button {
                Task { await appState.toggleRecording() }
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.22))
                            .frame(width: 32, height: 32)
                        Image(systemName: "mic.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    let isCloudASR = (appState.health?.asrMode ?? appState.config.asrMode).lowercased() == "cloud"
                    VStack(alignment: .leading, spacing: 2) {
                        Text("开始语音记录")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(.white)
                        Text(isCloudASR ? "云端转写增强 · 静音自动过滤" : "SenseVoice 本地转写 · 离线可用")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.86))
                    }

                    Spacer(minLength: 4)

                    if appState.globalHotkeysEnabled {
                        Text(appState.shortcutLabel(for: .toggleRecording))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.95))
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 3)
                            .background(Color.white.opacity(0.20))
                            .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(DesignTokens.CeramicGlass.recordReadyCTA)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .shadow(color: DesignTokens.CeramicGlass.emerald.opacity(0.24), radius: 8, y: 2.5)
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Smart Clipboard Quick-Clip / Live Pipeline Section

    @ViewBuilder
    private var smartClipboardSection: some View {
        if let activity = appState.islandClipActivity {
            let visual = activity.platformVisual
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .fill(
                            activity.isCompleted
                                ? DesignTokens.CeramicGlass.emerald.opacity(0.14)
                                : (activity.isFailed ? DesignTokens.CeramicGlass.coral.opacity(0.14) : visual.accentColor.opacity(0.12))
                        )
                        .frame(width: 28, height: 28)

                    if activity.isInProgress {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(DesignTokens.CeramicGlass.emerald)
                    } else if activity.isCompleted {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                    } else {
                        Image(systemName: "exclamationmark")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(DesignTokens.CeramicGlass.coral)
                    }
                }

                Button {
                    appState.openIslandTaskInWorkbench(taskId: activity.taskId)
                } label: {
                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 5) {
                            Text(visual.shortBadge)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(visual.accentColor)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(visual.accentColor.opacity(0.10))
                                .clipShape(Capsule(style: .continuous))
                            Text(activity.statusHeadline)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(
                                    activity.isCompleted
                                        ? DesignTokens.CeramicGlass.emerald
                                        : (activity.isFailed ? DesignTokens.CeramicGlass.coral : DesignTokens.CeramicGlass.inkPrimary)
                                )
                                .lineLimit(1)
                        }
                        if !activity.title.isEmpty {
                            Text(activity.title)
                                .font(.system(size: 10.5))
                                .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    appState.dismissIslandClipActivity()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8.5)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(DesignTokens.CeramicGlass.elevatedCard)
                    .shadow(color: DesignTokens.CeramicGlass.contactShadow, radius: 3, y: 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        activity.isFailed
                            ? DesignTokens.CeramicGlass.coral.opacity(0.28)
                            : DesignTokens.CeramicGlass.emerald.opacity(0.28),
                        lineWidth: 1
                    )
            )
        } else if let clip = activeClipboardClip {
            let visual = clip.platformVisual
            HStack(spacing: 8) {
                Button {
                    let raw = clip.rawText
                    let note = clip.suggestedNote
                    clipboardMonitor.markConsumed(clip.url)
                    popoverClipboardClip = nil
                    Task {
                        _ = await appState.submitClip(url: raw, note: note)
                    }
                } label: {
                    HStack(spacing: 8) {
                        ZStack {
                            Circle()
                                .fill(visual.accentColor.opacity(0.12))
                                .frame(width: 28, height: 28)
                            Image(systemName: visual.icon)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(visual.accentColor)
                        }

                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 5) {
                                Text(visual.shortBadge)
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(visual.accentColor)
                                    .padding(.horizontal, 5.5)
                                    .padding(.vertical, 1)
                                    .background(visual.accentColor.opacity(0.10))
                                    .clipShape(Capsule(style: .continuous))
                                Text("剪贴板可收录")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                            }
                            Text(clip.concisePreview)
                                .font(.system(size: 10.5))
                                .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer(minLength: 4)

                        Text("一键收录")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9.5)
                            .padding(.vertical, 4.5)
                            .background(DesignTokens.CeramicGlass.emeraldCTA)
                            .clipShape(Capsule(style: .continuous))
                            .shadow(color: DesignTokens.CeramicGlass.emerald.opacity(0.22), radius: 4, y: 1.5)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(appState.isSubmittingClip)

                Button {
                    clipboardMonitor.dismiss()
                    popoverClipboardClip = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("忽略此链接")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8.5)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(DesignTokens.CeramicGlass.elevatedCard)
                    .shadow(color: DesignTokens.CeramicGlass.contactShadow, radius: 4, y: 1.5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(DesignTokens.CeramicGlass.emerald.opacity(0.26), lineWidth: 1)
            )
        } else {
            studioActionRow(
                id: "clip",
                title: appState.isSubmittingClip ? "正在收录剪贴板链接…" : "剪贴板链接一键收录",
                icon: "link.badge.plus",
                iconColor: DesignTokens.CeramicGlass.emerald,
                shortcut: appState.globalHotkeysEnabled ? appState.shortcutLabel(for: .quickClip) : nil,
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

    // MARK: - Today Stats Strip & Floating Island Row

    private var todayStatsStrip: some View {
        HStack(spacing: 0) {
            miniStat("录音", "\(stats.audioChunks)")
            statDivider
            miniStat("时长", EchoTheme.formatDurationMMSS(stats.speechSec))
            statDivider
            miniStat("收藏", "\(stats.clipsCount)")
            statDivider
            miniStat("重点", "\(stats.highlightsCount)")
        }
        .padding(.vertical, 8.5)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(DesignTokens.CeramicGlass.elevatedCard)
                .shadow(color: DesignTokens.CeramicGlass.contactShadow, radius: 3, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(DesignTokens.CeramicGlass.hairlineBorder, lineWidth: 0.85)
        )
    }

    private var statDivider: some View {
        Rectangle()
            .fill(DesignTokens.CeramicGlass.subtleDivider)
            .frame(width: 0.75, height: 22)
    }

    private func miniStat(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var floatingIslandControlRow: some View {
        let isHovered = hoveredRow == "hud"
        return HStack(spacing: 6) {
            Button {
                appState.toggleFloatingHUD()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: appState.isFloatingHUDVisible ? "pip.exit" : "pip.enter")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(appState.isFloatingHUDVisible ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.inkSecondary)
                        .frame(width: 17)

                    Text("顶部悬浮胶囊")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if appState.isFloatingHUDVisible {
                        HStack(spacing: 3.5) {
                            Circle()
                                .fill(DesignTokens.CeramicGlass.emerald)
                                .frame(width: 5, height: 5)
                            Text("悬浮中")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                        }
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(DesignTokens.CeramicGlass.emerald.opacity(0.11))
                        .clipShape(Capsule(style: .continuous))
                    }

                    if appState.globalHotkeysEnabled {
                        Text(appState.shortcutLabel(for: .toggleFloatingHUD))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(DesignTokens.CeramicGlass.recessedWell)
                            .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                    }
                }
                .padding(.horizontal, 9.5)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if appState.isFloatingHUDVisible && !appState.isFloatingHUDDockedTopCenter {
                Button {
                    appState.recenterFloatingHUD()
                } label: {
                    Image(systemName: "arrow.up.to.line.compact")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                        .frame(width: 26, height: 26)
                        .background(DesignTokens.CeramicGlass.emerald.opacity(0.11))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.trailing, 5)
                .help("将悬浮胶囊归位至屏幕顶部居中")
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isHovered ? DesignTokens.CeramicGlass.elevatedCard : DesignTokens.CeramicGlass.elevatedCard.opacity(0.75))
                .shadow(color: isHovered ? DesignTokens.CeramicGlass.contactShadow : Color.clear, radius: 3, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    isHovered ? DesignTokens.CeramicGlass.emerald.opacity(0.24) : DesignTokens.CeramicGlass.hairlineBorder,
                    lineWidth: 0.75
                )
        )
        .onHover { setHover("hud", $0) }
    }

    private func studioActionRow(
        id: String,
        title: String,
        icon: String,
        iconColor: Color,
        badge: String? = nil,
        badgeColor: Color = DesignTokens.CeramicGlass.emerald,
        shortcut: String? = nil,
        emphasized: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredRow == id
        return Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .frame(width: 17)

                Text(title)
                    .font(.system(size: 12.5, weight: emphasized ? .semibold : .medium))
                    .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let badge {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.12))
                        .clipShape(Capsule(style: .continuous))
                }

                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(DesignTokens.CeramicGlass.recessedWell)
                        .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                }
            }
            .padding(.horizontal, 9.5)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1.0)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(
                    emphasized
                        ? (isHovered ? DesignTokens.CeramicGlass.emerald.opacity(0.11) : DesignTokens.CeramicGlass.elevatedCard)
                        : (isHovered ? DesignTokens.CeramicGlass.elevatedCard : DesignTokens.CeramicGlass.elevatedCard.opacity(0.75))
                )
                .shadow(color: (isHovered || emphasized) ? DesignTokens.CeramicGlass.contactShadow : Color.clear, radius: 3, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    emphasized
                        ? DesignTokens.CeramicGlass.emerald.opacity(isHovered ? 0.34 : 0.22)
                        : (isHovered ? DesignTokens.CeramicGlass.hairlineBorder.opacity(1.5) : DesignTokens.CeramicGlass.hairlineBorder),
                    lineWidth: 0.75
                )
        )
        .onHover { setHover(id, $0) }
    }

    private var shortcutLegendStrip: some View {
        HStack(spacing: 0) {
            if appState.globalHotkeysEnabled {
                let rec = appState.shortcutLabel(for: .toggleRecording)
                let clip = appState.shortcutLabel(for: .quickClip)
                let ask = appState.shortcutLabel(for: .askMemory)
                let hud = appState.shortcutLabel(for: .toggleFloatingHUD)
                Text("全局快捷键 · \(rec) 录音 · \(clip) 收录 · \(ask) 问AI · \(hud) 胶囊")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            } else {
                Text("全局快捷键已关闭（可在「设置」重新启用）")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 2)
    }

    private func setHover(_ id: String, _ hovering: Bool) {
        hoveredRow = hovering ? id : (hoveredRow == id ? nil : hoveredRow)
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
                        .fill(DesignTokens.CeramicGlass.emerald.opacity(0.14))
                        .frame(width: 24, height: 24)
                    Image(systemName: updateManager.isReadyToInstall ? "checkmark.seal.fill" : "arrow.down.circle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                }

                Text(updateManager.menuBarBadgeTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(DesignTokens.CeramicGlass.elevatedCard)
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(DesignTokens.CeramicGlass.emerald.opacity(0.06))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(DesignTokens.CeramicGlass.emerald.opacity(0.28), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
