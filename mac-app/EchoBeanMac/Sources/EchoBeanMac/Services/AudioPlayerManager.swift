import AVFoundation
import Foundation

@MainActor
final class AudioPlayerManager: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playingSegmentId: String?
    @Published private(set) var loadingSegmentId: String?
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var lastError: String?
    @Published private(set) var queueSegmentIds: [String] = []
    @Published private(set) var queueSessionId: String?

    var onError: ((String) -> Void)?
    var onQueueAdvance: ((String) -> Void)?

    private struct QueueEntry {
        let segmentId: String
        let audioPath: String?
    }

    private var player: AVAudioPlayer?
    private var progressTask: Task<Void, Never>?
    private var fetchTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var queue: [QueueEntry] = []
    private weak var lastAPIClient: EchoBeanAPIClient?
    private var lastToken: String = ""
    private var audioCache: [String: Data] = [:]
    private var cacheOrder: [String] = []
    private var tempFileURL: URL?

    private static let maxCachedSegments = 24

    deinit {
        progressTask?.cancel()
        fetchTask?.cancel()
        prefetchTask?.cancel()
        player?.stop()
        if let tmp = tempFileURL {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    func togglePlayPause(
        segmentId: String,
        audioPath: String? = nil,
        apiClient: EchoBeanAPIClient,
        token: String
    ) {
        if playingSegmentId == segmentId, let player {
            if player.isPlaying {
                player.pause()
                isPlaying = false
                stopProgressLoop()
            } else {
                if player.currentTime >= max(0, player.duration - 0.05) {
                    player.currentTime = 0
                    currentTime = 0
                }
                player.play()
                isPlaying = true
                startProgressLoop()
            }
            return
        }

        play(segmentId: segmentId, audioPath: audioPath, apiClient: apiClient, token: token)
    }

    private var pendingSeekFraction: Double?

    func play(
        segmentId: String,
        audioPath: String? = nil,
        apiClient: EchoBeanAPIClient,
        token: String
    ) {
        clearQueue()
        playSegmentInternal(segmentId: segmentId, audioPath: audioPath, seekFraction: nil, apiClient: apiClient, token: token)
    }

    func playAndSeek(
        segmentId: String,
        audioPath: String? = nil,
        seekFraction: Double,
        apiClient: EchoBeanAPIClient,
        token: String
    ) {
        let clamped = min(max(seekFraction, 0), 1)
        if playingSegmentId == segmentId, let player {
            let targetTime = clamped * max(0, player.duration)
            player.currentTime = targetTime
            currentTime = targetTime
            if !player.isPlaying {
                player.play()
                isPlaying = true
                startProgressLoop()
            }
            return
        }
        clearQueue()
        playSegmentInternal(segmentId: segmentId, audioPath: audioPath, seekFraction: clamped, apiClient: apiClient, token: token)
    }

    private func playSegmentInternal(
        segmentId: String,
        audioPath: String? = nil,
        seekFraction: Double? = nil,
        apiClient: EchoBeanAPIClient,
        token: String
    ) {
        stopPlaybackOnly()
        fetchTask?.cancel()

        lastError = nil
        loadingSegmentId = segmentId
        isLoading = true
        pendingSeekFraction = seekFraction

        if let cached = audioCache[segmentId] {
            isLoading = false
            loadingSegmentId = nil
            startPlayingData(cached, segmentId: segmentId)
            return
        }

        fetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await apiClient.fetchSegmentAudioData(
                    segmentId: segmentId,
                    audioPath: audioPath,
                    token: token
                )
                guard !Task.isCancelled, self.loadingSegmentId == segmentId else { return }
                self.cacheData(data, for: segmentId)
                self.isLoading = false
                self.loadingSegmentId = nil
                self.startPlayingData(data, segmentId: segmentId)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.loadingSegmentId == segmentId else { return }
                self.isLoading = false
                self.loadingSegmentId = nil
                self.pendingSeekFraction = nil
                self.lastError = error.localizedDescription
                self.onError?(error.localizedDescription)
            }
        }
    }

    func seek(segmentId: String, to time: TimeInterval) {
        guard playingSegmentId == segmentId, let player else { return }
        let clamped = min(max(0, time), max(0, player.duration))
        player.currentTime = clamped
        currentTime = clamped
    }

    func playQueue(
        items: [(segmentId: String, audioPath: String?)],
        startingAt segmentId: String? = nil,
        sessionId: String? = nil,
        apiClient: EchoBeanAPIClient,
        token: String
    ) {
        let entries = items.map { QueueEntry(segmentId: $0.segmentId, audioPath: $0.audioPath) }
        guard !entries.isEmpty else { return }
        self.queue = entries
        self.queueSegmentIds = entries.map(\.segmentId)
        self.queueSessionId = sessionId
        self.lastAPIClient = apiClient
        self.lastToken = token

        // If caller tapped session-level Play/Pause (startingAt == nil) and this session is already active,
        // toggle play/pause on the currently active segment instead of restarting from Slice #1!
        let startEntry: QueueEntry
        if let requestedId = segmentId,
           let matched = entries.first(where: { $0.segmentId == requestedId }) {
            startEntry = matched
        } else if let currentId = playingSegmentId,
                  player != nil,
                  let activeInSession = entries.first(where: { $0.segmentId == currentId }) {
            startEntry = activeInSession
        } else {
            startEntry = entries[0]
        }

        if playingSegmentId == startEntry.segmentId, player != nil {
            togglePlayPause(segmentId: startEntry.segmentId, audioPath: startEntry.audioPath, apiClient: apiClient, token: token)
        } else {
            playSegmentInternal(segmentId: startEntry.segmentId, audioPath: startEntry.audioPath, seekFraction: nil, apiClient: apiClient, token: token)
        }
        prefetchNextIfAvailable(after: startEntry.segmentId)
    }

    func clearQueue() {
        prefetchTask?.cancel()
        prefetchTask = nil
        queue = []
        queueSegmentIds = []
        queueSessionId = nil
    }

    private func prefetchNextIfAvailable(after segmentId: String) {
        prefetchTask?.cancel()
        guard let idx = queue.firstIndex(where: { $0.segmentId == segmentId }),
              idx + 1 < queue.count,
              let apiClient = lastAPIClient else {
            return
        }
        let next = queue[idx + 1]
        if audioCache[next.segmentId] != nil { return }
        let token = lastToken
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            if let data = try? await apiClient.fetchSegmentAudioData(
                segmentId: next.segmentId,
                audioPath: next.audioPath,
                token: token
            ), !Task.isCancelled {
                self.cacheData(data, for: next.segmentId)
            }
        }
    }

    func stop() {
        fetchTask?.cancel()
        fetchTask = nil
        clearQueue()
        isLoading = false
        loadingSegmentId = nil
        pendingSeekFraction = nil
        stopPlaybackOnly()
    }

    func invalidateCache(for segmentId: String) {
        audioCache.removeValue(forKey: segmentId)
        cacheOrder.removeAll { $0 == segmentId }
        queue.removeAll { $0.segmentId == segmentId }
        queueSegmentIds.removeAll { $0 == segmentId }
        if queue.isEmpty {
            queueSessionId = nil
        }
        if playingSegmentId == segmentId || loadingSegmentId == segmentId {
            stop()
        }
    }

    // MARK: - Private Playback Helpers

    private func startPlayingData(_ data: Data, segmentId: String) {
        let initialSeekFraction = pendingSeekFraction
        pendingSeekFraction = nil
        do {
            let newPlayer = try buildAVAudioPlayer(from: data, segmentId: segmentId)
            newPlayer.delegate = self
            newPlayer.prepareToPlay()
            player = newPlayer
            playingSegmentId = segmentId
            duration = max(newPlayer.duration, 0)
            if let frac = initialSeekFraction, duration > 0 {
                let targetTime = min(max(0, frac * duration), duration)
                newPlayer.currentTime = targetTime
                currentTime = targetTime
            } else {
                currentTime = 0
            }
            if newPlayer.play() {
                isPlaying = true
                startProgressLoop()
            } else {
                isPlaying = false
                let msg = "无法播放音频片段"
                lastError = msg
                onError?(msg)
            }
        } catch {
            isPlaying = false
            playingSegmentId = nil
            duration = 0
            currentTime = 0
            let msg = "音频解码失败：\(error.localizedDescription)"
            lastError = msg
            onError?(msg)
        }
    }

    private func buildAVAudioPlayer(from data: Data, segmentId: String) throws -> AVAudioPlayer {
        if let direct = try? AVAudioPlayer(data: data) {
            return direct
        }
        // Fallback: write temp file with guessed extension so AVAudioPlayer can sniff container
        cleanupTempFile()
        let ext = Self.detectAudioExtension(data)
        let safeName = segmentId.replacingOccurrences(of: "/", with: "_")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("echobean_play_\(safeName).\(ext)")
        try data.write(to: url, options: .atomic)
        tempFileURL = url
        return try AVAudioPlayer(contentsOf: url)
    }

    private static func detectAudioExtension(_ data: Data) -> String {
        if data.count >= 4 {
            let prefix4 = String(data: data.prefix(4), encoding: .ascii)
            if prefix4 == "RIFF" { return "wav" }
            if prefix4 == "OggS" { return "ogg" }
            if prefix4 == "fLaC" { return "flac" }
        }
        if data.count >= 12, let box = String(data: data[4..<8], encoding: .ascii), box == "ftyp" {
            return "m4a"
        }
        return "m4a"
    }

    private func stopPlaybackOnly() {
        stopProgressLoop()
        player?.stop()
        player = nil
        playingSegmentId = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        cleanupTempFile()
    }

    private func cleanupTempFile() {
        if let url = tempFileURL {
            try? FileManager.default.removeItem(at: url)
            tempFileURL = nil
        }
    }

    private func cacheData(_ data: Data, for segmentId: String) {
        if audioCache[segmentId] == nil {
            cacheOrder.append(segmentId)
        }
        audioCache[segmentId] = data
        while cacheOrder.count > Self.maxCachedSegments {
            let oldest = cacheOrder.removeFirst()
            audioCache.removeValue(forKey: oldest)
        }
    }

    private func startProgressLoop() {
        stopProgressLoop()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard let self, !Task.isCancelled else { break }
                guard let player = self.player else { break }
                self.currentTime = player.currentTime
                if !player.isPlaying {
                    self.isPlaying = false
                    break
                }
            }
        }
    }

    private func stopProgressLoop() {
        progressTask?.cancel()
        progressTask = nil
    }

    // MARK: - AVAudioPlayerDelegate

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.stopProgressLoop()
            self.isPlaying = false
            self.currentTime = 0
            player.currentTime = 0

            if flag,
               let finishedId = self.playingSegmentId,
               let idx = self.queue.firstIndex(where: { $0.segmentId == finishedId }),
               idx + 1 < self.queue.count,
               let apiClient = self.lastAPIClient {
                let next = self.queue[idx + 1]
                self.onQueueAdvance?(next.segmentId)
                self.playSegmentInternal(segmentId: next.segmentId, audioPath: next.audioPath, seekFraction: nil, apiClient: apiClient, token: self.lastToken)
                self.prefetchNextIfAvailable(after: next.segmentId)
            }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.stopPlaybackOnly()
            let msg = error?.localizedDescription ?? "音频播放解码出错"
            self.lastError = msg
            self.onError?(msg)
        }
    }
}
