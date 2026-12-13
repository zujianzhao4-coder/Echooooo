import AVFoundation
import Combine
import EchoBeanCore
import Foundation
import UIKit

/// Manages background-capable VAD-gated 16kHz mono `.m4a` recording, call interruptions, and route changes.
@MainActor
final class AudioRecorderManager: NSObject, ObservableObject {
    enum RecordingState: String {
        case idle
        case recording
        case pausedByUser
        case pausedByInterruption
    }

    @Published private(set) var state: RecordingState = .idle
    @Published private(set) var isSpeechActive: Bool = false
    @Published private(set) var currentDBFS: Float = -60.0
    @Published private(set) var currentChunkDuration: TimeInterval = 0
    @Published private(set) var waveformSamples: [Float] = Array(repeating: 0.06, count: 36)
    @Published private(set) var todaySpeechSeconds: TimeInterval = 0
    @Published private(set) var todaySavedSilenceSeconds: TimeInterval = 0
    @Published private(set) var currentChunkHighlighted: Bool = false
    @Published private(set) var currentHighlightNote: String = ""
    @Published private(set) var lastErrorMessage: String?

    @Published var vadThresholdDBFS: Float {
        didSet {
            UserDefaults.standard.set(vadThresholdDBFS, forKey: Self.thresholdDefaultsKey)
            vadQueue.async { [weak self, vadThresholdDBFS] in
                self?.vadDetector.config.rmsThresholdDBFS = vadThresholdDBFS
            }
        }
    }

    @Published var hangoverDuration: TimeInterval {
        didSet {
            UserDefaults.standard.set(hangoverDuration, forKey: Self.hangoverDefaultsKey)
            vadQueue.async { [weak self, hangoverDuration] in
                self?.vadDetector.config.hangoverDuration = hangoverDuration
            }
        }
    }

    @Published var maxChunkDuration: TimeInterval {
        didSet {
            UserDefaults.standard.set(maxChunkDuration, forKey: Self.maxChunkDefaultsKey)
            vadQueue.async { [weak self, maxChunkDuration] in
                self?.vadDetector.config.maxChunkDuration = maxChunkDuration
            }
        }
    }

    private static let thresholdDefaultsKey = "echobean.vad.thresholdDBFS"
    private static let hangoverDefaultsKey = "echobean.vad.hangoverSec"
    private static let maxChunkDefaultsKey = "echobean.vad.maxChunkSec"

    private let queueStore: SyncQueueStore
    private let onChunkEnqueued: () -> Void
    private let audioEngine = AVAudioEngine()
    private let vadQueue = DispatchQueue(label: "com.echobean.audio.vad", qos: .userInitiated)

    // Accessed exclusively on `vadQueue`.
    nonisolated(unsafe) private let vadDetector: VADDetector
    nonisolated(unsafe) private let preRollBuffer = PreRollRingBuffer(maxDuration: 0.40, maxBuffers: 5)
    nonisolated(unsafe) private var audioConverter: AVAudioConverter?
    nonisolated(unsafe) private var targetPCMFormat: AVAudioFormat
    nonisolated(unsafe) private var activeChunkId: UUID?
    nonisolated(unsafe) private var activeChunkFileName: String?
    nonisolated(unsafe) private var activeChunkStartDate: Date?
    nonisolated(unsafe) private var activeChunkPreRollDuration: TimeInterval = 0
    nonisolated(unsafe) private var activeAudioFile: AVAudioFile?
    nonisolated(unsafe) private var activeChunkHighlightFlag = false
    nonisolated(unsafe) private var activeChunkHighlightNote = ""
    nonisolated(unsafe) private var pendingSilenceFlushCounter: TimeInterval = 0

    private var wasRecordingBeforeInterruption = false
    private var isTapInstalled = false
    private var notificationTokens: [NSObjectProtocol] = []

    init(queueStore: SyncQueueStore, onChunkEnqueued: @escaping () -> Void) {
        self.queueStore = queueStore
        self.onChunkEnqueued = onChunkEnqueued

        let storedThreshold = UserDefaults.standard.object(forKey: Self.thresholdDefaultsKey) as? Float ?? -38.0
        let storedHangover = UserDefaults.standard.object(forKey: Self.hangoverDefaultsKey) as? TimeInterval ?? 2.5
        let storedMaxChunk = UserDefaults.standard.object(forKey: Self.maxChunkDefaultsKey) as? TimeInterval ?? 300.0

        self.vadThresholdDBFS = storedThreshold
        self.hangoverDuration = storedHangover
        self.maxChunkDuration = storedMaxChunk

        let config = VADConfig(
            sampleRate: 16_000,
            rmsThresholdDBFS: storedThreshold,
            minZCR: 0.015,
            maxZCR: 0.50,
            hangoverDuration: storedHangover,
            maxChunkDuration: storedMaxChunk,
            minChunkDuration: 0.6,
            minVoicedFrames: 5
        )
        self.vadDetector = VADDetector(config: config)
        self.targetPCMFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!

        super.init()

        refreshDailyMetricsFromStore()
        observeAudioSessionNotifications()
    }

    deinit {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Public Controls

    func toggleRecording() {
        switch state {
        case .idle, .pausedByUser, .pausedByInterruption:
            startRecording()
        case .recording:
            pauseRecording(byUser: true)
        }
    }

    func startRecording() {
        lastErrorMessage = nil
        requestMicrophonePermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.lastErrorMessage = "请在系统设置中允许录音豆访问麦克风。"
                return
            }
            self.configureAndStartEngine()
        }
    }

    func pauseRecording(byUser: Bool = true) {
        stopEngineAndFlushActiveChunk()
        state = byUser ? .pausedByUser : .pausedByInterruption
        isSpeechActive = false
        currentDBFS = -60.0
        currentChunkDuration = 0
        currentChunkHighlighted = false
        currentHighlightNote = ""
    }

    func stopRecording() {
        stopEngineAndFlushActiveChunk()
        state = .idle
        isSpeechActive = false
        currentDBFS = -60.0
        currentChunkDuration = 0
        currentChunkHighlighted = false
        currentHighlightNote = ""
    }

    /// Marks the currently active speech chunk as a highlight (and surfaces badge state in UI).
    func markCurrentChunkHighlight(note: String) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        currentChunkHighlighted = true
        if !trimmed.isEmpty {
            currentHighlightNote = trimmed
        }
        vadQueue.async { [weak self] in
            guard let self else { return }
            self.activeChunkHighlightFlag = true
            if !trimmed.isEmpty {
                self.activeChunkHighlightNote = trimmed
            }
        }
    }

    func refreshDailyMetricsFromStore() {
        let stats = queueStore.currentSnapshot().dailyStats
        todaySpeechSeconds = stats.recordedSpeechSec
        todaySavedSilenceSeconds = stats.savedSilenceSec
    }

    // MARK: - AVAudioSession & Engine

    private func requestMicrophonePermissionIfNeeded(completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted:
                completion(true)
            case .denied:
                completion(false)
            case .undetermined:
                AVAudioApplication.requestRecordPermission { granted in
                    Task { @MainActor in
                        completion(granted)
                    }
                }
            @unknown default:
                completion(false)
            }
        } else {
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted:
                completion(true)
            case .denied:
                completion(false)
            case .undetermined:
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    Task { @MainActor in
                        completion(granted)
                    }
                }
            @unknown default:
                completion(false)
            }
        }
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        #if compiler(>=6.2)
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
        #else
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth, .mixWithOthers]
        #endif
        try session.setCategory(.playAndRecord, mode: .measurement, options: options)
        try session.setPreferredSampleRate(16_000)
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)
    }

    private func configureAndStartEngine() {
        do {
            try configureAudioSession()
            try installInputTapIfNeeded()
            audioEngine.prepare()
            if !audioEngine.isRunning {
                try audioEngine.start()
            }
            state = .recording
        } catch {
            lastErrorMessage = "启动录音引擎失败：\(error.localizedDescription)"
            stopEngineAndFlushActiveChunk()
            state = .idle
        }
    }

    private func installInputTapIfNeeded() throws {
        let inputNode = audioEngine.inputNode
        if isTapInstalled {
            inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(
                domain: "EchoBean.Audio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "麦克风输入格式不可用，请检查音频设备。"]
            )
        }

        let targetFormat = targetPCMFormat
        let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        vadQueue.sync {
            self.audioConverter = converter
        }

        let bufferSize: AVAudioFrameCount = 2048
        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.vadQueue.async {
                self.processIncomingAudioBuffer(buffer)
            }
        }
        isTapInstalled = true
    }

    private func stopEngineAndFlushActiveChunk() {
        if isTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        if audioEngine.isRunning {
            audioEngine.stop()
        }

        vadQueue.sync {
            if let flushed = vadDetector.flush() {
                finalizeActiveFileLocked(completed: flushed)
            } else {
                flushPendingSilenceLocked()
                discardActiveFileLocked()
            }
            preRollBuffer.clear()
        }
        refreshDailyMetricsFromStore()
    }

    // MARK: - Audio Processing (vadQueue)

    nonisolated private func processIncomingAudioBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        guard let convertedBuffer = convertTo16kMono(inputBuffer),
              let channelData = convertedBuffer.floatChannelData?[0] else {
            return
        }

        let frameCount = Int(convertedBuffer.frameLength)
        guard frameCount > 0 else { return }

        let samples = Array(UnsafeBufferPointer(start: channelData, count: frameCount))
        let duration = Double(frameCount) / targetPCMFormat.sampleRate
        let result = vadDetector.process(samples: samples, duration: duration)

        switch result.event {
        case .none:
            if result.isRecordingActive {
                writeBufferToActiveFileLocked(convertedBuffer)
            } else {
                preRollBuffer.append(samples: samples, duration: duration)
                pendingSilenceFlushCounter += duration
                if pendingSilenceFlushCounter >= 5.0 {
                    let delta = pendingSilenceFlushCounter
                    pendingSilenceFlushCounter = 0
                    try? queueStore.recordSavedSilenceOnly(delta)
                }
            }

        case .speechStarted:
            pendingSilenceFlushCounter = 0
            let preRollFrames = preRollBuffer.drain()
            let preRollDuration = preRollFrames.reduce(0.0) { $0 + $1.duration }
            openNewAudioFileLocked(preRollDuration: preRollDuration)
            for frame in preRollFrames {
                if let pcm = makePCMBuffer(from: frame.samples) {
                    writeBufferToActiveFileLocked(pcm)
                }
            }
            writeBufferToActiveFileLocked(convertedBuffer)

        case .chunkSplit(let completed):
            writeBufferToActiveFileLocked(convertedBuffer)
            finalizeActiveFileLocked(completed: completed)
            openNewAudioFileLocked(preRollDuration: 0)

        case .speechEnded(let completed):
            writeBufferToActiveFileLocked(convertedBuffer)
            finalizeActiveFileLocked(completed: completed)
            preRollBuffer.clear()
        }

        let snapshot = queueStore.currentSnapshot()
        let normalizedLevel = max(0.05, min(1.0, (result.rmsDBFS + 60.0) / 55.0))
        let isSpeech = result.isRecordingActive
        let chunkDur = result.currentChunkDuration
        let totalSpeech = snapshot.dailyStats.recordedSpeechSec + chunkDur
        let totalSaved = snapshot.dailyStats.savedSilenceSec + pendingSilenceFlushCounter

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isSpeechActive = isSpeech
            self.currentDBFS = result.rmsDBFS
            self.currentChunkDuration = chunkDur
            self.todaySpeechSeconds = totalSpeech
            self.todaySavedSilenceSeconds = totalSaved
            self.appendWaveformBar(normalizedLevel)
        }
    }

    nonisolated private func convertTo16kMono(_ inputBuffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if inputBuffer.format.sampleRate == targetPCMFormat.sampleRate &&
            inputBuffer.format.channelCount == 1 &&
            inputBuffer.format.commonFormat == .pcmFormatFloat32 {
            return inputBuffer
        }

        guard let converter = audioConverter else { return nil }
        let ratio = targetPCMFormat.sampleRate / inputBuffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 16
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetPCMFormat, frameCapacity: outCapacity) else {
            return nil
        }

        var didSupplyInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if didSupplyInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didSupplyInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if status == .error || conversionError != nil {
            return nil
        }
        return outputBuffer
    }

    nonisolated private func makePCMBuffer(from samples: [Float]) -> AVAudioPCMBuffer? {
        let count = AVAudioFrameCount(samples.count)
        guard count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: targetPCMFormat, frameCapacity: count),
              let dst = buffer.floatChannelData?[0] else {
            return nil
        }
        buffer.frameLength = count
        samples.withUnsafeBufferPointer { src in
            guard let baseAddress = src.baseAddress else { return }
            dst.update(from: baseAddress, count: samples.count)
        }
        return buffer
    }

    nonisolated private func openNewAudioFileLocked(preRollDuration: TimeInterval = 0) {
        let chunkId = UUID()
        let fileName = "\(chunkId.uuidString).m4a"
        let fileURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000
        ]

        do {
            activeAudioFile = try AVAudioFile(
                forWriting: fileURL,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            activeChunkId = chunkId
            activeChunkFileName = fileName
            activeChunkPreRollDuration = max(0, preRollDuration)
            activeChunkStartDate = Date().addingTimeInterval(-max(0, preRollDuration))
            activeChunkHighlightFlag = false
            activeChunkHighlightNote = ""
            Task { @MainActor [weak self] in
                self?.currentChunkHighlighted = false
                self?.currentHighlightNote = ""
            }
        } catch {
            activeAudioFile = nil
            activeChunkId = nil
            activeChunkFileName = nil
            activeChunkPreRollDuration = 0
            Task { @MainActor [weak self] in
                self?.lastErrorMessage = "创建音频切片文件失败：\(error.localizedDescription)"
            }
        }
    }

    nonisolated private func writeBufferToActiveFileLocked(_ buffer: AVAudioPCMBuffer) {
        guard let activeAudioFile, buffer.frameLength > 0 else { return }
        do {
            try activeAudioFile.write(from: buffer)
        } catch {
            Task { @MainActor [weak self] in
                self?.lastErrorMessage = "写入音频切片失败：\(error.localizedDescription)"
            }
        }
    }

    nonisolated private func finalizeActiveFileLocked(completed: VADCompletedChunk) {
        let chunkId = activeChunkId
        let fileName = activeChunkFileName
        let recordedAt = activeChunkStartDate ?? Date()
        let preRollSec = activeChunkPreRollDuration
        let isHighlight = activeChunkHighlightFlag
        let highlightNote = activeChunkHighlightNote

        // Release AVAudioFile first so the `.m4a` container atom is flushed cleanly to disk.
        activeAudioFile = nil
        activeChunkId = nil
        activeChunkFileName = nil
        activeChunkStartDate = nil
        activeChunkPreRollDuration = 0
        activeChunkHighlightFlag = false
        activeChunkHighlightNote = ""

        guard let chunkId, let fileName else {
            if completed.savedSilenceSec > 0 {
                try? queueStore.recordSavedSilenceOnly(completed.savedSilenceSec)
            }
            return
        }

        let fileURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
        guard completed.meetsMinimumDuration else {
            try? FileManager.default.removeItem(at: fileURL)
            try? queueStore.recordSavedSilenceOnly(completed.savedSilenceSec + completed.durationSec)
            return
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize > 0 else {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }

        let deviceName = ProcessInfo.processInfo.hostName
        let effectiveDuration = completed.durationSec + preRollSec
        let effectiveSavedSilence = max(0, completed.savedSilenceSec - preRollSec)
        let item = ChunkQueueItem(
            chunkId: chunkId,
            fileName: fileName,
            recordedAt: recordedAt,
            durationSec: effectiveDuration,
            savedSilenceSec: effectiveSavedSilence,
            isHighlight: isHighlight,
            highlightNote: highlightNote,
            deviceName: deviceName
        )

        do {
            try queueStore.enqueueAudio(item)
            Task { @MainActor [weak self] in
                self?.currentChunkHighlighted = false
                self?.currentHighlightNote = ""
                self?.refreshDailyMetricsFromStore()
                self?.onChunkEnqueued()
            }
        } catch {
            Task { @MainActor [weak self] in
                self?.lastErrorMessage = "保存离线队列失败：\(error.localizedDescription)"
            }
        }
    }

    nonisolated private func flushPendingSilenceLocked() {
        guard pendingSilenceFlushCounter > 0 else { return }
        let delta = pendingSilenceFlushCounter
        pendingSilenceFlushCounter = 0
        try? queueStore.recordSavedSilenceOnly(delta)
    }

    nonisolated private func discardActiveFileLocked() {
        if let fileName = activeChunkFileName {
            let fileURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
            try? FileManager.default.removeItem(at: fileURL)
        }
        activeAudioFile = nil
        activeChunkId = nil
        activeChunkFileName = nil
        activeChunkStartDate = nil
        activeChunkPreRollDuration = 0
        activeChunkHighlightFlag = false
        activeChunkHighlightNote = ""
    }

    private func appendWaveformBar(_ level: Float) {
        var next = waveformSamples
        if !next.isEmpty {
            next.removeFirst()
        }
        next.append(level)
        waveformSamples = next
    }

    // MARK: - Interruption & Route Change Handling

    private func observeAudioSessionNotifications() {
        let center = NotificationCenter.default

        let interruptionToken = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                self?.handleInterruption(notification)
            }
        }

        let routeToken = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                self?.handleRouteChange(notification)
            }
        }

        notificationTokens = [interruptionToken, routeToken]
    }

    private func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeRaw = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
            return
        }

        switch type {
        case .began:
            wasRecordingBeforeInterruption = (state == .recording)
            if state == .recording {
                pauseRecording(byUser: false)
            }
        case .ended:
            let optionsRaw = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            if wasRecordingBeforeInterruption && options.contains(.shouldResume) {
                wasRecordingBeforeInterruption = false
                startRecording()
            } else {
                wasRecordingBeforeInterruption = false
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ notification: Notification) {
        guard state == .recording else { return }
        guard let userInfo = notification.userInfo,
              let reasonRaw = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else {
            return
        }

        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .categoryChange, .override:
            do {
                try configureAudioSession()
                try installInputTapIfNeeded()
                if !audioEngine.isRunning {
                    audioEngine.prepare()
                    try audioEngine.start()
                }
            } catch {
                lastErrorMessage = "音频设备切换后恢复失败：\(error.localizedDescription)"
            }
        default:
            break
        }
    }
}
