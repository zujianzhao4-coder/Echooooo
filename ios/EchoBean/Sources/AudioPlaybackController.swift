import AVFoundation
import EchoBeanCore
import Foundation

/// Plays local offline-queued `.m4a` chunks or streams remote Mac segments (`GET /api/segments/{id}/audio`).
@MainActor
final class AudioPlaybackController: NSObject, ObservableObject {
    enum ActiveSource: Equatable {
        case localChunk(UUID)
        case remoteSegment(String)
    }

    @Published private(set) var activeSource: ActiveSource?
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var errorMessage: String?

    private let isRecordingActive: () -> Bool
    private var audioPlayer: AVAudioPlayer?
    private var progressTimer: Timer?
    private var loadingTask: Task<Void, Never>?

    private let cacheDirectory: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("EchoBeanPlaybackCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    init(isRecordingActive: @escaping () -> Bool) {
        self.isRecordingActive = isRecordingActive
        super.init()
    }

    deinit {
        progressTimer?.invalidate()
        loadingTask?.cancel()
        audioPlayer?.stop()
    }

    // MARK: - Query Helpers

    func isPlayingLocal(_ chunkId: UUID) -> Bool {
        activeSource == .localChunk(chunkId) && isPlaying
    }

    func isActiveLocal(_ chunkId: UUID) -> Bool {
        activeSource == .localChunk(chunkId)
    }

    func isPlayingRemote(_ segmentId: String) -> Bool {
        activeSource == .remoteSegment(segmentId) && isPlaying
    }

    func isLoadingRemote(_ segmentId: String) -> Bool {
        activeSource == .remoteSegment(segmentId) && isLoading
    }

    func isActiveRemote(_ segmentId: String) -> Bool {
        activeSource == .remoteSegment(segmentId)
    }

    func isActive(_ source: ActiveSource) -> Bool {
        activeSource == source
    }

    func isPlaying(_ source: ActiveSource) -> Bool {
        activeSource == source && isPlaying
    }

    func isLoading(_ source: ActiveSource) -> Bool {
        activeSource == source && isLoading
    }

    func progress(for source: ActiveSource) -> Double {
        guard activeSource == source, duration > 0 else { return 0 }
        return min(1.0, max(0.0, currentTime / duration))
    }

    func seek(to targetTime: TimeInterval) {
        guard let player = audioPlayer else { return }
        let clamped = min(max(0, targetTime), max(0, player.duration))
        player.currentTime = clamped
        currentTime = clamped
    }

    func skip(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    // MARK: - Playback Controls

    func toggleLocalChunk(_ chunk: ChunkQueueItem, audioDirectory: URL) {
        let target = ActiveSource.localChunk(chunk.chunkId)
        if activeSource == target {
            togglePlayPauseCurrent()
            return
        }

        let fileURL = chunk.fileURL(in: audioDirectory)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            errorMessage = "这条录音已同步到电脑并清理本地缓存"
            return
        }

        stopPlaybackInternal(clearSource: false)
        activeSource = target
        errorMessage = nil
        startPlayer(with: fileURL)
    }

    func toggleRemoteSegment(_ item: RemoteSegmentItem, syncManager: BonjourSyncManager) {
        let target = ActiveSource.remoteSegment(item.id)
        if activeSource == target {
            if isLoading {
                stop()
            } else {
                togglePlayPauseCurrent()
            }
            return
        }

        stopPlaybackInternal(clearSource: false)
        activeSource = target
        errorMessage = nil

        if let cachedURL = existingCachedFile(for: item.id) {
            startPlayer(with: cachedURL)
            return
        }

        isLoading = true
        loadingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let (data, ext) = try await syncManager.downloadSegmentAudioData(for: item)
                if Task.isCancelled { return }
                let cachedURL = self.cacheFileURL(for: item.id, extension: ext)
                try data.write(to: cachedURL, options: [.atomic])
                guard self.activeSource == target else { return }
                self.isLoading = false
                self.startPlayer(with: cachedURL)
            } catch {
                guard self.activeSource == target else { return }
                self.isLoading = false
                self.activeSource = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func stop() {
        stopPlaybackInternal(clearSource: true)
    }

    // MARK: - Internals

    private func togglePlayPauseCurrent() {
        guard let player = audioPlayer else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            stopProgressTimer()
        } else {
            configureAudioSessionForPlayback()
            if player.play() {
                isPlaying = true
                startProgressTimer()
            }
        }
    }

    private func startPlayer(with url: URL) {
        do {
            configureAudioSessionForPlayback()
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.prepareToPlay()
            audioPlayer = player
            duration = player.duration
            currentTime = 0
            if player.play() {
                isPlaying = true
                startProgressTimer()
            } else {
                isPlaying = false
                errorMessage = "无法播放这段录音"
            }
        } catch {
            audioPlayer = nil
            isPlaying = false
            activeSource = nil
            errorMessage = "音频解码失败：\(error.localizedDescription)"
        }
    }

    private func stopPlaybackInternal(clearSource: Bool) {
        loadingTask?.cancel()
        loadingTask = nil
        isLoading = false
        stopProgressTimer()
        audioPlayer?.stop()
        audioPlayer = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        if clearSource {
            activeSource = nil
        }
    }

    private func configureAudioSessionForPlayback() {
        guard !isRecordingActive() else {
            // Keep active .playAndRecord/.measurement session untouched so live VAD recording continues uninterrupted.
            return
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        try? session.setActive(true)
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.audioPlayer else { return }
                self.currentTime = player.currentTime
                self.duration = player.duration
                if !player.isPlaying && self.isPlaying {
                    self.isPlaying = false
                    self.stopProgressTimer()
                }
            }
        }
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func sanitizedID(_ raw: String) -> String {
        raw.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }

    private func cacheFileURL(for segmentId: String, extension ext: String) -> URL {
        cacheDirectory.appendingPathComponent("\(sanitizedID(segmentId)).\(ext)", isDirectory: false)
    }

    private func existingCachedFile(for segmentId: String) -> URL? {
        for ext in ["m4a", "wav", "mp3", "qta", "aac", "ogg", "opus", "flac", "caf", "aiff"] {
            let url = cacheFileURL(for: segmentId, extension: ext)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }
}

extension AudioPlaybackController: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.audioPlayer === player else { return }
            self.stopProgressTimer()
            self.isPlaying = false
            self.currentTime = 0
            self.activeSource = nil
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        Task { @MainActor [weak self] in
            guard let self, self.audioPlayer === player else { return }
            self.stopProgressTimer()
            self.isPlaying = false
            self.activeSource = nil
            self.errorMessage = error?.localizedDescription ?? "音频播放解码出错"
        }
    }
}
