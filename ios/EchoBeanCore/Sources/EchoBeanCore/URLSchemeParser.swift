import Foundation

/// Parsed payload for `echobean://clip?url=...&note=...&source=...`
public struct ClipURLPayload: Equatable, Sendable {
    public let url: String
    public let note: String
    public let sourceApp: String

    public init(url: String, note: String = "", sourceApp: String = "web") {
        self.url = url
        self.note = note
        self.sourceApp = sourceApp
    }
}

/// Parsed payload for `echobean://pair?host=...&port=...&token=...&name=...`
public struct PairURLPayload: Equatable, Sendable {
    public let host: String
    public let port: Int
    public let token: String
    public let name: String

    public init(host: String, port: Int = 8765, token: String = "", name: String = "") {
        self.host = host
        self.port = port
        self.token = token
        self.name = name.isEmpty ? host : name
    }
}

/// Parsed payload for `echobean://highlight?note=...`
public struct HighlightURLPayload: Equatable, Sendable {
    public let note: String

    public init(note: String = "") {
        self.note = note
    }
}

/// Routes supported by the `echobean://` URL scheme.
public enum EchoBeanRoute: Equatable, Sendable {
    case clip(ClipURLPayload)
    case pair(PairURLPayload)
    case highlight(HighlightURLPayload)
}

/// Link extracted from arbitrary share text or clipboard content (e.g., Douyin copy-paste).
public struct ExtractedClipLink: Equatable, Sendable {
    public let url: String
    public let sourceApp: String

    public init(url: String, sourceApp: String) {
        self.url = url
        self.sourceApp = sourceApp
    }
}

public enum URLParseError: Error, Equatable, LocalizedError {
    case invalidURL
    case unsupportedScheme(String)
    case unsupportedAction(String)
    case missingParameter(String)
    case invalidParameter(String, String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid EchoBean URL."
        case .unsupportedScheme(let scheme):
            return "Unsupported URL scheme: \(scheme)."
        case .unsupportedAction(let action):
            return "Unsupported EchoBean action: \(action)."
        case .missingParameter(let name):
            return "Missing required parameter: \(name)."
        case .invalidParameter(let name, let value):
            return "Invalid value '\(value)' for parameter '\(name)'."
        }
    }
}

/// Pure-Swift parser for `echobean://` URLs and clipboard/share-sheet video links.
public enum URLSchemeParser {
    public static let scheme = "echobean"
    public static let defaultPort = 8765

    /// Parses an `echobean://` URL string into a typed `EchoBeanRoute`.
    public static func parse(_ urlString: String) throws -> EchoBeanRoute {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw URLParseError.invalidURL
        }
        return try parse(url)
    }

    /// Parses an `echobean://` URL into a typed `EchoBeanRoute`.
    public static func parse(_ url: URL) throws -> EchoBeanRoute {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw URLParseError.invalidURL
        }
        let actualScheme = (components.scheme ?? "").lowercased()
        guard actualScheme == scheme else {
            throw URLParseError.unsupportedScheme(actualScheme)
        }

        let action = (components.host ?? components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased()
        guard !action.isEmpty else {
            throw URLParseError.unsupportedAction("")
        }

        let queryMap = Dictionary(
            (components.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") },
            uniquingKeysWith: { _, latest in latest }
        )

        switch action {
        case "clip":
            let rawURL = (queryMap["url"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawURL.isEmpty else {
                throw URLParseError.missingParameter("url")
            }
            let extracted = extractVideoLink(from: rawURL)
            let resolvedURL = extracted?.url ?? rawURL
            guard isValidWebURL(resolvedURL) else {
                throw URLParseError.invalidParameter("url", rawURL)
            }
            let explicitSource = (queryMap["source"] ?? queryMap["source_app"] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let sourceApp = explicitSource.isEmpty ? inferSourceApp(for: resolvedURL) : explicitSource
            let note = (queryMap["note"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .clip(ClipURLPayload(url: resolvedURL, note: note, sourceApp: sourceApp))

        case "pair":
            let host = (queryMap["host"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else {
                throw URLParseError.missingParameter("host")
            }
            let port: Int
            if let portStr = queryMap["port"], !portStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let parsedPort = Int(portStr.trimmingCharacters(in: .whitespacesAndNewlines)),
                      (1...65_535).contains(parsedPort) else {
                    throw URLParseError.invalidParameter("port", portStr)
                }
                port = parsedPort
            } else {
                port = defaultPort
            }
            let token = (queryMap["token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (queryMap["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .pair(PairURLPayload(host: host, port: port, token: token, name: name.isEmpty ? host : name))

        case "highlight":
            let note = (queryMap["note"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .highlight(HighlightURLPayload(note: note))

        default:
            throw URLParseError.unsupportedAction(action)
        }
    }

    /// Extracts the first `http://` or `https://` URL from mixed share text (e.g., Douyin / Xiaohongshu copy text)
    /// and classifies its platform (`douyin`, `youtube`, `bilibili`, `xiaohongshu`, or `web`).
    public static func extractVideoLink(from text: String) -> ExtractedClipLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let pattern = #"https?://[A-Za-z0-9._~:/?#@!$&'()*+,;=%-]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, options: [], range: range),
              let matchRange = Range(match.range, in: trimmed) else {
            return nil
        }

        var candidate = String(trimmed[matchRange])
        while let last = candidate.last, ",.;!?。，；！？".contains(last) {
            candidate.removeLast()
        }
        guard isValidWebURL(candidate) else { return nil }
        return ExtractedClipLink(url: candidate, sourceApp: inferSourceApp(for: candidate))
    }

    /// Infers `source_app` identifier matching backend expectations from URL host.
    public static func inferSourceApp(for urlString: String) -> String {
        guard let host = URL(string: urlString)?.host?.lowercased() else {
            return "web"
        }
        if host.contains("douyin.com") || host.contains("iesdouyin.com") {
            return "douyin"
        }
        if host.contains("youtube.com") || host.contains("youtu.be") {
            return "youtube"
        }
        if host.contains("bilibili.com") || host.contains("b23.tv") {
            return "bilibili"
        }
        if host.contains("xiaohongshu.com") || host.contains("xhslink.com") {
            return "xiaohongshu"
        }
        return "web"
    }

    private static func isValidWebURL(_ value: String) -> Bool {
        guard let parsed = URL(string: value),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = parsed.host,
              !host.isEmpty else {
            return false
        }
        return true
    }
}
