import AppKit
import AVFoundation
import Foundation

struct AudioInputDevice: Identifiable, Hashable {
    let id: String
    let name: String
    let isDefault: Bool
}

enum MacRecorderError: LocalizedError {
    case permissionDenied
    case noMicrophoneAvailable
    case alreadyRecording
    case notRecording
    case failedToStart(String)
    case emptyRecording

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得麦克风访问权限。请在「系统设置 → 隐私与安全性 → 麦克风」中允许 Echooooo 使用麦克风。"
        case .noMicrophoneAvailable:
            return "未检测到可用的麦克风输入设备，请检查麦克风连接后重试。"
        case .alreadyRecording:
            return "当前正在录音中"
        case .notRecording:
            return "当前未在录音"
        case .failedToStart(let detail):
            return detail.isEmpty ? "无法启动本地录音，请检查麦克风设备设置" : detail
        case .emptyRecording:
            return "录音时长过短或未录到有效音频"
        }
    }
}

@MainActor
final class MacAudioRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate, AVCaptureFileOutputRecordingDelegate {
    static let systemDefaultID = "system_default"

    /// Persistent local folder for Mac mic recordings awaiting upload (`~/Library/Application Support/Echooooo/PendingUploads`).
    static var pendingUploadsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = base
            .appendingPathComponent("Echooooo", isDirectory: true)
            .appendingPathComponent("PendingUploads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func listPendingUploadFiles(excluding activeURL: URL? = nil) -> [URL] {
        let dir = pendingUploadsDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let allowed = Set(["m4a", "wav", "mp3", "aac", "ogg", "opus"])
        return urls
            .filter { url in
                if let activeURL, url.standardizedFileURL == activeURL.standardizedFileURL {
                    return false
                }
                guard allowed.contains(url.pathExtension.lowercased()) else { return false }
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return size > 256
            }
            .sorted { lhs, rhs in
                let lDate = (try? lhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return lDate < rDate
            }
    }

    var currentActiveRecordingURL: URL? {
        activeRecordingURL
    }

    @Published private(set) var availableDevices: [AudioInputDevice] = []
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var currentLevel: Float = 0
    @Published private(set) var permissionDenied: Bool = false

    private var audioRecorder: AVAudioRecorder?
    private var captureSession: AVCaptureSession?
    private var captureAudioOutput: AVCaptureAudioFileOutput?
    private var activeRecordingURL: URL?
    private var recordingStartDate: Date?
    private var timerTask: Task<Void, Never>?
    private var finishContinuation: CheckedContinuation<URL, Error>?
    private var finishTimeoutTask: Task<Void, Never>?
    private var deviceObservers: [NSObjectProtocol] = []

    override init() {
        super.init()
        refreshInputDevices()
        installDeviceChangeObservers()
    }

    deinit {
        for token in deviceObservers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func refreshInputDevices() {
        let defaultID = AVCaptureDevice.default(for: .audio)?.uniqueID
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        var seen = Set<String>()
        var mapped: [AudioInputDevice] = []
        for dev in discovery.devices {
            guard !dev.uniqueID.isEmpty, !seen.contains(dev.uniqueID) else { continue }
            seen.insert(dev.uniqueID)
            mapped.append(
                AudioInputDevice(
                    id: dev.uniqueID,
                    name: dev.localizedName,
                    isDefault: dev.uniqueID == defaultID
                )
            )
        }
        mapped.sort { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        availableDevices = mapped
    }

    func ensurePermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            permissionDenied = false
            return true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            permissionDenied = !granted
            if granted {
                refreshInputDevices()
            }
            return granted
        case .denied, .restricted:
            permissionDenied = true
            return false
        @unknown default:
            permissionDenied = true
            return false
        }
    }

    func openMicrophonePrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func startRecording(preferredDeviceID: String) async throws {
        guard !isRecording else { throw MacRecorderError.alreadyRecording }

        let permitted = await ensurePermission()
        guard permitted else {
            throw MacRecorderError.permissionDenied
        }

        refreshInputDevices()
        let defaultDevice = AVCaptureDevice.default(for: .audio)
        guard !availableDevices.isEmpty || defaultDevice != nil else {
            throw MacRecorderError.noMicrophoneAvailable
        }

        let cleanPreferred = preferredDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let useSystemDefault = cleanPreferred.isEmpty
            || cleanPreferred == Self.systemDefaultID
            || cleanPreferred == defaultDevice?.uniqueID

        let timestamp = Int(Date().timeIntervalSince1970)
        let outputURL = Self.pendingUploadsDirectory
            .appendingPathComponent("echobean_mic_\(timestamp)_\(UUID().uuidString.prefix(8)).m4a")
        try? FileManager.default.removeItem(at: outputURL)

        let actualOutputURL: URL
        if !useSystemDefault, let targetDevice = findCaptureDevice(uniqueID: cleanPreferred) {
            actualOutputURL = try startCaptureSessionRecording(device: targetDevice, to: outputURL)
        } else {
            try startAVAudioRecorder(to: outputURL)
            actualOutputURL = outputURL
        }

        activeRecordingURL = actualOutputURL
        recordingStartDate = Date()
        elapsedSeconds = 0
        currentLevel = 0
        isRecording = true
        startElapsedTimer()
    }

    func stopRecording() async throws -> URL {
        guard isRecording else { throw MacRecorderError.notRecording }

        stopElapsedTimer()
        let recordedDuration = elapsedSeconds

        if let recorder = audioRecorder {
            recorder.stop()
            audioRecorder = nil
            isRecording = false
            elapsedSeconds = 0
            currentLevel = 0
            recordingStartDate = nil

            guard let url = activeRecordingURL else {
                throw MacRecorderError.emptyRecording
            }
            activeRecordingURL = nil
            try validateRecordedFile(at: url, duration: recordedDuration)
            return url
        }

        if let output = captureAudioOutput {
            let expectedURL = activeRecordingURL
            let finalURL: URL
            if output.isRecording {
                finalURL = try await withCheckedThrowingContinuation { continuation in
                    self.finishContinuation = continuation
                    self.finishTimeoutTask?.cancel()
                    self.finishTimeoutTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        guard let self, let cont = self.finishContinuation else { return }
                        self.finishContinuation = nil
                        if let expectedURL,
                           let size = (try? FileManager.default.attributesOfItem(atPath: expectedURL.path)[.size] as? NSNumber)?.int64Value,
                           size > 256 {
                            cont.resume(returning: expectedURL)
                        } else {
                            cont.resume(throwing: MacRecorderError.emptyRecording)
                        }
                    }
                    output.stopRecording()
                }
            } else if let expectedURL {
                finalURL = expectedURL
            } else {
                teardownCaptureSession()
                isRecording = false
                elapsedSeconds = 0
                currentLevel = 0
                recordingStartDate = nil
                activeRecordingURL = nil
                throw MacRecorderError.emptyRecording
            }
            finishTimeoutTask?.cancel()
            finishTimeoutTask = nil
            teardownCaptureSession()
            isRecording = false
            elapsedSeconds = 0
            currentLevel = 0
            recordingStartDate = nil
            activeRecordingURL = nil
            try validateRecordedFile(at: finalURL, duration: recordedDuration)
            return finalURL
        }

        isRecording = false
        elapsedSeconds = 0
        currentLevel = 0
        recordingStartDate = nil
        activeRecordingURL = nil
        throw MacRecorderError.notRecording
    }

    func cancelRecording() {
        stopElapsedTimer()
        finishTimeoutTask?.cancel()
        finishTimeoutTask = nil
        if let recorder = audioRecorder {
            recorder.stop()
            audioRecorder = nil
        }
        if let output = captureAudioOutput, output.isRecording {
            output.stopRecording()
        }
        teardownCaptureSession()
        if let url = activeRecordingURL {
            try? FileManager.default.removeItem(at: url)
        }
        activeRecordingURL = nil
        recordingStartDate = nil
        elapsedSeconds = 0
        currentLevel = 0
        isRecording = false
        if let cont = finishContinuation {
            finishContinuation = nil
            cont.resume(throwing: CancellationError())
        }
    }

    // MARK: - Private Recorder Engines

    private func startAVAudioRecorder(to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            AVEncoderBitRateKey: 32000,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.delegate = self
        recorder.isMeteringEnabled = true
        guard recorder.prepareToRecord(), recorder.record() else {
            throw MacRecorderError.failedToStart("无法打开系统默认麦克风进行录音")
        }
        audioRecorder = recorder
    }

    private func startCaptureSessionRecording(device: AVCaptureDevice, to url: URL) throws -> URL {
        let session = AVCaptureSession()
        session.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw MacRecorderError.failedToStart("无法连接所选麦克风「\(device.localizedName)」")
        }
        session.addInput(input)

        let output = AVCaptureAudioFileOutput()
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw MacRecorderError.failedToStart("音频录制输出初始化失败")
        }
        session.addOutput(output)
        session.commitConfiguration()

        let supportedTypes = AVCaptureAudioFileOutput.availableOutputFileTypes()
        let fileType: AVFileType = supportedTypes.contains(.m4a) ? .m4a : (supportedTypes.first ?? .m4a)
        let targetURL = fileType == .m4a ? url : url.deletingPathExtension().appendingPathExtension("wav")
        if fileType == .m4a {
            output.audioSettings = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 16000.0,
                AVNumberOfChannelsKey: 1,
            ]
        }

        session.startRunning()
        output.startRecording(to: targetURL, outputFileType: fileType, recordingDelegate: self)

        captureSession = session
        captureAudioOutput = output
        return targetURL
    }

    private func teardownCaptureSession() {
        captureSession?.stopRunning()
        captureSession = nil
        captureAudioOutput = nil
    }

    private func findCaptureDevice(uniqueID: String) -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        return discovery.devices.first { $0.uniqueID == uniqueID }
    }

    private func validateRecordedFile(at url: URL, duration: TimeInterval) throws {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        if size <= 128 || duration < 0.25 {
            try? FileManager.default.removeItem(at: url)
            throw MacRecorderError.emptyRecording
        }
    }

    private func startElapsedTimer() {
        stopElapsedTimer()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 90_000_000)
                guard let self, !Task.isCancelled, self.isRecording else { break }
                if let start = self.recordingStartDate {
                    self.elapsedSeconds = max(0, Date().timeIntervalSince(start))
                }
                self.sampleInputLevel()
            }
        }
    }

    private func sampleInputLevel() {
        if let recorder = audioRecorder, recorder.isRecording {
            recorder.updateMeters()
            let normalized = Self.normalizeDecibels(recorder.averagePower(forChannel: 0))
            currentLevel = currentLevel * 0.4 + normalized * 0.6
            return
        }
        if let connection = captureAudioOutput?.connection(with: .audio),
           let channel = connection.audioChannels.first {
            let normalized = Self.normalizeDecibels(channel.averagePowerLevel)
            currentLevel = currentLevel * 0.4 + normalized * 0.6
            return
        }
        currentLevel = 0
    }

    private static func normalizeDecibels(_ dB: Float) -> Float {
        guard dB.isFinite else { return 0 }
        let clamped = max(-55.0, min(0.0, dB))
        let linear = (clamped + 55.0) / 55.0
        return pow(linear, 1.35)
    }

    private func stopElapsedTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    private func installDeviceChangeObservers() {
        let connected = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.AVCaptureDeviceWasConnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshInputDevices()
            }
        }
        let disconnected = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.AVCaptureDeviceWasDisconnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshInputDevices()
            }
        }
        deviceObservers = [connected, disconnected]
    }

    // MARK: - Delegates

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        // Synchronous stop() path handles file validation cleanly.
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.stopElapsedTimer()
            recorder.stop()
            self.audioRecorder = nil
            // Preserve valid captured audio in PendingUploads instead of deleting it on encode error.
            if let url = self.activeRecordingURL {
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                if size <= 256 {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            self.activeRecordingURL = nil
            self.recordingStartDate = nil
            self.elapsedSeconds = 0
            self.currentLevel = 0
            self.isRecording = false
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.finishTimeoutTask?.cancel()
            self.finishTimeoutTask = nil
            guard let cont = self.finishContinuation else { return }
            self.finishContinuation = nil
            if let error {
                // AVFoundation occasionally passes recording-stopped info in error even when file is valid
                let attrs = try? FileManager.default.attributesOfItem(atPath: outputFileURL.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                if size > 256 {
                    cont.resume(returning: outputFileURL)
                } else {
                    cont.resume(throwing: error)
                }
            } else {
                cont.resume(returning: outputFileURL)
            }
        }
    }
}
