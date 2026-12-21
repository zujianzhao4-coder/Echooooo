import SwiftUI

private struct HUDContentSizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 {
            value = next
        }
    }
}

private enum FloatingIslandMode: Equatable {
    case transcribingRecording
    case recording(paused: Bool)
    case clipPipeline(IslandClipActivity)
    case hardwareSync(IslandHardwareSyncToast)
    case clipboardClip(DetectedClipboardLink)
    case idle
}

/// Flagship bright Apple Daylight Ceramic Liquid Glass top-center Mac Island HUD.
/// Morphs smoothly across live voice capture, proactive clipboard video clipping with live pipeline progress,
/// multi-device hardware sync receipts, and quick AI memory Q&A without stealing focus from the current app.
struct FloatingCapsuleHUDView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var audioRecorder: MacAudioRecorder
    @ObservedObject private var clipboardMonitor: ClipboardLinkMonitor

    let onPreferredSizeChange: (CGSize) -> Void
    let onRecenterRequest: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var justMarkedHighlight: Bool = false
    @State private var hoveredControl: String? = nil
    @State private var isHoverExpanded: Bool = false
    @State private var hoverDebounceTask: Task<Void, Never>?

    init(
        appState: AppState,
        onPreferredSizeChange: @escaping (CGSize) -> Void,
        onRecenterRequest: @escaping () -> Void = {}
    ) {
        self.appState = appState
        _audioRecorder = ObservedObject(wrappedValue: appState.audioRecorder)
        _clipboardMonitor = ObservedObject(wrappedValue: appState.clipboardMonitor)
        self.onPreferredSizeChange = onPreferredSizeChange
        self.onRecenterRequest = onRecenterRequest
    }

    private var activeMode: FloatingIslandMode {
        if appState.isUploadingRecording {
            return .transcribingRecording
        }
        if audioRecorder.isRecording {
            return .recording(paused: audioRecorder.isPaused)
        }
        if let clipActivity = appState.islandClipActivity {
            return .clipPipeline(clipActivity)
        }
        if let hardwareToast = appState.islandHardwareToast {
            return .hardwareSync(hardwareToast)
        }
        if let clip = clipboardMonitor.detectedClip {
            return .clipboardClip(clip)
        }
        return .idle
    }

    private var isEngineOnline: Bool {
        appState.processManager.runState.isRunning || appState.health != nil
    }

    private var supportsHoverShelf: Bool {
        switch activeMode {
        case .recording, .clipboardClip, .idle:
            return true
        case .transcribingRecording, .clipPipeline, .hardwareSync:
            return false
        }
    }

    private var showExpandedShelf: Bool {
        isHoverExpanded && supportsHoverShelf
    }

    private var cornerRadius: CGFloat {
        showExpandedShelf ? 22 : 21
    }

    private var capsuleStateWash: Color {
        switch activeMode {
        case .recording(let paused):
            return paused
                ? DesignTokens.CeramicGlass.amber.opacity(0.055)
                : DesignTokens.CeramicGlass.coral.opacity(0.048)
        case .transcribingRecording, .hardwareSync:
            return DesignTokens.CeramicGlass.emerald.opacity(0.052)
        case .clipPipeline(let activity):
            if activity.isFailed {
                return DesignTokens.CeramicGlass.coral.opacity(0.05)
            }
            return DesignTokens.CeramicGlass.emerald.opacity(0.055)
        case .clipboardClip:
            return DesignTokens.CeramicGlass.emerald.opacity(0.04)
        case .idle:
            return Color.clear
        }
    }

    private var capsuleBorderColor: Color {
        switch activeMode {
        case .recording(let paused):
            return paused
                ? DesignTokens.CeramicGlass.amber.opacity(0.30)
                : DesignTokens.CeramicGlass.coral.opacity(0.28)
        case .transcribingRecording, .hardwareSync:
            return DesignTokens.CeramicGlass.emerald.opacity(0.28)
        case .clipPipeline(let activity):
            return activity.isFailed
                ? DesignTokens.CeramicGlass.coral.opacity(0.30)
                : DesignTokens.CeramicGlass.emerald.opacity(0.30)
        case .clipboardClip:
            return DesignTokens.CeramicGlass.emerald.opacity(0.26)
        case .idle:
            return DesignTokens.CeramicGlass.hairlineBorder
        }
    }

    private var capsuleAccentShadowColor: Color {
        switch activeMode {
        case .recording(let paused):
            return paused
                ? DesignTokens.CeramicGlass.amber.opacity(0.12)
                : DesignTokens.CeramicGlass.coral.opacity(0.14)
        case .transcribingRecording, .hardwareSync, .clipPipeline, .clipboardClip:
            return DesignTokens.CeramicGlass.emerald.opacity(0.13)
        case .idle:
            return DesignTokens.CeramicGlass.ambientShadow
        }
    }

    private var externalOnlineDevices: [OnlineDevicePill] {
        appState.connectedDevicePills.filter { !$0.isPrimaryMac && $0.isOnline }
    }

    private var modeAnimationKey: String {
        switch activeMode {
        case .transcribingRecording: return "transcribing"
        case .recording(let paused): return paused ? "recording-paused" : "recording-live"
        case .clipPipeline(let a): return "clip-pipe-\(a.id)-\(a.statusHeadline)"
        case .hardwareSync(let h): return "hw-\(h.id)-\(h.segmentCount)-\(h.isSyncing)"
        case .clipboardClip(let c): return "clip-\(c.url)"
        case .idle: return "idle-\(externalOnlineDevices.count)"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let expandUpward = appState.floatingHUDDockAlignment.isBottomAnchored

        VStack(alignment: .leading, spacing: 0) {
            // When bottom-anchored, render hover shelf ABOVE primaryIslandBar so the primary bar
            // stays rock-steady under the cursor instead of jumping away and oscillating.
            if showExpandedShelf && expandUpward {
                hoverExpandedShelf
                    .padding(.horizontal, 10)
                    .padding(.top, 9)
                    .padding(.bottom, 8)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .move(edge: .bottom))
                    )

                Rectangle()
                    .fill(DesignTokens.CeramicGlass.subtleDivider)
                    .frame(height: 0.75)
                    .padding(.horizontal, 12)
            }

            // Primary Island Bar
            primaryIslandBar
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

            // Smooth Downward Hover Shelf (top-anchored default)
            if showExpandedShelf && !expandUpward {
                Rectangle()
                    .fill(DesignTokens.CeramicGlass.subtleDivider)
                    .frame(height: 0.75)
                    .padding(.horizontal, 12)

                hoverExpandedShelf
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .padding(.bottom, 9)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .move(edge: .top))
                    )
            }
        }
        .background(
            ZStack {
                shape.fill(.regularMaterial)
                shape.fill(DesignTokens.CeramicGlass.glassGlaze)
                shape.fill(capsuleStateWash)
            }
        )
        .overlay(
            // Inner liquid-glass top specular rim
            shape
                .inset(by: 0.75)
                .strokeBorder(DesignTokens.CeramicGlass.specularRim, lineWidth: 0.9)
        )
        .overlay(
            // Outer crisp hairline definition
            shape
                .strokeBorder(capsuleBorderColor, lineWidth: 1.0)
        )
        .overlay(alignment: .bottom) {
            if case .clipPipeline(let activity) = activeMode, activity.isInProgress {
                clipProgressBottomStrip(activity: activity)
                    .clipShape(shape)
            }
        }
        .shadow(color: DesignTokens.CeramicGlass.contactShadow, radius: 2.5, x: 0, y: 1)
        .shadow(color: capsuleAccentShadowColor, radius: 16, x: 0, y: 7)
        .fixedSize()
        .onHover { hovering in
            handleCapsuleHover(hovering)
        }
        .contextMenu {
            let recKey = appState.shortcutLabel(for: .toggleRecording)
            let clipKey = appState.shortcutLabel(for: .quickClip)
            let askKey = appState.shortcutLabel(for: .askMemory)
            let hudKey = appState.shortcutLabel(for: .toggleFloatingHUD)
            Button(audioRecorder.isRecording ? "停止录音并转写 (\(recKey))" : "开始语音记录 (\(recKey))") {
                Task { await appState.toggleRecording() }
            }
            if audioRecorder.isRecording {
                Button(audioRecorder.isPaused ? "继续录音" : "暂停录音") {
                    appState.toggleRecordingPause()
                }
                Button("标记此刻为重点 ★") {
                    triggerHighlightTap()
                }
            }
            Divider()
            Button("剪贴板链接一键收录 (\(clipKey))") {
                Task { await appState.quickClipFromClipboardOrOpenComposer() }
            }
            Button("问问过去的自己 (\(askKey))") {
                appState.openAskMemoryFromGlobalTrigger()
            }
            Divider()
            Button("归位顶部居中") {
                onRecenterRequest()
            }
            Button("打开主工作台") {
                appState.bringMainWindowToFront()
            }
            Button("隐藏顶部悬浮胶囊 (\(hudKey))") {
                appState.setFloatingHUDVisible(false)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: HUDContentSizePreferenceKey.self, value: proxy.size)
            }
        )
        .onPreferenceChange(HUDContentSizePreferenceKey.self) { size in
            onPreferredSizeChange(size)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: appState.floatingHUDDockAlignment.swiftUIAlignment)
        .onChange(of: supportsHoverShelf) { _, supported in
            if !supported {
                resetHoverState()
            }
        }
        .onChange(of: modeAnimationKey) { _, _ in
            if !supportsHoverShelf {
                resetHoverState()
            }
        }
        .onChange(of: appState.floatingHUDResetHoverTrigger) { _, _ in
            resetHoverState()
        }
        .onDisappear {
            resetHoverState()
        }
        .animation(reduceMotion ? nil : DesignTokens.CeramicGlass.islandSpring, value: modeAnimationKey)
        .animation(reduceMotion ? nil : DesignTokens.CeramicGlass.islandSpring, value: showExpandedShelf)
        .animation(reduceMotion ? nil : DesignTokens.CeramicGlass.microSpring, value: justMarkedHighlight)
        .environment(\.colorScheme, .light)
    }

    // MARK: - Primary Top Bar Switcher

    @ViewBuilder
    private var primaryIslandBar: some View {
        switch activeMode {
        case .transcribingRecording:
            transcribingRecordingBar
        case .recording(let paused):
            liveRecordingBar(isPaused: paused)
        case .clipPipeline(let activity):
            clipPipelineBar(activity)
        case .hardwareSync(let toast):
            hardwareSyncBar(toast)
        case .clipboardClip(let clip):
            proactiveClipboardBar(clip)
        case .idle:
            compactIdleBar
        }
    }

    // MARK: - State 1: Live Recording / Paused / Transcribing

    private func liveRecordingBar(isPaused: Bool) -> some View {
        HStack(spacing: 8) {
            // Live indicator dot + 7-bar acoustic waveform
            HStack(spacing: 6) {
                PulsingStatusDot(
                    isOnline: !isPaused,
                    onlineColor: DesignTokens.CeramicGlass.coral
                )
                .help(isPaused ? "录音已暂停 · 拖拽空白处移动胶囊" : "正在录音 · 拖拽空白处移动胶囊")

                IslandAcousticWaveform(
                    level: audioRecorder.currentLevel,
                    isPaused: isPaused,
                    activeColor: DesignTokens.CeramicGlass.coral,
                    pausedColor: DesignTokens.CeramicGlass.amber,
                    barWidth: 2.3,
                    spacing: 2.0,
                    maxHeight: 16
                )
            }

            // Crisp monospaced timer
            Text(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds))
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)

            // SenseVoice local micro-badge or Paused badge
            HStack(spacing: 3.5) {
                Circle()
                    .fill(isPaused ? DesignTokens.CeramicGlass.amber : DesignTokens.CeramicGlass.emerald)
                    .frame(width: 5, height: 5)
                Text(isPaused ? "已暂停" : appState.asrIslandBadgeText)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isPaused ? DesignTokens.CeramicGlass.amber : DesignTokens.CeramicGlass.emerald)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7.5)
            .padding(.vertical, 3.5)
            .background(
                Capsule(style: .continuous)
                    .fill((isPaused ? DesignTokens.CeramicGlass.amber : DesignTokens.CeramicGlass.emerald).opacity(0.10))
            )

            hairlineDivider(height: 18)

            // Tactile Inline Controls: ★ 标重点 / 暂停 / 停止
            HStack(spacing: 5) {
                // ★ Highlight marker pill
                Button {
                    triggerHighlightTap()
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: justMarkedHighlight ? "checkmark" : "star.fill")
                            .font(.system(size: 10.5, weight: .bold))
                        Text(justMarkedHighlight ? "已标" : "标重点")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(justMarkedHighlight ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.amber)
                    .padding(.horizontal, 8.5)
                    .frame(height: 28)
                    .background(
                        Capsule(style: .continuous)
                            .fill(
                                justMarkedHighlight
                                    ? DesignTokens.CeramicGlass.emerald.opacity(0.13)
                                    : DesignTokens.CeramicGlass.amber.opacity(hoveredControl == "highlight" ? 0.19 : 0.11)
                            )
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                (justMarkedHighlight ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.amber).opacity(0.28),
                                lineWidth: 0.8
                            )
                    )
                }
                .buttonStyle(.plain)
                .onHover { setHover("highlight", $0) }
                .help("标记此刻为重点高光 ★")

                // Pause / Resume pill button
                Button {
                    appState.toggleRecordingPause()
                } label: {
                    Image(systemName: isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(
                            isPaused
                                ? DesignTokens.CeramicGlass.emerald
                                : DesignTokens.CeramicGlass.inkPrimary
                        )
                        .frame(width: 28, height: 28)
                        .background(
                            Circle()
                                .fill(
                                    isPaused
                                        ? DesignTokens.CeramicGlass.emerald.opacity(hoveredControl == "pause" ? 0.20 : 0.12)
                                        : (hoveredControl == "pause" ? DesignTokens.CeramicGlass.pillHoverFill : DesignTokens.CeramicGlass.recessedWell)
                                )
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    isPaused
                                        ? DesignTokens.CeramicGlass.emerald.opacity(0.30)
                                        : DesignTokens.CeramicGlass.hairlineBorder,
                                    lineWidth: 0.8
                                )
                        )
                }
                .buttonStyle(.plain)
                .onHover { setHover("pause", $0) }
                .help(isPaused ? "继续录音" : "暂停录音")

                // Tactile Stop CTA
                Button {
                    Task { await appState.toggleRecording() }
                } label: {
                    HStack(spacing: 4.5) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(Color.white)
                            .frame(width: 7.5, height: 7.5)
                        Text("停止")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(DesignTokens.CeramicGlass.coralStopCTA)
                    .clipShape(Capsule(style: .continuous))
                    .shadow(color: DesignTokens.CeramicGlass.coral.opacity(0.26), radius: 5, y: 1.5)
                }
                .buttonStyle(.plain)
                .help("停止录音并本地转写 (\(appState.shortcutLabel(for: .toggleRecording)))")
            }
        }
        .frame(height: 32)
    }

    private var transcribingRecordingBar: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(DesignTokens.CeramicGlass.emerald.opacity(0.13))
                    .frame(width: 26, height: 26)
                ProgressView()
                    .controlSize(.mini)
                    .tint(DesignTokens.CeramicGlass.emerald)
            }

            let isCloudASR = (appState.health?.asrMode ?? appState.config.asrMode).lowercased() == "cloud"
            Text(isCloudASR ? "云端语音转写中…" : "SenseVoice 本地转写中…")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                .lineLimit(1)

            Text("→ \(appState.primaryDestinationLabel)")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3)
                .background(DesignTokens.CeramicGlass.emerald.opacity(0.11))
                .clipShape(Capsule(style: .continuous))
        }
        .frame(height: 30)
    }

    // MARK: - State 2: Proactive Clipboard Clip Island

    private func proactiveClipboardBar(_ clip: DetectedClipboardLink) -> some View {
        let visual = clip.platformVisual
        return HStack(spacing: 8) {
            // Platform visual pill
            HStack(spacing: 4.5) {
                Image(systemName: visual.icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(visual.accentColor)
                Text(visual.shortBadge)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(visual.accentColor)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8.5)
            .frame(height: 26)
            .background(
                Capsule(style: .continuous)
                    .fill(visual.accentColor.opacity(0.11))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(visual.accentColor.opacity(0.22), lineWidth: 0.75)
            )

            // Concise URL or extracted title snippet
            Text(clip.concisePreview)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 168, alignment: .leading)

            // Luminous Emerald One-Tap Collect CTA
            Button {
                let raw = clip.rawText
                let note = clip.suggestedNote
                clipboardMonitor.markConsumed(clip.url)
                Task {
                    _ = await appState.submitClip(url: raw, note: note)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .bold))
                    Text("一键收录")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(DesignTokens.CeramicGlass.emeraldCTA)
                .clipShape(Capsule(style: .continuous))
                .shadow(color: DesignTokens.CeramicGlass.emerald.opacity(0.30), radius: 6, y: 2)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.26), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .help("后台收录该 \(clip.platformLabel) 链接并自动提炼写入 \(appState.primaryDestinationLabel) (\(appState.shortcutLabel(for: .quickClip)))")

            // Crisp Dismiss Button
            microIconButton(
                id: "dismiss-clip",
                icon: "xmark",
                iconSize: 9.5,
                help: "忽略此链接"
            ) {
                clipboardMonitor.dismiss()
            }
        }
        .frame(height: 30)
    }

    // MARK: - State 3: Live Clip Pipeline Progress Pill

    private func clipPipelineBar(_ activity: IslandClipActivity) -> some View {
        let visual = activity.platformVisual
        return HStack(spacing: 8) {
            // Platform badge
            ZStack {
                Circle()
                    .fill(
                        activity.isCompleted
                            ? DesignTokens.CeramicGlass.emerald.opacity(0.14)
                            : (activity.isFailed ? DesignTokens.CeramicGlass.coral.opacity(0.14) : visual.accentColor.opacity(0.12))
                    )
                    .frame(width: 26, height: 26)

                if activity.isInProgress {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(DesignTokens.CeramicGlass.emerald)
                } else if activity.isCompleted {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                } else {
                    Image(systemName: "exclamationmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(DesignTokens.CeramicGlass.coral)
                }
            }

            Button {
                appState.openIslandTaskInWorkbench(taskId: activity.taskId)
            } label: {
                HStack(spacing: 6) {
                    Text(visual.shortBadge)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(visual.accentColor)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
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

                    if let pct = activity.progressPct, activity.isInProgress, pct > 0, pct < 100 {
                        Text("\(pct)%")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(DesignTokens.CeramicGlass.emerald.opacity(0.10))
                            .clipShape(Capsule(style: .continuous))
                    } else if !activity.title.isEmpty, activity.isInProgress {
                        Text(activity.title)
                            .font(.system(size: 11))
                            .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 115, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("点击在主工作台查看该收录内容")

            microIconButton(
                id: "dismiss-pipeline",
                icon: "xmark",
                iconSize: 9.5,
                help: "收起进度提示"
            ) {
                appState.dismissIslandClipActivity()
            }
        }
        .frame(height: 30)
    }

    private func clipProgressBottomStrip(activity: IslandClipActivity) -> some View {
        let fraction: CGFloat = {
            if let pct = activity.progressPct, pct > 0 {
                return min(1.0, max(0.14, CGFloat(pct) / 100.0))
            }
            if case .submitting = activity.phase {
                return 0.22
            }
            return 0.56
        }()
        return GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Color.clear
                Capsule(style: .continuous)
                    .fill(DesignTokens.CeramicGlass.emeraldCTA)
                    .frame(width: proxy.size.width * fraction, height: 2.2)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: fraction)
            }
        }
        .frame(height: 2.2)
        .padding(.horizontal, 14)
        .padding(.bottom, 1)
    }

    // MARK: - State 4: Hardware Sync Toast Island

    private func hardwareSyncBar(_ toast: IslandHardwareSyncToast) -> some View {
        HStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(DesignTokens.CeramicGlass.emerald.opacity(0.13))
                    .frame(width: 26, height: 26)
                Image(systemName: toast.deviceIcon)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(DesignTokens.CeramicGlass.emerald)
            }

            Button {
                appState.openIslandTaskInWorkbench(taskId: nil)
                appState.dismissIslandHardwareToast()
            } label: {
                HStack(spacing: 6) {
                    Text(toast.headline)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                        .lineLimit(1)

                    if toast.isSyncing {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(DesignTokens.CeramicGlass.emerald)
                    } else {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(toast.transportLabel)
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(DesignTokens.CeramicGlass.emerald.opacity(0.11))
                        .clipShape(Capsule(style: .continuous))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("点击查看今日归档记录")

            microIconButton(
                id: "dismiss-hw",
                icon: "xmark",
                iconSize: 9.5,
                help: "关闭硬件同步提示"
            ) {
                appState.dismissIslandHardwareToast()
            }
        }
        .frame(height: 30)
    }

    // MARK: - State 5: Compact Idle Studio Island

    private var compactIdleBar: some View {
        HStack(spacing: 7) {
            // Engine presence dot (serves as subtle drag handle)
            PulsingStatusDot(
                isOnline: isEngineOnline,
                onlineColor: DesignTokens.CeramicGlass.emerald
            )
            .help(isEngineOnline ? "Echooooo 本地引擎就绪 · 拖拽可自由移动" : "本地服务未就绪")

            // Tactile Emerald Primary Record CTA
            Button {
                Task { await appState.toggleRecording() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text("录音")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11.5)
                .frame(height: 28)
                .background(DesignTokens.CeramicGlass.recordReadyCTA)
                .clipShape(Capsule(style: .continuous))
                .shadow(color: DesignTokens.CeramicGlass.emerald.opacity(0.24), radius: 5, y: 1.5)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .help("开始语音记录 (\(appState.shortcutLabel(for: .toggleRecording)))")

            hairlineDivider(height: 16)

            // Quick Clipboard Clip trigger
            Button {
                Task { await appState.quickClipFromClipboardOrOpenComposer() }
            } label: {
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(
                        hoveredControl == "clip-idle"
                            ? DesignTokens.CeramicGlass.emerald
                            : DesignTokens.CeramicGlass.inkPrimary
                    )
                    .frame(width: 28, height: 28)
                    .background(
                        Circle()
                            .fill(
                                hoveredControl == "clip-idle"
                                    ? DesignTokens.CeramicGlass.emerald.opacity(0.13)
                                    : DesignTokens.CeramicGlass.pillFill
                            )
                    )
            }
            .buttonStyle(.plain)
            .onHover { setHover("clip-idle", $0) }
            .help("一键收录剪贴板链接 (\(appState.shortcutLabel(for: .quickClip)))")

            // Quick Ask AI trigger
            Button {
                appState.openAskMemoryFromGlobalTrigger()
            } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(
                        hoveredControl == "ask-idle"
                            ? DesignTokens.CeramicGlass.emerald
                            : DesignTokens.CeramicGlass.inkPrimary
                    )
                    .frame(width: 28, height: 28)
                    .background(
                        Circle()
                            .fill(
                                hoveredControl == "ask-idle"
                                    ? DesignTokens.CeramicGlass.emerald.opacity(0.13)
                                    : DesignTokens.CeramicGlass.pillFill
                            )
                    )
            }
            .buttonStyle(.plain)
            .onHover { setHover("ask-idle", $0) }
            .help("问问过去的自己 (\(appState.shortcutLabel(for: .askMemory)))")

            // Optional compact external device online indicator
            if let firstExternal = externalOnlineDevices.first {
                Button {
                    appState.bringMainWindowToFront()
                    appState.selectedTab = .devices
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(DesignTokens.CeramicGlass.emerald)
                            .frame(width: 5, height: 5)
                        Image(systemName: firstExternal.icon)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                        if externalOnlineDevices.count > 1 {
                            Text("+\(externalOnlineDevices.count - 1)")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                        }
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 26)
                    .background(
                        Capsule(style: .continuous)
                            .fill(DesignTokens.CeramicGlass.emerald.opacity(0.10))
                    )
                }
                .buttonStyle(.plain)
                .help("已连接 \(externalOnlineDevices.map(\.name).joined(separator: "、"))")
            }
        }
        .frame(height: 30)
    }

    // MARK: - Smooth Hover-Expanded Shelf

    @ViewBuilder
    private var hoverExpandedShelf: some View {
        switch activeMode {
        case .recording(let isPaused):
            recordingHoverShelf(isPaused: isPaused)
        case .clipboardClip(let clip):
            clipboardHoverShelf(clip)
        case .idle:
            idleHoverShelf
        default:
            EmptyView()
        }
    }

    private func recordingHoverShelf(isPaused: Bool) -> some View {
        let micName = audioRecorder.activeMicrophoneDisplayName(preferredDeviceID: appState.selectedMicrophoneId)
        let previewText: String = {
            if let recent = appState.latestCapturePreviewSnippet, !recent.isEmpty {
                return "最近记录：\(recent)"
            }
            let isCloudASR = (appState.health?.asrMode ?? appState.config.asrMode).lowercased() == "cloud"
            if isPaused {
                return isCloudASR
                    ? "已暂停录制，点击继续恢复录音，点击停止立即上传转写。"
                    : "已暂停录制，点击继续恢复录音，点击停止立即本地转写。"
            }
            return isCloudASR
                ? "云端语音转写已就绪 · 静音自动过滤 · 停止后自动写入 \(appState.primaryDestinationLabel)"
                : "SenseVoice 本地引擎就绪 · 静音自动过滤 · 停止后自动写入 \(appState.primaryDestinationLabel)"
        }()

        return VStack(alignment: .leading, spacing: 7) {
            // Mini Live Status & Transcript Preview Card
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(isPaused ? DesignTokens.CeramicGlass.amber : DesignTokens.CeramicGlass.coral)
                    Text(micName)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                        .lineLimit(1)

                    if appState.recordingSessionHighlightCount > 0 {
                        Text("★ \(appState.recordingSessionHighlightCount) 处重点")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(DesignTokens.CeramicGlass.amber)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(DesignTokens.CeramicGlass.amber.opacity(0.12))
                            .clipShape(Capsule(style: .continuous))
                    }

                    Spacer(minLength: 4)

                    Text(isPaused ? "暂停中" : "实时降噪")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                }

                Text(previewText)
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .frame(maxWidth: 380, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DesignTokens.CeramicGlass.recessedWell)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DesignTokens.CeramicGlass.hairlineBorder, lineWidth: 0.75)
            )

            // Quick jump actions inside recording shelf
            HStack(spacing: 6) {
                quickAskCompactPill

                Spacer(minLength: 4)

                shelfMicroButton(id: "rec-main", icon: "macwindow", label: "工作台") {
                    appState.bringMainWindowToFront()
                }
            }
        }
    }

    private func clipboardHoverShelf(_ clip: DetectedClipboardLink) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "link")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                Text(DetectedClipboardLink.compactDisplayURL(clip.url))
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text("后台静默收录 · 不离开当前应用")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DesignTokens.CeramicGlass.emerald)
            }

            HStack(spacing: 6) {
                shelfMicroButton(id: "clip-rec", icon: "mic.fill", label: "语音记录") {
                    Task { await appState.toggleRecording() }
                }

                quickAskCompactPill

                Spacer(minLength: 4)

                shelfMicroButton(id: "clip-main", icon: "macwindow", label: "工作台") {
                    appState.bringMainWindowToFront()
                }
            }
        }
        .frame(maxWidth: 360, alignment: .leading)
    }

    private var idleHoverShelf: some View {
        let stats = appState.daily?.stats ?? .empty
        return VStack(alignment: .leading, spacing: 7) {
            // Prominent Quick Ask Jump: 问问过去的自己
            Button {
                appState.openAskMemoryFromGlobalTrigger()
            } label: {
                HStack(spacing: 7) {
                    ZStack {
                        Circle()
                            .fill(DesignTokens.CeramicGlass.emerald.opacity(0.13))
                            .frame(width: 22, height: 22)
                        Image(systemName: "sparkles")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                    }

                    Text("问问过去的自己")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)

                    Spacer(minLength: 8)

                    Text(appState.shortcutLabel(for: .askMemory))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DesignTokens.CeramicGlass.elevatedCard)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(DesignTokens.CeramicGlass.hairlineBorder, lineWidth: 0.75)
                        )
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(
                            hoveredControl == "shelf-ask"
                                ? DesignTokens.CeramicGlass.emerald.opacity(0.10)
                                : DesignTokens.CeramicGlass.recessedWell
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                            hoveredControl == "shelf-ask"
                                ? DesignTokens.CeramicGlass.emerald.opacity(0.28)
                                : DesignTokens.CeramicGlass.hairlineBorder,
                            lineWidth: 0.8
                        )
                )
            }
            .buttonStyle(.plain)
            .onHover { setHover("shelf-ask", $0) }
            .help("检索全部历史录音与 Obsidian 笔记并提问 (\(appState.shortcutLabel(for: .askMemory)))")

            // Bottom Studio Meta & Micro Window Controls
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Text("今日 \(stats.audioChunks) 段")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                    Text("·")
                        .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                    Text(EchoTheme.formatDurationMMSS(stats.speechSec))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
                    Text("·")
                        .foregroundStyle(DesignTokens.CeramicGlass.inkTertiary)
                    Text(appState.asrIslandBadgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                }

                Spacer(minLength: 8)

                HStack(spacing: 3) {
                    if !appState.isFloatingHUDDockedTopCenter {
                        microIconButton(
                            id: "recenter",
                            icon: "arrow.up.to.line.compact",
                            iconSize: 10.5,
                            help: "归位顶部居中"
                        ) {
                            onRecenterRequest()
                        }
                    }

                    microIconButton(
                        id: "main",
                        icon: "macwindow",
                        iconSize: 10.5,
                        help: "打开主工作台"
                    ) {
                        appState.bringMainWindowToFront()
                    }

                    microIconButton(
                        id: "hide",
                        icon: "xmark",
                        iconSize: 9.5,
                        help: "隐藏悬浮胶囊 (\(appState.shortcutLabel(for: .toggleFloatingHUD)))"
                    ) {
                        appState.setFloatingHUDVisible(false)
                    }
                }
            }
        }
        .frame(minWidth: 274)
    }

    // MARK: - Reusable Micro Components

    private var quickAskCompactPill: some View {
        Button {
            appState.openAskMemoryFromGlobalTrigger()
        } label: {
            HStack(spacing: 4.5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                Text("问问过去的自己")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4.5)
            .background(
                Capsule(style: .continuous)
                    .fill(
                        hoveredControl == "quick-ask"
                            ? DesignTokens.CeramicGlass.emerald.opacity(0.14)
                            : DesignTokens.CeramicGlass.emerald.opacity(0.08)
                    )
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(DesignTokens.CeramicGlass.emerald.opacity(0.20), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .onHover { setHover("quick-ask", $0) }
        .help("问问过去的自己 (\(appState.shortcutLabel(for: .askMemory)))")
    }

    private func shelfMicroButton(
        id: String,
        icon: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredControl == id
        return Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(hovered ? DesignTokens.CeramicGlass.inkPrimary : DesignTokens.CeramicGlass.inkSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .background(
                Capsule(style: .continuous)
                    .fill(hovered ? DesignTokens.CeramicGlass.pillHoverFill : DesignTokens.CeramicGlass.pillFill)
            )
        }
        .buttonStyle(.plain)
        .onHover { setHover(id, $0) }
    }

    private func microIconButton(
        id: String,
        icon: String,
        iconSize: CGFloat = 11,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredControl == id
        return Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(hovered ? DesignTokens.CeramicGlass.inkPrimary : DesignTokens.CeramicGlass.inkSecondary)
                .frame(width: 24, height: 24)
                .background(
                    Circle()
                        .fill(hovered ? DesignTokens.CeramicGlass.pillHoverFill : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { setHover(id, $0) }
        .help(help)
    }

    private func hairlineDivider(height: CGFloat) -> some View {
        Rectangle()
            .fill(DesignTokens.CeramicGlass.subtleDivider)
            .frame(width: 1, height: height)
    }

    private func setHover(_ id: String, _ hovering: Bool) {
        hoveredControl = hovering ? id : (hoveredControl == id ? nil : hoveredControl)
    }

    private func resetHoverState() {
        hoverDebounceTask?.cancel()
        hoverDebounceTask = nil
        isHoverExpanded = false
        hoveredControl = nil
    }

    private func handleCapsuleHover(_ hovering: Bool) {
        hoverDebounceTask?.cancel()
        if hovering {
            guard supportsHoverShelf else { return }
            hoverDebounceTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
                isHoverExpanded = true
            }
        } else {
            hoverDebounceTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 240_000_000)
                guard !Task.isCancelled else { return }
                isHoverExpanded = false
            }
        }
    }

    private func triggerHighlightTap() {
        justMarkedHighlight = true
        Task {
            await appState.markHighlight(note: "")
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            justMarkedHighlight = false
        }
    }
}
