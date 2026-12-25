import EchoBeanCore
import Foundation
import Testing
@testable import EchoBeanMac

@Suite("EchoBeanMac P0–P3 Regression Tests")
struct EchoBeanMacLogicTests {

    // MARK: - P0-3: Non-Conflicting Global Hotkey Defaults & Labels

    @Test("Default hotkey preset uses Control+Option instead of hijacking Cmd+Shift universal shortcuts")
    func hotkeyPresetsAndLabels() {
        #expect(GlobalHotkeyPreset.controlOption.shortLabel == "⌃⌥")
        #expect(GlobalHotkeyAction.toggleRecording.shortcutLabel(for: .controlOption) == "⌃⌥R")
        #expect(GlobalHotkeyAction.quickClip.shortcutLabel(for: .controlOption) == "⌃⌥V")
        #expect(GlobalHotkeyAction.askMemory.shortcutLabel(for: .controlOption) == "⌃⌥K")
        #expect(GlobalHotkeyAction.toggleFloatingHUD.shortcutLabel(for: .controlOption) == "⌃⌥E")

        #expect(GlobalHotkeyPreset.commandShift.shortLabel == "⌘⇧")
        #expect(GlobalHotkeyAction.toggleRecording.shortcutLabel(for: .commandShift) == "⌘⇧R")
        #expect(GlobalHotkeyAction.quickClip.shortcutLabel(for: .commandShift) == "⌘⇧V")
        #expect(GlobalHotkeyAction.askMemory.shortcutLabel(for: .commandShift) == "⌘⇧K")
        #expect(GlobalHotkeyAction.toggleFloatingHUD.shortcutLabel(for: .commandShift) == "⌘⇧E")
    }

    // MARK: - P0-2: Floating Capsule HUD Bottom-Anchor Detection

    @Test("FloatingHUDDockAlignment identifies bottom-anchored placements accurately")
    func floatingHUDDockBottomAnchored() {
        #expect(FloatingHUDDockAlignment.bottomLeading.isBottomAnchored == true)
        #expect(FloatingHUDDockAlignment.bottomTrailing.isBottomAnchored == true)
        #expect(FloatingHUDDockAlignment.topLeading.isBottomAnchored == false)
        #expect(FloatingHUDDockAlignment.topCenter.isBottomAnchored == false)
        #expect(FloatingHUDDockAlignment.topTrailing.isBottomAnchored == false)
    }

    // MARK: - P0-4: Cached DateFormatters Round-Trip & Format Parsing

    @Test("Cached EchoTheme date formatters round-trip cleanly")
    func cachedDateFormattersRoundTrip() {
        let parsed = EchoTheme.parseYYYYMMDD("2026-04-17")
        #expect(parsed != nil)
        if let parsed {
            #expect(EchoTheme.formatYYYYMMDD(parsed) == "2026-04-17")
        }
        #expect(EchoTheme.parseYYYYMMDD("invalid-date") == nil)
    }

    @Test("EchoDateParser parses ISO8601 with/without fractional seconds and SQLite timestamps")
    func echoDateParserFormats() {
        #expect(EchoDateParser.parseISO8601("2026-04-17T10:20:30.123Z") != nil)
        #expect(EchoDateParser.parseISO8601("2026-04-17T10:20:30Z") != nil)
        #expect(EchoDateParser.parseISO8601("2026-04-17 10:20:30") != nil)
        #expect(EchoDateParser.parseISO8601("   ") == nil)
        #expect(EchoDateParser.parseISO8601(nil) == nil)
    }

    // MARK: - P1-9 & Team 5: API Model Decoding & Partial Config PATCH Encoding

    @Test("HealthResponse decodes auth_ok and token_required cleanly")
    func healthResponseAuthFields() throws {
        let json = """
        {
          "ok": true,
          "hostname": "test-mac",
          "lan_ip": "192.168.1.10",
          "port": 8765,
          "token_required": true,
          "auth_ok": false
        }
        """
        let decoded = try JSONDecoder().decode(HealthResponse.self, from: Data(json.utf8))
        #expect(decoded.ok == true)
        #expect(decoded.tokenRequired == true)
        #expect(decoded.authOk == false)
        #expect(decoded.port == 8765)
    }

    @Test("SSETaskPayload decodes status and device_id for task.done and device.heartbeat")
    func sseTaskPayloadDecoding() throws {
        let json = """
        {
          "task_id": "t-123",
          "date": "2026-04-17",
          "kind": "clip",
          "status": "error",
          "device_id": "passport-01"
        }
        """
        let decoded = try JSONDecoder().decode(SSETaskPayload.self, from: Data(json.utf8))
        #expect(decoded.taskId == "t-123")
        #expect(decoded.status == "error")
        #expect(decoded.deviceId == "passport-01")
    }

    @Test("ConfigPatchPayload only encodes non-nil fields so Settings never clobbers unrelated config")
    func configPatchPayloadPartialEncoding() throws {
        var patch = ConfigPatchPayload()
        patch.llmModel = "deepseek-chat"
        patch.obsidianEnabled = true
        let data = try JSONEncoder().encode(patch)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(obj?["llm_model"] as? String == "deepseek-chat")
        #expect(obj?["obsidian_enabled"] as? Bool == true)
        #expect(obj?["feishu_enabled"] == nil)
        #expect(obj?["gdrive_rclone_remote"] == nil)
        #expect(obj?["plaud_client_id"] == nil)
    }

    @Test("TaskItem.effectiveTranscript respects preferPolished flag")
    func taskItemEffectiveTranscript() throws {
        let json = """
        {
          "id": "seg-1",
          "kind": "audio",
          "status": "done",
          "transcript": "原始口语转写",
          "polished_transcript": "润色后的书面表达"
        }
        """
        let task = try JSONDecoder().decode(TaskItem.self, from: Data(json.utf8))
        #expect(task.effectiveTranscript(preferPolished: true) == "润色后的书面表达")
        #expect(task.effectiveTranscript(preferPolished: false) == "原始口语转写")
    }

    // MARK: - P1-3: Clipboard Media Source Recognition

    @Test("Popover clipboard detection filters out localhost/non-media URLs while recognizing video sources")
    func clipboardRecognizedMediaSource() {
        let bili = URLSchemeParser.extractSharePayload(from: "https://www.bilibili.com/video/BV1xx411c7mD")
        let yt = URLSchemeParser.extractSharePayload(from: "https://youtu.be/dQw4w9WgXcQ")
        let local = URLSchemeParser.extractSharePayload(from: "http://localhost:3000/dashboard")
        let loopback = URLSchemeParser.extractSharePayload(from: "http://127.0.0.1:8765/api/health")

        #expect(bili?.isRecognizedMediaSource == true)
        #expect(yt?.isRecognizedMediaSource == true)
        #expect(local?.isRecognizedMediaSource != true)
        #expect(loopback?.isRecognizedMediaSource != true)
    }

    // MARK: - P2: AudioPlayerManager Queue Cleanup on Delete

    @Test("AudioPlayerManager.invalidateCache strips deleted segment from queue")
    @MainActor
    func audioPlayerInvalidateStripsDeletedFromQueue() {
        let player = AudioPlayerManager()
        let client = EchoBeanAPIClient(port: 1)
        player.playQueue(
            items: [
                (segmentId: "a", audioPath: "/audio/a.m4a"),
                (segmentId: "b", audioPath: "/audio/b.m4a"),
                (segmentId: "c", audioPath: "/audio/c.m4a"),
            ],
            startingAt: "a",
            sessionId: "sess-1",
            apiClient: client,
            token: ""
        )
        #expect(player.queueSegmentIds == ["a", "b", "c"])
        player.invalidateCache(for: "b")
        #expect(player.queueSegmentIds == ["a", "c"])
        player.stop()
        #expect(player.queueSegmentIds.isEmpty)
    }

    // MARK: - Build Formula Monotonicity

    @Test("Monotonic APP_BUILD formula strictly increases across minor and patch rollovers")
    func monotonicAppBuildFormula() {
        func appBuild(_ major: Int, _ minor: Int, _ patch: Int) -> Int {
            major * 10000 + minor * 100 + patch
        }
        #expect(appBuild(1, 6, 1) == 10601)
        #expect(appBuild(1, 9, 99) < appBuild(1, 10, 0))
        #expect(appBuild(1, 10, 0) < appBuild(2, 0, 0))
    }

    // MARK: - TCC Protected Folder & Backend Working Directory Guards

    @Test("BackendProcessManager identifies TCC-protected user folders accurately")
    func protectedUserFolderDetection() {
        let home = "/tmp/echobean-test-home"
        #expect(BackendProcessManager.isProtectedUserFolder("\(home)/Desktop", homeDirectory: home) == true)
        #expect(BackendProcessManager.isProtectedUserFolder("\(home)/Desktop/sub/dir", homeDirectory: home) == true)
        #expect(BackendProcessManager.isProtectedUserFolder("\(home)/Documents", homeDirectory: home) == true)
        #expect(BackendProcessManager.isProtectedUserFolder("\(home)/Downloads/file", homeDirectory: home) == true)
        #expect(BackendProcessManager.isProtectedUserFolder("\(home)/DesktopArchive", homeDirectory: home) == false)
        #expect(BackendProcessManager.isProtectedUserFolder("\(home)/Library/Application Support/Echooooo", homeDirectory: home) == false)
        #expect(BackendProcessManager.isProtectedUserFolder("/Applications/Echooooo.app/Contents/Resources/backend-runtime", homeDirectory: home) == false)
    }

    @Test("BackendProcessManager redirects protected working directories to Application Support")
    func safeWorkingDirectoryFallback() throws {
        let fm = FileManager.default
        let fakeHome = fm.temporaryDirectory.appendingPathComponent("echobean-cwd-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: fakeHome) }

        let safeBundleDir = URL(fileURLWithPath: "/Applications/Echooooo.app/Contents/Resources/backend-runtime", isDirectory: true)
        #expect(BackendProcessManager.safeWorkingDirectory(preferred: safeBundleDir, homeDirectory: fakeHome.path, fileManager: fm) == safeBundleDir)

        let desktopDir = fakeHome.appendingPathComponent("Desktop/echo-checkout", isDirectory: true)
        let resolved = BackendProcessManager.safeWorkingDirectory(preferred: desktopDir, homeDirectory: fakeHome.path, fileManager: fm)
        let expected = fakeHome.appendingPathComponent("Library/Application Support/Echooooo", isDirectory: true)
        #expect(resolved.standardizedFileURL.path == expected.standardizedFileURL.path)
        var isDir: ObjCBool = false
        #expect(fm.fileExists(atPath: resolved.path, isDirectory: &isDir) && isDir.boolValue)
    }

    @Test("BackendProcessManager resolves symlinks pointing into TCC-protected folders")
    func protectedUserFolderSymlinkDetection() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("echobean-symlink-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let desktopSub = fakeHome.appendingPathComponent("Desktop/project", isDirectory: true)
        let safeTarget = root.appendingPathComponent("safe-workspace", isDirectory: true)
        try fm.createDirectory(at: desktopSub, withIntermediateDirectories: true)
        try fm.createDirectory(at: safeTarget, withIntermediateDirectories: true)

        let linkToDesktop = root.appendingPathComponent("link-to-desktop")
        let linkToDesktopSub = root.appendingPathComponent("link-to-desktop-sub")
        let linkToSafe = root.appendingPathComponent("link-to-safe")
        try fm.createSymbolicLink(at: linkToDesktop, withDestinationURL: fakeHome.appendingPathComponent("Desktop", isDirectory: true))
        try fm.createSymbolicLink(at: linkToDesktopSub, withDestinationURL: desktopSub)
        try fm.createSymbolicLink(at: linkToSafe, withDestinationURL: safeTarget)

        #expect(BackendProcessManager.isProtectedUserFolder(linkToDesktop.path, homeDirectory: fakeHome.path) == true)
        #expect(BackendProcessManager.isProtectedUserFolder(linkToDesktopSub.path, homeDirectory: fakeHome.path) == true)
        #expect(BackendProcessManager.isProtectedUserFolder(linkToSafe.path, homeDirectory: fakeHome.path) == false)

        let redirected = BackendProcessManager.safeWorkingDirectory(preferred: linkToDesktopSub, homeDirectory: fakeHome.path, fileManager: fm)
        let expected = fakeHome.appendingPathComponent("Library/Application Support/Echooooo", isDirectory: true)
        #expect(redirected.standardizedFileURL.path == expected.standardizedFileURL.path)
    }
}
