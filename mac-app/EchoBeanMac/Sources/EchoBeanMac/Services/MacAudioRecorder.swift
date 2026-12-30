import AppKit
import AVFoundation
import EchoBeanCore
import Foundation
import UniformTypeIdentifiers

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

    /// The recorder writes its start time into the filename before opening the microphone.
    /// Reading it back also works after termination or an overnight offline retry.
    nonisolated static func recordingStartDate(from url: URL) -> Date? {
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "_")
        guard parts.count == 4, parts[0] == "echobean", parts[1] == "mic",
              let epoch = Int64(parts[2]), epoch > 0, epoch <= 253_402_300_799,
              parts[3].count == 8, parts[3].allSatisfy({ $0.isHexDigit }) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(epoch))
    }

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

    /// Persistent local folder for corrupted/exhausted uploads quarantined out of `PendingUploads`.
    static var quarantinedUploadsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Echooooo/QuarantinedUploads", isDirectory: true)
    }

    static func quarantinedRecordingCount(in directory: URL? = nil) -> Int {
        let items = try? FileManager.default.contentsOfDirectory(
            at: directory ?? quarantinedUploadsDirectory, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        return items?.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }.count ?? 0
    }

    @discardableResult
    static func quarantinePendingUploadFile(_ url: URL, in directory: URL? = nil) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return false }
        let destDir = directory ?? quarantinedUploadsDirectory
        let baseName = url.lastPathComponent.isEmpty ? "corrupted_\(UUID().uuidString.prefix(8)).m4a" : url.lastPathComponent
        var destURL = destDir.appendingPathComponent(baseName)
        if fm.fileExists(atPath: destURL.path) {
            let stem = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            let suffix = String(UUID().uuidString.prefix(6))
            destURL = destDir.appendingPathComponent("\(stem)_\(suffix).\(ext)")
        }
        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            try fm.moveItem(at: url, to: destURL)
            return true
        } catch {
            // The pending file may be the only remaining copy. Leave it for recovery.
            return false
        }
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
    @Published private(set) var sessionPhase: RecordingSessionPhase = .idle
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var currentLevel: Float = 0
    @Published private(set) var permissionDenied: Bool = false

    var isBusy: Bool {
        sessionPhase.isBusy
    }

    var canPause: Bool {
        sessionPhase.canPause
    }

    var canResume: Bool {
        sessionPhase.canResume
    }

    func activeMicrophoneDisplayName(preferredDeviceID: String) -> String {
        let clean = preferredDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty && clean != Self.systemDefaultID,
           let matched = availableDevices.first(where: { $0.id == clean }) {
            return matched.name
        }
        if let def = availableDevices.first(where: { $0.isDefault }) {
            return def.name
        }
        return availableDevices.first?.name ?? "系统默认麦克风"
    }

    var onUnexpectedRecordingStop: ((_ preservedURL: URL?, _ message: String) -> Void)?

    private var stateMachine = RecordingSessionStateMachine()
    private var audioRecorder: AVAudioRecorder?
    private var captureSession: AVCaptureSession?
    private var captureAudioOutput: AVCaptureAudioFileOutput?
    private var activeCaptureDeviceUniqueID: String?
    private var activeRecordingURL: URL?
    private var timerTask: Task<Void, Never>?
    private var finishContinuation: CheckedContinuation<URL, Error>?
    private var finishTimeoutTask: Task<Void, Never>?
    private var deviceObservers: [NSObjectProtocol] = []

    private func monotonicNow() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    private func syncPhaseFromStateMachine() {
        sessionPhase = stateMachine.phase
        isRecording = stateMachine.phase.isActiveSession
        isPaused = stateMachine.phase.isPaused
    }

    override init() {
        super.init()
        refreshInputDevices()
        installDeviceChangeObservers()
    }

    deinit {
        timerTask?.cancel()
        finishTimeoutTask?.cancel()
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
        let prep = stateMachine.transition(.beginPrepare(now: monotonicNow()))
        guard prep.accepted else {
            throw MacRecorderError.alreadyRecording
        }
        let sessionGeneration = prep.generation
        syncPhaseFromStateMachine()

        let permitted = await ensurePermission()
        guard stateMachine.isCurrentGeneration(sessionGeneration),
              stateMachine.phase == .preparing else {
            throw CancellationError()
        }
        guard permitted else {
            stateMachine.transition(.fail(message: MacRecorderError.permissionDenied.errorDescription ?? "权限未开启", now: monotonicNow()))
            syncPhaseFromStateMachine()
            throw MacRecorderError.permissionDenied
        }

        refreshInputDevices()
        let defaultDevice = AVCaptureDevice.default(for: .audio)
        guard !availableDevices.isEmpty || defaultDevice != nil else {
            stateMachine.transition(.fail(message: MacRecorderError.noMicrophoneAvailable.errorDescription ?? "无可用麦克风", now: monotonicNow()))
            syncPhaseFromStateMachine()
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
        let chosenDeviceID: String?
        do {
            if !useSystemDefault, let targetDevice = findCaptureDevice(uniqueID: cleanPreferred) {
                actualOutputURL = try startCaptureSessionRecording(device: targetDevice, to: outputURL)
                chosenDeviceID = targetDevice.uniqueID
            } else {
                try startAVAudioRecorder(to: outputURL)
                actualOutputURL = outputURL
                chosenDeviceID = defaultDevice?.uniqueID
            }
        } catch {
            audioRecorder?.stop()
            audioRecorder = nil
            teardownCaptureSession()
            activeCaptureDeviceUniqueID = nil
            try? FileManager.default.removeItem(at: outputURL)
            stateMachine.transition(.fail(message: error.localizedDescription, now: monotonicNow()))
            syncPhaseFromStateMachine()
            throw error
        }

        guard stateMachine.isCurrentGeneration(sessionGeneration) else {
            audioRecorder?.stop()
            audioRecorder = nil
            teardownCaptureSession()
            activeCaptureDeviceUniqueID = nil
            try? FileManager.default.removeItem(at: actualOutputURL)
            throw CancellationError()
        }

        let started = stateMachine.transition(.engineStarted(now: monotonicNow()))
        guard started.accepted else {
            audioRecorder?.stop()
            audioRecorder = nil
            teardownCaptureSession()
            activeCaptureDeviceUniqueID = nil
            try? FileManager.default.removeItem(at: actualOutputURL)
            syncPhaseFromStateMachine()
            throw MacRecorderError.failedToStart("录音状态机未能切换到录制阶段")
        }

        activeCaptureDeviceUniqueID = chosenDeviceID
        activeRecordingURL = actualOutputURL
        elapsedSeconds = 0
        currentLevel = 0
        syncPhaseFromStateMachine()
        startElapsedTimer(generation: sessionGeneration)
    }

    func pauseRecording() {
        let now = monotonicNow()
        let result = stateMachine.transition(.pause(reason: .user, now: now))
        guard result.accepted else { return }
        audioRecorder?.pause()
        if let output = captureAudioOutput, output.isRecording, !output.isRecordingPaused {
            output.pauseRecording()
        }
        elapsedSeconds = stateMachine.elapsedSeconds(at: now)
        currentLevel = 0
        syncPhaseFromStateMachine()
    }

    func resumeRecording() {
        let now = monotonicNow()
        let result = stateMachine.transition(.resume(now: now))
        guard result.accepted else { return }
        if let recorder = audioRecorder {
            _ = recorder.record()
        }
        if let output = captureAudioOutput, output.isRecording, output.isRecordingPaused {
            output.resumeRecording()
        }
        syncPhaseFromStateMachine()
    }

    func togglePause() {
        if isPaused {
            resumeRecording()
        } else if canPause {
            pauseRecording()
        }
    }

    func stopRecording() async throws -> URL {
        let now = monotonicNow()
        let recordedDuration = stateMachine.elapsedSeconds(at: now)
        let fin = stateMachine.transition(.beginFinalize(now: now))
        guard fin.accepted else {
            throw MacRecorderError.notRecording
        }
        let sessionGeneration = fin.generation
        stopElapsedTimer()
        syncPhaseFromStateMachine()

        defer {
            finishTimeoutTask?.cancel()
            finishTimeoutTask = nil
            if let cont = finishContinuation {
                finishContinuation = nil
                cont.resume(throwing: CancellationError())
            }
            if let recorder = audioRecorder {
                recorder.stop()
                audioRecorder = nil
            }
            teardownCaptureSession()
            activeCaptureDeviceUniqueID = nil
            activeRecordingURL = nil
            elapsedSeconds = 0
            currentLevel = 0
            if stateMachine.isCurrentGeneration(sessionGeneration),
               case .finalizing = stateMachine.phase {
                stateMachine.transition(.finalizeCompleted(now: monotonicNow()))
            }
            syncPhaseFromStateMachine()
        }

        if let recorder = audioRecorder {
            recorder.stop()
            audioRecorder = nil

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
                        guard let self,
                              !Task.isCancelled,
                              self.stateMachine.isCurrentGeneration(sessionGeneration),
                              let cont = self.finishContinuation else { return }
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
                throw MacRecorderError.emptyRecording
            }
            activeRecordingURL = nil
            try validateRecordedFile(at: finalURL, duration: recordedDuration)
            return finalURL
        }

        throw MacRecorderError.notRecording
    }

    /// Synchronously finalizes any active recording during app termination / forced logout,
    /// preserving valid recorded bytes in `PendingUploads` so they auto-upload on next launch.
    @discardableResult
    func finalizeAndPreserveForTermination() -> URL? {
        guard isRecording || activeRecordingURL != nil else { return nil }
        stopElapsedTimer()
        finishTimeoutTask?.cancel()
        finishTimeoutTask = nil
        let urlToPreserve = activeRecordingURL
        activeRecordingURL = nil
        activeCaptureDeviceUniqueID = nil

        if let recorder = audioRecorder {
            audioRecorder = nil
            recorder.stop()
        }
        if let output = captureAudioOutput, output.isRecording {
            output.stopRecording()
        }
        teardownCaptureSession()
        elapsedSeconds = 0
        currentLevel = 0
        stateMachine.transition(.reset)
        syncPhaseFromStateMachine()
        if let cont = finishContinuation {
            finishContinuation = nil
            cont.resume(throwing: CancellationError())
        }

        guard let url = urlToPreserve else { return nil }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        if size > 256 {
            return url
        }
        try? FileManager.default.removeItem(at: url)
        return nil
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
        activeCaptureDeviceUniqueID = nil
        activeRecordingURL = nil
        elapsedSeconds = 0
        currentLevel = 0
        stateMachine.transition(.reset)
        syncPhaseFromStateMachine()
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
        let ext = UTType(fileType.rawValue)?.preferredFilenameExtension ?? "m4a"
        let targetURL = fileType == .m4a ? url : url.deletingPathExtension().appendingPathExtension(ext)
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

    private func startElapsedTimer(generation: UInt64) {
        stopElapsedTimer()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 90_000_000)
                guard let self,
                      !Task.isCancelled,
                      self.stateMachine.isCurrentGeneration(generation),
                      self.stateMachine.phase.isActiveSession else { break }
                self.elapsedSeconds = self.stateMachine.elapsedSeconds(at: self.monotonicNow())
                if self.stateMachine.phase.isRecording {
                    self.sampleInputLevel()
                } else {
                    self.currentLevel = 0
                }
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
        ) { [weak self] note in
            let disconnectedDevice = note.object as? AVCaptureDevice
            let disconnectedID = disconnectedDevice?.uniqueID
            let disconnectedName = disconnectedDevice?.localizedName
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshInputDevices()
                guard self.isRecording else { return }
                let matchesActive = (disconnectedID != nil && disconnectedID == self.activeCaptureDeviceUniqueID)
                let noDevicesLeft = self.availableDevices.isEmpty && AVCaptureDevice.default(for: .audio) == nil
                if matchesActive || noDevicesLeft {
                    let label = disconnectedName ?? "当前麦克风"
                    self.handleUnexpectedRecordingInterruption(
                        candidateURL: self.activeRecordingURL,
                        reason: "麦克风「\(label)」已断开连接，已自动停止并保存已录内容"
                    )
                }
            }
        }
        deviceObservers = [connected, disconnected]
    }

    private func handleUnexpectedRecordingInterruption(candidateURL: URL?, reason: String) {
        stopElapsedTimer()
        finishTimeoutTask?.cancel()
        finishTimeoutTask = nil
        let targetURL = candidateURL ?? activeRecordingURL
        activeRecordingURL = nil
        activeCaptureDeviceUniqueID = nil

        if let recorder = audioRecorder {
            audioRecorder = nil
            if recorder.isRecording {
                recorder.stop()
            }
        }
        if let output = captureAudioOutput, output.isRecording {
            output.stopRecording()
        }
        teardownCaptureSession()

        var preservedURL: URL?
        if let url = targetURL {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            if size > 256 {
                preservedURL = url
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }

        elapsedSeconds = 0
        currentLevel = 0
        stateMachine.transition(.fail(message: reason, now: monotonicNow()))
        syncPhaseFromStateMachine()
        onUnexpectedRecordingStop?(preservedURL, reason)
    }

    // MARK: - Delegates

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let recordedURL = recorder.url
        Task { @MainActor [weak self] in
            guard let self, self.audioRecorder === recorder, self.isRecording else { return }
            let msg = flag
                ? "录音设备路由变更导致录音提前结束，已保存已录音频"
                : "麦克风意外中断，已尝试保存已录音频"
            self.handleUnexpectedRecordingInterruption(candidateURL: self.activeRecordingURL ?? recordedURL, reason: msg)
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let errText = error?.localizedDescription
        let recordedURL = recorder.url
        Task { @MainActor [weak self] in
            guard let self, self.audioRecorder === recorder else { return }
            let msg = errText.map { "录音编码中断：\($0)" } ?? "录音编码中断，已保留已录音频"
            self.handleUnexpectedRecordingInterruption(candidateURL: self.activeRecordingURL ?? recordedURL, reason: msg)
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
            if let cont = self.finishContinuation {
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
                return
            }

            // Unexpected finish while still recording (e.g. USB mic unplugged or Bluetooth route dropped)
            if self.isRecording && self.captureAudioOutput === output {
                let reason = error.map { "外接麦克风中断（\($0.localizedDescription)），已保存已录内容" }
                    ?? "外接麦克风已断开，已自动保存已录内容"
                self.handleUnexpectedRecordingInterruption(candidateURL: outputFileURL, reason: reason)
            }
        }
    }
}
