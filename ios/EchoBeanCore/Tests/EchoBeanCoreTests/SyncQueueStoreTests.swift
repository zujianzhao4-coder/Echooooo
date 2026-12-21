import Foundation
import Testing
@testable import EchoBeanCore

@Suite("SyncQueueStore Tests")
struct SyncQueueStoreTests {
    private func makeTempPaths() -> (tempDir: URL, storeURL: URL, audioDir: URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoBeanCoreTests-\(UUID().uuidString)", isDirectory: true)
        let storeURL = tempDir.appendingPathComponent("sync_queue.json")
        let audioDir = tempDir.appendingPathComponent("audio_chunks", isDirectory: true)
        return (tempDir, storeURL, audioDir)
    }

    @Test("Idempotent enqueue and JSON persistence across reloads")
    func idempotentEnqueueAndPersistenceAcrossReloads() throws {
        let paths = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: paths.tempDir) }

        let now = Date()
        let store = try SyncQueueStore(storeFileURL: paths.storeURL, audioDirectoryURL: paths.audioDir, now: now)

        let chunkId = UUID()
        let audioFile = paths.audioDir.appendingPathComponent("\(chunkId.uuidString).m4a")
        try Data("fake-m4a".utf8).write(to: audioFile)

        let item = ChunkQueueItem(
            chunkId: chunkId,
            fileName: audioFile.lastPathComponent,
            recordedAt: now,
            durationSec: 18.5,
            savedSilenceSec: 42.0,
            isHighlight: true,
            highlightNote: "架构讨论"
        )

        #expect(try store.enqueueAudio(item, now: now))
        #expect(try !store.enqueueAudio(item, now: now))

        let clip = ClipQueueItem(url: "https://youtu.be/abc", sourceApp: "youtube", note: "演讲")
        #expect(try store.enqueueClip(clip, now: now))
        #expect(try !store.enqueueClip(clip, now: now))

        let reloaded = try SyncQueueStore(storeFileURL: paths.storeURL, audioDirectoryURL: paths.audioDir, now: now)
        let snapshot = reloaded.currentSnapshot(now: now)
        #expect(snapshot.audioChunks.count == 1)
        #expect(snapshot.clips.count == 1)
        #expect(abs(snapshot.dailyStats.recordedSpeechSec - 18.5) < 0.001)
        #expect(abs(snapshot.dailyStats.savedSilenceSec - 42.0) < 0.001)
        #expect(snapshot.dailyStats.chunksCount == 1)
        #expect(snapshot.dailyStats.clipsCount == 1)
        #expect(snapshot.dailyStats.highlightsCount == 1)
    }

    @Test("Mark audio uploaded deletes local file only after confirmation")
    func markAudioUploadedDeletesLocalFileOnlyAfterConfirmation() throws {
        let paths = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: paths.tempDir) }

        let now = Date()
        let store = try SyncQueueStore(storeFileURL: paths.storeURL, audioDirectoryURL: paths.audioDir, now: now)

        let chunkId = UUID()
        let audioFile = paths.audioDir.appendingPathComponent("\(chunkId.uuidString).m4a")
        try Data("fake-m4a-bytes".utf8).write(to: audioFile)

        try store.enqueueAudio(ChunkQueueItem(
            chunkId: chunkId,
            fileName: audioFile.lastPathComponent,
            recordedAt: now,
            durationSec: 10,
            savedSilenceSec: 20
        ), now: now)

        try store.markAudioUploading(chunkId: chunkId)
        try store.markAudioFailed(chunkId: chunkId, error: "Connection refused")
        #expect(FileManager.default.fileExists(atPath: audioFile.path))
        #expect(store.pendingAudioChunks().first?.retryCount == 1)

        let deleted = try store.markAudioUploaded(chunkId: chunkId)
        #expect(deleted)
        #expect(!FileManager.default.fileExists(atPath: audioFile.path))
        #expect(store.pendingAudioChunks().isEmpty)
    }

    @Test("Prune uploaded records and orphan files keeps pending items intact")
    func pruneUploadedAndOrphanFilesKeepsPendingIntact() throws {
        let paths = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: paths.tempDir) }

        let now = Date()
        let store = try SyncQueueStore(storeFileURL: paths.storeURL, audioDirectoryURL: paths.audioDir, now: now)

        let uploadedId = UUID()
        let pendingId = UUID()
        let pendingFile = paths.audioDir.appendingPathComponent("\(pendingId.uuidString).m4a")
        let orphanFile = paths.audioDir.appendingPathComponent("orphan.m4a")
        try Data("pending".utf8).write(to: pendingFile)
        try Data("orphan".utf8).write(to: orphanFile)

        try store.enqueueAudio(ChunkQueueItem(
            chunkId: uploadedId,
            fileName: "\(uploadedId.uuidString).m4a",
            recordedAt: now,
            durationSec: 5,
            savedSilenceSec: 5
        ), now: now)
        try store.markAudioUploaded(chunkId: uploadedId)

        try store.enqueueAudio(ChunkQueueItem(
            chunkId: pendingId,
            fileName: pendingFile.lastPathComponent,
            recordedAt: now,
            durationSec: 8,
            savedSilenceSec: 12
        ), now: now)

        let removedOrphans = try store.pruneUploadedAndOrphanFiles()
        #expect(removedOrphans == 1)
        #expect(!FileManager.default.fileExists(atPath: orphanFile.path))
        #expect(FileManager.default.fileExists(atPath: pendingFile.path))
        #expect(store.currentSnapshot(now: now).audioChunks.count == 1)
    }

    @Test("Uploading items recover to pending on restart")
    func uploadingItemsRecoverToPendingOnRestart() throws {
        let paths = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: paths.tempDir) }

        let now = Date()
        let store = try SyncQueueStore(storeFileURL: paths.storeURL, audioDirectoryURL: paths.audioDir, now: now)
        let chunkId = UUID()
        try store.enqueueAudio(ChunkQueueItem(
            chunkId: chunkId,
            fileName: "\(chunkId.uuidString).m4a",
            recordedAt: now,
            durationSec: 12,
            savedSilenceSec: 30
        ), now: now)
        try store.markAudioUploading(chunkId: chunkId)

        let restarted = try SyncQueueStore(storeFileURL: paths.storeURL, audioDirectoryURL: paths.audioDir, now: now)
        #expect(restarted.pendingAudioChunks().count == 1)
        #expect(restarted.pendingAudioChunks().first?.status == .pending)
    }

    @Test("ChunkQueueItem session fields persist and decode backwards-compatibly")
    func chunkQueueItemSessionFieldsAndBackwardCompatibility() throws {
        let paths = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: paths.tempDir) }

        let now = Date()
        let store = try SyncQueueStore(storeFileURL: paths.storeURL, audioDirectoryURL: paths.audioDir, now: now)
        let chunkId = UUID()
        let item = ChunkQueueItem(
            chunkId: chunkId,
            fileName: "\(chunkId.uuidString).m4a",
            recordedAt: now,
            durationSec: 4.5,
            savedSilenceSec: 0,
            sessionId: "sess_001",
            sessionLabel: "会议",
            forceTranscribe: true
        )
        #expect(try store.enqueueAudio(item, now: now))

        let reloaded = try SyncQueueStore(storeFileURL: paths.storeURL, audioDirectoryURL: paths.audioDir, now: now)
        let loadedItem = reloaded.currentSnapshot(now: now).audioChunks.first
        #expect(loadedItem?.sessionId == "sess_001")
        #expect(loadedItem?.sessionLabel == "会议")
        #expect(loadedItem?.forceTranscribe == true)

        // Verify legacy JSON without sessionId / sessionLabel / forceTranscribe still decodes cleanly.
        let legacyJSON = """
        {
          "audioChunks": [{
            "chunkId": "11111111-1111-1111-1111-111111111111",
            "createdAt": "2026-12-14T00:00:00Z",
            "deviceName": "iPhone",
            "durationSec": 3.2,
            "fileName": "legacy.m4a",
            "highlightNote": "",
            "isHighlight": false,
            "recordedAt": "2026-12-14T00:00:00Z",
            "retryCount": 0,
            "savedSilenceSec": 1.0,
            "status": "pending"
          }],
          "clips": [],
          "dailyStats": {
            "chunksCount": 1,
            "clipsCount": 0,
            "dateKey": "2026-12-14",
            "highlightsCount": 0,
            "recordedSpeechSec": 3.2,
            "savedSilenceSec": 1.0
          },
          "highlights": []
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedLegacy = try decoder.decode(SyncQueueSnapshot.self, from: legacyJSON)
        #expect(decodedLegacy.audioChunks.count == 1)
        #expect(decodedLegacy.audioChunks[0].sessionId == nil)
        #expect(decodedLegacy.audioChunks[0].sessionLabel == nil)
        #expect(decodedLegacy.audioChunks[0].forceTranscribe == nil)
    }

    @Test("Prune and recover never delete live temporary recording files, and permanent missing-file failures stop retrying")
    func liveTempFileProtectionAndPermanentFailureIsolation() throws {
        let paths = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: paths.tempDir) }

        let now = Date()
        let store = try SyncQueueStore(storeFileURL: paths.storeURL, audioDirectoryURL: paths.audioDir, now: now)

        let liveTmp = AtomicAudioFileNaming.temporaryURL(in: paths.audioDir, finalFileName: "live-recording.m4a")
        let staleTmp = AtomicAudioFileNaming.temporaryURL(in: paths.audioDir, finalFileName: "stale-crash.m4a")
        try Data("active-recording".utf8).write(to: liveTmp)
        try Data("stale".utf8).write(to: staleTmp)

        // Prune must NEVER touch `.tmp.m4a` files!
        let pruned = try store.pruneUploadedAndOrphanFiles()
        #expect(pruned == 0)
        #expect(FileManager.default.fileExists(atPath: liveTmp.path))

        // Startup recovery with excluded active temp file purges only stale temp file!
        let recovery = store.recoverOrphanedAudioFiles(
            deviceName: "Leo",
            excludingTempFileNames: [liveTmp.lastPathComponent],
            now: now
        )
        #expect(recovery.purgedTempCount == 1)
        #expect(FileManager.default.fileExists(atPath: liveTmp.path))
        #expect(!FileManager.default.fileExists(atPath: staleTmp.path))

        // Permanent failure stops infinite retry loop and excludes from pendingCount.
        let missingId = UUID()
        #expect(!store.hasAudioChunk(chunkId: missingId))
        try store.enqueueAudio(ChunkQueueItem(
            chunkId: missingId,
            fileName: "\(missingId.uuidString).m4a",
            recordedAt: now,
            durationSec: 6.0,
            savedSilenceSec: 0
        ), now: now)
        #expect(store.hasAudioChunk(chunkId: missingId))
        #expect(store.pendingCount == 1)

        try store.markAudioPermanentlyFailed(chunkId: missingId, error: "本地音频文件缺失")
        #expect(store.pendingAudioChunks().isEmpty)
        #expect(store.pendingCount == 0)

        // Highlight uploading transition & recent clip dedup query
        let hl = HighlightQueueItem(timestamp: now, note: "关键结论")
        try store.enqueueHighlight(hl, now: now)
        try store.markHighlightUploading(id: hl.id)
        #expect(store.currentSnapshot(now: now).highlights.first?.status == .uploading)

        let clip = ClipQueueItem(url: "https://youtu.be/dup123", sourceApp: "youtube", clippedAt: now)
        try store.enqueueClip(clip, now: now)
        #expect(store.hasRecentClip(url: "https://youtu.be/dup123", within: 5.0, now: now.addingTimeInterval(2)))
        #expect(!store.hasRecentClip(url: "https://youtu.be/dup123", within: 5.0, now: now.addingTimeInterval(10)))
    }

    @Test("Orphan recovery parses prefixed UUIDs without duplicates, honors provider exclusion, and supports flac/qta/mp4")
    func orphanRecoveryPrefixedUUIDDedupAndExtendedFormats() throws {
        let paths = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: paths.tempDir) }

        let now = Date()
        let store = try SyncQueueStore(storeFileURL: paths.storeURL, audioDirectoryURL: paths.audioDir, now: now)

        // Pre-existing watch item whose UUID matches a prefixed file on disk (even if filename differs in casing/ext).
        let existingWatchId = UUID()
        let existingWatchName = "watch_\(existingWatchId.uuidString.lowercased()).m4a"
        try Data(repeating: 0x11, count: 2048).write(to: paths.audioDir.appendingPathComponent(existingWatchName))
        try store.enqueueAudio(ChunkQueueItem(
            chunkId: existingWatchId,
            fileName: "other_alias.m4a",
            recordedAt: now,
            durationSec: 3.0,
            savedSilenceSec: 0
        ), now: now)

        // Unregistered prefixed orphans across watch_, passport_ble_, safety_, import_ and flac/qta/mp4 extensions.
        let bleId = UUID()
        let safetyId = UUID()
        let importId = UUID()
        try Data(repeating: 0x22, count: 2048).write(to: paths.audioDir.appendingPathComponent("passport_ble_\(bleId.uuidString.lowercased()).flac"))
        try Data(repeating: 0x33, count: 2048).write(to: paths.audioDir.appendingPathComponent("safety_\(safetyId.uuidString.lowercased()).qta"))
        try Data(repeating: 0x44, count: 2048).write(to: paths.audioDir.appendingPathComponent("import_\(importId.uuidString.lowercased()).mp4"))

        // Live temp file protected dynamically via provider closure.
        let liveTmp = AtomicAudioFileNaming.temporaryURL(in: paths.audioDir, finalFileName: "live.m4a")
        try Data(repeating: 0x55, count: 1024).write(to: liveTmp)

        let res = store.recoverOrphanedAudioFiles(
            deviceName: "iPhone",
            excludingTempFileNamesProvider: { [liveTmp.lastPathComponent] },
            now: now
        )
        #expect(res.purgedTempCount == 0)
        #expect(FileManager.default.fileExists(atPath: liveTmp.path))
        #expect(res.recoveredCount == 3)
        let ids = Set(store.pendingAudioChunks().map(\.chunkId))
        #expect(ids.contains(existingWatchId))
        #expect(ids.contains(bleId))
        #expect(ids.contains(safetyId))
        #expect(ids.contains(importId))
        #expect(store.pendingAudioChunks().count == 4)
    }
}
