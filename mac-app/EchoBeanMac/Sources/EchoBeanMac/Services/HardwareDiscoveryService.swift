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
    let offlinePending: Int?

    enum CodingKeys: String, CodingKey {
        case ok, board, firmware, mdns
        case deviceId = "device_id"
        case hasWifi = "has_wifi"
        case offlinePending = "offline_pending"
    }

    func withOfflinePending(_ count: Int) -> SerialDeviceInfo {
        SerialDeviceInfo(
            ok: ok,
            board: board,
            deviceId: deviceId,
            firmware: firmware,
            mdns: mdns,
            hasWifi: hasWifi,
            offlinePending: max(0, count)
        )
    }
}

struct SerialOfflineSlotData: Sendable {
    let seq: Int
    let sampleRate: Int
    let crc32Hex: String
    let isHighlight: Bool
    let adpcmData: Data
}

enum SerialOfflinePullOutcome: Sendable {
    case slot(SerialOfflineSlotData)
    case empty
    case busy(String)
    case failed(String)
}

struct DetectedSerialHardware: Identifiable, Equatable {
    var id: String { devicePath }
    let devicePath: String
    let portName: String
    let displayName: String
    let chipHint: String
    var probedInfo: SerialDeviceInfo?

    /// Preserves hardware-reported unique `device_id` (`ECHOBEAN_INFO_ACK`),
    /// falling back to a deterministic port-derived ID rather than collapsing all boards.
    var resolvedDeviceId: String {
        if let probed = probedInfo?.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !probed.isEmpty {
            return probed
        }
        let cleaned = portName
            .lowercased()
            .replacingOccurrences(of: "cu.", with: "")
            .replacingOccurrences(of: "usbmodem", with: "")
            .replacingOccurrences(of: "wchusbserial", with: "")
            .replacingOccurrences(of: "slab_usbtouart", with: "")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return cleaned.isEmpty ? "esp32-serial" : "esp32-\(cleaned)"
    }
}

enum WiFiSSIDDetectionSource: String, Equatable {
    case live
    case saved
    case unavailable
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
    let deviceId: String?

    init(ok: Bool, message: String, hostMode: String, deviceId: String? = nil) {
        self.ok = ok
        self.message = message
        self.hostMode = hostMode
        self.deviceId = deviceId
    }
}

@MainActor
final class HardwareDiscoveryService: ObservableObject {
    @Published var detectedUSBVolumes: [DetectedUSBRecorderVolume] = []
    @Published var detectedSerialDevices: [DetectedSerialHardware] = []
    @Published var suggestedExportFolders: [SuggestedExportFolder] = []
    @Published var currentWiFiSSID: String = ""
    @Published var knownWiFiSSIDs: [String] = []
    @Published var wifiSSIDSource: WiFiSSIDDetectionSource = .unavailable
    @Published var isCurrentWiFi5GHz: Bool = false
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
    private var syncingSerialPaths: Set<String> = []
    private var lastSerialProbeAt: [String: Date] = [:]
    private var dismissedAutoPromptPaths: Set<String> = []
    var onSerialOfflinePending: ((DetectedSerialHardware) -> Void)?

    private static let lastProvisionedSSIDKey = "echobean.lastProvisionedSSID"

    deinit {
        serialPollTask?.cancel()
        let nc = NSWorkspace.shared.notificationCenter
        if let obs = mountObserver {
            nc.removeObserver(obs)
        }
        if let obs = unmountObserver {
            nc.removeObserver(obs)
        }
    }

    nonisolated private static let supportedAudioExtensions: Set<String> = [
        "m4a", "qta", "mp3", "wav", "opus", "ogg", "aac", "flac"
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
        let iface = CWWiFiClient.shared().interface()
        let cwInterfaceName = iface?.interfaceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cwSSID = Self.sanitizeSSID(iface?.ssid())
        let cwIs5GHz = iface?.wlanChannel()?.channelBand == .band5GHz
        let savedSSID = Self.sanitizeSSID(UserDefaults.standard.string(forKey: Self.lastProvisionedSSIDKey))

        if !cwSSID.isEmpty {
            currentWiFiSSID = cwSSID
            wifiSSIDSource = .live
            isCurrentWiFi5GHz = cwIs5GHz || Self.looksLike5GHzSSID(cwSSID)
        } else if !savedSSID.isEmpty {
            if currentWiFiSSID.isEmpty {
                currentWiFiSSID = savedSSID
            }
            if wifiSSIDSource == .unavailable {
                wifiSSIDSource = .saved
            }
            isCurrentWiFi5GHz = cwIs5GHz || Self.looksLike5GHzSSID(currentWiFiSSID)
        } else {
            isCurrentWiFi5GHz = cwIs5GHz
        }

        Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) { () -> (live: String, preferred: [String]) in
                let wifiIface = cwInterfaceName.isEmpty ? Self.detectWiFiInterfaceName() : cwInterfaceName
                var detectedLive = cwSSID
                if detectedLive.isEmpty {
                    detectedLive = Self.readCurrentSSIDViaIpconfig(interface: wifiIface)
                }
                if detectedLive.isEmpty {
                    detectedLive = Self.readCurrentSSIDViaNetworksetup(interface: wifiIface)
                }
                let preferred = Self.readPreferredWiFiSSIDs(interface: wifiIface)
                return (detectedLive, preferred)
            }.value
            guard let self else { return }

            let liveSSID = snapshot.live
            // Put 2.4GHz-friendly candidates before likely-5GHz SSIDs in dropdown options
            let preferred24G = snapshot.preferred.filter { !Self.looksLike5GHzSSID($0) }
            let preferred5G = snapshot.preferred.filter { Self.looksLike5GHzSSID($0) }

            var ordered: [String] = []
            var seen: Set<String> = []
            for candidate in ([liveSSID, savedSSID] + preferred24G + preferred5G) {
                let clean = Self.sanitizeSSID(candidate)
                if !clean.isEmpty && seen.insert(clean).inserted {
                    ordered.append(clean)
                }
            }
            self.knownWiFiSSIDs = ordered

            if !liveSSID.isEmpty {
                self.currentWiFiSSID = liveSSID
                self.wifiSSIDSource = .live
                self.isCurrentWiFi5GHz = cwIs5GHz || Self.looksLike5GHzSSID(liveSSID)
            } else if !savedSSID.isEmpty {
                if self.currentWiFiSSID.isEmpty {
                    self.currentWiFiSSID = savedSSID
                }
                self.wifiSSIDSource = .saved
                self.isCurrentWiFi5GHz = cwIs5GHz || Self.looksLike5GHzSSID(self.currentWiFiSSID)
            } else {
                // Do not silently auto-fill a random historical SSID when macOS hides live Wi-Fi;
                // keep the field explicit so the user picks the intended 2.4GHz SSID or types it.
                if self.wifiSSIDSource != .live {
                    self.wifiSSIDSource = .unavailable
                }
                self.isCurrentWiFi5GHz = cwIs5GHz
            }
        }
    }

    nonisolated private static func sanitizeSSID(_ raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        if lower == "<redacted>" || lower == "redacted" || lower == "(null)" {
            return ""
        }
        return trimmed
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

    nonisolated private static func runQuickCommand(executable: String, arguments: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return "" }
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }

    nonisolated private static func detectWiFiInterfaceName() -> String {
        let output = runQuickCommand(executable: "/usr/sbin/networksetup", arguments: ["-listallhardwareports"])
        var expectingDevice = false
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("Hardware Port:") {
                let portTitle = line.dropFirst("Hardware Port:".count).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                expectingDevice = portTitle.contains("wi-fi") || portTitle.contains("airport")
            } else if expectingDevice && line.hasPrefix("Device:") {
                let dev = line.dropFirst("Device:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !dev.isEmpty {
                    return dev
                }
                expectingDevice = false
            }
        }
        return "en0"
    }

    nonisolated private static func readCurrentSSIDViaIpconfig(interface: String) -> String {
        let output = runQuickCommand(executable: "/usr/sbin/ipconfig", arguments: ["getsummary", interface])
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("SSID") && line.contains(":") {
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2 {
                    let candidate = sanitizeSSID(String(parts[1]))
                    if !candidate.isEmpty {
                        return candidate
                    }
                }
            }
        }
        return ""
    }

    nonisolated private static func readCurrentSSIDViaNetworksetup(interface: String) -> String {
        let output = runQuickCommand(executable: "/usr/sbin/networksetup", arguments: ["-getairportnetwork", interface])
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let range = line.range(of: "Current Wi-Fi Network:") ?? line.range(of: "Current AirPort Network:") {
                return sanitizeSSID(String(line[range.upperBound...]))
            }
        }
        return ""
    }

    nonisolated private static func readPreferredWiFiSSIDs(interface: String) -> [String] {
        let output = runQuickCommand(executable: "/usr/sbin/networksetup", arguments: ["-listpreferredwirelessnetworks", interface])
        guard !output.isEmpty else { return [] }
        var ssids: [String] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = sanitizeSSID(rawLine)
            if line.isEmpty || line.hasPrefix("Preferred networks") {
                continue
            }
            ssids.append(line)
            if ssids.count >= 16 { break }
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
        let existingByPath = Dictionary(uniqueKeysWithValues: detectedSerialDevices.map { ($0.devicePath, $0) })
        Task { [weak self] in
            let scanned = await Task.detached(priority: .utility) { () -> [DetectedSerialHardware] in
                let fm = FileManager.default
                guard let entries = try? fm.contentsOfDirectory(atPath: "/dev") else { return [] }
                var found: [DetectedSerialHardware] = []
                for name in entries.sorted() {
                    guard name.hasPrefix("cu.") else { continue }
                    let lower = name.lowercased()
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
                return found
            }.value

            guard let self else { return }
            self.applyScannedSerialPorts(scanned)
        }
    }

    private func applyScannedSerialPorts(_ found: [DetectedSerialHardware]) {
        if found != detectedSerialDevices {
            detectedSerialDevices = found
        }

        let activePaths = Set(found.map(\.devicePath))
        probedSerialPaths = probedSerialPaths.intersection(activePaths)
        syncingSerialPaths = syncingSerialPaths.intersection(activePaths)
        lastSerialProbeAt = lastSerialProbeAt.filter { activePaths.contains($0.key) }
        dismissedAutoPromptPaths = dismissedAutoPromptPaths.intersection(activePaths)
        if let prompting = autoPromptDevice, !activePaths.contains(prompting.devicePath) {
            autoPromptDevice = nil
        }

        // Probe newly connected USB serial devices immediately.
        // Avoid periodically reopening already-probed CH340/CP210x external UART bridges, which toggle DTR/RTS and reset ESP32 boards!
        let now = Date()
        for dev in found where !probingSerialPaths.contains(dev.devicePath) && !syncingSerialPaths.contains(dev.devicePath) && !isProvisioningSerial {
            let needsInitialProbe = !probedSerialPaths.contains(dev.devicePath)
            let isExternalUARTBridge = Self.isExternalUARTBridgePath(dev.devicePath)
            let hasPendingOffline = (dev.probedInfo?.offlinePending ?? 0) > 0
            let needsPeriodicReprobe = !isExternalUARTBridge
                && hasPendingOffline
                && (lastSerialProbeAt[dev.devicePath].map { now.timeIntervalSince($0) >= 60.0 } ?? false)
            guard needsInitialProbe || needsPeriodicReprobe else { continue }

            probingSerialPaths.insert(dev.devicePath)
            let portPath = dev.devicePath
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.probingSerialPaths.remove(portPath)
                    self.probedSerialPaths.insert(portPath)
                    self.lastSerialProbeAt[portPath] = Date()
                }
                if let info = await self.probeSerialDevice(portPath: portPath), info.ok,
                   let updated = self.detectedSerialDevices.first(where: { $0.devicePath == portPath }) {
                    if info.hasWifi == false,
                       !self.dismissedAutoPromptPaths.contains(portPath),
                       self.autoPromptDevice == nil {
                        self.autoPromptDevice = updated
                    }
                    if (info.offlinePending ?? 0) > 0 {
                        self.onSerialOfflinePending?(updated)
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
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) { () -> [SuggestedExportFolder] in
                let fm = FileManager.default
                let home = fm.homeDirectoryForCurrentUser.path
                let candidates: [(String, String)] = [
                    ("Echooooo iCloud 收件箱（手机/手表快捷指令直传）", "\(home)/Library/Mobile Documents/com~apple~CloudDocs/Echooooo Inbox"),
                    ("Plaud 导出目录（文稿）", "\(home)/Documents/Plaud"),
                    ("Plaud 导出目录（下载）", "\(home)/Downloads/Plaud"),
                    ("iCloud 录音目录", "\(home)/Library/Mobile Documents/com~apple~CloudDocs/Plaud"),
                    ("录音文件夹（文稿）", "\(home)/Documents/Recordings"),
                    ("语音备忘录", "\(home)/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings")
                ]

                var results: [SuggestedExportFolder] = []
                for (label, path) in candidates {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                        results.append(SuggestedExportFolder(label: label, path: path))
                    }
                }
                return results
            }.value
            guard let self else { return }
            self.suggestedExportFolders = found
        }
    }

    // MARK: - USB Serial Provisioning (115200 8N1)

    func probeSerialDevice(portPath: String) async -> SerialDeviceInfo? {
        let responseLine: String? = await Task.detached(priority: .userInitiated) { () -> String? in
            if let first = Self.sendSerialCommand(
                portPath: portPath,
                command: "ECHOBEAN_INFO\n",
                expectedPrefix: "ECHOBEAN_INFO_ACK",
                timeoutSec: 1.4
            ) {
                return first
            }
            // Retry once in case USB-UART bridge triggered boot splash on first attach
            usleep(220_000)
            return Self.sendSerialCommand(
                portPath: portPath,
                command: "ECHOBEAN_INFO\n",
                expectedPrefix: "ECHOBEAN_INFO_ACK",
                timeoutSec: 1.6
            )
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
        deviceName: String = "",
        deviceId: String? = nil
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
        if let cleanDeviceId = deviceId?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanDeviceId.isEmpty {
            payload["device_id"] = cleanDeviceId
        }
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
            let ackDeviceId = (dict["device_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if ok {
                UserDefaults.standard.set(cleanSSID, forKey: Self.lastProvisionedSSIDKey)
                currentWiFiSSID = cleanSSID
                wifiSSIDSource = .live
                probedSerialPaths.remove(portPath)
                let res = SerialProvisionResult(
                    ok: true,
                    message: "配对已写入设备并自动重启！现在可以拔掉数据线，回家连接同一 Wi-Fi 即可自动发现这台 Mac 并同步到 Obsidian。",
                    hostMode: cleanHost,
                    deviceId: (ackDeviceId?.isEmpty == false) ? ackDeviceId : deviceId
                )
                lastProvisionResult = res
                return res
            } else {
                let err = (dict["error"] as? String) ?? "设备拒绝写入配置"
                let res = SerialProvisionResult(ok: false, message: "写入失败：\(err)", hostMode: cleanHost, deviceId: ackDeviceId)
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

    // MARK: - USB Serial Direct Offline Slot Sync

    func beginSerialOfflineSync(portPath: String) -> Bool {
        guard !syncingSerialPaths.contains(portPath), !isProvisioningSerial else {
            return false
        }
        syncingSerialPaths.insert(portPath)
        return true
    }

    func endSerialOfflineSync(portPath: String, remainingPending: Int?) {
        syncingSerialPaths.remove(portPath)
        lastSerialProbeAt[portPath] = Date()
        if let remainingPending {
            updateDetectedSerialPendingCount(portPath: portPath, pending: remainingPending)
        }
    }

    func updateDetectedSerialPendingCount(portPath: String, pending: Int) {
        guard let idx = detectedSerialDevices.firstIndex(where: { $0.devicePath == portPath }),
              let info = detectedSerialDevices[idx].probedInfo else { return }
        let dev = detectedSerialDevices[idx]
        detectedSerialDevices[idx] = DetectedSerialHardware(
            devicePath: dev.devicePath,
            portName: dev.portName,
            displayName: dev.displayName,
            chipHint: dev.chipHint,
            probedInfo: info.withOfflinePending(pending)
        )
    }

    func pullNextOfflineSlot(portPath: String) async -> SerialOfflinePullOutcome {
        await Task.detached(priority: .userInitiated) {
            guard let fd = Self.openSerialPort(portPath: portPath) else {
                return .failed("无法打开 USB 串口 \(portPath)")
            }
            defer { Darwin.close(fd) }

            var readBuffer = ""
            guard let peekLine = Self.sendCommandOnOpenFD(
                fd: fd,
                command: "ECHOBEAN_OFFLINE_PEEK\n",
                expectedPrefix: "ECHOBEAN_OFFLINE_PEEK_ACK",
                timeoutSec: 2.0,
                lineBuffer: &readBuffer
            ), let peekDict = Self.parseJSONSuffix(from: peekLine) else {
                return .empty
            }

            let ok = (peekDict["ok"] as? Bool) ?? false
            if !ok {
                let err = (peekDict["error"] as? String) ?? "unknown"
                if err == "recording_active" {
                    return .busy("recording_active")
                }
                return .failed(err)
            }
            if (peekDict["empty"] as? Bool) == true {
                return .empty
            }

            guard let seq = peekDict["seq"] as? Int,
                  let dataLen = peekDict["data_len"] as? Int,
                  seq > 0,
                  dataLen > 0 else {
                return .empty
            }

            let sampleRate = (peekDict["sample_rate"] as? Int) ?? 16_000
            let expectedCRC = ((peekDict["crc32"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isHighlight = (peekDict["hl"] as? Bool) ?? false

            var payload = Data(capacity: dataLen)
            var offset = 0
            while offset < dataLen {
                let reqLen = min(768, dataLen - offset)
                let cmd = "ECHOBEAN_OFFLINE_READ \(seq) \(offset) \(reqLen)\n"
                guard let readLine = Self.sendCommandOnOpenFD(
                    fd: fd,
                    command: cmd,
                    expectedPrefix: "ECHOBEAN_OFFLINE_READ_ACK",
                    timeoutSec: 2.5,
                    lineBuffer: &readBuffer
                ), let readDict = Self.parseJSONSuffix(from: readLine) else {
                    return .failed("串口读取超时 (seq=\(seq), offset=\(offset))")
                }

                guard (readDict["ok"] as? Bool) == true else {
                    let err = (readDict["error"] as? String) ?? "read_error"
                    if err == "recording_active" { return .busy("recording_active") }
                    return .failed("串口读取失败: \(err)")
                }

                guard let b64 = readDict["data"] as? String,
                      let chunk = Data(base64Encoded: b64) else {
                    return .failed("串口 Base64 解码失败")
                }
                let reportedLen = (readDict["len"] as? Int) ?? chunk.count
                guard !chunk.isEmpty, chunk.count == reportedLen else {
                    return .failed("串口块长度不一致")
                }
                payload.append(chunk)
                offset += chunk.count
            }

            guard payload.count == dataLen else {
                return .failed("接收字节数不完整 (\(payload.count)/\(dataLen))")
            }
            if !expectedCRC.isEmpty {
                let actualCRC = String(format: "%08x", Self.ieeeCRC32(payload))
                if actualCRC != expectedCRC {
                    return .failed("CRC32 校验失败 (expected \(expectedCRC), got \(actualCRC))")
                }
            }

            return .slot(SerialOfflineSlotData(
                seq: seq,
                sampleRate: sampleRate,
                crc32Hex: expectedCRC,
                isHighlight: isHighlight,
                adpcmData: payload
            ))
        }.value
    }

    func popOfflineSlot(portPath: String, seq: Int) async -> (ok: Bool, remainingPending: Int?) {
        await Task.detached(priority: .userInitiated) {
            guard let line = Self.sendSerialCommand(
                portPath: portPath,
                command: "ECHOBEAN_OFFLINE_POP \(seq)\n",
                expectedPrefix: "ECHOBEAN_OFFLINE_POP_ACK",
                timeoutSec: 2.5
            ), let dict = Self.parseJSONSuffix(from: line) else {
                return (false, nil)
            }
            let ok = (dict["ok"] as? Bool) ?? false
            let pending = dict["pending"] as? Int
            return (ok, pending)
        }.value
    }

    nonisolated private static func isExternalUARTBridgePath(_ portPath: String) -> Bool {
        let lower = portPath.lowercased()
        return lower.contains("wchusbserial")
            || lower.contains("slab_usbtouart")
            || lower.contains("cp210")
            || lower.contains("usbserial")
    }

    nonisolated private static func parseJSONSuffix(from line: String) -> [String: Any]? {
        guard let jsonStart = line.firstIndex(of: "{"),
              let data = String(line[jsonStart...]).data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return dict
    }

    nonisolated private static func ieeeCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -Int32(crc & 1))
                crc = (crc >> 1) ^ (0xEDB88320 & mask)
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    nonisolated private static func openSerialPort(portPath: String) -> Int32? {
        let fd = Darwin.open(portPath, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return nil }

        var options = termios()
        if tcgetattr(fd, &options) == 0 {
            cfmakeraw(&options)
            cfsetispeed(&options, speed_t(B115200))
            cfsetospeed(&options, speed_t(B115200))
            options.c_cflag |= tcflag_t(CLOCAL | CREAD)
            // Prevent HUPCL from dropping DTR and resetting CH340/CP210x ESP32 boards on close
            options.c_cflag &= ~tcflag_t(PARENB | CSTOPB | HUPCL)
            options.c_cflag &= ~tcflag_t(CSIZE)
            options.c_cflag |= tcflag_t(CS8)
            _ = tcsetattr(fd, TCSANOW, &options)
        }

        let isExternalUARTBridge = Self.isExternalUARTBridgePath(portPath)

        if isExternalUARTBridge {
            // Release DTR/RTS so ESP32 auto-reset transistor logic does not hold EN low
            var modemBits: Int32 = TIOCM_DTR | TIOCM_RTS
            _ = Darwin.ioctl(fd, UInt(TIOCMBIC), &modemBits)
            usleep(120_000)
        } else {
            // Allow native USB-CDC interface to settle briefly
            usleep(60_000)
        }
        tcflush(fd, TCIFLUSH)
        return fd
    }

    nonisolated private static func sendCommandOnOpenFD(
        fd: Int32,
        command: String,
        expectedPrefix: String,
        timeoutSec: Double,
        lineBuffer: inout String
    ) -> String? {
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
                usleep(5_000)
            } else {
                return nil
            }
        }
        tcdrain(fd)

        let deadline = Date().addingTimeInterval(timeoutSec)
        var readBuf = [UInt8](repeating: 0, count: 2048)

        while Date() < deadline {
            while let nlRange = lineBuffer.rangeOfCharacter(from: .newlines) {
                let complete = String(lineBuffer[..<nlRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                lineBuffer.removeSubrange(lineBuffer.startIndex..<nlRange.upperBound)
                if complete.contains(expectedPrefix) {
                    return complete
                }
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remainingMs = max(10, Int32(deadline.timeIntervalSinceNow * 1000))
            let pollRet = Darwin.poll(&pfd, 1, min(remainingMs, 100))
            if pollRet > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let count = Darwin.read(fd, &readBuf, readBuf.count)
                if count > 0, let chunk = String(bytes: readBuf[0..<count], encoding: .utf8) {
                    lineBuffer += chunk
                    if lineBuffer.count > 16_384 {
                        lineBuffer = String(lineBuffer.suffix(8192))
                    }
                }
            } else if pollRet < 0 && errno != EINTR {
                break
            }
        }
        return nil
    }

    nonisolated private static func sendSerialCommand(
        portPath: String,
        command: String,
        expectedPrefix: String,
        timeoutSec: Double
    ) -> String? {
        guard let fd = openSerialPort(portPath: portPath) else { return nil }
        defer { Darwin.close(fd) }
        var lineBuffer = ""
        return sendCommandOnOpenFD(
            fd: fd,
            command: command,
            expectedPrefix: expectedPrefix,
            timeoutSec: timeoutSec,
            lineBuffer: &lineBuffer
        )
    }
}
