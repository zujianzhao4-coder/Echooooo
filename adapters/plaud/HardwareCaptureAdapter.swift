import Foundation

/// Recording mode reported by hardware capture accessories such as Plaud Note.
public enum HardwareCaptureMode: String, Codable, Sendable {
    case ambient
    case call
}

/// Transport channel used between hardware and the EchoBean host.
public enum HardwareTransport: String, Codable, Sendable {
    case wifi
    case bleRelay = "ble_relay"
    case usb
    case folder
}

/// Metadata describing a discovered or bound capture device.
public struct HardwareDeviceDescriptor: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let vendor: String
    public let name: String
    public let firmwareVersion: String
    public let batteryPct: Int?
    public let storageFreeMB: Double?
    public let transport: HardwareTransport

    public init(
        id: String,
        vendor: String,
        name: String,
        firmwareVersion: String = "",
        batteryPct: Int? = nil,
        storageFreeMB: Double? = nil,
        transport: HardwareTransport = .wifi
    ) {
        self.id = id
        self.vendor = vendor
        self.name = name
        self.firmwareVersion = firmwareVersion
        self.batteryPct = batteryPct
        self.storageFreeMB = storageFreeMB
        self.transport = transport
    }
}

/// Recording file metadata stored on the hardware device prior to Wi-Fi fast transfer.
public struct HardwareAudioFile: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let deviceId: String
    public let fileName: String
    public let codec: String
    public let durationSec: Double
    public let sizeBytes: Int64
    public let recordedAtISO8601: String
    public let captureMode: HardwareCaptureMode
    public let isHighlight: Bool
    public let highlightNote: String

    public init(
        id: String,
        deviceId: String,
        fileName: String,
        codec: String,
        durationSec: Double,
        sizeBytes: Int64,
        recordedAtISO8601: String,
        captureMode: HardwareCaptureMode = .ambient,
        isHighlight: Bool = false,
        highlightNote: String = ""
    ) {
        self.id = id
        self.deviceId = deviceId
        self.fileName = fileName
        self.codec = codec
        self.durationSec = durationSec
        self.sizeBytes = sizeBytes
        self.recordedAtISO8601 = recordedAtISO8601
        self.captureMode = captureMode
        self.isHighlight = isHighlight
        self.highlightNote = highlightNote
    }
}

/// Durable receipt returned by EchoBean `/api/ingest/file` confirming SQLite commit before cleanup.
public struct TransferReceipt: Codable, Hashable, Sendable {
    public let hardwareFileId: String
    public let segmentId: String
    public let taskId: String
    public let status: String
    public let duplicate: Bool
    public let safeToDelete: Bool
    public let localFileURL: URL?
    public let transferredAtISO8601: String

    public init(
        hardwareFileId: String,
        segmentId: String,
        taskId: String,
        status: String,
        duplicate: Bool,
        safeToDelete: Bool,
        localFileURL: URL? = nil,
        transferredAtISO8601: String
    ) {
        self.hardwareFileId = hardwareFileId
        self.segmentId = segmentId
        self.taskId = taskId
        self.status = status
        self.duplicate = duplicate
        self.safeToDelete = safeToDelete
        self.localFileURL = localFileURL
        self.transferredAtISO8601 = transferredAtISO8601
    }
}

public enum HardwareCaptureAdapterError: Error, LocalizedError, Sendable {
    case partnerCredentialsMissing
    case deviceNotBound(String)
    case transferFailed(String)
    case cleanupRejectedUncommitted(String)

    public var errorDescription: String? {
        switch self {
        case .partnerCredentialsMissing:
            return "Partner credentials are not configured; use Track B Watch Folder or configure PartnerConfig.xcconfig."
        case .deviceNotBound(let id):
            return "Hardware device is not bound: \(id)"
        case .transferFailed(let detail):
            return "Wi-Fi fast transfer failed: \(detail)"
        case .cleanupRejectedUncommitted(let fileId):
            return "Refusing hardware cleanup because EchoBean has not committed safe_to_delete for \(fileId)"
        }
    }
}

/// Vendor-neutral adapter contract for Plaud Partner SDK and future hardware capture bridges.
///
/// Closed-source vendor binaries (.xcframework / .framework / .aar) are never committed to EchoBean;
/// concrete Partner SDK implementations conform to this protocol inside private partner builds.
public protocol HardwareCaptureAdapter: Sendable {
    var vendorId: String { get }

    func scan(timeout: TimeInterval) async throws -> [HardwareDeviceDescriptor]
    func bind(device: HardwareDeviceDescriptor) async throws -> HardwareDeviceDescriptor
    func listFiles(from device: HardwareDeviceDescriptor) async throws -> [HardwareAudioFile]
    func pullViaWiFi(
        _ file: HardwareAudioFile,
        from device: HardwareDeviceDescriptor,
        to destinationDir: URL
    ) async throws -> URL
    func ackCleanup(
        files: [HardwareAudioFile],
        on device: HardwareDeviceDescriptor,
        receipts: [TransferReceipt]
    ) async throws
}
