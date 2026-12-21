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
    private var pendingSeekTime: TimeInterval?
    private var didActivatePlaybackSession: Bool = false
    private var notificationTokens: [NSObjectProtocol] = []

    private static let maxCacheAgeSeconds: TimeInterval = 7 * 24 * 3600
    private static let maxCacheSizeBytes: Int64 = 100 * 1024 * 1024
    private static let targetCacheSizeBytes: Int64 = 80 * 1024 * 1024

    private let cacheDirectory: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("EchoBeanPlaybackCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    init(isRecordingActive: @escaping () -> Bool) {
        self.isRecordingActive = isRecordingActive
        super.init()
        observeAudioSessionNotifications()
        prunePlaybackCacheAsync()
    }

    deinit {
        progressTimer?.invalidate()
        loadingTask?.cancel()
        audioPlayer?.stop()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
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
        let safeTarget = max(0, targetTime)
        guard let player = audioPlayer else {
            if isLoading || activeSource != nil {
                pendingSeekTime = safeTarget
                currentTime = safeTarget
            }
            return
        }
        let clamped = min(safeTarget, max(0, player.duration))
        player.currentTime = clamped
        currentTime = clamped
        pendingSeekTime = nil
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

        if isRecordingActive() {
            stopPlaybackInternal(clearSource: true)
            activeSource = target
            errorMessage = "正在录音中，请先暂停或结束录音后再回放"
            return
        }

        let fileURL = chunk.fileURL(in: audioDirectory)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            activeSource = target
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

        if isRecordingActive() {
            stopPlaybackInternal(clearSource: true)
            activeSource = target
            errorMessage = "正在录音中，请先暂停或结束录音后再回放"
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
                self.prunePlaybackCacheAsync()
                guard self.activeSource == target else { return }
                self.isLoading = false
                if self.isRecordingActive() {
                    self.pendingSeekTime = nil
                    self.errorMessage = "正在录音中，请先暂停或结束录音后再回放"
                    return
                }
                self.startPlayer(with: cachedURL)
            } catch {
                guard self.activeSource == target else { return }
                self.isLoading = false
                self.pendingSeekTime = nil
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
            if isRecordingActive() {
                errorMessage = "正在录音中，请先暂停或结束录音后再回放"
                return
            }
            errorMessage = nil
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
            if let seekTarget = pendingSeekTime {
                let clamped = min(max(0, seekTarget), max(0, player.duration))
                player.currentTime = clamped
                currentTime = clamped
                pendingSeekTime = nil
            } else {
                currentTime = 0
            }
            if player.play() {
                isPlaying = true
                startProgressTimer()
            } else {
                isPlaying = false
                errorMessage = "无法播放这段录音"
                deactivateAudioSessionIfSafe()
            }
        } catch {
            audioPlayer = nil
            isPlaying = false
            pendingSeekTime = nil
            errorMessage = "音频解码失败：\(error.localizedDescription)"
            deactivateAudioSessionIfSafe()
        }
    }

    private func stopPlaybackInternal(clearSource: Bool) {
        let hadPlayer = (audioPlayer != nil || isPlaying || didActivatePlaybackSession)
        loadingTask?.cancel()
        loadingTask = nil
        isLoading = false
        stopProgressTimer()
        audioPlayer?.stop()
        audioPlayer = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        pendingSeekTime = nil
        if clearSource {
            activeSource = nil
            errorMessage = nil
            if hadPlayer {
                deactivateAudioSessionIfSafe()
            }
        }
    }

    private func configureAudioSessionForPlayback() {
        guard !isRecordingActive() else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        try? session.setActive(true)
        didActivatePlaybackSession = true
    }

    private func deactivateAudioSessionIfSafe() {
        guard didActivatePlaybackSession else { return }
        didActivatePlaybackSession = false
        guard !isRecordingActive() else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observeAudioSessionNotifications() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        let interruptionToken = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            Task { @MainActor [weak self] in
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                if type == .began, self.isPlaying {
                    self.audioPlayer?.pause()
                    self.isPlaying = false
                    self.stopProgressTimer()
                }
            }
        }

        let routeToken = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            Task { @MainActor [weak self] in
                guard let self, let reasonRaw,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
                if reason == .oldDeviceUnavailable, self.isPlaying {
                    self.audioPlayer?.pause()
                    self.isPlaying = false
                    self.stopProgressTimer()
                }
            }
        }

        notificationTokens = [interruptionToken, routeToken]
    }

    private func prunePlaybackCacheAsync() {
        let dir = cacheDirectory
        let maxAge = Self.maxCacheAgeSeconds
        let maxBytes = Self.maxCacheSizeBytes
        let targetBytes = Self.targetCacheSizeBytes
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            let cutoff = Date().addingTimeInterval(-maxAge)
            var surviving: [(url: URL, modified: Date, size: Int64)] = []
            var totalBytes: Int64 = 0

            for url in urls {
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let modDate = values?.contentModificationDate ?? Date.distantPast
                let size = Int64(values?.fileSize ?? 0)
                if modDate < cutoff {
                    try? fm.removeItem(at: url)
                } else {
                    surviving.append((url, modDate, size))
                    totalBytes += size
                }
            }

            if totalBytes > maxBytes {
                let oldestFirst = surviving.sorted { $0.modified < $1.modified }
                for entry in oldestFirst where totalBytes > targetBytes {
                    try? fm.removeItem(at: entry.url)
                    totalBytes -= entry.size
                }
            }
        }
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
            self.audioPlayer = nil
            self.isPlaying = false
            self.currentTime = 0
            self.activeSource = nil
            self.deactivateAudioSessionIfSafe()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        Task { @MainActor [weak self] in
            guard let self, self.audioPlayer === player else { return }
            self.stopProgressTimer()
            self.audioPlayer = nil
            self.isPlaying = false
            self.errorMessage = error?.localizedDescription ?? "音频播放解码出错"
            self.deactivateAudioSessionIfSafe()
        }
    }
}
