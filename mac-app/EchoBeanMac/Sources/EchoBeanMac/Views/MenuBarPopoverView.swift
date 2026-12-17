import AppKit
import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var audioRecorder: MacAudioRecorder
    @ObservedObject var clipboardMonitor: ClipboardLinkMonitor
    @Environment(\.openWindow) private var openWindow

    init(appState: AppState) {
        self.appState = appState
        self.audioRecorder = appState.audioRecorder
        self.clipboardMonitor = appState.clipboardMonitor
    }

    private var stats: DailyStats {
        appState.daily?.stats ?? .empty
    }

    private var liveClipboardClip: DetectedClipboardLink? {
        clipboardMonitor.detectedClip ?? clipboardMonitor.inspectCurrentClipboardAnyURL()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(EchoTheme.heroGradient)
                        .frame(width: 36, height: 36)
                    Image(systemName: "waveform")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Echooooo")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                    HStack(spacing: 6) {
                        Circle()
                            .fill(appState.processManager.runState.isRunning ? DesignTokens.Colors.accent : DesignTokens.Colors.amber)
                            .frame(width: 7, height: 7)
                        Text(appState.processManager.runState.isRunning ? "本地声纹引擎就绪" : "正在连接")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            Divider()

            HStack(spacing: 12) {
                miniStat("录音", "\(stats.audioChunks)")
                miniStat("时长", EchoTheme.formatDurationMMSS(stats.speechSec))
                miniStat("视频", "\(stats.clipsCount)")
                miniStat("重点", "\(stats.highlightsCount)")
            }
            .padding(9)
            .frame(maxWidth: .infinity)
            .background(DesignTokens.Colors.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
            )

            VStack(spacing: 6) {
                menuButton(
                    audioRecorder.isRecording
                        ? "停止并转写 (\(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds)))"
                        : "开始录音",
                    icon: audioRecorder.isRecording ? "stop.circle.fill" : "mic.fill",
                    disabled: appState.isUploadingRecording
                ) {
                    Task { await appState.toggleRecording() }
                }

                Button {
                    Task {
                        let ok = await appState.submitClipFromClipboard()
                        if ok {
                            openMainWindow()
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "link.badge.plus")
                            .foregroundStyle(DesignTokens.Colors.indigo)
                            .frame(width: 16)
                        Text(appState.isSubmittingClip ? "正在提交链接..." : "粘贴视频/音频链接并提炼")
                            .lineLimit(1)
                        Spacer()
                        if let clip = liveClipboardClip {
                            Text(clip.platformLabel)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DesignTokens.Colors.indigo)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(DesignTokens.Colors.indigo.opacity(0.12))
                                .clipShape(Capsule())
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(appState.isSubmittingClip)
                .background(DesignTokens.Colors.indigo.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 7))

                menuButton("打开主面板", icon: "macwindow") {
                    openMainWindow()
                }
                menuButton(
                    appState.isSummarizing ? "正在生成今日总结..." : "生成今日总结",
                    icon: "sparkles",
                    disabled: appState.isSummarizing
                ) {
                    Task { await appState.summarizeToday() }
                }
                menuButton("打开学习包目录", icon: "folder") {
                    let dir = appState.health?.notebooklmDir ?? appState.config.notebooklmDir
                    appState.openInFinder(dir)
                }
            }

            Divider()

            menuButton("退出 Echooooo", icon: "power", role: .destructive) {
                appState.shutdown()
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    private func miniStat(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.caption.bold().monospacedDigit())
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func menuButton(
        _ title: String,
        icon: String,
        role: ButtonRole? = nil,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .frame(width: 16)
                Text(title)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .background(Color.primary.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private func openMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "main")
    }
}
