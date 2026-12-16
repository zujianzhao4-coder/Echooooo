import AppKit
import CoreWLAN
import Darwin
import Foundation

struct DetectedUSBRecorderVolume: Identifiable, Equatable {
    var id: String { volumePath }
    let volumeName: String
    let volumePath: String
    let audioFileURLs: [URL]
    let totalBytes: Int64
    let isLikelyRecorder: Bool

    var audioCount: Int { audioFileURLs.count }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

struct SerialDeviceInfo: Codable, Equatable {
    let ok: Bool
    let board: String?
    let deviceId: String?
    let firmware: String?
    let mdns: Bool?
    let hasWifi: Bool?

    enum CodingKeys: String, CodingKey {
        case ok, board, firmware, mdns
        case deviceId = "device_id"
        case hasWifi = "has_wifi"
    }
}

struct DetectedSerialHardware: Identifiable, Equatable {
    var id: String { devicePath }
    let devicePath: String
    let portName: String
    let displayName: String
    let chipHint: String
    var probedInfo: SerialDeviceInfo?
}

struct SuggestedExportFolder: Identifiable, Equatable {
    var id: String { path }
    let label: String
    let path: String
}

struct SerialProvisionResult: Equatable {
    let ok: Bool
    let message: String
    let hostMode: String
}

@MainActor
final class HardwareDiscoveryService: ObservableObject {
    @Published var detectedUSBVolumes: [DetectedUSBRecorderVolume] = []
    @Published var detectedSerialDevices: [DetectedSerialHardware] = []
    @Published var suggestedExportFolders: [SuggestedExportFolder] = []
    @Published var currentWiFiSSID: String = ""
    @Published var knownWiFiSSIDs: [String] = []
    @Published var isScanningUSB: Bool = false
    @Published var isProvisioningSerial: Bool = false
    @Published var lastProvisionResult: SerialProvisionResult?
    @Published var autoPromptDevice: DetectedSerialHardware?

    private var mountObserver: NSObjectProtocol?
    private var unmountObserver: NSObjectProtocol?
    private var serialPollTask: Task<Void, Never>?
    private var isStarted = false
    private var probedSerialPaths: Set<String> = []
    private var probingSerialPaths: Set<String> = []
    private var dismissedAutoPromptPaths: Set<String> = []

    private static let lastProvisionedSSIDKey = "echobean.lastProvisionedSSID"

    nonisolated private static let supportedAudioExtensions: Set<String> = [
        "m4a", "mp3", "wav", "opus", "ogg", "aac", "flac"
    ]

    nonisolated private static let recorderNameHints: [String] = [
        "record", "recorder", "voice", "sony", "ic recorder", "plaud",
        "philips", "iflytek", "olympus", "zoom", "tascam", "audio", "dicta", "rec"
    ]

    func start() {
        guard !isStarted else { return }
        isStarted = true

        let nc = NSWorkspace.shared.notificationCenter
        mountObserver = nc.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.scanMountedUSBVolumes()
            }
        }

        unmountObserver = nc.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.scanMountedUSBVolumes()
            }
        }

        refreshCurrentWiFiSSID()
        scanSuggestedExportFolders()
        Task { await scanMountedUSBVolumes() }
        scanSerialPorts()

        serialPollTask?.cancel()
        serialPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled else { break }
                self.scanSerialPorts()
            }
        }
    }

    func stop() {
        isStarted = false
        let nc = NSWorkspace.shared.notificationCenter
        if let obs = mountObserver {
            nc.removeObserver(obs)
            mountObserver = nil
        }
        if let obs = unmountObserver {
            nc.removeObserver(obs)
            unmountObserver = nil
        }
        serialPollTask?.cancel()
        serialPollTask = nil
    }

    func refreshAllNow() async {
        refreshCurrentWiFiSSID()
        scanSuggestedExportFolders()
        scanSerialPorts()
        await scanMountedUSBVolumes()
    }

    func refreshCurrentWiFiSSID() {
        let liveSSID = CWWiFiClient.shared().interface()?.ssid()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let savedSSID = (UserDefaults.standard.string(forKey: Self.lastProvisionedSSIDKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if !liveSSID.isEmpty {
            currentWiFiSSID = liveSSID
        } else if currentWiFiSSID.isEmpty && !savedSSID.isEmpty {
            currentWiFiSSID = savedSSID
        }

        Task { [weak self] in
            let preferred = await Task.detached(priority: .utility) {
                Self.readPreferredWiFiSSIDs()
            }.value
            guard let self else { return }
            var ordered: [String] = []
            var seen: Set<String> = []
            for candidate in ([liveSSID, savedSSID] + preferred) {
                let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty && seen.insert(clean).inserted {
                    ordered.append(clean)
                }
            }
            self.knownWiFiSSIDs = ordered
            if self.currentWiFiSSID.isEmpty {
                // Prefer a 2.4GHz-looking SSID first (ESP32-C3 only supports 2.4GHz)
                if let first24G = ordered.first(where: { !Self.looksLike5GHzSSID($0) }) {
                    self.currentWiFiSSID = first24G
                } else if let first = ordered.first {
                    self.currentWiFiSSID = first
                }
            }
        }
    }

    nonisolated static func looksLike5GHzSSID(_ ssid: String) -> Bool {
        let lower = ssid.lowercased()
        return lower.hasSuffix("_5g")
            || lower.hasSuffix("-5g")
            || lower.hasSuffix(" 5g")
            || lower.contains("5ghz")
            || lower.contains("_5g_")
            || lower.contains("-5g-")
    }

    nonisolated private static func readPreferredWiFiSSIDs() -> [String] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        proc.arguments = ["-listpreferredwirelessnetworks", "en0"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8) else { return [] }
        var ssids: [String] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("Preferred networks") {
                continue
            }
            ssids.append(line)
            if ssids.count >= 12 { break }
        }
        return ssids
    }

    func dismissAutoPrompt(for portPath: String) {
        dismissedAutoPromptPaths.insert(portPath)
        if autoPromptDevice?.devicePath == portPath {
            autoPromptDevice = nil
        }
    }

    func openProvisionSheet(for device: DetectedSerialHardware) {
        autoPromptDevice = device
    }

    // MARK: - USB Mass Storage Recorder Detection

    func scanMountedUSBVolumes() async {
        isScanningUSB = true
        defer { isScanningUSB = false }

        let volumes = await Task.detached(priority: .utility) {
            Self.discoverExternalRecorderVolumes()
        }.value

        detectedUSBVolumes = volumes
    }

    nonisolated private static func discoverExternalRecorderVolumes() -> [DetectedUSBRecorderVolume] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeIsRemovableKey,
            .volumeIsInternalKey,
            .volumeIsLocalKey,
            .volumeIsReadOnlyKey,
            .volumeIsEjectableKey
        ]
        guard let mountedURLs = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            return []
        }

        var results: [DetectedUSBRecorderVolume] = []

        for volURL in mountedURLs {
            let path = volURL.path
            guard path.hasPrefix("/Volumes/") else { continue }
            guard let vals = try? volURL.resourceValues(forKeys: Set(keys)) else { continue }

            let isInternal = vals.volumeIsInternal ?? true
            let isRemovable = vals.volumeIsRemovable ?? false
            let isEjectable = vals.volumeIsEjectable ?? false
            let isLocal = vals.volumeIsLocal ?? true

            // Keep external / removable / ejectable local drives (skip boot disk and network shares)
            guard isLocal, (!isInternal || isRemovable || isEjectable) else { continue }

            let volName = (vals.volumeName ?? volURL.lastPathComponent).trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerName = volName.lowercased()
            if lowerName.contains("time machine") || lowerName.contains("backups") || lowerName.contains("installer") {
                continue
            }

            let scan = scanAudioFiles(in: volURL, maxDepth: 3, maxFiles: 300)
            let nameSuggestsRecorder = recorderNameHints.contains { lowerName.contains($0) }
            let hasRecorderSubdir = scan.hasRecorderSubdir

            // Surface volumes that contain audio files OR clearly look like a recorder / SD card
            if !scan.audioURLs.isEmpty || nameSuggestsRecorder || hasRecorderSubdir {
                results.append(
                    DetectedUSBRecorderVolume(
                        volumeName: volName.isEmpty ? "外接录音设备" : volName,
                        volumePath: path,
                        audioFileURLs: scan.audioURLs,
                        totalBytes: scan.totalBytes,
                        isLikelyRecorder: !scan.audioURLs.isEmpty || nameSuggestsRecorder || hasRecorderSubdir
                    )
                )
            }
        }

        results.sort { lhs, rhs in
            if lhs.audioCount != rhs.audioCount {
                return lhs.audioCount > rhs.audioCount
            }
            return lhs.volumeName.localizedCaseInsensitiveCompare(rhs.volumeName) == .orderedAscending
        }
        return results
    }

    private struct VolumeScanSummary {
        var audioURLs: [URL] = []
        var totalBytes: Int64 = 0
        var hasRecorderSubdir: Bool = false
    }

    nonisolated private static func scanAudioFiles(in rootURL: URL, maxDepth: Int, maxFiles: Int) -> VolumeScanSummary {
        let fm = FileManager.default
        var summary = VolumeScanSummary()

        func walk(_ dirURL: URL, depth: Int) {
            guard depth <= maxDepth, summary.audioURLs.count < maxFiles else { return }
            guard let children = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            for child in children {
                guard summary.audioURLs.count < maxFiles else { return }
                let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
                if vals?.isDirectory == true {
                    let subLower = child.lastPathComponent.lowercased()
                    if subLower == "record" || subLower == "voice" || subLower == "recordings" || subLower == "rec" || subLower == "audio" {
                        summary.hasRecorderSubdir = true
                    }
                    if subLower == "trashes" || subLower == "spotlight-v100" || subLower == "fseventsd" {
                        continue
                    }
                    walk(child, depth: depth + 1)
                } else if vals?.isRegularFile == true {
                    let ext = child.pathExtension.lowercased()
                    if supportedAudioExtensions.contains(ext) {
                        let size = Int64(vals?.fileSize ?? 0)
                        if size > 0 {
                            summary.audioURLs.append(child)
                            summary.totalBytes += size
                        }
                    }
                }
            }
        }

        walk(rootURL, depth: 0)
        summary.audioURLs.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        return summary
    }

    func ejectVolume(at path: String) -> Bool {
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: path))
            detectedUSBVolumes.removeAll { $0.volumePath == path }
            return true
        } catch {
            return false
        }
    }

    // MARK: - USB Serial Hardware Detection (ESP32-C3 / ESP32-S3 / FoloToy)

    func scanSerialPorts() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: "/dev") else { return }

        var found: [DetectedSerialHardware] = []
        let existingByPath = Dictionary(uniqueKeysWithValues: detectedSerialDevices.map { ($0.devicePath, $0) })

        for name in entries.sorted() {
            guard name.hasPrefix("cu.") else { continue }
            let lower = name.lowercased()
            // Ignore Bluetooth and debug virtual ports
            if lower.contains("bluetooth") || lower.contains("debug-console") || lower.contains("wlan") {
                continue
            }
            let isUSBSerial = lower.contains("usbmodem")
                || lower.contains("usbserial")
                || lower.contains("slab_usbtouart")
                || lower.contains("wchusbserial")
                || lower.contains("cp210")

            guard isUSBSerial else { continue }

            let fullPath = "/dev/\(name)"
            let (displayName, chipHint) = Self.classifySerialPort(portName: name)
            var item = DetectedSerialHardware(
                devicePath: fullPath,
                portName: name,
                displayName: displayName,
                chipHint: chipHint,
                probedInfo: existingByPath[fullPath]?.probedInfo
            )
            if let board = item.probedInfo?.board, !board.isEmpty {
                item = DetectedSerialHardware(
                    devicePath: fullPath,
                    portName: name,
                    displayName: Self.friendlyBoardName(board),
                    chipHint: chipHint,
                    probedInfo: item.probedInfo
                )
            }
            found.append(item)
        }

        if found != detectedSerialDevices {
            detectedSerialDevices = found
        }

        let activePaths = Set(found.map(\.devicePath))
        probedSerialPaths = probedSerialPaths.intersection(activePaths)
        dismissedAutoPromptPaths = dismissedAutoPromptPaths.intersection(activePaths)
        if let prompting = autoPromptDevice, !activePaths.contains(prompting.devicePath) {
            autoPromptDevice = nil
        }

        // Auto-probe newly connected USB serial devices so Echooooo offers 1-click pairing immediately
        for dev in found where !probedSerialPaths.contains(dev.devicePath) && !probingSerialPaths.contains(dev.devicePath) {
            probingSerialPaths.insert(dev.devicePath)
            let portPath = dev.devicePath
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.probingSerialPaths.remove(portPath)
                    self.probedSerialPaths.insert(portPath)
                }
                if let info = await self.probeSerialDevice(portPath: portPath), info.ok {
                    if info.hasWifi == false,
                       !self.dismissedAutoPromptPaths.contains(portPath),
                       self.autoPromptDevice == nil,
                       let updated = self.detectedSerialDevices.first(where: { $0.devicePath == portPath }) {
                        self.autoPromptDevice = updated
                    }
                }
            }
        }
    }

    nonisolated private static func classifySerialPort(portName: String) -> (String, String) {
        let lower = portName.lowercased()
        if lower.contains("usbmodem") {
            return ("FoloToy / ESP32 随身硬件", "USB-CDC / JTAG")
        }
        if lower.contains("wchusbserial") {
            return ("ESP32 开源随身硬件", "CH34x USB 串口")
        }
        if lower.contains("slab_usbtouart") || lower.contains("cp210") {
            return ("ESP32 开源随身硬件", "CP210x USB 串口")
        }
        return ("USB 串口随身硬件", "USB-Serial")
    }

    nonisolated private static func friendlyBoardName(_ board: String) -> String {
        let lower = board.lowercased()
        if lower.contains("folotoy") || lower.contains("passport") {
            return "FoloToy AI Passport"
        }
        if lower.contains("esp32-s3") || lower.contains("esp32s3") {
            return "ESP32-S3 随身节点"
        }
        if lower.contains("esp32") {
            return "ESP32 随身硬件"
        }
        return board
    }

    // MARK: - Suggested Export Folders (Plaud / Cloud / Local Recordings)

    func scanSuggestedExportFolders() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates: [(String, String)] = [
            ("Plaud 导出目录（文稿）", "\(home)/Documents/Plaud"),
            ("Plaud 导出目录（下载）", "\(home)/Downloads/Plaud"),
            ("iCloud 录音目录", "\(home)/Library/Mobile Documents/com~apple~CloudDocs/Plaud"),
            ("录音文件夹（文稿）", "\(home)/Documents/Recordings"),
            ("语音备忘录", "\(home)/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings")
        ]

        var found: [SuggestedExportFolder] = []
        for (label, path) in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                found.append(SuggestedExportFolder(label: label, path: path))
            }
        }
        suggestedExportFolders = found
    }

    // MARK: - USB Serial Provisioning (115200 8N1)

    func probeSerialDevice(portPath: String) async -> SerialDeviceInfo? {
        let responseLine = await Task.detached(priority: .userInitiated) {
            Self.sendSerialCommand(portPath: portPath, command: "ECHOBEAN_INFO\n", expectedPrefix: "ECHOBEAN_INFO_ACK", timeoutSec: 1.6)
        }.value

        guard let line = responseLine,
              let jsonStart = line.firstIndex(of: "{"),
              let data = String(line[jsonStart...]).data(using: .utf8),
              let info = try? JSONDecoder().decode(SerialDeviceInfo.self, from: data) else {
            return nil
        }

        if let idx = detectedSerialDevices.firstIndex(where: { $0.devicePath == portPath }) {
            var updated = detectedSerialDevices[idx]
            updated.probedInfo = info
            if let board = info.board, !board.isEmpty {
                updated = DetectedSerialHardware(
                    devicePath: updated.devicePath,
                    portName: updated.portName,
                    displayName: Self.friendlyBoardName(board),
                    chipHint: updated.chipHint,
                    probedInfo: info
                )
            }
            detectedSerialDevices[idx] = updated
        }
        return info
    }

    func provisionSerialDevice(
        portPath: String,
        ssid: String,
        password: String,
        backupSSID: String = "",
        backupPassword: String = "",
        host: String = "auto",
        port: Int = 8765,
        token: String = "",
        deviceName: String = ""
    ) async -> SerialProvisionResult {
        let cleanSSID = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSSID.isEmpty else {
            let res = SerialProvisionResult(ok: false, message: "请输入 Wi-Fi 名称（SSID）", hostMode: host)
            lastProvisionResult = res
            return res
        }

        isProvisioningSerial = true
        defer { isProvisioningSerial = false }

        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "auto" : host.trimmingCharacters(in: .whitespacesAndNewlines)
        var payload: [String: Any] = [
            "ssid": cleanSSID,
            "pass": password,
            "host": cleanHost,
            "port": port,
            "token": token.trimmingCharacters(in: .whitespacesAndNewlines),
            "name": deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        let cleanBackupSSID = backupSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanBackupSSID.isEmpty {
            payload["ssid1"] = cleanBackupSSID
            payload["pass1"] = backupPassword
            payload["ssid2"] = cleanBackupSSID
            payload["pass2"] = backupPassword
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let jsonStr = String(data: jsonData, encoding: .utf8) else {
            let res = SerialProvisionResult(ok: false, message: "配网指令序列化失败", hostMode: cleanHost)
            lastProvisionResult = res
            return res
        }

        let command = "ECHOBEAN_PROV \(jsonStr)\n"
        let reply = await Task.detached(priority: .userInitiated) {
            Self.sendSerialCommand(portPath: portPath, command: command, expectedPrefix: "ECHOBEAN_PROV_ACK", timeoutSec: 3.0)
        }.value

        if let reply, let jsonStart = reply.firstIndex(of: "{"),
           let data = String(reply[jsonStart...]).data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let ok = (dict["ok"] as? Bool) ?? false
            if ok {
                UserDefaults.standard.set(cleanSSID, forKey: Self.lastProvisionedSSIDKey)
                currentWiFiSSID = cleanSSID
                probedSerialPaths.remove(portPath)
                let res = SerialProvisionResult(
                    ok: true,
                    message: "配对已写入设备并自动重启！现在可以拔掉数据线，回家连接同一 Wi-Fi 即可自动发现这台 Mac 并同步到 Obsidian。",
                    hostMode: cleanHost
                )
                lastProvisionResult = res
                return res
            } else {
                let err = (dict["error"] as? String) ?? "设备拒绝写入配置"
                let res = SerialProvisionResult(ok: false, message: "写入失败：\(err)", hostMode: cleanHost)
                lastProvisionResult = res
                return res
            }
        }

        let res = SerialProvisionResult(
            ok: false,
            message: "已通过串口发送配网指令，但未收到新版固件回执。请确认设备已烧录最新 Echooooo 固件且未被串口监视器占用。",
            hostMode: cleanHost
        )
        lastProvisionResult = res
        return res
    }

    nonisolated private static func sendSerialCommand(
        portPath: String,
        command: String,
        expectedPrefix: String,
        timeoutSec: Double
    ) -> String? {
        let fd = Darwin.open(portPath, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var options = termios()
        if tcgetattr(fd, &options) == 0 {
            cfmakeraw(&options)
            cfsetispeed(&options, speed_t(B115200))
            cfsetospeed(&options, speed_t(B115200))
            options.c_cflag |= tcflag_t(CLOCAL | CREAD)
            options.c_cflag &= ~tcflag_t(PARENB | CSTOPB)
            options.c_cflag &= ~tcflag_t(CSIZE)
            options.c_cflag |= tcflag_t(CS8)
            _ = tcsetattr(fd, TCSANOW, &options)
        }

        // Allow USB-CDC interface to settle briefly and flush stale boot logs
        usleep(60_000)
        tcflush(fd, TCIFLUSH)

        // Prepend newline to clear any partial line buffered on ESP32 side
        let bytes = Array(("\n" + command).utf8)
        var written = 0
        while written < bytes.count {
            let n = bytes.withUnsafeBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: written), bytes.count - written)
            }
            if n > 0 {
                written += n
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                usleep(10_000)
            } else {
                return nil
            }
        }
        tcdrain(fd)

        let deadline = Date().addingTimeInterval(timeoutSec)
        var buffer = ""
        var readBuf = [UInt8](repeating: 0, count: 512)

        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remainingMs = max(20, Int32(deadline.timeIntervalSinceNow * 1000))
            let pollRet = Darwin.poll(&pfd, 1, min(remainingMs, 150))
            if pollRet > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let count = Darwin.read(fd, &readBuf, readBuf.count)
                if count > 0, let chunk = String(bytes: readBuf[0..<count], encoding: .utf8) {
                    buffer += chunk
                    let lines = buffer.components(separatedBy: CharacterSet.newlines)
                    for line in lines {
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.contains(expectedPrefix) {
                            return trimmed
                        }
                    }
                    if buffer.count > 4096 {
                        buffer = String(buffer.suffix(1024))
                    }
                }
            }
        }

        return nil
    }
}
