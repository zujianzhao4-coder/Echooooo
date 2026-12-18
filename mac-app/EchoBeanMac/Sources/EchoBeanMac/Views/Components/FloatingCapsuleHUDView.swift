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

/// Apple-native floating Studio Glass Capsule HUD for instant voice recording,
/// one-tap highlight marking, smart clipboard URL clipping, and AI memory Q&A.
struct FloatingCapsuleHUDView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var audioRecorder: MacAudioRecorder
    @ObservedObject private var clipboardMonitor: ClipboardLinkMonitor

    let onPreferredSizeChange: (CGSize) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var justMarkedHighlight: Bool = false
    @State private var hoveredControl: String? = nil

    init(appState: AppState, onPreferredSizeChange: @escaping (CGSize) -> Void) {
        self.appState = appState
        _audioRecorder = ObservedObject(wrappedValue: appState.audioRecorder)
        _clipboardMonitor = ObservedObject(wrappedValue: appState.clipboardMonitor)
        self.onPreferredSizeChange = onPreferredSizeChange
    }

    private var isEngineOnline: Bool {
        appState.processManager.runState.isRunning || appState.health != nil
    }

    private var capsuleBorderColor: Color {
        if audioRecorder.isRecording {
            return DesignTokens.Colors.coral.opacity(0.42)
        }
        if clipboardMonitor.detectedClip != nil {
            return DesignTokens.Colors.indigo.opacity(0.38)
        }
        return DesignTokens.Colors.hairlineBorder
    }

    private var capsuleWashColor: Color {
        if audioRecorder.isRecording {
            return DesignTokens.Colors.coral.opacity(0.08)
        }
        if clipboardMonitor.detectedClip != nil {
            return DesignTokens.Colors.indigo.opacity(0.06)
        }
        return Color.clear
    }

    private var capsuleShadowColor: Color {
        if audioRecorder.isRecording {
            return DesignTokens.Colors.coral.opacity(0.20)
        }
        return Color.black.opacity(0.18)
    }

    var body: some View {
        HStack(spacing: 7) {
            // Live engine status dot (also serves as drag anchor)
            PulsingStatusDot(
                isOnline: isEngineOnline || audioRecorder.isRecording,
                onlineColor: audioRecorder.isRecording ? DesignTokens.Colors.coral : DesignTokens.Colors.accent
            )
            .help(
                audioRecorder.isRecording
                    ? "正在录音 · 拖拽空白处移动悬浮胶囊"
                    : (isEngineOnline ? "Echooooo 引擎就绪 · 拖拽空白处移动悬浮胶囊" : "本地服务未就绪")
            )

            // Primary Record / Stop + Recording Highlight Action
            recordSection

            hairlineDivider(height: 18)

            // Smart Clipboard Quick-Clip Button
            smartClipButton

            // Ask AI Memory Button
            askAIButton

            hairlineDivider(height: 15)

            // Subtle Window & Dismiss Micro Controls
            HStack(spacing: 3) {
                microIconButton(
                    id: "main",
                    icon: "macwindow",
                    help: "打开主工作台"
                ) {
                    appState.bringMainWindowToFront()
                }

                microIconButton(
                    id: "hide",
                    icon: "xmark",
                    iconSize: 10,
                    help: "隐藏桌面悬浮胶囊 (⌘⇧E)"
                ) {
                    appState.setFloatingHUDVisible(false)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            Capsule(style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    Capsule(style: .continuous)
                        .fill(capsuleWashColor)
                )
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(capsuleBorderColor, lineWidth: 1)
        )
        .shadow(color: capsuleShadowColor, radius: 13, x: 0, y: 5)
        .fixedSize()
        .padding(12)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: HUDContentSizePreferenceKey.self, value: proxy.size)
            }
        )
        .onPreferenceChange(HUDContentSizePreferenceKey.self) { size in
            onPreferredSizeChange(size)
        }
        .animation(
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84),
            value: audioRecorder.isRecording
        )
        .animation(
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86),
            value: clipboardMonitor.detectedClip?.url
        )
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.16),
            value: appState.isUploadingRecording
        )
    }

    // MARK: - Record / Stop & Highlight Section

    @ViewBuilder
    private var recordSection: some View {
        if appState.isUploadingRecording {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
                Text("转写中")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(EchoTheme.recordIdleGradient.opacity(0.82))
            .clipShape(Capsule(style: .continuous))
        } else if audioRecorder.isRecording {
            HStack(spacing: 6) {
                Button {
                    Task { await appState.toggleRecording() }
                } label: {
                    HStack(spacing: 7) {
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(Color.white)
                            .frame(width: 8.5, height: 8.5)

                        if !reduceMotion {
                            RecordingMicroWaveformBars(level: audioRecorder.currentLevel, color: .white)
                        }

                        Text(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds))
                            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .background(EchoTheme.recordActiveGradient)
                    .clipShape(Capsule(style: .continuous))
                    .shadow(color: DesignTokens.Colors.coral.opacity(0.32), radius: 7, y: 2)
                }
                .buttonStyle(.plain)
                .help("停止录音并转写 (⌘⇧R)")

                Button {
                    triggerHighlightTap()
                } label: {
                    Image(systemName: justMarkedHighlight ? "checkmark" : "star.fill")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(justMarkedHighlight ? DesignTokens.Colors.accent : DesignTokens.Colors.amber)
                        .frame(width: 28, height: 28)
                        .background(
                            Circle()
                                .fill(
                                    justMarkedHighlight
                                        ? DesignTokens.Colors.accent.opacity(0.16)
                                        : DesignTokens.Colors.amber.opacity(hoveredControl == "highlight" ? 0.24 : 0.15)
                                )
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    (justMarkedHighlight ? DesignTokens.Colors.accent : DesignTokens.Colors.amber).opacity(0.34),
                                    lineWidth: 0.9
                                )
                        )
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredControl = hovering ? "highlight" : (hoveredControl == "highlight" ? nil : hoveredControl)
                }
                .help("标记此刻为重点高光 ★")
            }
        } else {
            Button {
                Task { await appState.toggleRecording() }
            } label: {
                HStack(spacing: 5.5) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("录音")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(EchoTheme.recordIdleGradient)
                .clipShape(Capsule(style: .continuous))
                .shadow(color: DesignTokens.Colors.accent.opacity(0.28), radius: 7, y: 2)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .help("开始语音记录 (⌘⇧R)")
        }
    }

    // MARK: - Smart Clipboard Clip Button

    @ViewBuilder
    private var smartClipButton: some View {
        if appState.isSubmittingClip {
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(DesignTokens.Colors.indigo)
                Text("提炼中")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.indigo)
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(DesignTokens.Colors.indigo.opacity(0.13))
            .clipShape(Capsule(style: .continuous))
        } else if let clip = clipboardMonitor.detectedClip {
            Button {
                let raw = clip.rawText
                let note = clip.suggestedNote
                clipboardMonitor.markConsumed(clip.url)
                Task {
                    _ = await appState.submitClip(url: raw, note: note)
                }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(DesignTokens.Colors.indigo)
                        .frame(width: 6, height: 6)
                    Image(systemName: "link.badge.plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text(clip.platformLabel)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(DesignTokens.Colors.indigo)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    Capsule(style: .continuous)
                        .fill(DesignTokens.Colors.indigo.opacity(hoveredControl == "clip" ? 0.22 : 0.14))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(DesignTokens.Colors.indigo.opacity(0.36), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                hoveredControl = hovering ? "clip" : (hoveredControl == "clip" ? nil : hoveredControl)
            }
            .help("一键收录 \(clip.platformLabel) 链接并 AI 提炼 (⌘⇧V)")
        } else {
            Button {
                Task { await appState.quickClipFromClipboardOrOpenComposer() }
            } label: {
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(hoveredControl == "clip" ? DesignTokens.Colors.indigo : .primary)
                    .frame(width: 28, height: 28)
                    .background(
                        Circle()
                            .fill(hoveredControl == "clip" ? DesignTokens.Colors.indigo.opacity(0.13) : Color.primary.opacity(0.06))
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                hoveredControl = hovering ? "clip" : (hoveredControl == "clip" ? nil : hoveredControl)
            }
            .help("一键剪藏剪贴板链接 (⌘⇧V)")
        }
    }

    // MARK: - Ask AI Button

    private var askAIButton: some View {
        Button {
            appState.openAskMemoryFromGlobalTrigger()
        } label: {
            Image(systemName: "sparkles")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hoveredControl == "ask" ? DesignTokens.Colors.accent : .primary)
                .frame(width: 28, height: 28)
                .background(
                    Circle()
                        .fill(hoveredControl == "ask" ? DesignTokens.Colors.accent.opacity(0.14) : Color.primary.opacity(0.06))
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredControl = hovering ? "ask" : (hoveredControl == "ask" ? nil : hoveredControl)
        }
        .help("问问过去的自己 (⌘⇧K)")
    }

    // MARK: - Helpers

    private func microIconButton(
        id: String,
        icon: String,
        iconSize: CGFloat = 11.5,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredControl == id
        return Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(hovered ? .primary : .secondary)
                .frame(width: 24, height: 24)
                .background(
                    Circle()
                        .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            hoveredControl = isHovering ? id : (hoveredControl == id ? nil : hoveredControl)
        }
        .help(help)
    }

    private func hairlineDivider(height: CGFloat) -> some View {
        Rectangle()
            .fill(DesignTokens.Colors.hairlineBorder)
            .frame(width: 1, height: height)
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
