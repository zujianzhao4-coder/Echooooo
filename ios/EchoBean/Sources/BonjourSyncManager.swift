import Combine
import EchoBeanCore
import Foundation
import Network
import UIKit

/// Discovered Mac backend on the local network via `_echobean._tcp`.
struct DiscoveredMacService: Identifiable, Equatable {
    let id: String
    let serviceName: String
    let displayName: String
    let endpoint: NWEndpoint
    let tokenRequired: Bool
    var resolvedHost: String?
    var resolvedPort: Int?
}

/// Server readiness snapshot returned by `GET /api/health`.
struct ServerHealthInfo: Decodable, Equatable {
    let ok: Bool
    let service: String?
    let version: String?
    let port: Int?
    let lanIp: String?
    let hostname: String?
    let asrEngine: String?
    let asrReady: Bool?
    let asrModel: String?
    let ytDlpReady: Bool?
    let ffmpegReady: Bool?

    enum CodingKeys: String, CodingKey {
        case ok
        case service
        case version
        case port
        case lanIp = "lan_ip"
        case hostname
        case asrEngine = "asr_engine"
        case asrReady = "asr_ready"
        case asrModel = "asr_model"
        case ytDlpReady = "yt_dlp_ready"
        case ffmpegReady = "ffmpeg_ready"
    }
}

/// Segment / clip / highlight item returned by Mac `GET /api/daily` or `GET /api/tasks`.
struct RemoteSegmentItem: Codable, Identifiable, Equatable {
    let id: String
    let kind: String
    let status: String
    let title: String?
    let localHHMM: String?
    let sourceURL: String?
    let author: String?
    let platform: String?
    let transcript: String?
    let durationSec: Double?
    let savedSilenceSec: Double?
    let isHighlight: Bool?
    let highlightNote: String?
    let hasAudio: Bool?
    let audioURL: String?
    let asrEngine: String?
    let createdAt: String?
    let error: String?
    let sessionId: String?
    let sessionLabel: String?

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case status
        case title
        case localHHMM = "local_hhmm"
        case sourceURL = "source_url"
        case author
        case platform
        case transcript
        case durationSec = "duration_sec"
        case savedSilenceSec = "saved_silence_sec"
        case isHighlight = "is_highlight"
        case highlightNote = "highlight_note"
        case hasAudio = "has_audio"
        case audioURL = "audio_url"
        case asrEngine = "asr_engine"
        case createdAt = "created_at"
        case error
        case sessionId = "session_id"
        case sessionLabel = "session_label"
    }
}

struct RemoteDailyStats: Codable, Equatable {
    let audioChunks: Int?
    let speechSec: Double?
    let savedSilenceSec: Double?
    let clipsCount: Int?
    let highlightsCount: Int?

    enum CodingKeys: String, CodingKey {
        case audioChunks = "audio_chunks"
        case speechSec = "speech_sec"
        case savedSilenceSec = "saved_silence_sec"
        case clipsCount = "clips_count"
        case highlightsCount = "highlights_count"
    }
}

struct RemoteSummaryTodo: Codable, Equatable, Identifiable {
    var id: String { text }
    let text: String
    let done: Bool?
}

struct RemoteSummaryVideoCard: Codable, Equatable, Identifiable {
    var id: String { "\(url ?? "")|\(title ?? "")" }
    let title: String?
    let author: String?
    let platform: String?
    let url: String?
    let takeaway: String?
}

struct RemoteSummaryHighlight: Codable, Equatable, Identifiable {
    var id: String { "\(time ?? "")|\(note ?? "")|\(transcript ?? "")" }
    let time: String?
    let note: String?
    let transcript: String?
}

struct RemoteDailySummaryStructured: Codable, Equatable {
    let overview: String?
    let keyPoints: [String]?
    let todos: [RemoteSummaryTodo]?
    let videoCards: [RemoteSummaryVideoCard]?
    let highlights: [RemoteSummaryHighlight]?
    let tags: [String]?

    enum CodingKeys: String, CodingKey {
        case overview
        case keyPoints = "key_points"
        case todos
        case videoCards = "video_cards"
        case highlights
        case tags
    }
}

struct RemoteDailyResponse: Codable, Equatable {
    let date: String?
    let stats: RemoteDailyStats?
    let tasks: [RemoteSegmentItem]?
    let transcriptMarkdown: String?
    let summaryMarkdown: String?
    let summaryStructured: RemoteDailySummaryStructured?

    enum CodingKeys: String, CodingKey {
        case date
        case stats
        case tasks
        case transcriptMarkdown = "transcript_markdown"
        case summaryMarkdown = "summary_markdown"
        case summaryStructured = "summary_structured"
    }
}

/// Manages Bonjour (`_echobean._tcp`) discovery, QR/manual pairing, and silent HTTP sync to the Mac backend.
@MainActor
final class BonjourSyncManager: NSObject, ObservableObject {
    enum ConnectionState: Equatable {
        case unconfigured
        case discovering
        case connecting
        case connected(macName: String, host: String, port: Int)
        case offline(macName: String, host: String, port: Int, reason: String)

        var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }
    }

    @Published private(set) var connectionState: ConnectionState = .unconfigured
    @Published private(set) var discoveredServices: [DiscoveredMacService] = []
    @Published private(set) var serverHealth: ServerHealthInfo?
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var pendingAudioCount: Int = 0
    @Published private(set) var pendingClipCount: Int = 0
    @Published private(set) var pendingHighlightCount: Int = 0
    @Published private(set) var recentAudioChunks: [ChunkQueueItem] = []
    @Published private(set) var recentClips: [ClipQueueItem] = []
    @Published private(set) var remoteTasks: [RemoteSegmentItem] = []
    @Published private(set) var remoteDailyStats: RemoteDailyStats?
    @Published private(set) var remoteSummaryStructured: RemoteDailySummaryStructured?
    @Published private(set) var remoteSummaryMarkdown: String = ""
    @Published private(set) var remoteAsrEngine: String?
    @Published private(set) var isFetchingDaily: Bool = false
    @Published private(set) var isGeneratingSummary: Bool = false
    @Published private(set) var lastSyncMessage: String?

    var audioDirectoryURL: URL {
        queueStore.audioDirectoryURL
    }

    @Published var configuredHost: String {
        didSet { UserDefaults.standard.set(configuredHost, forKey: Self.hostKey) }
    }
    @Published var configuredPort: Int {
        didSet { UserDefaults.standard.set(configuredPort, forKey: Self.portKey) }
    }
    @Published var configuredToken: String {
        didSet { UserDefaults.standard.set(configuredToken, forKey: Self.tokenKey) }
    }
    @Published var configuredName: String {
        didSet { UserDefaults.standard.set(configuredName, forKey: Self.nameKey) }
    }

    var totalPendingCount: Int {
        pendingAudioCount + pendingClipCount + pendingHighlightCount
    }

    var resolvedEndpointLabel: String {
        switch connectionState {
        case .connected(_, let host, let port), .offline(_, let host, let port, _):
            return "\(host):\(port)"
        default:
            if !configuredHost.isEmpty {
                return "\(configuredHost):\(configuredPort)"
            }
            return "未配对"
        }
    }

    private static let hostKey = "echobean.server.host"
    private static let portKey = "echobean.server.port"
    private static let tokenKey = "echobean.server.token"
    private static let nameKey = "echobean.server.name"

    private let queueStore: SyncQueueStore
    private let session: URLSession
    private var browser: NWBrowser?
    private var activeResolutions: [String: NWConnection] = [:]
    private var netServiceResolver: NetService?
    private var netServiceContinuation: CheckedContinuation<(host: String, port: Int)?, Never>?
    private var syncTask: Task<Void, Never>?
    private var bonjourRefreshTask: Task<Void, Never>?
    private var periodicSyncTimer: Timer?

    private let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone.current
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private func localISOString(from date: Date) -> String {
        isoFormatter.timeZone = TimeZone.current
        return isoFormatter.string(from: date)
    }

    private func localDateKey(from date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    init(queueStore: SyncQueueStore) {
        self.queueStore = queueStore
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)

        self.configuredHost = UserDefaults.standard.string(forKey: Self.hostKey) ?? ""
        let savedPort = UserDefaults.standard.integer(forKey: Self.portKey)
        self.configuredPort = savedPort > 0 ? savedPort : URLSchemeParser.defaultPort
        self.configuredToken = UserDefaults.standard.string(forKey: Self.tokenKey) ?? ""
        self.configuredName = UserDefaults.standard.string(forKey: Self.nameKey) ?? ""

        super.init()

        reloadQueueState()
        startBonjourBrowsing()
        startPeriodicSyncLoop()

        if !configuredHost.isEmpty {
            Task {
                await checkHealthAndSyncIfReady()
            }
        }
    }

    deinit {
        browser?.cancel()
        bonjourRefreshTask?.cancel()
        periodicSyncTimer?.invalidate()
        for connection in activeResolutions.values {
            connection.cancel()
        }
    }

    // MARK: - Queue Refresh & Enqueue Helpers

    func reloadQueueState() {
        let snap = queueStore.currentSnapshot()
        recentAudioChunks = snap.audioChunks.sorted { $0.recordedAt > $1.recordedAt }
        recentClips = snap.clips.sorted { $0.clippedAt > $1.clippedAt }
        pendingAudioCount = snap.audioChunks.filter { $0.status != .uploaded }.count
        pendingClipCount = snap.clips.filter { $0.status != .uploaded }.count
        pendingHighlightCount = snap.highlights.filter { $0.status != .uploaded }.count
    }

    func enqueueClip(url: String, sourceApp: String = "", note: String = "") {
        let extracted = URLSchemeParser.extractSharePayload(from: url)
        let resolvedURL = extracted?.url ?? url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedURL.isEmpty else {
            lastSyncMessage = "未检测到有效的视频或网页链接"
            return
        }

        let explicitSource = sourceApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedSource: String
        if !explicitSource.isEmpty && explicitSource != "web" {
            resolvedSource = explicitSource
        } else {
            resolvedSource = extracted?.sourceApp ?? URLSchemeParser.inferSourceApp(for: resolvedURL)
        }

        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedNote = trimmedNote.isEmpty ? (extracted?.formattedNote ?? "") : trimmedNote

        let item = ClipQueueItem(
            url: resolvedURL,
            sourceApp: resolvedSource,
            note: resolvedNote,
            clippedAt: Date()
        )
        do {
            try queueStore.enqueueClip(item)
            reloadQueueState()
            triggerSync()
        } catch {
            lastSyncMessage = "加入视频链接队列失败：\(error.localizedDescription)"
        }
    }

    @discardableResult
    func enqueueShareText(_ rawText: String, note: String = "") -> ShareTextPayload? {
        guard let payload = URLSchemeParser.extractSharePayload(from: rawText) else {
            return nil
        }
        enqueueClip(url: payload.url, sourceApp: payload.sourceApp, note: note.isEmpty ? payload.formattedNote : note)
        return payload
    }

    func enqueueHighlight(note: String) {
        let item = HighlightQueueItem(timestamp: Date(), note: note)
        do {
            try queueStore.enqueueHighlight(item)
            reloadQueueState()
            triggerSync()
        } catch {
            lastSyncMessage = "记录高光打标失败：\(error.localizedDescription)"
        }
    }

    func removeAudioChunk(_ chunkId: UUID) {
        try? queueStore.removeAudio(chunkId: chunkId)
        reloadQueueState()
    }

    func removeClip(_ clipId: UUID) {
        try? queueStore.removeClip(clipId: clipId)
        reloadQueueState()
    }

    func pruneUploadedHistory() {
        _ = try? queueStore.pruneUploadedAndOrphanFiles()
        reloadQueueState()
    }

    // MARK: - Pairing & Configuration

    func applyPairing(_ payload: PairURLPayload) {
        configuredHost = payload.host
        configuredPort = payload.port
        configuredToken = payload.token
        configuredName = payload.name
        Task {
            await checkHealthAndSyncIfReady()
        }
    }

    func updateManualEndpoint(host: String, port: Int, token: String, name: String) {
        configuredHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        configuredPort = (1...65_535).contains(port) ? port : URLSchemeParser.defaultPort
        configuredToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        configuredName = trimmedName.isEmpty ? configuredHost : trimmedName
        Task {
            await checkHealthAndSyncIfReady()
        }
    }

    func selectDiscoveredService(_ service: DiscoveredMacService) {
        Task {
            connectionState = .connecting
            if let resolved = await resolveEndpoint(service, forceRefresh: true) {
                configuredHost = resolved.host
                configuredPort = resolved.port
                configuredName = service.displayName
                await checkHealthAndSyncIfReady()
            } else {
                connectionState = .offline(
                    macName: service.displayName,
                    host: service.serviceName,
                    port: URLSchemeParser.defaultPort,
                    reason: "无法解析局域网地址"
                )
            }
        }
    }

    // MARK: - Bonjour Discovery

    func startBonjourBrowsing() {
        browser?.cancel()
        discoveredServices.removeAll()

        if configuredHost.isEmpty {
            connectionState = .discovering
        }

        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: "_echobean._tcp",
            domain: "local."
        )
        let newBrowser = NWBrowser(for: descriptor, using: params)

        newBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .failed(let error) = state, self.configuredHost.isEmpty {
                    self.lastSyncMessage = "Bonjour 扫描中断：\(error.localizedDescription)"
                }
            }
        }

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                self?.handleBrowseResults(results)
            }
        }

        newBrowser.start(queue: .main)
        self.browser = newBrowser
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        var services: [DiscoveredMacService] = []
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            var displayName = name
            var tokenRequired = false

            if case .bonjour(let txtRecord) = result.metadata {
                if case .string(let txtName) = txtRecord.getEntry(for: "name"), !txtName.isEmpty {
                    displayName = txtName
                }
                if case .string(let tokenFlag) = txtRecord.getEntry(for: "token_required") {
                    tokenRequired = (tokenFlag == "1" || tokenFlag.lowercased() == "true")
                }
            }

            let id = "\(name)|\(displayName)"
            let existing = discoveredServices.first(where: { $0.id == id })
            services.append(DiscoveredMacService(
                id: id,
                serviceName: name,
                displayName: displayName,
                endpoint: result.endpoint,
                tokenRequired: tokenRequired,
                resolvedHost: existing?.resolvedHost,
                resolvedPort: existing?.resolvedPort
            ))
        }

        discoveredServices = services.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        // Auto-connect if unconfigured, or refresh live host/port when Bonjour resolves a matching/offline Mac.
        if configuredHost.isEmpty {
            if let autoTarget = discoveredServices.first(where: { !$0.tokenRequired }) {
                selectDiscoveredService(autoTarget)
            }
        } else if let candidate = matchingDiscoveredService(in: discoveredServices) {
            refreshConfiguredEndpointFromBonjour(candidate)
        }
    }

    private func matchingDiscoveredService(in services: [DiscoveredMacService]) -> DiscoveredMacService? {
        let lowerConfiguredName = configuredName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lowerConfiguredName.isEmpty,
           let matchedByName = services.first(where: {
               $0.displayName.lowercased() == lowerConfiguredName ||
               $0.serviceName.lowercased() == lowerConfiguredName
           }) {
            return matchedByName
        }

        if let matchedByHost = services.first(where: { $0.resolvedHost == configuredHost }) {
            return matchedByHost
        }

        if !connectionState.isConnected {
            return services.first(where: { !$0.tokenRequired || !configuredToken.isEmpty })
        }

        return nil
    }

    private func refreshConfiguredEndpointFromBonjour(_ service: DiscoveredMacService) {
        bonjourRefreshTask?.cancel()
        bonjourRefreshTask = Task { [weak self] in
            guard let self else { return }
            guard let resolved = await self.resolveEndpoint(service, forceRefresh: true) else { return }
            if Task.isCancelled { return }

            let endpointChanged = (resolved.host != self.configuredHost) || (resolved.port != self.configuredPort)
            if endpointChanged || !self.connectionState.isConnected {
                self.configuredHost = resolved.host
                self.configuredPort = resolved.port
                if self.configuredName.isEmpty {
                    self.configuredName = service.displayName
                }
                await self.checkHealthAndSyncIfReady()
            }
        }
    }

    private func resolveEndpoint(_ service: DiscoveredMacService, forceRefresh: Bool = false) async -> (host: String, port: Int)? {
        if !forceRefresh, let host = service.resolvedHost, let port = service.resolvedPort {
            return (host, port)
        }

        if let resolved = await resolveViaNWConnection(service) {
            updateResolvedService(id: service.id, host: resolved.host, port: resolved.port)
            return resolved
        }

        if let fallback = await resolveViaNetService(serviceName: service.serviceName) {
            updateResolvedService(id: service.id, host: fallback.host, port: fallback.port)
            return fallback
        }

        return nil
    }

    private func updateResolvedService(id: String, host: String, port: Int) {
        if let idx = discoveredServices.firstIndex(where: { $0.id == id }) {
            discoveredServices[idx].resolvedHost = host
            discoveredServices[idx].resolvedPort = port
        }
    }

    private func resolveViaNWConnection(_ service: DiscoveredMacService) async -> (host: String, port: Int)? {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(to: service.endpoint, using: .tcp)
            let key = service.id
            var finished = false

            let finish: ((host: String, port: Int)?) -> Void = { [weak self] result in
                guard !finished else { return }
                finished = true
                connection.cancel()
                Task { @MainActor [weak self] in
                    self?.activeResolutions.removeValue(forKey: key)
                }
                continuation.resume(returning: result)
            }

            activeResolutions[key] = connection
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let host, let port) = connection.currentPath?.remoteEndpoint {
                        let rawHost = Self.cleanHostString(host)
                        finish((rawHost, Int(port.rawValue)))
                    } else {
                        finish(nil)
                    }
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))

            DispatchQueue.global().asyncAfter(deadline: .now() + 3.0) {
                finish(nil)
            }
        }
    }

    private func resolveViaNetService(serviceName: String) async -> (host: String, port: Int)? {
        await withCheckedContinuation { continuation in
            netServiceResolver?.stop()
            let resolver = NetService(domain: "local.", type: "_echobean._tcp.", name: serviceName)
            resolver.delegate = self
            self.netServiceResolver = resolver
            self.netServiceContinuation = continuation
            resolver.resolve(withTimeout: 3.0)
        }
    }

    private nonisolated static func cleanHostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let addr):
            return "\(addr)".split(separator: "%").first.map(String.init) ?? "\(addr)"
        case .ipv6(let addr):
            let raw = "\(addr)".split(separator: "%").first.map(String.init) ?? "\(addr)"
            return "[\(raw)]"
        case .name(let name, _):
            return name
        @unknown default:
            return "\(host)"
        }
    }

    // MARK: - Health & Sync Engine

    func triggerSync() {
        guard syncTask == nil else { return }
        syncTask = Task {
            await checkHealthAndSyncIfReady()
            syncTask = nil
        }
    }

    @discardableResult
    func checkHealthAndSyncIfReady() async -> Bool {
        guard !configuredHost.isEmpty else {
            connectionState = discoveredServices.isEmpty ? .unconfigured : .discovering
            return false
        }

        let displayName = configuredName.isEmpty ? configuredHost : configuredName
        if !connectionState.isConnected {
            connectionState = .connecting
        }

        guard let healthURL = buildURL(path: "/api/health") else {
            connectionState = .offline(macName: displayName, host: configuredHost, port: configuredPort, reason: "无效主机地址")
            return false
        }

        var request = URLRequest(url: healthURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        applyAuthHeader(&request)

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                connectionState = .offline(macName: displayName, host: configuredHost, port: configuredPort, reason: "无 HTTP 响应")
                return false
            }
            guard httpResponse.statusCode == 200 else {
                let reason = httpResponse.statusCode == 401 ? "配对 Token 无效" : "HTTP \(httpResponse.statusCode)"
                connectionState = .offline(macName: displayName, host: configuredHost, port: configuredPort, reason: reason)
                return false
            }

            let decoded = try? JSONDecoder().decode(ServerHealthInfo.self, from: data)
            serverHealth = decoded
            if let engine = decoded?.asrEngine, !engine.isEmpty {
                remoteAsrEngine = engine
            }
            let resolvedMacName = decoded?.hostname ?? displayName
            configuredName = resolvedMacName
            connectionState = .connected(macName: resolvedMacName, host: configuredHost, port: configuredPort)

            await syncPendingQueue()
            await fetchRemoteDailyAndTasks()
            return true
        } catch {
            connectionState = .offline(
                macName: displayName,
                host: configuredHost,
                port: configuredPort,
                reason: error.localizedDescription
            )
            return false
        }
    }

    func syncPendingQueue() async {
        guard connectionState.isConnected, !isSyncing else { return }
        isSyncing = true
        defer {
            isSyncing = false
            reloadQueueState()
        }

        let pendingChunks = queueStore.pendingAudioChunks()
        for chunk in pendingChunks {
            await uploadAudioChunk(chunk)
        }

        let pendingClips = queueStore.pendingClips()
        for clip in pendingClips {
            await uploadClip(clip)
        }

        let pendingHighlights = queueStore.pendingHighlights()
        for highlight in pendingHighlights {
            await uploadHighlight(highlight)
        }
    }

    private struct UploadSyncResponse: Decodable {
        let ok: Bool?
        let status: String?
        let transcript: String?
        let error: String?
    }

    private func uploadAudioChunk(_ chunk: ChunkQueueItem) async {
        guard let url = buildURL(path: "/api/audio/upload?sync=1") else { return }
        let fileURL = chunk.fileURL(in: queueStore.audioDirectoryURL)
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let audioData = try? Data(contentsOf: fileURL) else {
            // If file vanished from sandbox, do not loop forever.
            try? queueStore.markAudioFailed(chunkId: chunk.chunkId, error: "本地音频文件不存在")
            return
        }

        try? queueStore.markAudioUploading(chunkId: chunk.chunkId)

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)

        let fields: [(String, String)] = [
            ("chunk_id", chunk.chunkId.uuidString),
            ("recorded_at", localISOString(from: chunk.recordedAt)),
            ("duration_sec", String(format: "%.2f", chunk.durationSec)),
            ("saved_silence_sec", String(format: "%.2f", chunk.savedSilenceSec)),
            ("is_highlight", chunk.isHighlight ? "true" : "false"),
            ("highlight_note", chunk.highlightNote),
            ("device_name", chunk.deviceName),
            ("force_transcribe", (chunk.forceTranscribe ?? false) ? "true" : "false"),
            ("session_id", chunk.sessionId ?? ""),
            ("session_label", chunk.sessionLabel ?? "")
        ]

        var body = Data()
        for (name, value) in fields {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(chunk.fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/mp4\r\n\r\n".data(using: .utf8)!)
        body.append(audioData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        request.httpBody = body

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                try? queueStore.markAudioFailed(chunkId: chunk.chunkId, error: "无效响应")
                return
            }
            if httpResponse.statusCode == 200 {
                // Only delete local .m4a file after confirmed HTTP 200.
                _ = try? queueStore.markAudioUploaded(chunkId: chunk.chunkId)
                let decoded = try? JSONDecoder().decode(UploadSyncResponse.self, from: data)
                if let err = decoded?.error, !err.isEmpty {
                    lastSyncMessage = "已上传，但转写异常：\(err)"
                } else if let text = decoded?.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty {
                    let preview = text.count > 24 ? "\(text.prefix(24))…" : text
                    lastSyncMessage = "已转写：\(preview)"
                } else {
                    lastSyncMessage = "已同步语音切片（\(String(format: "%.1f", chunk.durationSec))s）"
                }
                await fetchRemoteDailyAndTasks()
            } else {
                try? queueStore.markAudioFailed(chunkId: chunk.chunkId, error: "HTTP \(httpResponse.statusCode)")
            }
        } catch {
            try? queueStore.markAudioFailed(chunkId: chunk.chunkId, error: error.localizedDescription)
        }
    }

    private func uploadClip(_ clip: ClipQueueItem) async {
        guard let url = buildURL(path: "/api/clip") else { return }
        try? queueStore.markClipUploading(clipId: clip.clipId)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)

        let payload: [String: Any] = [
            "url": clip.url,
            "source_app": clip.sourceApp,
            "note": clip.note,
            "clipped_at": localISOString(from: clip.clippedAt),
            "sync": false
        ]

        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            try? queueStore.markClipFailed(clipId: clip.clipId, error: "JSON 编码失败")
            return
        }
        request.httpBody = body

        do {
            let (_, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                try? queueStore.markClipFailed(clipId: clip.clipId, error: "无效响应")
                return
            }
            if httpResponse.statusCode == 200 {
                try? queueStore.markClipUploaded(clipId: clip.clipId)
                lastSyncMessage = "已同步视频链接（\(clip.sourceApp)）"
            } else {
                try? queueStore.markClipFailed(clipId: clip.clipId, error: "HTTP \(httpResponse.statusCode)")
            }
        } catch {
            try? queueStore.markClipFailed(clipId: clip.clipId, error: error.localizedDescription)
        }
    }

    private func uploadHighlight(_ highlight: HighlightQueueItem) async {
        guard let url = buildURL(path: "/api/highlight") else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)

        let payload: [String: Any] = [
            "timestamp": localISOString(from: highlight.timestamp),
            "note": highlight.note
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        request.httpBody = body

        do {
            let (_, response) = try await session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                try? queueStore.markHighlightUploaded(id: highlight.id)
                lastSyncMessage = "已同步高光标记"
            } else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                try? queueStore.markHighlightFailed(id: highlight.id, error: "HTTP \(code)")
            }
        } catch {
            try? queueStore.markHighlightFailed(id: highlight.id, error: error.localizedDescription)
        }
    }

    // MARK: - Live Remote Transcripts & Audio Streaming

    func fetchRemoteDailyAndTasks() async {
        guard connectionState.isConnected, !isFetchingDaily else { return }
        let today = localDateKey()
        guard let url = buildURL(path: "/api/daily?date=\(today)") else { return }

        isFetchingDaily = true
        defer { isFetchingDaily = false }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        applyAuthHeader(&request)

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return
            }
            let decoded = try JSONDecoder().decode(RemoteDailyResponse.self, from: data)
            let tasks = decoded.tasks ?? []
            remoteTasks = tasks.sorted { ($0.createdAt ?? "") > ($1.createdAt ?? "") }
            remoteDailyStats = decoded.stats
            remoteSummaryStructured = decoded.summaryStructured
            remoteSummaryMarkdown = (decoded.summaryMarkdown ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if let serverEngine = serverHealth?.asrEngine, !serverEngine.isEmpty {
                remoteAsrEngine = serverEngine
            } else if let taskEngine = tasks.compactMap(\.asrEngine).first(where: { !$0.isEmpty }) {
                remoteAsrEngine = taskEngine
            }
        } catch {
            // Keep previously fetched Mac transcripts visible on transient network errors.
        }
    }

    func requestRemoteSummarize() async {
        guard connectionState.isConnected, !isGeneratingSummary else { return }
        guard let url = buildURL(path: "/api/summarize") else { return }

        isGeneratingSummary = true
        defer { isGeneratingSummary = false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)

        let bodyDict: [String: Any] = [
            "date": localDateKey(),
            "provider": "auto"
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: bodyDict)

        do {
            let (_, response) = try await session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                await fetchRemoteDailyAndTasks()
                lastSyncMessage = "已更新今日 AI 总结"
            }
        } catch {
            lastSyncMessage = "生成总结失败：\(error.localizedDescription)"
        }
    }

    func retranscribeSegment(_ segmentId: String) async {
        guard connectionState.isConnected else { return }
        guard let url = buildURL(path: "/api/segments/\(segmentId)/retranscribe") else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)
        request.httpBody = Data("{}".utf8)

        do {
            let (_, response) = try await session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                lastSyncMessage = "已重新提交转写"
                await fetchRemoteDailyAndTasks()
            } else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                lastSyncMessage = "重新转写失败 (HTTP \(code))"
            }
        } catch {
            lastSyncMessage = "重新转写失败：\(error.localizedDescription)"
        }
    }

    func downloadSegmentAudioData(for item: RemoteSegmentItem) async throws -> (data: Data, fileExtension: String) {
        let path: String
        if let rawURL = item.audioURL, !rawURL.isEmpty {
            path = rawURL.hasPrefix("/") ? rawURL : "/\(rawURL)"
        } else {
            path = "/api/segments/\(item.id)/audio"
        }

        guard let url = buildURL(path: path) else {
            throw NSError(
                domain: "EchoBean.Sync",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "未配置有效的 Mac 服务地址"]
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        applyAuthHeader(&request)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(
                domain: "EchoBean.Sync",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Mac 音频流响应异常"]
            )
        }
        guard httpResponse.statusCode == 200 else {
            throw NSError(
                domain: "EchoBean.Sync",
                code: httpResponse.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "音频拉取失败 (HTTP \(httpResponse.statusCode))"]
            )
        }

        let contentType = (httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let ext = contentType.contains("wav") ? "wav" : "m4a"
        return (data, ext)
    }

    private func buildURL(path: String) -> URL? {
        guard !configuredHost.isEmpty else { return nil }
        return URL(string: "http://\(configuredHost):\(configuredPort)\(path)")
    }

    private func applyAuthHeader(_ request: inout URLRequest) {
        if !configuredToken.isEmpty {
            request.setValue(configuredToken, forHTTPHeaderField: "X-EchoBean-Token")
        }
    }

    private func startPeriodicSyncLoop() {
        periodicSyncTimer?.invalidate()
        periodicSyncTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard !self.configuredHost.isEmpty else { return }
                if self.totalPendingCount > 0 || !self.connectionState.isConnected {
                    await self.checkHealthAndSyncIfReady()
                } else {
                    await self.fetchRemoteDailyAndTasks()
                }
            }
        }
    }
}

// MARK: - NetServiceDelegate Fallback

extension BonjourSyncManager: NetServiceDelegate {
    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let hostName = sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let port = sender.port
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let hostName, !hostName.isEmpty, port > 0 {
                self.netServiceContinuation?.resume(returning: (host: hostName, port: port))
            } else {
                self.netServiceContinuation?.resume(returning: nil)
            }
            self.netServiceContinuation = nil
            self.netServiceResolver = nil
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        Task { @MainActor [weak self] in
            self?.netServiceContinuation?.resume(returning: nil)
            self?.netServiceContinuation = nil
            self?.netServiceResolver = nil
        }
    }
}
