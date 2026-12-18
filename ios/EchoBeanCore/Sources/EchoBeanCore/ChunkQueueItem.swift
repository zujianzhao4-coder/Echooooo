import Foundation

/// Synchronization state for offline-queued audio chunks, clip links, and highlights.
public enum SyncItemStatus: String, Codable, Equatable, Sendable {
    case pending
    case uploading
    case uploaded
    case failed
}

/// Offline queue entry representing a VAD-segmented `.m4a` audio recording chunk.
public struct ChunkQueueItem: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID { chunkId }

    public let chunkId: UUID
    public let fileName: String
    public let recordedAt: Date
    public let durationSec: Double
    public let savedSilenceSec: Double
    public var isHighlight: Bool
    public var highlightNote: String
    public let deviceName: String
    public var deviceType: String?
    public var status: SyncItemStatus
    public var retryCount: Int
    public var isPermanentFailure: Bool?
    public var lastError: String?
    public let createdAt: Date
    public var sessionId: String?
    public var sessionLabel: String?
    public var forceTranscribe: Bool?
    public var deviceId: String?
    public var transport: String?
    public var externalChunkId: String?
    public var seq: Int?
    public var batteryPct: Int?
    public var firmwareVersion: String?

    public init(
        chunkId: UUID = UUID(),
        fileName: String,
        recordedAt: Date = Date(),
        durationSec: Double,
        savedSilenceSec: Double,
        isHighlight: Bool = false,
        highlightNote: String = "",
        deviceName: String = "iPhone",
        deviceType: String? = nil,
        status: SyncItemStatus = .pending,
        retryCount: Int = 0,
        isPermanentFailure: Bool? = nil,
        lastError: String? = nil,
        createdAt: Date = Date(),
        sessionId: String? = nil,
        sessionLabel: String? = nil,
        forceTranscribe: Bool? = nil,
        deviceId: String? = nil,
        transport: String? = nil,
        externalChunkId: String? = nil,
        seq: Int? = nil,
        batteryPct: Int? = nil,
        firmwareVersion: String? = nil
    ) {
        self.chunkId = chunkId
        self.fileName = fileName
        self.recordedAt = recordedAt
        self.durationSec = max(0, durationSec)
        self.savedSilenceSec = max(0, savedSilenceSec)
        self.isHighlight = isHighlight
        self.highlightNote = highlightNote
        self.deviceName = deviceName
        self.deviceType = deviceType
        self.status = status
        self.retryCount = retryCount
        self.isPermanentFailure = isPermanentFailure
        self.lastError = lastError
        self.createdAt = createdAt
        self.sessionId = sessionId
        self.sessionLabel = sessionLabel
        self.forceTranscribe = forceTranscribe
        self.deviceId = deviceId
        self.transport = transport
        self.externalChunkId = externalChunkId
        self.seq = seq
        self.batteryPct = batteryPct
        self.firmwareVersion = firmwareVersion
    }

    public func fileURL(in audioDirectory: URL) -> URL {
        audioDirectory.appendingPathComponent(fileName, isDirectory: false)
    }
}

/// Offline queue entry representing a shared or pasted video/web clip URL.
public struct ClipQueueItem: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID { clipId }

    public let clipId: UUID
    public let url: String
    public let sourceApp: String
    public var note: String
    public let clippedAt: Date
    public var status: SyncItemStatus
    public var retryCount: Int
    public var lastError: String?

    public init(
        clipId: UUID = UUID(),
        url: String,
        sourceApp: String,
        note: String = "",
        clippedAt: Date = Date(),
        status: SyncItemStatus = .pending,
        retryCount: Int = 0,
        lastError: String? = nil
    ) {
        self.clipId = clipId
        self.url = url
        self.sourceApp = sourceApp
        self.note = note
        self.clippedAt = clippedAt
        self.status = status
        self.retryCount = retryCount
        self.lastError = lastError
    }
}

/// Offline queue entry representing a standalone timestamped highlight marker (`POST /api/highlight`).
public struct HighlightQueueItem: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public var note: String
    public var status: SyncItemStatus
    public var retryCount: Int
    public var lastError: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        note: String = "",
        status: SyncItemStatus = .pending,
        retryCount: Int = 0,
        lastError: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.note = note
        self.status = status
        self.retryCount = retryCount
        self.lastError = lastError
    }
}

/// Persistent daily acoustic metrics shown on the main dashboard.
public struct DailyAcousticStats: Codable, Equatable, Sendable {
    public var dateKey: String
    public var recordedSpeechSec: Double
    public var savedSilenceSec: Double
    public var chunksCount: Int
    public var clipsCount: Int
    public var highlightsCount: Int

    public init(
        dateKey: String,
        recordedSpeechSec: Double = 0,
        savedSilenceSec: Double = 0,
        chunksCount: Int = 0,
        clipsCount: Int = 0,
        highlightsCount: Int = 0
    ) {
        self.dateKey = dateKey
        self.recordedSpeechSec = recordedSpeechSec
        self.savedSilenceSec = savedSilenceSec
        self.chunksCount = chunksCount
        self.clipsCount = clipsCount
        self.highlightsCount = highlightsCount
    }
}
