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
    public let hasExplicitPort: Bool

    public init(
        host: String,
        port: Int = 8765,
        token: String = "",
        name: String = "",
        hasExplicitPort: Bool = false
    ) {
        self.host = host
        self.port = port
        self.token = token
        self.name = name.isEmpty ? host : name
        self.hasExplicitPort = hasExplicitPort
    }

    public static func == (lhs: PairURLPayload, rhs: PairURLPayload) -> Bool {
        lhs.host == rhs.host
            && lhs.port == rhs.port
            && lhs.token == rhs.token
            && lhs.name == rhs.name
    }
}

/// Normalized HTTP / WebSocket endpoint resolved from user input or pairing payload.
public struct ResolvedEndpoint: Equatable, Sendable {
    public let scheme: String
    public let host: String
    public let port: Int?
    public let basePath: String
    public let hasExplicitPort: Bool

    public var webSocketScheme: String {
        scheme == "https" ? "wss" : "ws"
    }

    public var authority: String {
        if let port {
            return "\(host):\(port)"
        }
        return host
    }

    public var baseURLString: String {
        "\(scheme)://\(authority)\(basePath)"
    }

    public var webSocketBaseURLString: String {
        "\(webSocketScheme)://\(authority)\(basePath)"
    }

    public var displayLabel: String {
        if scheme == "https" {
            return baseURLString
        }
        if basePath.isEmpty {
            return authority
        }
        return baseURLString
    }
}

/// Pure-Swift URL resolver supporting LAN IPv4/IPv6, `host:port`, `http://`, `https://`, `ws://`, `wss://`, and `*.ts.net`.
public enum EndpointURLResolver {
    public static func isTailscaleDomain(_ host: String) -> Bool {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "ts.net" || lower.hasSuffix(".ts.net")
    }

    public static func resolve(
        host rawHost: String,
        port: Int? = nil,
        explicitPort: Bool = false
    ) -> ResolvedEndpoint? {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        let detectedScheme: String?
        let normalizedForParsing: String

        if lower.hasPrefix("https://") {
            detectedScheme = "https"
            normalizedForParsing = trimmed
        } else if lower.hasPrefix("wss://") {
            detectedScheme = "https"
            normalizedForParsing = "https://" + String(trimmed.dropFirst(6))
        } else if lower.hasPrefix("http://") {
            detectedScheme = "http"
            normalizedForParsing = trimmed
        } else if lower.hasPrefix("ws://") {
            detectedScheme = "http"
            normalizedForParsing = "http://" + String(trimmed.dropFirst(5))
        } else if trimmed.contains("://") {
            return nil
        } else {
            detectedScheme = nil
            // Bracket bare IPv6 literals such as "::1" or "fd7a:115c:a1e0::1"
            let colonCount = trimmed.filter { $0 == ":" }.count
            if colonCount >= 2 && !trimmed.hasPrefix("[") && !trimmed.contains("/") {
                normalizedForParsing = "http://[\(trimmed)]"
            } else {
                normalizedForParsing = "http://\(trimmed)"
            }
        }

        guard let comps = URLComponents(string: normalizedForParsing),
              let parsedHostRaw = comps.host,
              !parsedHostRaw.isEmpty,
              !parsedHostRaw.contains(where: { $0.isWhitespace }) else {
            return nil
        }

        let formattedHost = parsedHostRaw.contains(":") && !parsedHostRaw.hasPrefix("[")
            ? "[\(parsedHostRaw)]"
            : parsedHostRaw

        var cleanBasePath = comps.percentEncodedPath
        while cleanBasePath.hasSuffix("/") {
            cleanBasePath.removeLast()
        }

        let embeddedPort = comps.port
        let validProvidedPort = port.flatMap { (1...65_535).contains($0) ? $0 : nil }

        if let explicitScheme = detectedScheme {
            let finalPort: Int?
            let resolvedExplicitPort: Bool
            if let embedded = embeddedPort, (1...65_535).contains(embedded) {
                resolvedExplicitPort = true
                let isStandard = (explicitScheme == "https" && embedded == 443)
                    || (explicitScheme == "http" && embedded == 80)
                finalPort = isStandard ? nil : embedded
            } else if explicitScheme == "https" {
                if explicitPort, let p = validProvidedPort {
                    resolvedExplicitPort = true
                    finalPort = (p == 443) ? nil : p
                } else if let p = validProvidedPort, p != URLSchemeParser.defaultPort, p != 443 {
                    resolvedExplicitPort = true
                    finalPort = p
                } else {
                    resolvedExplicitPort = false
                    finalPort = nil
                }
            } else {
                // http:// or ws:// without embedded port
                if explicitPort, let p = validProvidedPort {
                    resolvedExplicitPort = true
                    finalPort = (p == 80) ? nil : p
                } else if let p = validProvidedPort {
                    resolvedExplicitPort = false
                    finalPort = (p == 80) ? nil : p
                } else {
                    resolvedExplicitPort = false
                    finalPort = nil
                }
            }

            return ResolvedEndpoint(
                scheme: explicitScheme,
                host: formattedHost,
                port: finalPort,
                basePath: cleanBasePath,
                hasExplicitPort: resolvedExplicitPort
            )
        }

        // Bare host / IP / host:port / *.ts.net
        let isTailscale = isTailscaleDomain(parsedHostRaw)
        let resolvedScheme: String
        let finalPort: Int?
        let resolvedExplicitPort: Bool

        if let embedded = embeddedPort, (1...65_535).contains(embedded) {
            resolvedExplicitPort = true
            if embedded == 443 || (isTailscale && embedded == 8443) {
                resolvedScheme = "https"
                finalPort = (embedded == 443) ? nil : embedded
            } else {
                resolvedScheme = "http"
                finalPort = (embedded == 80) ? nil : embedded
            }
        } else if isTailscale {
            if let p = validProvidedPort {
                if p == 443 {
                    resolvedScheme = "https"
                    finalPort = nil
                    resolvedExplicitPort = explicitPort
                } else if explicitPort {
                    resolvedScheme = (p == 8443) ? "https" : "http"
                    finalPort = (p == 80) ? nil : p
                    resolvedExplicitPort = true
                } else if p != URLSchemeParser.defaultPort {
                    resolvedScheme = (p == 8443) ? "https" : "http"
                    finalPort = (p == 80) ? nil : p
                    resolvedExplicitPort = true
                } else {
                    resolvedScheme = "http"
                    finalPort = p
                    resolvedExplicitPort = false
                }
            } else {
                resolvedScheme = "https"
                finalPort = nil
                resolvedExplicitPort = false
            }
        } else if let p = validProvidedPort {
            if p == 443 {
                resolvedScheme = "https"
                finalPort = nil
            } else {
                resolvedScheme = "http"
                finalPort = (p == 80) ? nil : p
            }
            resolvedExplicitPort = explicitPort
        } else {
            resolvedScheme = "http"
            finalPort = nil
            resolvedExplicitPort = false
        }

        return ResolvedEndpoint(
            scheme: resolvedScheme,
            host: formattedHost,
            port: finalPort,
            basePath: cleanBasePath,
            hasExplicitPort: resolvedExplicitPort
        )
    }

    public static func buildHTTPURL(
        host: String,
        port: Int? = nil,
        explicitPort: Bool = false,
        path: String
    ) -> URL? {
        guard let resolved = resolve(host: host, port: port, explicitPort: explicitPort) else {
            return nil
        }
        return buildURL(base: resolved.baseURLString, path: path)
    }

    public static func buildWebSocketURL(
        host: String,
        port: Int? = nil,
        explicitPort: Bool = false,
        path: String
    ) -> URL? {
        guard let resolved = resolve(host: host, port: port, explicitPort: explicitPort) else {
            return nil
        }
        return buildURL(base: resolved.webSocketBaseURLString, path: path)
    }

    public static func displayLabel(
        host: String,
        port: Int? = nil,
        explicitPort: Bool = false
    ) -> String {
        resolve(host: host, port: port, explicitPort: explicitPort)?.displayLabel ?? host
    }

    private static func buildURL(base: String, path: String) -> URL? {
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPath.isEmpty {
            return URL(string: base)
        }
        let normalizedPath = trimmedPath.hasPrefix("/") ? trimmedPath : "/\(trimmedPath)"
        return URL(string: base + normalizedPath)
    }
}

/// Parsed payload for `echobean://record?source=...`
public struct RecordURLPayload: Equatable, Sendable {
    public let source: String

    public init(source: String = "") {
        self.source = source
    }
}

/// Parsed payload for `echobean://ask?q=...`
public struct AskURLPayload: Equatable, Sendable {
    public let query: String

    public init(query: String = "") {
        self.query = query
    }
}

/// Parsed payload for `echobean://highlight?note=...`
public struct HighlightURLPayload: Equatable, Sendable {
    public let note: String

    public init(note: String = "") {
        self.note = note
    }
}

/// Routes supported by the `echobean://` URL scheme across iOS, Watch, Widgets, AppIntents, and macOS.
public enum EchoBeanRoute: Equatable, Sendable {
    case record(RecordURLPayload)
    case togglePause
    case stop
    case highlight(HighlightURLPayload)
    case clip(ClipURLPayload)
    case openClipComposer
    case ask(AskURLPayload)
    case today
    case pair(PairURLPayload)

    /// Deterministic deduplication key used by `IdempotentRouteGate`.
    public var idempotencyKey: String {
        switch self {
        case .record(let payload):
            return "record:\(payload.source)"
        case .togglePause:
            return "togglePause"
        case .stop:
            return "stop"
        case .highlight(let payload):
            return "highlight:\(payload.note)"
        case .clip(let payload):
            return "clip:\(payload.url)|\(payload.note)"
        case .openClipComposer:
            return "openClipComposer"
        case .ask(let payload):
            return "ask:\(payload.query)"
        case .today:
            return "today"
        case .pair(let payload):
            return "pair:\(payload.host):\(payload.port)"
        }
    }
}

/// Unified action route alias shared across iOS, WidgetKit, AppIntents, and macOS.
public typealias EchoActionRoute = EchoBeanRoute

/// Canonical builder & parser namespace for `echobean://` deep links.
public enum EchoDeepLink {
    public static let scheme = URLSchemeParser.scheme

    public static var recordURL: URL {
        recordURL(source: nil)
    }

    public static func recordURL(source: String?) -> URL {
        buildURL(action: "record", queryItems: source.flatMap { trimmed($0) }.map { [URLQueryItem(name: "source", value: $0)] } ?? [])
    }

    public static var stopURL: URL {
        buildURL(action: "stop")
    }

    public static var togglePauseURL: URL {
        buildURL(action: "pause")
    }

    public static func highlightURL(note: String? = nil) -> URL {
        buildURL(action: "highlight", queryItems: note.flatMap { trimmed($0) }.map { [URLQueryItem(name: "note", value: $0)] } ?? [])
    }

    public static func clipURL(url: String? = nil, note: String? = nil, source: String? = nil) -> URL {
        var items: [URLQueryItem] = []
        if let u = url.flatMap({ trimmed($0) }) {
            items.append(URLQueryItem(name: "url", value: u))
        }
        if let n = note.flatMap({ trimmed($0) }) {
            items.append(URLQueryItem(name: "note", value: n))
        }
        if let s = source.flatMap({ trimmed($0) }) {
            items.append(URLQueryItem(name: "source", value: s))
        }
        return buildURL(action: "clip", queryItems: items)
    }

    public static func askURL(query: String? = nil) -> URL {
        buildURL(action: "ask", queryItems: query.flatMap { trimmed($0) }.map { [URLQueryItem(name: "q", value: $0)] } ?? [])
    }

    public static var todayURL: URL {
        buildURL(action: "today")
    }

    public static func parse(_ url: URL) throws -> EchoActionRoute {
        try URLSchemeParser.parse(url)
    }

    public static func parse(_ urlString: String) throws -> EchoActionRoute {
        try URLSchemeParser.parse(urlString)
    }

    private static func trimmed(_ value: String) -> String? {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }

    private static func buildURL(action: String, queryItems: [URLQueryItem] = []) -> URL {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = action
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        if let url = comps.url {
            return url
        }
        return URL(string: "\(scheme)://\(action)") ?? URL(fileURLWithPath: "/")
    }
}

/// Cooldown-based idempotency gate preventing duplicate execution when iOS/macOS redelivers
/// a deep link, widget tap, or AppIntent invocation in rapid succession.
public struct IdempotentRouteGate: Equatable, Sendable {
    public let cooldownSeconds: TimeInterval
    private var lastKey: String?
    private var lastTimestamp: TimeInterval = -.greatestFiniteMagnitude

    public init(cooldownSeconds: TimeInterval = 1.5) {
        self.cooldownSeconds = max(0, cooldownSeconds)
    }

    public mutating func shouldAccept(_ route: EchoActionRoute, at uptime: TimeInterval) -> Bool {
        let key = route.idempotencyKey
        if key == lastKey, (uptime - lastTimestamp) < cooldownSeconds {
            return false
        }
        lastKey = key
        lastTimestamp = uptime
        return true
    }

    public mutating func reset() {
        lastKey = nil
        lastTimestamp = -.greatestFiniteMagnitude
    }
}

/// Single-source-of-truth action dispatcher unifying `onOpenURL` (`echobean://...`),
/// WidgetKit links, Control Center controls, iPhone Action Button, and Siri `AppIntents`.
/// Enforces idempotency via `IdempotentRouteGate` while preserving cold-launch intents
/// queued before the root SwiftUI scene attaches its handler.
@MainActor
public final class EchoAppActionDispatcher {
    public static let shared = EchoAppActionDispatcher()
    public static let maxPendingRoutes = 16

    private var routeGate: IdempotentRouteGate
    private var syncHandler: (@MainActor (EchoActionRoute) -> Void)?
    private var asyncHandler: (@MainActor (EchoActionRoute) async -> Void)?
    private var pendingRoutes: [EchoActionRoute] = []
    private var lastImmediateKey: String?
    private var lastImmediateUptime: TimeInterval = -.greatestFiniteMagnitude

    /// Optional status hook supplied by the host app so Siri `AppIntents` can speak truthful dialogs.
    public var isRecordingActiveProvider: (@MainActor () -> Bool)?

    public var pendingCount: Int {
        pendingRoutes.count
    }

    public init(cooldownSeconds: TimeInterval = 1.5) {
        self.routeGate = IdempotentRouteGate(cooldownSeconds: cooldownSeconds)
    }

    public func attachHandler(_ handler: @escaping @MainActor (EchoActionRoute) -> Void) {
        self.syncHandler = handler
        self.asyncHandler = nil
        drainPendingRoutesSync(using: handler)
    }

    public func attachAsyncHandler(_ handler: @escaping @MainActor (EchoActionRoute) async -> Void) {
        self.asyncHandler = handler
        self.syncHandler = nil
        let queued = takePendingRoutes()
        guard !queued.isEmpty else { return }
        Task { @MainActor in
            for route in queued {
                await handler(route)
            }
        }
    }

    public func detachHandler() {
        self.syncHandler = nil
        self.asyncHandler = nil
    }

    @discardableResult
    public func dispatchURL(_ url: URL, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        do {
            let route = try EchoDeepLink.parse(url)
            return dispatch(route, at: uptime)
        } catch {
            return false
        }
    }

    @discardableResult
    public func dispatch(_ route: EchoActionRoute, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard routeGate.shouldAccept(route, at: uptime) else {
            return false
        }
        if let syncHandler {
            syncHandler(route)
        } else if let asyncHandler {
            Task { @MainActor in
                await asyncHandler(route)
            }
        } else {
            enqueuePendingRoute(route)
        }
        return true
    }

    /// Cooldown-gated async dispatch (used by Siri & Control Center `AppIntents`).
    @discardableResult
    public func dispatchAndAwait(
        _ route: EchoActionRoute,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) async -> Bool {
        guard routeGate.shouldAccept(route, at: uptime) else {
            return false
        }
        if let asyncHandler {
            await asyncHandler(route)
        } else if let syncHandler {
            syncHandler(route)
        } else {
            enqueuePendingRoute(route)
        }
        return true
    }

    /// Executes an interactive control route (such as Dynamic Island / Lock Screen Live Activity pills)
    /// immediately with lightweight double-tap debounce instead of the 1.5s deep-link cooldown.
    public func dispatchImmediate(
        _ route: EchoActionRoute,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard acceptImmediate(route, at: uptime) else { return }
        if let syncHandler {
            syncHandler(route)
        } else if let asyncHandler {
            Task { @MainActor in
                await asyncHandler(route)
            }
        } else {
            enqueuePendingRoute(route)
        }
    }

    /// Async variant awaited by `LiveActivityIntent.perform()` so ActivityKit updates/ends finish
    /// before iOS suspends the process.
    @discardableResult
    public func dispatchImmediateAndAwait(
        _ route: EchoActionRoute,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) async -> Bool {
        guard acceptImmediate(route, at: uptime) else {
            return false
        }
        if let asyncHandler {
            await asyncHandler(route)
        } else if let syncHandler {
            syncHandler(route)
        } else {
            enqueuePendingRoute(route)
        }
        return true
    }

    public func resetForTesting() {
        routeGate.reset()
        pendingRoutes.removeAll()
        syncHandler = nil
        asyncHandler = nil
        isRecordingActiveProvider = nil
        lastImmediateKey = nil
        lastImmediateUptime = -.greatestFiniteMagnitude
    }

    private func enqueuePendingRoute(_ route: EchoActionRoute) {
        if pendingRoutes.count >= Self.maxPendingRoutes {
            pendingRoutes.removeFirst()
        }
        pendingRoutes.append(route)
    }

    private func takePendingRoutes() -> [EchoActionRoute] {
        let queued = pendingRoutes
        pendingRoutes.removeAll()
        return queued
    }

    private func drainPendingRoutesSync(using handler: @MainActor (EchoActionRoute) -> Void) {
        let queued = takePendingRoutes()
        for route in queued {
            // Each queued route already passed gating when dispatched during cold launch.
            handler(route)
        }
    }

    private func acceptImmediate(_ route: EchoActionRoute, at uptime: TimeInterval) -> Bool {
        let debounce = Self.immediateDebounceSeconds(for: route)
        let key = route.idempotencyKey
        if debounce > 0, key == lastImmediateKey, (uptime - lastImmediateUptime) < debounce {
            return false
        }
        lastImmediateKey = key
        lastImmediateUptime = uptime
        return true
    }

    private static func immediateDebounceSeconds(for route: EchoActionRoute) -> TimeInterval {
        switch route {
        case .highlight:
            return 0.25
        case .togglePause, .stop:
            return 0.30
        case .record(let payload) where payload.source.hasPrefix("live_activity_"):
            return 0.30
        default:
            return 0.25
        }
    }
}

/// Link extracted from arbitrary share text or clipboard content (e.g., Douyin copy-paste).
public struct ExtractedClipLink: Equatable, Sendable {
    public let url: String
    public let sourceApp: String

    public init(url: String, sourceApp: String) {
        self.url = url
        self.sourceApp = sourceApp
    }

    public var platformLabel: String {
        URLSchemeParser.platformDisplayName(for: sourceApp)
    }
}

/// Structured share-copy payload extracted from Douyin / Xiaohongshu / Bilibili / YouTube copy-paste text.
public struct ShareTextPayload: Equatable, Sendable {
    public let url: String
    public let sourceApp: String
    public let captionTitle: String
    public let author: String

    public init(url: String, sourceApp: String, captionTitle: String = "", author: String = "") {
        self.url = url
        self.sourceApp = sourceApp
        self.captionTitle = captionTitle
        self.author = author
    }

    public var formattedNote: String {
        if !author.isEmpty && !captionTitle.isEmpty {
            return "\(author)：\(captionTitle)"
        }
        return captionTitle.isEmpty ? author : captionTitle
    }

    public var platformLabel: String {
        URLSchemeParser.platformDisplayName(for: sourceApp)
    }

    public var isRecognizedMediaSource: Bool {
        URLSchemeParser.isSupportedMediaPlatform(sourceApp)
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
        case "record", "start":
            let source = (queryMap["source"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .record(RecordURLPayload(source: source))

        case "pause", "resume", "toggle-pause":
            return .togglePause

        case "stop":
            return .stop

        case "ask":
            let query = (queryMap["q"] ?? queryMap["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .ask(AskURLPayload(query: query))

        case "today", "summary":
            return .today

        case "clip":
            let rawURL = (queryMap["url"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if rawURL.isEmpty {
                return .openClipComposer
            }
            let extracted = extractSharePayload(from: rawURL)
            let resolvedURL = extracted?.url ?? rawURL
            guard isValidWebURL(resolvedURL) else {
                throw URLParseError.invalidParameter("url", rawURL)
            }
            let explicitSource = (queryMap["source"] ?? queryMap["source_app"] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let sourceApp = explicitSource.isEmpty
                ? (extracted?.sourceApp ?? inferSourceApp(for: resolvedURL))
                : explicitSource
            let explicitNote = (queryMap["note"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let note = explicitNote.isEmpty ? (extracted?.formattedNote ?? "") : explicitNote
            return .clip(ClipURLPayload(url: resolvedURL, note: note, sourceApp: sourceApp))

        case "pair":
            let rawHost = (queryMap["host"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawHost.isEmpty else {
                throw URLParseError.missingParameter("host")
            }
            let explicitQueryPort: Int?
            let hasQueryPort: Bool
            if let portStr = queryMap["port"], !portStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let parsedPort = Int(portStr.trimmingCharacters(in: .whitespacesAndNewlines)),
                      (1...65_535).contains(parsedPort) else {
                    throw URLParseError.invalidParameter("port", portStr)
                }
                explicitQueryPort = parsedPort
                hasQueryPort = true
            } else {
                explicitQueryPort = nil
                hasQueryPort = false
            }

            let lowerRaw = rawHost.lowercased()
            let hasExplicitScheme = lowerRaw.hasPrefix("https://")
                || lowerRaw.hasPrefix("wss://")
                || lowerRaw.hasPrefix("http://")
                || lowerRaw.hasPrefix("ws://")
            let fallbackPort: Int? = hasQueryPort
                ? explicitQueryPort
                : (hasExplicitScheme ? nil : defaultPort)

            guard let resolved = EndpointURLResolver.resolve(
                host: rawHost,
                port: fallbackPort,
                explicitPort: hasQueryPort
            ) else {
                throw URLParseError.invalidParameter("host", rawHost)
            }

            let storedHost: String = hasExplicitScheme
                ? "\(resolved.scheme)://\(resolved.host)\(resolved.basePath)"
                : (resolved.basePath.isEmpty ? resolved.host : "\(resolved.host)\(resolved.basePath)")
            let storedPort: Int = resolved.port ?? (resolved.scheme == "https" ? 443 : 80)

            let token = (queryMap["token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (queryMap["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .pair(
                PairURLPayload(
                    host: storedHost,
                    port: storedPort,
                    token: token,
                    name: name.isEmpty ? resolved.host : name,
                    hasExplicitPort: resolved.hasExplicitPort
                )
            )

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
        guard let payload = extractSharePayload(from: text) else { return nil }
        return ExtractedClipLink(url: payload.url, sourceApp: payload.sourceApp)
    }

    /// Extracts URL, platform, readable caption title, and optional author from arbitrary share copy-paste text.
    public static func extractSharePayload(from text: String) -> ShareTextPayload? {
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
        while let last = candidate.last {
            if ",.;!?。，；！？\"'”’】》」".contains(last) {
                candidate.removeLast()
            } else if last == ")" && candidate.filter({ $0 == "(" }).count < candidate.filter({ $0 == ")" }).count {
                candidate.removeLast()
            } else {
                break
            }
        }
        guard isValidWebURL(candidate) else { return nil }

        let sourceApp = inferSourceApp(for: candidate)
        let beforeURL = String(trimmed[..<matchRange.lowerBound])
        let afterURL = String(trimmed[matchRange.upperBound...])
        let (captionTitle, author) = extractTitleAndAuthor(
            beforeURL: beforeURL,
            afterURL: afterURL,
            sourceApp: sourceApp
        )

        return ShareTextPayload(
            url: candidate,
            sourceApp: sourceApp,
            captionTitle: captionTitle,
            author: author
        )
    }

    private static func extractTitleAndAuthor(
        beforeURL: String,
        afterURL: String,
        sourceApp: String
    ) -> (captionTitle: String, author: String) {
        var combined = "\(beforeURL) \(afterURL)"
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        var author = ""

        // Douyin author marker: 【某博主的作品】
        if let authorMatch = firstCapture(
            pattern: #"【([^】]{1,40}?)的作品】"#,
            in: combined
        ) {
            author = authorMatch.trimmingCharacters(in: .whitespacesAndNewlines)
            combined = replacingRegex(#"【[^】]{1,40}?的作品】"#, in: combined, with: " ")
        }

        // Bilibili / general UP主 or 作者 marker
        if author.isEmpty, let upMatch = firstCapture(
            pattern: #"(?:UP主|作者)\s*[:：]\s*([^\s,，。！!；;]+)"#,
            in: combined
        ) {
            author = upMatch.trimmingCharacters(in: .whitespacesAndNewlines)
            combined = replacingRegex(#"(?:UP主|作者)\s*[:：]\s*[^\s,，。！!；;]+"#, in: combined, with: " ")
        }

        // Xiaohongshu author marker: "<Author> 发布了一篇小红书笔记"
        if author.isEmpty, sourceApp == "xiaohongshu",
           let xhsAuthor = firstCapture(
               pattern: #"^\s*([^\s,，。！!]{1,30}?)\s*发布了一篇小红书笔记"#,
               in: combined
           ) {
            author = xhsAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
            combined = replacingRegex(#"发布了一篇小红书笔记[，,\s]*(?:快来看吧[！!]*)?"#, in: combined, with: " ")
            combined = replacingRegex("^\(NSRegularExpression.escapedPattern(for: author))", in: combined, with: " ")
        }

        // Douyin copy-paste appends machine tokens such as `#... :2pm <share-code> 12/07 jpQ:/`.
        if sourceApp == "douyin" {
            combined = stripDouyinShareNoise(combined)
        }

        // Strip common platform share boilerplate
        let cleanupPatterns = [
            #"^\s*\d+(?:\.\d+)?\s*(?:[A-Za-z0-9@._/:+-]{3,24}\s+\d{2}/\d{2}\s+[A-Za-z:/]{2,10}\s+)?"#,
            #"复制打开抖音[，,\s]*(?:看看)?\s*"#,
            #"复制此链接[，,\s]*打开(?:Dou|抖)音.*$"#,
            #"长按复制此条消息.*$"#,
            #"打开(?:Dou|抖)音[，,\s]*(?:搜索)?[，,\s]*直接观看视频[！!]*"#,
            #"^\s*(?:\d+\s*)?小红书App[，,\s]*"#,
            #"复制本条信息[，,\s]*打开【?小红书】?.*$"#,
            #"打开【?小红书】?App查看精彩内容[！!]*"#,
            #"[，,\s]*快来看看[！!]*$"#
        ]
        for pattern in cleanupPatterns {
            combined = replacingRegex(pattern, in: combined, with: " ")
        }

        // Collapse whitespace and trim surrounding boilerplate punctuation.
        var cleaned = replacingRegex(#"\s+"#, in: combined, with: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，;；。.!！")))

        if cleaned.hasPrefix("【") && cleaned.hasSuffix("】") && cleaned.count >= 2 {
            let inner = String(cleaned.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.contains("】") {
                cleaned = inner
            }
        }

        if cleaned.count > 200 {
            cleaned = String(cleaned.prefix(200)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (cleaned, author)
    }

    // MARK: - Douyin share noise

    private static let douyinStrongNoisePatterns: [NSRegularExpression] = [
        #"^:\d{1,2}(?:am|pm)$"#,                                   // :2pm
        #"^[A-Za-z0-9]{1,4}@[A-Za-z0-9]{1,4}\.[A-Za-z0-9]{1,4}$"#,  // 1-4 chars, at sign, 1-4 chars, dot, 1-4 chars
        #"^[A-Za-z0-9]{2,6}:/$"#                                    // jpQ:/ / WZm:/
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let douyinWeakNoisePatterns: [NSRegularExpression] = [
        #"^\d{1,2}/\d{1,2}$"#,        // 12/07
        #"^#(?:\.{2,3}|…)$"#           // truncated hashtag marker
    ].compactMap { try? NSRegularExpression(pattern: $0, options: []) }

    private static func matchesAny(_ token: String, _ patterns: [NSRegularExpression]) -> Bool {
        let range = NSRange(token.startIndex..<token.endIndex, in: token)
        return patterns.contains { $0.firstMatch(in: token, options: [], range: range) != nil }
    }

    /// Removes Douyin machine tokens (`:2pm`, `<share-code>`, `jpQ:/`, `12/07`, `#...`) that surround the caption.
    /// A run of tokens is only dropped when it contains at least one strong token, so a caption that merely
    /// ends with a date-like word is left alone.
    public static func stripDouyinShareNoise(_ text: String) -> String {
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return "" }

        func isStrong(_ t: String) -> Bool { matchesAny(t, douyinStrongNoisePatterns) }
        func isNoise(_ t: String) -> Bool { isStrong(t) || matchesAny(t, douyinWeakNoisePatterns) }

        var drop = [Bool](repeating: false, count: tokens.count)
        var i = 0
        while i < tokens.count {
            guard isNoise(tokens[i]) else { i += 1; continue }
            var j = i
            var hasStrong = false
            while j < tokens.count, isNoise(tokens[j]) {
                hasStrong = hasStrong || isStrong(tokens[j])
                j += 1
            }
            if hasStrong {
                for k in i..<j { drop[k] = true }
            }
            i = j
        }
        var kept = tokens.enumerated().filter { !drop[$0.offset] }.map(\.element)
        if let last = kept.last, matchesAny(last, douyinWeakNoisePatterns), last.hasPrefix("#") {
            kept.removeLast()
        }
        return kept.joined(separator: " ")
    }

    /// Cleans a pasted Douyin share message into a readable caption (no URL expected).
    public static func cleanDouyinShareCaption(_ text: String) -> String {
        var combined = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        combined = stripDouyinShareNoise(combined)
        let patterns = [
            #"复制打开抖音[，,\s]*(?:看看)?\s*"#,
            #"复制此链接[，,\s]*打开(?:Dou|抖)音.*$"#,
            #"长按复制此条消息.*$"#,
            #"^\s*\d+(?:\.\d+)?\s+"#
        ]
        for pattern in patterns {
            combined = replacingRegex(pattern, in: combined, with: " ")
        }
        return replacingRegex(#"\s+"#, in: combined, with: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，;；。.!！")))
    }

    private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[captureRange])
    }

    private static func replacingRegex(_ pattern: String, in text: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
    }

    /// Infers `source_app` identifier matching backend expectations from URL host and path.
    public static func inferSourceApp(for urlString: String) -> String {
        guard let parsed = URL(string: urlString),
              let host = parsed.host?.lowercased() else {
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
        if host == "x.com" || host.hasSuffix(".x.com") || host.contains("twitter.com") {
            return "x"
        }
        if host.contains("xiaoyuzhoufm.com") {
            return "xiaoyuzhou"
        }
        if host.contains("podcasts.apple.com") || host.contains("overcast.fm") || host.contains("pocketcasts.com") || host.contains("pca.st") {
            return "podcast"
        }
        if host.contains("plaud.ai") {
            return "plaud"
        }
        if host.hasSuffix("feishu.cn") || host.hasSuffix("larksuite.com") || host.hasSuffix("larkoffice.com") {
            return "feishu"
        }

        let pathLower = parsed.path.lowercased()
        let pathExt = parsed.pathExtension.lowercased()
        let directMediaExtensions: Set<String> = ["mp3", "m4a", "wav", "mp4", "aac", "opus", "webm", "ogg", "flac", "mov", "qta"]
        if directMediaExtensions.contains(pathExt) {
            return "direct_media"
        }

        let queryLower = (parsed.query ?? "").lowercased()
        if pathExt == "rss" || pathExt == "xml" ||
            pathLower.hasSuffix("/feed") || pathLower.hasSuffix("/feed/") ||
            pathLower.hasSuffix("/rss") || pathLower.hasSuffix("/rss/") ||
            pathLower.contains("/podcast") || pathLower.contains("/feed.xml") ||
            queryLower.contains("format=rss") || queryLower.contains("feed=rss") {
            return "podcast"
        }

        return "web"
    }

    /// Returns a concise Chinese display label for a platform identifier.
    public static func platformDisplayName(for sourceApp: String) -> String {
        let lower = sourceApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "youtube": return "YouTube"
        case "bilibili", "b站": return "B站"
        case "xiaohongshu", "xhs": return "小红书"
        case "douyin": return "抖音"
        case "x", "twitter": return "X"
        case "xiaoyuzhou", "xiaoyuzhoufm": return "小宇宙播客"
        case "podcast", "apple_podcasts", "rss": return "播客"
        case "plaud": return "Plaud"
        case "feishu", "lark": return "飞书"
        case "apple_voicememos", "voicememos": return "语音备忘录"
        case "direct_media", "media", "audio_url": return "音视频直链"
        case "webhook": return "快捷推送"
        case "web", "": return "网页"
        default: return sourceApp
        }
    }

    /// Returns true if the platform identifier is a recognized video, podcast, or direct media source
    /// suitable for proactive clipboard suggestions.
    public static func isSupportedMediaPlatform(_ sourceApp: String) -> Bool {
        let lower = sourceApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "douyin", "youtube", "bilibili", "xiaohongshu", "x", "twitter", "xiaoyuzhou", "podcast", "direct_media", "plaud", "feishu":
            return true
        default:
            return false
        }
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
