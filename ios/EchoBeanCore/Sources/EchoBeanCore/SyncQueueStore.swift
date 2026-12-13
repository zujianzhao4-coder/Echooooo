import Foundation

/// Serializable snapshot of all offline queues and daily stats.
public struct SyncQueueSnapshot: Codable, Equatable, Sendable {
    public var audioChunks: [ChunkQueueItem]
    public var clips: [ClipQueueItem]
    public var highlights: [HighlightQueueItem]
    public var dailyStats: DailyAcousticStats

    public init(
        audioChunks: [ChunkQueueItem] = [],
        clips: [ClipQueueItem] = [],
        highlights: [HighlightQueueItem] = [],
        dailyStats: DailyAcousticStats
    ) {
        self.audioChunks = audioChunks
        self.clips = clips
        self.highlights = highlights
        self.dailyStats = dailyStats
    }
}

/// Thread-safe, JSON-backed offline queue store for audio chunks, clip links, and highlights.
/// Guarantees idempotent enqueueing, atomic JSON persistence, and local `.m4a` deletion only after upload confirmation.
public final class SyncQueueStore: @unchecked Sendable {
    public let storeFileURL: URL
    public let audioDirectoryURL: URL

    private let lock = NSLock()
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var snapshot: SyncQueueSnapshot

    public init(
        storeFileURL: URL,
        audioDirectoryURL: URL,
        fileManager: FileManager = .default,
        now: Date = Date()
    ) throws {
        self.storeFileURL = storeFileURL
        self.audioDirectoryURL = audioDirectoryURL
        self.fileManager = fileManager

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        try fileManager.createDirectory(at: storeFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: audioDirectoryURL, withIntermediateDirectories: true)

        let todayKey = Self.dateKey(for: now)
        if fileManager.fileExists(atPath: storeFileURL.path) {
            let data = try Data(contentsOf: storeFileURL)
            var loaded = try decoder.decode(SyncQueueSnapshot.self, from: data)
            if loaded.dailyStats.dateKey != todayKey {
                loaded.dailyStats = DailyAcousticStats(dateKey: todayKey)
            }
            // Recover any items left in `.uploading` state after an unexpected app termination.
            for idx in loaded.audioChunks.indices where loaded.audioChunks[idx].status == .uploading {
                loaded.audioChunks[idx].status = .pending
            }
            for idx in loaded.clips.indices where loaded.clips[idx].status == .uploading {
                loaded.clips[idx].status = .pending
            }
            for idx in loaded.highlights.indices where loaded.highlights[idx].status == .uploading {
                loaded.highlights[idx].status = .pending
            }
            self.snapshot = loaded
        } else {
            self.snapshot = SyncQueueSnapshot(dailyStats: DailyAcousticStats(dateKey: todayKey))
            try persistLocked()
        }
    }

    public static func dateKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    // MARK: - Queries

    public func currentSnapshot(now: Date = Date()) -> SyncQueueSnapshot {
        lock.lock()
        defer { lock.unlock() }
        rolloverDailyStatsIfNeededLocked(now: now)
        return snapshot
    }

    public func pendingAudioChunks() -> [ChunkQueueItem] {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.audioChunks.filter { $0.status == .pending || $0.status == .failed }
    }

    public func pendingClips() -> [ClipQueueItem] {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.clips.filter { $0.status == .pending || $0.status == .failed }
    }

    public func pendingHighlights() -> [HighlightQueueItem] {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.highlights.filter { $0.status == .pending || $0.status == .failed }
    }

    public var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        let a = snapshot.audioChunks.filter { $0.status != .uploaded }.count
        let c = snapshot.clips.filter { $0.status != .uploaded }.count
        let h = snapshot.highlights.filter { $0.status != .uploaded }.count
        return a + c + h
    }

    // MARK: - Daily Metrics

    public func recordSavedSilenceOnly(_ seconds: Double, now: Date = Date()) throws {
        guard seconds > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        rolloverDailyStatsIfNeededLocked(now: now)
        snapshot.dailyStats.savedSilenceSec += seconds
        try persistLocked()
    }

    // MARK: - Enqueue (Idempotent)

    /// Idempotently enqueues an audio chunk. Returns `true` if newly inserted, `false` if `chunkId` already existed.
    @discardableResult
    public func enqueueAudio(_ item: ChunkQueueItem, now: Date = Date()) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        rolloverDailyStatsIfNeededLocked(now: now)

        if snapshot.audioChunks.contains(where: { $0.chunkId == item.chunkId }) {
            return false
        }

        snapshot.audioChunks.append(item)
        snapshot.dailyStats.recordedSpeechSec += item.durationSec
        snapshot.dailyStats.savedSilenceSec += item.savedSilenceSec
        snapshot.dailyStats.chunksCount += 1
        if item.isHighlight {
            snapshot.dailyStats.highlightsCount += 1
        }
        try persistLocked()
        return true
    }

    /// Idempotently enqueues a video/web clip. Returns `true` if newly inserted, `false` if duplicate.
    @discardableResult
    public func enqueueClip(_ item: ClipQueueItem, now: Date = Date()) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        rolloverDailyStatsIfNeededLocked(now: now)

        if snapshot.clips.contains(where: { $0.clipId == item.clipId }) {
            return false
        }

        snapshot.clips.append(item)
        snapshot.dailyStats.clipsCount += 1
        try persistLocked()
        return true
    }

    /// Idempotently enqueues a standalone highlight event. Returns `true` if newly inserted.
    @discardableResult
    public func enqueueHighlight(_ item: HighlightQueueItem, now: Date = Date()) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        rolloverDailyStatsIfNeededLocked(now: now)

        if snapshot.highlights.contains(where: { $0.id == item.id }) {
            return false
        }

        snapshot.highlights.append(item)
        snapshot.dailyStats.highlightsCount += 1
        try persistLocked()
        return true
    }

    // MARK: - State Transitions

    public func markAudioUploading(chunkId: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.audioChunks.firstIndex(where: { $0.chunkId == chunkId }) else { return }
        snapshot.audioChunks[idx].status = .uploading
        snapshot.audioChunks[idx].lastError = nil
        try persistLocked()
    }

    /// Marks an audio chunk as uploaded and deletes its local `.m4a` file.
    /// Returns `true` if a local audio file existed and was deleted.
    @discardableResult
    public func markAudioUploaded(chunkId: UUID) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.audioChunks.firstIndex(where: { $0.chunkId == chunkId }) else {
            return false
        }
        snapshot.audioChunks[idx].status = .uploaded
        snapshot.audioChunks[idx].lastError = nil
        let fileURL = snapshot.audioChunks[idx].fileURL(in: audioDirectoryURL)
        var deletedFile = false
        if fileManager.fileExists(atPath: fileURL.path) {
            try fileManager.removeItem(at: fileURL)
            deletedFile = true
        }
        try persistLocked()
        return deletedFile
    }

    public func markAudioFailed(chunkId: UUID, error: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.audioChunks.firstIndex(where: { $0.chunkId == chunkId }) else { return }
        snapshot.audioChunks[idx].status = .failed
        snapshot.audioChunks[idx].retryCount += 1
        snapshot.audioChunks[idx].lastError = error
        try persistLocked()
    }

    public func markClipUploading(clipId: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.clips.firstIndex(where: { $0.clipId == clipId }) else { return }
        snapshot.clips[idx].status = .uploading
        snapshot.clips[idx].lastError = nil
        try persistLocked()
    }

    public func markClipUploaded(clipId: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.clips.firstIndex(where: { $0.clipId == clipId }) else { return }
        snapshot.clips[idx].status = .uploaded
        snapshot.clips[idx].lastError = nil
        try persistLocked()
    }

    public func markClipFailed(clipId: UUID, error: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.clips.firstIndex(where: { $0.clipId == clipId }) else { return }
        snapshot.clips[idx].status = .failed
        snapshot.clips[idx].retryCount += 1
        snapshot.clips[idx].lastError = error
        try persistLocked()
    }

    public func markHighlightUploaded(id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.highlights.firstIndex(where: { $0.id == id }) else { return }
        snapshot.highlights[idx].status = .uploaded
        snapshot.highlights[idx].lastError = nil
        try persistLocked()
    }

    public func markHighlightFailed(id: UUID, error: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.highlights.firstIndex(where: { $0.id == id }) else { return }
        snapshot.highlights[idx].status = .failed
        snapshot.highlights[idx].retryCount += 1
        snapshot.highlights[idx].lastError = error
        try persistLocked()
    }

    /// Removes a specific audio item and deletes any un-uploaded local `.m4a` file.
    public func removeAudio(chunkId: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        if let idx = snapshot.audioChunks.firstIndex(where: { $0.chunkId == chunkId }) {
            let fileURL = snapshot.audioChunks[idx].fileURL(in: audioDirectoryURL)
            if fileManager.fileExists(atPath: fileURL.path) {
                try fileManager.removeItem(at: fileURL)
            }
            snapshot.audioChunks.remove(at: idx)
            try persistLocked()
        }
    }

    public func removeClip(clipId: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        snapshot.clips.removeAll { $0.clipId == clipId }
        try persistLocked()
    }

    /// Prunes completed (`.uploaded`) records from the visible history while keeping pending/failed items intact.
    /// Also removes any orphaned `.m4a` files in `audioDirectoryURL` that are not referenced by pending/failed items.
    @discardableResult
    public func pruneUploadedAndOrphanFiles() throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        snapshot.audioChunks.removeAll { $0.status == .uploaded }
        snapshot.clips.removeAll { $0.status == .uploaded }
        snapshot.highlights.removeAll { $0.status == .uploaded }

        let activeNames = Set(snapshot.audioChunks.map { $0.fileName })
        var removedOrphans = 0
        if let files = try? fileManager.contentsOfDirectory(at: audioDirectoryURL, includingPropertiesForKeys: nil) {
            for fileURL in files where !activeNames.contains(fileURL.lastPathComponent) {
                try? fileManager.removeItem(at: fileURL)
                removedOrphans += 1
            }
        }
        try persistLocked()
        return removedOrphans
    }

    // MARK: - Private

    private func rolloverDailyStatsIfNeededLocked(now: Date) {
        let key = Self.dateKey(for: now)
        if snapshot.dailyStats.dateKey != key {
            snapshot.dailyStats = DailyAcousticStats(dateKey: key)
        }
    }

    private func persistLocked() throws {
        let data = try encoder.encode(snapshot)
        try data.write(to: storeFileURL, options: [.atomic])
    }
}
