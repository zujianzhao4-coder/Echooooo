import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let appState: AppState = AppState.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        appState.startUp()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard appState.audioRecorder.isRecording else {
            return .terminateNow
        }

        sender.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "正在录音中，确定退出吗？"
        alert.informativeText = "当前语音录制尚未停止。选择「保存录音并退出」会将已录音频安全存入本地待传队列，下次打开 Echooooo 时自动转写。"
        alert.addButton(withTitle: "保存录音并退出")
        alert.addButton(withTitle: "继续录音")
        alert.addButton(withTitle: "放弃并退出")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            appState.audioRecorder.finalizeAndPreserveForTermination()
            appState.refreshPendingLocalUploadsCount()
            return .terminateNow
        case .alertThirdButtonReturn:
            appState.audioRecorder.cancelRecording()
            return .terminateNow
        default:
            return .terminateCancel
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState.shutdown()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            appState.handleDeepLink(url)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let hasVisibleMainWindow = sender.windows.contains { window in
            !(window is NSPanel) && window.canBecomeMain && window.isVisible
        }
        if !hasVisibleMainWindow {
            appState.bringMainWindowToFront()
            return false
        }
        sender.activate(ignoringOtherApps: true)
        return false
    }
}

private struct MenuBarStatusLabel: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var audioRecorder: MacAudioRecorder
    @ObservedObject private var clipboardMonitor: ClipboardLinkMonitor

    init(appState: AppState) {
        self.appState = appState
        _audioRecorder = ObservedObject(wrappedValue: appState.audioRecorder)
        _clipboardMonitor = ObservedObject(wrappedValue: appState.clipboardMonitor)
    }

    private var isBackendOffline: Bool {
        guard !appState.processManager.runState.isRunning, appState.health == nil else {
            return false
        }
        if case .starting = appState.processManager.runState {
            return false
        }
        return true
    }

    var body: some View {
        if audioRecorder.isRecording && audioRecorder.isPaused {
            HStack(spacing: 4) {
                Image(systemName: "pause.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, DesignTokens.CeramicGlass.amber)
                Text(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
            }
        } else if audioRecorder.isRecording {
            HStack(spacing: 4) {
                Image(systemName: "record.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, DesignTokens.CeramicGlass.coral)
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .semibold))
                Text(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
            }
        } else if appState.isUploadingRecording {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, DesignTokens.CeramicGlass.emerald)
                Text("转写中")
                    .font(.system(size: 11.5, weight: .medium))
            }
        } else if let clipActivity = appState.islandClipActivity, clipActivity.isInProgress {
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                    .foregroundStyle(DesignTokens.CeramicGlass.emerald)
                Text("收录中")
                    .font(.system(size: 11.5, weight: .medium))
            }
        } else if clipboardMonitor.detectedClip != nil {
            HStack(spacing: 3) {
                Image(systemName: "waveform.circle.fill")
                Image(systemName: "link.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, DesignTokens.CeramicGlass.emerald)
            }
        } else if isBackendOffline {
            Image(systemName: "exclamationmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.white, DesignTokens.CeramicGlass.amber)
        } else {
            Image(systemName: "waveform.circle.fill")
        }
    }
}

@main
struct EchoBeanMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var appState = AppState.shared

    var body: some Scene {
        Window("Echooooo", id: "main") {
            MainWindowView(appState: appState)
                .onOpenURL { url in
                    appState.handleDeepLink(url)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") {
                    appState.checkForUpdatesManually()
                }
            }

            CommandGroup(after: .pasteboard) {
                let mods = appState.globalHotkeyPreset.swiftUIEventModifiers
                Button(appState.audioRecorder.isRecording ? "停止录音并转写" : "开始语音记录") {
                    Task { @MainActor in
                        await appState.toggleRecording()
                    }
                }
                .keyboardShortcut("r", modifiers: mods)

                if appState.audioRecorder.isRecording {
                    Button(appState.audioRecorder.isPaused ? "继续录音" : "暂停录音") {
                        appState.toggleRecordingPause()
                    }
                }

                Button("粘贴链接并 AI 提炼") {
                    Task { @MainActor in
                        _ = await appState.quickClipFromClipboardOrOpenComposer()
                    }
                }
                .keyboardShortcut("v", modifiers: mods)

                Button("问问过去的自己") {
                    appState.openAskMemoryFromGlobalTrigger()
                }
                .keyboardShortcut("k", modifiers: mods)

                Button(appState.isFloatingHUDVisible ? "隐藏顶部悬浮胶囊" : "显示顶部悬浮胶囊") {
                    appState.toggleFloatingHUD()
                }
                .keyboardShortcut("e", modifiers: mods)

                if appState.isFloatingHUDVisible {
                    Button("顶部悬浮胶囊居中归位") {
                        appState.recenterFloatingHUD()
                    }
                }
            }
        }

        MenuBarExtra {
            MenuBarPopoverView(appState: appState)
        } label: {
            MenuBarStatusLabel(appState: appState)
        }
        .menuBarExtraStyle(.window)
    }
}
