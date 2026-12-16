import AVFoundation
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

/// Citation item returned by Mac `POST /api/ask` (including Obsidian notes) or local offline search.
struct MobileAskCitationItem: Codable, Identifiable, Equatable {
    var id: String { "\(date)|\(time)|\(taskId)|\(title)" }
    let date: String
    let time: String
    let taskId: String
    let kind: String
    let title: String
    let snippet: String
    let score: Double
    let source: String?

    enum CodingKeys: String, CodingKey {
        case date
        case time
        case taskId = "task_id"
        case kind
        case title
        case snippet
        case score
        case source
    }

    init(
        date: String,
        time: String,
        taskId: String = "",
        kind: String,
        title: String,
        snippet: String,
        score: Double,
        source: String? = nil
    ) {
        self.date = date
        self.time = time
        self.taskId = taskId
        self.kind = kind
        self.title = title
        self.snippet = snippet
        self.score = score
        self.source = source
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.date = (try? container.decode(String.self, forKey: .date)) ?? ""
        self.time = (try? container.decode(String.self, forKey: .time)) ?? ""
        self.taskId = (try? container.decode(String.self, forKey: .taskId)) ?? ""
        self.kind = (try? container.decode(String.self, forKey: .kind)) ?? "audio"
        self.title = (try? container.decode(String.self, forKey: .title)) ?? "未命名记录"
        self.snippet = (try? container.decode(String.self, forKey: .snippet)) ?? ""
        self.score = (try? container.decode(Double.self, forKey: .score)) ?? 0
        self.source = try? container.decode(String.self, forKey: .source)
    }

    var isObsidian: Bool {
        kind.lowercased() == "obsidian" || (source?.lowercased().contains("obsidian") ?? false)
    }

    var kindDisplayLabel: String {
        if isObsidian { return "Obsidian 笔记" }
        switch kind.lowercased() {
        case "highlight": return "重点标记"
        case "clip": return "视频剪藏"
        case "summary": return "每日总结"
        default: return "语音记忆"
        }
    }

    var kindIconName: String {
        if isObsidian { return "book.closed.fill" }
        switch kind.lowercased() {
        case "highlight": return "star.fill"
        case "clip": return "play.rectangle.fill"
        case "summary": return "sparkles"
        default: return "waveform"
        }
    }
}

/// Response returned by `POST /api/ask` or generated locally while offline.
struct MobileAskMemoryResponse: Codable, Equatable {
    let ok: Bool?
    let question: String?
    let answer: String
    let mode: String
    let citations: [MobileAskCitationItem]

    var isOfflineFallback: Bool {
        mode.lowercased() == "offline_local"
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
    @Published private(set) var recentHighlights: [HighlightQueueItem] = []
    @Published private(set) var remoteTasks: [RemoteSegmentItem] = []
    @Published private(set) var remoteHistoryTasks: [RemoteSegmentItem] = []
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
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITestSeed") {
            applyUITestSeed()
            return
        }
        #endif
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
        recentHighlights = snap.highlights.sorted { $0.timestamp > $1.timestamp }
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

    /// Imports user-selected local audio files (Plaud App / Voice Memos / Files) into the standalone offline queue.
    /// Works completely without Mac connection and auto-syncs when a paired Mac becomes reachable.
    func importAudioFiles(_ urls: [URL], sourceLabel: String = "导入录音") async -> (imported: Int, failed: Int) {
        let supportedExts: Set<String> = ["m4a", "mp3", "wav", "opus", "ogg", "flac", "mp4", "aac"]
        let fm = FileManager.default
        var imported = 0
        var failed = 0

        for sourceURL in urls {
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
            }

            let ext = sourceURL.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let resolvedExt = supportedExts.contains(ext) ? ext : (ext.isEmpty ? "m4a" : ext)
            let chunkId = UUID()
            let destinationFileName = "import_\(chunkId.uuidString.lowercased()).\(resolvedExt)"
            let destinationURL = queueStore.audioDirectoryURL.appendingPathComponent(destinationFileName, isDirectory: false)

            do {
                try fm.createDirectory(at: queueStore.audioDirectoryURL, withIntermediateDirectories: true)
                if fm.fileExists(atPath: destinationURL.path) {
                    try fm.removeItem(at: destinationURL)
                }
                try fm.copyItem(at: sourceURL, to: destinationURL)

                var durationSec: Double = 0
                let asset = AVURLAsset(url: destinationURL)
                if let cmDuration = try? await asset.load(.duration), cmDuration.isNumeric {
                    let secs = CMTimeGetSeconds(cmDuration)
                    if secs.isFinite && secs > 0 {
                        durationSec = secs
                    }
                }

                let originalName = sourceURL.deletingPathExtension().lastPathComponent
                let item = ChunkQueueItem(
                    chunkId: chunkId,
                    fileName: destinationFileName,
                    recordedAt: Date(),
                    durationSec: max(durationSec, 1.0),
                    savedSilenceSec: 0,
                    isHighlight: false,
                    highlightNote: originalName.isEmpty ? "" : "导入：\(originalName)",
                    deviceName: sourceLabel,
                    sessionLabel: sourceLabel,
                    forceTranscribe: true
                )
                try queueStore.enqueueAudio(item)
                imported += 1
            } catch {
                failed += 1
            }
        }

        if imported > 0 {
            reloadQueueState()
            lastSyncMessage = "已导入 \(imported) 段音频，可本地回放并自动同步"
            triggerSync()
        }
        return (imported, failed)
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
                if case .failed = state, self.configuredHost.isEmpty {
                    self.lastSyncMessage = "暂未发现同一 Wi-Fi 下的电脑"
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
            await fetchRemoteDailyAndTasks(includePastDays: remoteHistoryTasks.isEmpty)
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

        var fields: [(String, String)] = [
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
        if let deviceType = chunk.deviceType, !deviceType.isEmpty {
            fields.append(("device_type", deviceType))
        }

        var body = Data()
        for (name, value) in fields {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(chunk.fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(EchoBeanTheme.audioMimeType(forFileName: chunk.fileName))\r\n\r\n".data(using: .utf8)!)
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
                    lastSyncMessage = "已同步一条录音（\(EchoBeanTheme.formatChineseDuration(chunk.durationSec))）"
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
                lastSyncMessage = "已同步一条\(EchoBeanTheme.sourceDisplayName(clip.sourceApp))收藏"
                await fetchRemoteDailyAndTasks()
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
                lastSyncMessage = "已同步重点标记"
            } else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                try? queueStore.markHighlightFailed(id: highlight.id, error: "HTTP \(code)")
            }
        } catch {
            try? queueStore.markHighlightFailed(id: highlight.id, error: error.localizedDescription)
        }
    }

    // MARK: - Live Remote Transcripts & Audio Streaming

    private struct RemoteTasksResponse: Decodable {
        let date: String?
        let tasks: [RemoteSegmentItem]?
    }

    func fetchRemoteDailyAndTasks(includePastDays: Bool = false) async {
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
            let todayTasks = (decoded.tasks ?? []).sorted { ($0.createdAt ?? "") > ($1.createdAt ?? "") }
            remoteTasks = todayTasks
            remoteDailyStats = decoded.stats
            remoteSummaryStructured = decoded.summaryStructured
            remoteSummaryMarkdown = (decoded.summaryMarkdown ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if let serverEngine = serverHealth?.asrEngine, !serverEngine.isEmpty {
                remoteAsrEngine = serverEngine
            } else if let taskEngine = todayTasks.compactMap(\.asrEngine).first(where: { !$0.isEmpty }) {
                remoteAsrEngine = taskEngine
            }

            if includePastDays {
                let pastTasks = await fetchPastDaysTasks(days: 13)
                mergeHistoryTasks(todayTasks: todayTasks, pastTasks: pastTasks)
            } else {
                mergeTodayIntoHistoryTasks(todayTasks: todayTasks, todayKey: today)
            }
        } catch {
            // Keep previously fetched Mac transcripts visible on transient network errors.
        }
    }

    private func fetchPastDaysTasks(days: Int) async -> [RemoteSegmentItem] {
        let calendar = Calendar.current
        let today = Date()
        let dateKeys: [String] = (1...days).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return localDateKey(from: date)
        }

        var collected: [RemoteSegmentItem] = []
        await withTaskGroup(of: [RemoteSegmentItem].self) { group in
            for key in dateKeys {
                guard let url = buildURL(path: "/api/tasks?date=\(key)&limit=200") else { continue }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.timeoutInterval = 6
                applyAuthHeader(&req)
                let sessionRef = self.session
                group.addTask {
                    do {
                        let (data, resp) = try await sessionRef.data(for: req)
                        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return [] }
                        let decoded = try JSONDecoder().decode(RemoteTasksResponse.self, from: data)
                        return decoded.tasks ?? []
                    } catch {
                        return []
                    }
                }
            }
            for await items in group {
                collected.append(contentsOf: items)
            }
        }
        return collected
    }

    private func mergeHistoryTasks(todayTasks: [RemoteSegmentItem], pastTasks: [RemoteSegmentItem]) {
        var byId: [String: RemoteSegmentItem] = [:]
        for item in pastTasks {
            byId[item.id] = item
        }
        for item in todayTasks {
            byId[item.id] = item
        }
        remoteHistoryTasks = byId.values.sorted { ($0.createdAt ?? "") > ($1.createdAt ?? "") }
    }

    private func mergeTodayIntoHistoryTasks(todayTasks: [RemoteSegmentItem], todayKey: String) {
        let todayIds = Set(todayTasks.map(\.id))
        let calendar = Calendar.current
        let preserved = remoteHistoryTasks.filter { item in
            if todayIds.contains(item.id) { return false }
            if let date = EchoBeanTheme.parseISODate(item.createdAt) {
                return !calendar.isDateInToday(date)
            }
            return !(item.createdAt ?? "").hasPrefix(todayKey)
        }
        remoteHistoryTasks = (todayTasks + preserved).sorted { ($0.createdAt ?? "") > ($1.createdAt ?? "") }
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
                lastSyncMessage = "已更新今日要点与待办"
            }
        } catch {
            lastSyncMessage = "生成要点失败，请稍后重试"
        }
    }

    @discardableResult
    func retranscribeSegment(_ segmentId: String) async -> Bool {
        guard connectionState.isConnected else { return false }
        guard let url = buildURL(path: "/api/segments/\(segmentId)/retranscribe") else { return false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)
        request.httpBody = Data("{}".utf8)

        do {
            let (_, response) = try await session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                lastSyncMessage = "已重新识别文字"
                await fetchRemoteDailyAndTasks()
                return true
            } else {
                lastSyncMessage = "重新识别失败，请稍后重试"
                return false
            }
        } catch {
            lastSyncMessage = "重新识别失败，请检查电脑连接"
            return false
        }
    }

    @discardableResult
    func deleteRemoteSegment(_ segmentId: String) async -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITestSeed") {
            remoteTasks.removeAll { $0.id == segmentId }
            remoteHistoryTasks.removeAll { $0.id == segmentId }
            lastSyncMessage = "已删除记录"
            return true
        }
        #endif

        guard connectionState.isConnected else { return false }
        guard let url = buildURL(path: "/api/segments/\(segmentId)") else { return false }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 15
        applyAuthHeader(&request)

        do {
            let (_, response) = try await session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                remoteTasks.removeAll { $0.id == segmentId }
                remoteHistoryTasks.removeAll { $0.id == segmentId }
                lastSyncMessage = "已删除记录"
                await fetchRemoteDailyAndTasks()
                return true
            } else {
                lastSyncMessage = "删除失败，请稍后重试"
                return false
            }
        } catch {
            lastSyncMessage = "删除失败，请检查电脑连接"
            return false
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

    // MARK: - Ask My Echoes (Mac + Obsidian Online / Local Offline Fallback)

    func askMemories(
        question: String,
        days: Int = 90,
        limit: Int = 8,
        includeObsidian: Bool = true
    ) async -> MobileAskMemoryResponse {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return MobileAskMemoryResponse(
                ok: true,
                question: trimmed,
                answer: "请输入你想回顾的问题或关键词。",
                mode: "offline_local",
                citations: []
            )
        }

        if connectionState.isConnected, let url = buildURL(path: "/api/ask") {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            applyAuthHeader(&request)

            let payload: [String: Any] = [
                "question": trimmed,
                "days": max(1, min(365, days)),
                "limit": max(1, min(20, limit)),
                "include_obsidian": includeObsidian
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

            do {
                let (data, response) = try await session.data(for: request)
                if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200,
                   let decoded = try? JSONDecoder().decode(MobileAskMemoryResponse.self, from: data) {
                    return decoded
                }
            } catch {
                // Fall back gracefully to local offline search below.
            }
        }

        return searchLocalMemoriesOffline(question: trimmed, days: days, limit: limit)
    }

    func searchLocalMemoriesOffline(question: String, days: Int = 90, limit: Int = 8) -> MobileAskMemoryResponse {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerQuery = trimmed.lowercased()
        let cutoff = Calendar.current.date(byAdding: .day, value: -max(1, days), to: Date()) ?? Date.distantPast

        let wantsHighlight = lowerQuery.contains("重点") || lowerQuery.contains("高光") || lowerQuery.contains("星标")
        let wantsTodo = lowerQuery.contains("待办") || lowerQuery.contains("任务") || lowerQuery.contains("todo")
        let wantsRecentSummary = lowerQuery.contains("总结") || lowerQuery.contains("回顾") || lowerQuery.contains("想法") || lowerQuery.contains("最近")

        let queryTokens = extractSearchTokens(from: lowerQuery)

        var matches: [MobileAskCitationItem] = []

        // 1. Search cached remote tasks (if previously fetched from Mac)
        let cachedRemote = remoteHistoryTasks.isEmpty ? remoteTasks : remoteHistoryTasks
        for item in cachedRemote {
            let itemDate = EchoBeanTheme.parseISODate(item.createdAt) ?? Date()
            if itemDate < cutoff { continue }
            let title = EchoBeanTheme.humanTitle(for: item)
            let transcript = (item.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let note = (item.highlightNote ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let haystack = "\(title) \(note) \(transcript) \(item.author ?? "") \(item.platform ?? "")".lowercased()

            var score = scoreText(haystack: haystack, fullQuery: lowerQuery, tokens: queryTokens)
            if wantsHighlight && (item.isHighlight == true || item.kind.lowercased() == "highlight") {
                score += 2.5
            }
            if wantsTodo && (haystack.contains("待办") || haystack.contains("需要") || haystack.contains("明天") || haystack.contains("确认")) {
                score += 1.5
            }
            if wantsRecentSummary && score == 0 {
                score = 0.5
            }
            guard score > 0 else { continue }

            let snippet = !note.isEmpty && (item.kind.lowercased() == "highlight" || transcript.isEmpty)
                ? note
                : (transcript.isEmpty ? note : String(transcript.prefix(140)))
            matches.append(MobileAskCitationItem(
                date: localDateKey(from: itemDate),
                time: EchoBeanTheme.remoteLocalTime(item),
                taskId: item.id,
                kind: item.kind,
                title: title,
                snippet: snippet,
                score: score
            ))
        }

        // 2. Search local SyncQueueStore audio chunks
        for chunk in recentAudioChunks where chunk.recordedAt >= cutoff {
            let badgeLabel = EchoBeanTheme.deviceDisplayBadge(chunk.deviceName, deviceType: chunk.deviceType)?.label ?? chunk.deviceName
            let title = "\(badgeLabel) · \(EchoBeanTheme.formatChineseDuration(chunk.durationSec))"
            let note = chunk.highlightNote.trimmingCharacters(in: .whitespacesAndNewlines)
            let haystack = "\(title) \(note) \(chunk.sessionLabel ?? "") 录音".lowercased()

            var score = scoreText(haystack: haystack, fullQuery: lowerQuery, tokens: queryTokens)
            if wantsHighlight && chunk.isHighlight {
                score += 2.8
            }
            if wantsRecentSummary && score == 0 {
                score = 0.45
            }
            guard score > 0 else { continue }

            let snippet = note.isEmpty
                ? "本地已保存 \(EchoBeanTheme.formatChineseDuration(chunk.durationSec)) 音频，连上 Mac 后自动转为文字。"
                : note
            matches.append(MobileAskCitationItem(
                date: localDateKey(from: chunk.recordedAt),
                time: EchoBeanTheme.formatLocalHHMM(chunk.recordedAt),
                taskId: chunk.chunkId.uuidString,
                kind: chunk.isHighlight ? "highlight" : "audio",
                title: title,
                snippet: snippet,
                score: score
            ))
        }

        // 3. Search local highlights
        for hl in recentHighlights where hl.timestamp >= cutoff {
            let note = hl.note.trimmingCharacters(in: .whitespacesAndNewlines)
            let haystack = "重点 高光 \(note)".lowercased()
            var score = scoreText(haystack: haystack, fullQuery: lowerQuery, tokens: queryTokens)
            if wantsHighlight { score += 3.0 }
            if wantsRecentSummary && score == 0 { score = 0.4 }
            guard score > 0 else { continue }

            matches.append(MobileAskCitationItem(
                date: localDateKey(from: hl.timestamp),
                time: EchoBeanTheme.formatLocalHHMM(hl.timestamp),
                taskId: hl.id.uuidString,
                kind: "highlight",
                title: note.isEmpty ? "重点标记" : note,
                snippet: note.isEmpty ? "于 \(EchoBeanTheme.formatLocalHHMM(hl.timestamp)) 标记的重点时刻" : note,
                score: score
            ))
        }

        // 4. Search local video/web clips
        for clip in recentClips where clip.clippedAt >= cutoff {
            let sourceName = EchoBeanTheme.sourceDisplayName(clip.sourceApp)
            let note = clip.note.trimmingCharacters(in: .whitespacesAndNewlines)
            let haystack = "\(sourceName) \(note) \(clip.url)".lowercased()
            var score = scoreText(haystack: haystack, fullQuery: lowerQuery, tokens: queryTokens)
            if wantsRecentSummary && score == 0 { score = 0.35 }
            guard score > 0 else { continue }

            matches.append(MobileAskCitationItem(
                date: localDateKey(from: clip.clippedAt),
                time: EchoBeanTheme.formatLocalHHMM(clip.clippedAt),
                taskId: clip.clipId.uuidString,
                kind: "clip",
                title: note.isEmpty ? "\(sourceName)收藏" : note,
                snippet: clip.url,
                score: score
            ))
        }

        let sorted = matches
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return "\(lhs.date) \(lhs.time)" > "\(rhs.date) \(rhs.time)"
            }
        let top = Array(sorted.prefix(max(1, limit)))

        let answer: String
        if top.isEmpty {
            answer = "当前处于手机离线模式，在近 \(days) 天的本机录音与重点记录中暂未找到与「\(trimmed)」直接匹配的内容。连上同一 Wi-Fi 下的 Mac 后，可跨全部历史语音与 Obsidian 笔记深度检索。"
        } else {
            let lines = top.prefix(4).enumerated().map { idx, item -> String in
                let detail = item.snippet.isEmpty ? item.title : item.snippet
                return "\(idx + 1). [\(item.date) \(item.time)] \(detail)"
            }
            answer = "当前为手机离线检索模式，已在本机缓存与队列中找到 \(top.count) 条相关记录：\n\n"
                + lines.joined(separator: "\n")
                + "\n\n提示：回到家连上 Mac Wi-Fi 后，将自动启用 Mac 全量记忆 + Obsidian 笔记联合检索。"
        }

        return MobileAskMemoryResponse(
            ok: true,
            question: trimmed,
            answer: answer,
            mode: "offline_local",
            citations: top
        )
    }

    private func extractSearchTokens(from lowerQuery: String) -> [String] {
        let stopWords: Set<String> = ["最近", "帮我", "整理", "一下", "什么", "哪些", "这个", "那个", "关于", "一下", "的", "了", "吗", "我", "你", "是", "在", "有", "和"]
        var tokens: [String] = []
        let parts = lowerQuery.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        for part in parts {
            if part.count >= 2 && !stopWords.contains(part) {
                tokens.append(part)
            }
            // Add CJK bigrams for natural Chinese substring matching.
            let scalars = Array(part)
            if scalars.count >= 3 {
                for i in 0..<(scalars.count - 1) {
                    let bigram = String(scalars[i...(i + 1)])
                    if !stopWords.contains(bigram) && !tokens.contains(bigram) {
                        tokens.append(bigram)
                    }
                }
            }
        }
        return tokens
    }

    private func scoreText(haystack: String, fullQuery: String, tokens: [String]) -> Double {
        var score: Double = 0
        if !fullQuery.isEmpty && haystack.contains(fullQuery) {
            score += 4.0
        }
        for token in tokens where haystack.contains(token) {
            score += 1.2
        }
        return score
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

    #if DEBUG
    /// Populates isolated sample records ONLY when launched with `-UITestSeed` for screenshot/UI verification.
    func applyUITestSeed() {
        let now = Date()
        let calendar = Calendar.current
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
        let threeDaysAgo = calendar.date(byAdding: .day, value: -3, to: now) ?? now.addingTimeInterval(-259_200)

        let todayAudio = RemoteSegmentItem(
            id: "seed_audio_today_1",
            kind: "audio",
            status: "done",
            title: "录音 10:15",
            localHHMM: "10:15",
            sourceURL: nil,
            author: nil,
            platform: nil,
            transcript: "今天重点把首页交互简化成零选择的一键录音流程，客户拿到手机打开就能直接开始，停下就出文字和要点总结。",
            durationSec: 84,
            savedSilenceSec: 32,
            isHighlight: true,
            highlightNote: "首页零学习成本方案已确认",
            hasAudio: false,
            audioURL: nil,
            asrEngine: nil,
            createdAt: localISOString(from: now.addingTimeInterval(-1800)),
            error: nil,
            sessionId: nil,
            sessionLabel: nil
        )

        let todayClip = RemoteSegmentItem(
            id: "seed_clip_today_1",
            kind: "clip",
            status: "done",
            title: "极简语音笔记产品设计分享",
            localHHMM: "09:40",
            sourceURL: "https://v.douyin.com/example/",
            author: "效率工具观察",
            platform: "douyin",
            transcript: "好工具的核心在于把高频动作放在拇指最容易触达的位置，减少任何多余的分类弹窗，让用户专注内容本身。",
            durationSec: 135,
            savedSilenceSec: 0,
            isHighlight: false,
            highlightNote: "高频动作放底部拇指区",
            hasAudio: false,
            audioURL: nil,
            asrEngine: nil,
            createdAt: localISOString(from: now.addingTimeInterval(-5400)),
            error: nil,
            sessionId: nil,
            sessionLabel: nil
        )

        let yesterdayAudio = RemoteSegmentItem(
            id: "seed_audio_yesterday_1",
            kind: "audio",
            status: "done",
            title: "录音 16:20",
            localHHMM: "16:20",
            sourceURL: nil,
            author: nil,
            platform: nil,
            transcript: "客户反馈希望录音界面像系统自带语音备忘录一样直观，查历史记录时能快速搜到关键词并一键复制全文。",
            durationSec: 62,
            savedSilenceSec: 18,
            isHighlight: false,
            highlightNote: nil,
            hasAudio: false,
            audioURL: nil,
            asrEngine: nil,
            createdAt: localISOString(from: yesterday),
            error: nil,
            sessionId: nil,
            sessionLabel: nil
        )

        let earlierClip = RemoteSegmentItem(
            id: "seed_clip_earlier_1",
            kind: "clip",
            status: "done",
            title: "桌面知识库自动整理工作流",
            localHHMM: "14:05",
            sourceURL: "https://www.xiaohongshu.com/explore/example",
            author: "数字笔记研究",
            platform: "xiaohongshu",
            transcript: "日常零散语音和短视频灵感自动归档到按天整理的笔记本里，每周复盘只需要几分钟即可提炼行动清单。",
            durationSec: 95,
            savedSilenceSec: 0,
            isHighlight: true,
            highlightNote: "按天归档、每周提炼待办",
            hasAudio: false,
            audioURL: nil,
            asrEngine: nil,
            createdAt: localISOString(from: threeDaysAgo),
            error: nil,
            sessionId: nil,
            sessionLabel: nil
        )

        remoteTasks = [todayAudio, todayClip]
        remoteHistoryTasks = [todayAudio, todayClip, yesterdayAudio, earlierClip]
        remoteDailyStats = RemoteDailyStats(
            audioChunks: 1,
            speechSec: 84,
            savedSilenceSec: 32,
            clipsCount: 1,
            highlightsCount: 1
        )
        remoteSummaryStructured = RemoteDailySummaryStructured(
            overview: "今日围绕极简录音交互与短视频灵感收藏进行了整理，明确了零选择录制和一键复制的核心体验。",
            keyPoints: [
                "打开应用即可一键开始录音，停下自动转为文字",
                "支持从抖音、小红书、YouTube 一键粘贴收藏内容"
            ],
            todos: [
                RemoteSummaryTodo(text: "完成手机端三标签极简界面验证", done: true),
                RemoteSummaryTodo(text: "整理本周常用视频收藏笔记", done: false)
            ],
            videoCards: nil,
            highlights: nil,
            tags: nil
        )
        connectionState = .connected(macName: "工作室电脑", host: "127.0.0.1", port: 8765)
        discoveredServices = [
            DiscoveredMacService(
                id: "seed-mac",
                serviceName: "StudioMac",
                displayName: "工作室电脑",
                endpoint: NWEndpoint.hostPort(host: "127.0.0.1", port: 8765),
                tokenRequired: false,
                resolvedHost: "127.0.0.1",
                resolvedPort: 8765
            )
        ]
    }
    #endif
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
