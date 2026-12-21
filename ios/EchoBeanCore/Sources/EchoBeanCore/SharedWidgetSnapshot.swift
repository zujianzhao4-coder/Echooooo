import Foundation

/// Lightweight snapshot shared between the host iOS app and `EchoBeanWidget` when an App Group is configured.
/// Under $0 Free Personal Team signing (where App Groups are unavailable), `SharedWidgetSnapshotStore`
/// safely detects absence of the group container without logging sandbox errors and returns `nil`,
/// allowing widgets to render their evergreen Apple-native quick-launch layout cleanly.
public struct WidgetQuickSnapshot: Codable, Equatable, Sendable {
    public let dateKey: String
    public let todaySpeechSec: Double
    public let todayChunksCount: Int
    public let todayClipsCount: Int
    public let todayHighlightsCount: Int
    public let pendingSyncCount: Int
    public let isRecording: Bool
    public let lastSummaryTitle: String
    public let updatedAt: Date

    public init(
        dateKey: String,
        todaySpeechSec: Double = 0,
        todayChunksCount: Int = 0,
        todayClipsCount: Int = 0,
        todayHighlightsCount: Int = 0,
        pendingSyncCount: Int = 0,
        isRecording: Bool = false,
        lastSummaryTitle: String = "",
        updatedAt: Date = Date()
    ) {
        self.dateKey = dateKey
        self.todaySpeechSec = max(0, todaySpeechSec)
        self.todayChunksCount = max(0, todayChunksCount)
        self.todayClipsCount = max(0, todayClipsCount)
        self.todayHighlightsCount = max(0, todayHighlightsCount)
        self.pendingSyncCount = max(0, pendingSyncCount)
        self.isRecording = isRecording
        self.lastSummaryTitle = lastSummaryTitle
        self.updatedAt = updatedAt
    }

    public var formattedSpeechMinutes: String {
        let totalMinutes = Int((todaySpeechSec / 60.0).rounded())
        if totalMinutes <= 0 {
            let secs = Int(todaySpeechSec.rounded())
            return secs > 0 ? "\(secs)s" : "0m"
        }
        return "\(totalMinutes)m"
    }

    /// Returns `true` when this snapshot belongs to the calendar day of `date`.
    public func isSameDay(as date: Date = Date()) -> Bool {
        dateKey == SyncQueueStore.dateKey(for: date)
    }
}

/// Optional App-Group-backed reader/writer that degrades gracefully with zero errors on free personal signing.
public enum SharedWidgetSnapshotStore {
    public static let defaultAppGroupIdentifier = "group.com.echobean.shared"
    private static let storageKey = "echobean.widget.quick_snapshot.v1"

    /// Resolves the configured App Group identifier if present in Info.plist (`ECHO_APP_GROUP_ID`) or fallback default,
    /// returning a non-nil `URL` ONLY when the process actually possesses the App Group entitlement.
    public static func availableContainerURL(
        appGroupIdentifier: String? = nil,
        fileManager: FileManager = .default
    ) -> (groupID: String, url: URL)? {
        let candidate = (appGroupIdentifier ?? configuredGroupIDFromBundle())
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }
        guard let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: candidate) else {
            return nil
        }
        return (candidate, url)
    }

    /// Writes the latest widget snapshot if and only if an App Group container is actively entitled.
    @discardableResult
    public static func save(
        _ snapshot: WidgetQuickSnapshot,
        appGroupIdentifier: String? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let available = availableContainerURL(appGroupIdentifier: appGroupIdentifier, fileManager: fileManager),
              let defaults = UserDefaults(suiteName: available.groupID) else {
            return false
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return false }
        defaults.set(data, forKey: storageKey)
        return true
    }

    /// Reads the latest widget snapshot when an App Group container is entitled; otherwise returns `nil`.
    public static func load(
        appGroupIdentifier: String? = nil,
        fileManager: FileManager = .default
    ) -> WidgetQuickSnapshot? {
        guard let available = availableContainerURL(appGroupIdentifier: appGroupIdentifier, fileManager: fileManager),
              let defaults = UserDefaults(suiteName: available.groupID),
              let data = defaults.data(forKey: storageKey) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetQuickSnapshot.self, from: data)
    }

    private static func configuredGroupIDFromBundle() -> String {
        if let configured = Bundle.main.object(forInfoDictionaryKey: "ECHO_APP_GROUP_ID") as? String,
           !configured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return configured
        }
        return defaultAppGroupIdentifier
    }
}
