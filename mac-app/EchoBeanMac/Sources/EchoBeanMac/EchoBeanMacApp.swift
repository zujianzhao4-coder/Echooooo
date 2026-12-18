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
        } else {
            sender.activate(ignoringOtherApps: true)
        }
        return true
    }
}

private struct MenuBarStatusLabel: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var audioRecorder: MacAudioRecorder

    init(appState: AppState) {
        self.appState = appState
        _audioRecorder = ObservedObject(wrappedValue: appState.audioRecorder)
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
        if audioRecorder.isRecording {
            HStack(spacing: 4) {
                Image(systemName: "record.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, DesignTokens.Colors.coral)
                Text(EchoTheme.formatDurationMMSS(audioRecorder.elapsedSeconds))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
            }
        } else if appState.isUploadingRecording {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, DesignTokens.Colors.accent)
                Text("转写中")
                    .font(.system(size: 11.5, weight: .medium))
            }
        } else if isBackendOffline {
            Image(systemName: "exclamationmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.white, DesignTokens.Colors.amber)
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
                Button(appState.audioRecorder.isRecording ? "停止录音并转写" : "开始语音记录") {
                    Task { @MainActor in
                        await appState.toggleRecording()
                    }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button("粘贴链接并 AI 提炼") {
                    Task { @MainActor in
                        _ = await appState.quickClipFromClipboardOrOpenComposer()
                    }
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])

                Button("问问过去的自己") {
                    appState.openAskMemoryFromGlobalTrigger()
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])

                Button(appState.isFloatingHUDVisible ? "隐藏桌面悬浮胶囊" : "显示桌面悬浮胶囊") {
                    appState.toggleFloatingHUD()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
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
