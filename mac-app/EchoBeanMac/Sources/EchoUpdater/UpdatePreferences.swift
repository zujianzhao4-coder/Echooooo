import Foundation

/// Persisted user preferences for Echooooo macOS OTA updates.
public final class UpdatePreferences: @unchecked Sendable {
    public enum Keys {
        public static let autoCheckEnabled = "echooooo.updater.autoCheckEnabled"
        public static let autoDownloadEnabled = "echooooo.updater.autoDownloadEnabled"
        public static let channel = "echooooo.updater.channel"
        public static let customFeedURL = "echooooo.updater.customFeedURL"
        public static let skippedVersion = "echooooo.updater.skippedVersion"
        public static let lastCheckedAt = "echooooo.updater.lastCheckedAt"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var autoCheckEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.autoCheckEnabled) == nil {
                return true
            }
            return defaults.bool(forKey: Keys.autoCheckEnabled)
        }
        set {
            defaults.set(newValue, forKey: Keys.autoCheckEnabled)
        }
    }

    public var autoDownloadEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.autoDownloadEnabled) == nil {
                return false
            }
            return defaults.bool(forKey: Keys.autoDownloadEnabled)
        }
        set {
            defaults.set(newValue, forKey: Keys.autoDownloadEnabled)
        }
    }

    public var channel: UpdateChannel {
        get {
            guard let raw = defaults.string(forKey: Keys.channel),
                  let parsed = UpdateChannel(rawValue: raw) else {
                return .stable
            }
            return parsed
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.channel)
        }
    }

    public var customFeedURLString: String {
        get {
            defaults.string(forKey: Keys.customFeedURL) ?? ""
        }
        set {
            defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.customFeedURL)
        }
    }

    public var skippedVersion: String {
        get {
            defaults.string(forKey: Keys.skippedVersion) ?? ""
        }
        set {
            defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.skippedVersion)
        }
    }

    public var lastCheckedAt: Date? {
        get {
            defaults.object(forKey: Keys.lastCheckedAt) as? Date
        }
        set {
            defaults.set(newValue, forKey: Keys.lastCheckedAt)
        }
    }

    public func isVersionSkipped(_ version: String) -> Bool {
        let skipped = skippedVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !skipped.isEmpty else { return false }
        return skipped == version.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves ordered feed URLs:
    /// 1. User-configured custom feed URL (if valid)
    /// 2. Bundle Info.plist configured feed URLs
    /// 3. Built-in canonical GitHub Releases feed URLs
    public func resolvedFeedURLs(bundle: Bundle = .main) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()

        func appendUnique(_ url: URL) {
            let key = url.absoluteString
            if !seen.contains(key) {
                seen.insert(key)
                result.append(url)
            }
        }

        let custom = customFeedURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty, let customURL = URL(string: custom) {
            appendUnique(customURL)
        }

        for configured in UpdateTrustAnchor.bundleConfiguredFeedURLs(channel: channel, bundle: bundle) {
            appendUnique(configured)
        }

        let builtIn = channel == .beta
            ? UpdateTrustAnchor.defaultBetaFeedURLStrings
            : UpdateTrustAnchor.defaultStableFeedURLStrings
        for raw in builtIn {
            if let url = URL(string: raw) {
                appendUnique(url)
            }
        }
        return result
    }
}
