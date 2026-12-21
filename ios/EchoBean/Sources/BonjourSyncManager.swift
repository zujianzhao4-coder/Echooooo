import AVFoundation
import Combine
import EchoBeanCore
import Foundation
import Network
import UIKit
#if canImport(WidgetKit)
import WidgetKit
#endif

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
    let tailscaleIp: String?
    let tailscaleDnsName: String?
    let tailscaleHttpsUrl: String?
    let tailscalePairingUrl: String?
    let hostname: String?
    let asrEngine: String?
    let asrReady: Bool?
    let asrModel: String?
    let ytDlpReady: Bool?
    let ffmpegReady: Bool?
    let runtimeMode: String?
    let tokenRequired: Bool?
    let authOk: Bool?

    enum CodingKeys: String, CodingKey {
        case ok
        case service
        case version
        case port
        case lanIp = "lan_ip"
        case tailscaleIp = "tailscale_ip"
        case tailscaleDnsName = "tailscale_dns_name"
        case tailscaleHttpsUrl = "tailscale_https_url"
        case tailscalePairingUrl = "tailscale_pairing_url"
        case hostname
        case asrEngine = "asr_engine"
        case asrReady = "asr_ready"
        case asrModel = "asr_model"
        case ytDlpReady = "yt_dlp_ready"
        case ffmpegReady = "ffmpeg_ready"
        case runtimeMode = "runtime_mode"
        case tokenRequired = "token_required"
        case authOk = "auth_ok"
    }
}

struct MobileMemoryFlashcard: Codable, Identifiable, Equatable, Hashable {
    var id: String { "\(front)||\(back)" }
    let front: String
    let back: String

    init(front: String, back: String) {
        self.front = front
        self.back = back
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        front = (try? c.decode(String.self, forKey: .front)) ?? ""
        back = (try? c.decode(String.self, forKey: .back)) ?? ""
    }
}

struct MobileSegmentInsights: Codable, Equatable {
    let oneLiner: String
    let keyPoints: [String]
    let goldenQuotes: [String]
    let actionItems: [String]
    let tags: [String]
    let flashcards: [MobileMemoryFlashcard]
    let generatedAt: String?
    let mode: String?

    enum CodingKeys: String, CodingKey {
        case tags, flashcards, mode
        case oneLiner = "one_liner"
        case keyPoints = "key_points"
        case goldenQuotes = "golden_quotes"
        case actionItems = "action_items"
        case generatedAt = "generated_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        oneLiner = (try? c.decode(String.self, forKey: .oneLiner)) ?? ""
        keyPoints = (try? c.decode([String].self, forKey: .keyPoints)) ?? []
        goldenQuotes = (try? c.decode([String].self, forKey: .goldenQuotes)) ?? []
        actionItems = (try? c.decode([String].self, forKey: .actionItems)) ?? []
        tags = (try? c.decode([String].self, forKey: .tags)) ?? []
        flashcards = (try? c.decode([MobileMemoryFlashcard].self, forKey: .flashcards)) ?? []
        generatedAt = try? c.decode(String.self, forKey: .generatedAt)
        mode = try? c.decode(String.self, forKey: .mode)
    }

    var isMeaningful: Bool {
        !oneLiner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !keyPoints.isEmpty
            || !goldenQuotes.isEmpty
            || !actionItems.isEmpty
            || !flashcards.isEmpty
    }
}

struct MobileChatMessage: Codable, Identifiable, Equatable {
    let id: String
    let role: String
    let content: String

    enum CodingKeys: String, CodingKey {
        case role, content
    }

    init(id: String = UUID().uuidString, role: String, content: String) {
        self.id = id
        self.role = role
        self.content = content
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = UUID().uuidString
        role = (try? c.decode(String.self, forKey: .role)) ?? "user"
        content = (try? c.decode(String.self, forKey: .content)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(role, forKey: .role)
        try c.encode(content, forKey: .content)
    }
}

struct MobileSegmentInsightsResponse: Codable, Equatable {
    let ok: Bool?
    let taskId: String?
    let insights: MobileSegmentInsights?

    enum CodingKeys: String, CodingKey {
        case ok, insights
        case taskId = "task_id"
    }
}

struct MobileSegmentChatResponse: Codable, Equatable {
    let ok: Bool?
    let taskId: String?
    let answer: String
    let mode: String
    let model: String?
    let suggestedFollowups: [String]
    let relatedIds: [String]

    enum CodingKeys: String, CodingKey {
        case ok, answer, mode, model
        case taskId = "task_id"
        case suggestedFollowups = "suggested_followups"
        case relatedIds = "related_ids"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try? c.decode(Bool.self, forKey: .ok)
        taskId = try? c.decode(String.self, forKey: .taskId)
        answer = (try? c.decode(String.self, forKey: .answer)) ?? ""
        mode = (try? c.decode(String.self, forKey: .mode)) ?? "local"
        model = try? c.decode(String.self, forKey: .model)
        suggestedFollowups = (try? c.decode([String].self, forKey: .suggestedFollowups)) ?? []
        relatedIds = (try? c.decode([String].self, forKey: .relatedIds)) ?? []
    }
}

struct MobileRelatedMemoryItem: Codable, Identifiable, Equatable {
    var id: String { "\(date)_\(taskId)" }
    let taskId: String
    let date: String
    let title: String
    let kind: String
    let platform: String?
    let snippet: String
    let score: Double
    let sharedTerms: [String]

    enum CodingKeys: String, CodingKey {
        case date, title, kind, platform, snippet, score
        case taskId = "task_id"
        case sharedTerms = "shared_terms"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskId = (try? c.decode(String.self, forKey: .taskId)) ?? ""
        date = (try? c.decode(String.self, forKey: .date)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "audio"
        platform = try? c.decode(String.self, forKey: .platform)
        snippet = (try? c.decode(String.self, forKey: .snippet)) ?? ""
        score = (try? c.decode(Double.self, forKey: .score)) ?? 0
        sharedTerms = (try? c.decode([String].self, forKey: .sharedTerms)) ?? []
    }
}

struct MobileRelatedMemoriesResponse: Codable, Equatable {
    let ok: Bool?
    let taskId: String?
    let related: [MobileRelatedMemoryItem]?

    enum CodingKeys: String, CodingKey {
        case ok, related
        case taskId = "task_id"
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
    let polishedTranscript: String?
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
    let seq: Int?
    let stage: String?
    let stageLabel: String?
    let progressPct: Int?
    let coverUrl: String?
    var highlighted: Bool?
    var insights: MobileSegmentInsights?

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
        case polishedTranscript = "polished_transcript"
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
        case seq
        case stage
        case stageLabel = "stage_label"
        case progressPct = "progress_pct"
        case coverUrl = "cover_url"
        case highlighted
        case insights
    }

    init(
        id: String,
        kind: String,
        status: String,
        title: String? = nil,
        localHHMM: String? = nil,
        sourceURL: String? = nil,
        author: String? = nil,
        platform: String? = nil,
        transcript: String? = nil,
        polishedTranscript: String? = nil,
        durationSec: Double? = nil,
        savedSilenceSec: Double? = nil,
        isHighlight: Bool? = nil,
        highlightNote: String? = nil,
        hasAudio: Bool? = nil,
        audioURL: String? = nil,
        asrEngine: String? = nil,
        createdAt: String? = nil,
        error: String? = nil,
        sessionId: String? = nil,
        sessionLabel: String? = nil,
        seq: Int? = nil,
        stage: String? = nil,
        stageLabel: String? = nil,
        progressPct: Int? = nil,
        coverUrl: String? = nil,
        highlighted: Bool? = nil,
        insights: MobileSegmentInsights? = nil
    ) {
        self.id = id
        self.kind = kind
        self.status = status
        self.title = title
        self.localHHMM = localHHMM
        self.sourceURL = sourceURL
        self.author = author
        self.platform = platform
        self.transcript = transcript
        self.polishedTranscript = polishedTranscript
        self.durationSec = durationSec
        self.savedSilenceSec = savedSilenceSec
        self.isHighlight = isHighlight
        self.highlightNote = highlightNote
        self.hasAudio = hasAudio
        self.audioURL = audioURL
        self.asrEngine = asrEngine
        self.createdAt = createdAt
        self.error = error
        self.sessionId = sessionId
        self.sessionLabel = sessionLabel
        self.seq = seq
        self.stage = stage
        self.stageLabel = stageLabel
        self.progressPct = progressPct
        self.coverUrl = coverUrl
        self.highlighted = highlighted
        self.insights = insights
    }

    var isProcessingActive: Bool {
        let s = status.lowercased()
        return s == "queued" || s == "processing" || s == "pending" || s == "running"
    }

    var displayStageLabel: String {
        if let label = stageLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        switch (stage ?? "").lowercased() {
        case "queued": return "排队处理中..."
        case "resolving_url": return "解析链接中..."
        case "fetching_metadata": return "获取标题与封面..."
        case "extracting_audio": return "提取音轨中..."
        case "transcribing": return "语音转文字中..."
        case "generating_insights": return "AI 提炼洞察中..."
        case "exporting": return "写入知识库中..."
        default: return isProcessingActive ? "整理中..." : ""
        }
    }

    var effectiveHighlighted: Bool {
        if let highlighted { return highlighted }
        return isHighlight == true || kind.lowercased() == "highlight"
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
    let sourcePath: String?
    let obsidianURL: String?

    enum CodingKeys: String, CodingKey {
        case date
        case time
        case taskId = "task_id"
        case kind
        case title
        case snippet
        case score
        case source
        case sourcePath = "source_path"
        case obsidianURL = "obsidian_url"
    }

    init(
        date: String,
        time: String,
        taskId: String = "",
        kind: String,
        title: String,
        snippet: String,
        score: Double,
        source: String? = nil,
        sourcePath: String? = nil,
        obsidianURL: String? = nil
    ) {
        self.date = date
        self.time = time
        self.taskId = taskId
        self.kind = kind
        self.title = title
        self.snippet = snippet
        self.score = score
        self.source = source
        self.sourcePath = sourcePath
        self.obsidianURL = obsidianURL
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
        self.sourcePath = try? container.decode(String.self, forKey: .sourcePath)
        self.obsidianURL = try? container.decode(String.self, forKey: .obsidianURL)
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
    let suggestedFollowups: [String]?

    enum CodingKeys: String, CodingKey {
        case ok, question, answer, mode, citations
        case suggestedFollowups = "suggested_followups"
    }

    init(
        ok: Bool? = true,
        question: String? = nil,
        answer: String,
        mode: String,
        citations: [MobileAskCitationItem],
        suggestedFollowups: [String]? = nil
    ) {
        self.ok = ok
        self.question = question
        self.answer = answer
        self.mode = mode
        self.citations = citations
        self.suggestedFollowups = suggestedFollowups
    }

    var isOfflineFallback: Bool {
        mode.lowercased() == "offline_local"
    }
}

/// Thread-safe one-shot gate preventing `CheckedContinuation` double-resume across NWConnection callbacks and timeouts.
private final class SingleShotContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var didFinish = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !didFinish else { return false }
        didFinish = true
        return true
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

    var activeASREngineDisplayName: String {
        EchoBeanTheme.asrDisplayName(remoteAsrEngine ?? serverHealth?.asrEngine)
    }

    var workbenchEnvironmentSnapshot: WorkbenchEnvironmentSnapshot? {
        guard let h = serverHealth else { return nil }
        return WorkbenchEnvironmentSnapshot(
            version: h.version ?? "",
            runtimeMode: h.runtimeMode ?? "unknown",
            asrReady: h.asrReady ?? false,
            ffmpegReady: h.ffmpegReady ?? false,
            ytDlpReady: h.ytDlpReady ?? false
        )
    }

    var workbenchAvailability: WorkbenchAvailabilityState {
        WorkbenchDeploymentSpec.evaluateAvailability(
            isConnected: connectionState.isConnected,
            discoveredServiceNames: discoveredServices.map(\.displayName),
            needsPairingServiceName: pendingTokenProtectedService?.displayName,
            environment: workbenchEnvironmentSnapshot
        )
    }
    @Published private(set) var isGeneratingSummary: Bool = false
    @Published private(set) var lastSyncMessage: String?

    var audioDirectoryURL: URL {
        queueStore.audioDirectoryURL
    }

    @Published var configuredHost: String {
        didSet {
            if !isUITestSeedMode {
                UserDefaults.standard.set(configuredHost, forKey: Self.hostKey)
            }
        }
    }
    @Published var configuredPort: Int {
        didSet {
            if !isUITestSeedMode {
                UserDefaults.standard.set(configuredPort, forKey: Self.portKey)
            }
        }
    }
    @Published var configuredExplicitPort: Bool {
        didSet {
            if !isUITestSeedMode {
                UserDefaults.standard.set(configuredExplicitPort, forKey: Self.explicitPortKey)
            }
        }
    }
    @Published var configuredToken: String {
        didSet {
            if !isUITestSeedMode {
                UserDefaults.standard.set(configuredToken, forKey: Self.tokenKey)
            }
        }
    }
    @Published var configuredName: String {
        didSet {
            if !isUITestSeedMode {
                UserDefaults.standard.set(configuredName, forKey: Self.nameKey)
            }
        }
    }

    var totalPendingCount: Int {
        pendingAudioCount + pendingClipCount + pendingHighlightCount
    }

    var resolvedEndpointLabel: String {
        switch connectionState {
        case .connected(_, let host, let port), .offline(_, let host, let port, _):
            return EndpointURLResolver.displayLabel(
                host: host,
                port: port,
                explicitPort: configuredExplicitPort
            )
        default:
            if !configuredHost.isEmpty {
                return EndpointURLResolver.displayLabel(
                    host: configuredHost,
                    port: configuredPort,
                    explicitPort: configuredExplicitPort
                )
            }
            return "未配对"
        }
    }

    var unpairedDiscoveredService: DiscoveredMacService? {
        guard configuredHost.isEmpty, !connectionState.isConnected else { return nil }
        return discoveredServices.first(where: { !$0.tokenRequired }) ?? discoveredServices.first
    }

    var pendingTokenProtectedService: DiscoveredMacService? {
        guard !connectionState.isConnected else { return nil }
        if configuredHost.isEmpty {
            return discoveredServices.first(where: { $0.tokenRequired })
        }
        if case .offline(_, _, _, let reason) = connectionState,
           reason.contains("Token") || reason.contains("401") || reason.contains("口令") {
            return matchingDiscoveredService(in: discoveredServices)
                ?? discoveredServices.first(where: { $0.tokenRequired })
        }
        return nil
    }

    var needsPairingAuthPrompt: Bool {
        if case .offline(_, _, _, let reason) = connectionState,
           reason.contains("Token") || reason.contains("401") || reason.contains("口令") {
            return true
        }
        return pendingTokenProtectedService != nil
    }

    private static let hostKey = "echobean.server.host"
    private static let portKey = "echobean.server.port"
    private static let explicitPortKey = "echobean.server.explicit_port"
    private static let tokenKey = "echobean.server.token"
    private static let nameKey = "echobean.server.name"

    private let queueStore: SyncQueueStore
    private let session: URLSession
    private let isUITestSeedMode: Bool
    private var browser: NWBrowser?
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.echobean.network.monitor", qos: .utility)
    private var lastPathWasSatisfied: Bool = false
    private struct NetServiceResolutionEntry {
        let service: NetService
        let gate: SingleShotContinuationGate
        let continuation: CheckedContinuation<(host: String, port: Int)?, Never>
    }

    private var activeResolutions: [String: NWConnection] = [:]
    private var activeNetServiceResolutions: [ObjectIdentifier: NetServiceResolutionEntry] = [:]
    private var syncTask: Task<Void, Never>?
    private var needsAnotherSyncPass: Bool = false
    private var isCheckingHealth: Bool = false
    private var bonjourRefreshTask: Task<Void, Never>?
    private var endpointSwitchGeneration: UInt64 = 0
    private var periodicSyncTimer: Timer?
    private var lastKnownIsRecording: Bool = false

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
        SyncQueueStore.dateKey(for: date)
    }

    init(queueStore: SyncQueueStore) {
        self.queueStore = queueStore
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)

        let uiTestSeed: Bool
        #if DEBUG
        uiTestSeed = ProcessInfo.processInfo.arguments.contains("-UITestSeed")
        #else
        uiTestSeed = false
        #endif
        self.isUITestSeedMode = uiTestSeed

        if uiTestSeed {
            // Isolate UI test previews completely from persisted Mac endpoints and LAN sync.
            self.configuredHost = ""
            self.configuredPort = URLSchemeParser.defaultPort
            self.configuredExplicitPort = false
            self.configuredToken = ""
            self.configuredName = ""
        } else {
            self.configuredHost = UserDefaults.standard.string(forKey: Self.hostKey) ?? ""
            let savedPort = UserDefaults.standard.integer(forKey: Self.portKey)
            self.configuredPort = savedPort > 0 ? savedPort : URLSchemeParser.defaultPort
            if UserDefaults.standard.object(forKey: Self.explicitPortKey) != nil {
                self.configuredExplicitPort = UserDefaults.standard.bool(forKey: Self.explicitPortKey)
            } else {
                self.configuredExplicitPort = savedPort > 0 && savedPort != URLSchemeParser.defaultPort && savedPort != 443
            }
            self.configuredToken = UserDefaults.standard.string(forKey: Self.tokenKey) ?? ""
            self.configuredName = UserDefaults.standard.string(forKey: Self.nameKey) ?? ""
        }

        super.init()

        reloadQueueState()

        #if DEBUG
        if isUITestSeedMode {
            applyUITestSeed()
            return
        }
        #endif
        startBonjourBrowsing()
        startNetworkPathMonitoring()
        startPeriodicSyncLoop()

        if !configuredHost.isEmpty {
            triggerSync()
        }
    }

    deinit {
        browser?.cancel()
        pathMonitor?.cancel()
        bonjourRefreshTask?.cancel()
        syncTask?.cancel()
        periodicSyncTimer?.invalidate()
        for entry in activeNetServiceResolutions.values {
            entry.service.stop()
            if entry.gate.claim() {
                entry.continuation.resume(returning: nil)
            }
        }
        activeNetServiceResolutions.removeAll()
        for connection in activeResolutions.values {
            connection.cancel()
        }
    }

    /// Called when the app enters background so the 10s periodic sync timer pauses cleanly to save battery.
    func handleAppEnteredBackground() {
        periodicSyncTimer?.invalidate()
        periodicSyncTimer = nil
    }

    /// Called when the app returns to foreground so zero-friction discovery & sync resumes silently.
    func handleAppBecameActive() {
        reloadQueueState()
        guard !isUITestSeedMode else { return }
        if periodicSyncTimer == nil {
            startPeriodicSyncLoop()
        }
        if browser == nil {
            startBonjourBrowsing()
        }
        if !configuredHost.isEmpty && (totalPendingCount > 0 || !connectionState.isConnected) {
            triggerSync()
        } else if connectionState.isConnected {
            Task {
                await fetchRemoteDailyAndTasks()
            }
        }
    }

    private func startNetworkPathMonitoring() {
        guard !isUITestSeedMode else { return }
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            let onWifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let becameOnline = satisfied && !self.lastPathWasSatisfied
                self.lastPathWasSatisfied = satisfied
                if satisfied && (becameOnline || (onWifi && !self.connectionState.isConnected)) {
                    if self.discoveredServices.isEmpty {
                        self.startBonjourBrowsing()
                    }
                    if !self.configuredHost.isEmpty {
                        self.triggerSync()
                    }
                }
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    // MARK: - Queue Refresh & Enqueue Helpers

    func reloadQueueState() {
        let snap = queueStore.currentSnapshot()
        recentAudioChunks = snap.audioChunks.sorted { $0.recordedAt > $1.recordedAt }
        recentClips = snap.clips.sorted { $0.clippedAt > $1.clippedAt }
        recentHighlights = snap.highlights.sorted { $0.timestamp > $1.timestamp }
        pendingAudioCount = snap.audioChunks.filter { $0.status != .uploaded && $0.isPermanentFailure != true }.count
        pendingClipCount = snap.clips.filter { $0.status != .uploaded }.count
        pendingHighlightCount = snap.highlights.filter { $0.status != .uploaded }.count
        publishSharedWidgetSnapshotIfEntitled(snapshot: snap)
    }

    /// Writes lightweight daily metrics to App Group storage ONLY when entitled (paid team).
    /// On $0 Free Personal Team builds, this cleanly no-ops with zero console warnings.
    func publishSharedWidgetSnapshotIfEntitled(
        snapshot: SyncQueueSnapshot? = nil,
        isRecording: Bool? = nil
    ) {
        if let isRecording {
            lastKnownIsRecording = isRecording
        }
        let snap = snapshot ?? queueStore.currentSnapshot()
        let stats = snap.dailyStats
        let widgetSnapshot = WidgetQuickSnapshot(
            dateKey: stats.dateKey,
            todaySpeechSec: max(stats.recordedSpeechSec, remoteDailyStats?.speechSec ?? 0),
            todayChunksCount: max(stats.chunksCount, remoteDailyStats?.audioChunks ?? 0),
            todayClipsCount: max(stats.clipsCount, remoteDailyStats?.clipsCount ?? 0),
            todayHighlightsCount: max(stats.highlightsCount, remoteDailyStats?.highlightsCount ?? 0),
            pendingSyncCount: totalPendingCount,
            isRecording: lastKnownIsRecording,
            lastSummaryTitle: remoteSummaryStructured?.overview ?? ""
        )
        if SharedWidgetSnapshotStore.save(widgetSnapshot) {
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadTimelines(ofKind: "EchoQuickLaunchWidget")
            #endif
        }
    }

    func enqueueClip(url: String, sourceApp: String = "", note: String = "") {
        let extracted = URLSchemeParser.extractSharePayload(from: url)
        let resolvedURL = extracted?.url ?? url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedURL.isEmpty else {
            lastSyncMessage = "未检测到有效的视频或网页链接"
            return
        }
        // Prevent duplicate clip enqueue when Shortcuts / deep links redeliver rapidly.
        if queueStore.hasRecentClip(url: resolvedURL, within: 3.0) {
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
        let supportedExts: Set<String> = ["m4a", "qta", "mp3", "wav", "opus", "ogg", "flac", "mp4", "aac"]
        let audioDir = queueStore.audioDirectoryURL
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
            let destinationURL = audioDir.appendingPathComponent(destinationFileName, isDirectory: false)
            let originalName = sourceURL.deletingPathExtension().lastPathComponent

            do {
                try await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    try fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
                    if fm.fileExists(atPath: destinationURL.path) {
                        try fm.removeItem(at: destinationURL)
                    }
                    try fm.copyItem(at: sourceURL, to: destinationURL)
                }.value

                var durationSec: Double = 0
                let asset = AVURLAsset(url: destinationURL)
                if let cmDuration = try? await asset.load(.duration), cmDuration.isNumeric {
                    let secs = CMTimeGetSeconds(cmDuration)
                    if secs.isFinite && secs > 0 {
                        durationSec = secs
                    }
                }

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
                do {
                    try queueStore.enqueueAudio(item)
                    imported += 1
                } catch {
                    try? FileManager.default.removeItem(at: destinationURL)
                    failed += 1
                }
            } catch {
                try? FileManager.default.removeItem(at: destinationURL)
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

    private func cancelInFlightAndResetRemoteCachesForEndpointSwitch() {
        endpointSwitchGeneration &+= 1
        syncTask?.cancel()
        syncTask = nil
        bonjourRefreshTask?.cancel()
        bonjourRefreshTask = nil
        needsAnotherSyncPass = false
        isCheckingHealth = false
        remoteTasks = []
        remoteHistoryTasks = []
        remoteDailyStats = nil
        remoteSummaryStructured = nil
        remoteSummaryMarkdown = ""
        segmentInsightsCache = [:]
        serverHealth = nil
        remoteAsrEngine = nil
        lastError = nil
    }

    func applyPairing(_ payload: PairURLPayload) {
        guard !isUITestSeedMode else { return }
        cancelInFlightAndResetRemoteCachesForEndpointSwitch()
        configuredHost = payload.host
        configuredPort = payload.port
        configuredExplicitPort = payload.hasExplicitPort
        configuredToken = payload.token
        configuredName = payload.name
        triggerSync()
    }

    func updateManualEndpoint(
        host: String,
        port: Int?,
        token: String,
        name: String,
        explicitPort: Bool? = nil
    ) {
        guard !isUITestSeedMode else { return }
        cancelInFlightAndResetRemoteCachesForEndpointSwitch()
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedExplicit = explicitPort ?? (port != nil && port != URLSchemeParser.defaultPort)
        if let resolved = EndpointURLResolver.resolve(host: trimmedHost, port: port, explicitPort: resolvedExplicit) {
            let lowerRaw = trimmedHost.lowercased()
            let hadScheme = lowerRaw.hasPrefix("https://")
                || lowerRaw.hasPrefix("wss://")
                || lowerRaw.hasPrefix("http://")
                || lowerRaw.hasPrefix("ws://")
            configuredHost = hadScheme
                ? "\(resolved.scheme)://\(resolved.host)\(resolved.basePath)"
                : (resolved.basePath.isEmpty ? resolved.host : "\(resolved.host)\(resolved.basePath)")
            configuredPort = resolved.port ?? (resolved.scheme == "https" ? 443 : URLSchemeParser.defaultPort)
            configuredExplicitPort = resolved.hasExplicitPort
        } else {
            configuredHost = trimmedHost
            let validPort = port.flatMap { (1...65_535).contains($0) ? $0 : nil }
            configuredPort = validPort ?? URLSchemeParser.defaultPort
            configuredExplicitPort = resolvedExplicit
        }
        configuredToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        configuredName = trimmedName.isEmpty ? configuredHost : trimmedName
        triggerSync()
    }

    func pairDiscoveredService(_ service: DiscoveredMacService, token: String) {
        configuredToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        selectDiscoveredService(service)
    }

    func selectDiscoveredService(_ service: DiscoveredMacService) {
        guard !isUITestSeedMode else { return }
        cancelInFlightAndResetRemoteCachesForEndpointSwitch()
        let switchGen = endpointSwitchGeneration
        bonjourRefreshTask = Task { [weak self] in
            guard let self else { return }
            self.connectionState = .connecting
            if let resolved = await self.resolveEndpoint(service, forceRefresh: true) {
                guard !Task.isCancelled, self.endpointSwitchGeneration == switchGen else { return }
                self.configuredHost = resolved.host
                self.configuredPort = resolved.port
                self.configuredExplicitPort = true
                self.configuredName = service.displayName
                self.triggerSync()
            } else {
                guard !Task.isCancelled, self.endpointSwitchGeneration == switchGen else { return }
                self.connectionState = .offline(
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
        guard !isUITestSeedMode else { return }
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

        // Never auto-pair to an unconfirmed Bonjour Mac without explicit user consent,
        // and only refresh an already-paired Mac when its identity explicitly matches.
        if configuredHost.isEmpty {
            if let protectedTarget = discoveredServices.first(where: { $0.tokenRequired }) {
                lastSyncMessage = "发现 Mac「\(protectedTarget.displayName)」（已开启配对口令保护），请扫码或输入口令完成配对"
            } else if let discovered = discoveredServices.first {
                lastSyncMessage = "发现局域网电脑「\(discovered.displayName)」，请在首页或设置中确认配对"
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

        let trimmedConfiguredHost = configuredHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !trimmedConfiguredHost.isEmpty,
           let matchedByHost = services.first(where: {
               ($0.resolvedHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == trimmedConfiguredHost)
           }) {
            return matchedByHost
        }

        return nil
    }

    private static func isTailscaleCGNATIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              let a = Int(parts[0]),
              let b = Int(parts[1]),
              let c = Int(parts[2]),
              let d = Int(parts[3]),
              a == 100,
              (64...127).contains(b),
              (0...255).contains(c),
              (0...255).contains(d) else {
            return false
        }
        return true
    }

    private static func isProtectedRemoteEndpoint(_ rawHost: String) -> Bool {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("wss://") {
            return true
        }
        if let resolved = EndpointURLResolver.resolve(host: trimmed) {
            let bareHost = resolved.host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if resolved.scheme == "https"
                || EndpointURLResolver.isTailscaleDomain(bareHost)
                || isTailscaleCGNATIPv4(bareHost) {
                return true
            }
        }
        return EndpointURLResolver.isTailscaleDomain(lower) || isTailscaleCGNATIPv4(lower)
    }

    private func refreshConfiguredEndpointFromBonjour(_ service: DiscoveredMacService) {
        let switchGen = endpointSwitchGeneration
        bonjourRefreshTask?.cancel()
        bonjourRefreshTask = Task { [weak self] in
            guard let self else { return }
            guard let resolved = await self.resolveEndpoint(service, forceRefresh: true) else { return }
            if Task.isCancelled || self.endpointSwitchGeneration != switchGen { return }

            let endpointChanged = (resolved.host != self.configuredHost) || (resolved.port != self.configuredPort)
            if endpointChanged || !self.connectionState.isConnected {
                // Never overwrite HTTPS or Tailscale (*.ts.net / 100.64.0.0/10) endpoints with a LAN Bonjour IP.
                if !Self.isProtectedRemoteEndpoint(self.configuredHost) {
                    self.configuredHost = resolved.host
                    self.configuredPort = resolved.port
                    self.configuredExplicitPort = true
                }
                if self.configuredName.isEmpty {
                    self.configuredName = service.displayName
                }
                self.triggerPeriodicSyncIfDue()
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
        let connection = NWConnection(to: service.endpoint, using: .tcp)
        let key = service.id
        let gate = SingleShotContinuationGate()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let finish: @Sendable ((host: String, port: Int)?) -> Void = { [weak self] result in
                    guard gate.claim() else { return }
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    Task { @MainActor [weak self] in
                        if let self, self.activeResolutions[key] === connection {
                            self.activeResolutions.removeValue(forKey: key)
                        }
                    }
                    continuation.resume(returning: result)
                }

                if let existing = activeResolutions[key], existing !== connection {
                    existing.stateUpdateHandler = nil
                    existing.cancel()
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
        } onCancel: {
            connection.cancel()
        }
    }

    private func resolveViaNetService(serviceName: String) async -> (host: String, port: Int)? {
        await withCheckedContinuation { continuation in
            let gate = SingleShotContinuationGate()
            let resolver = NetService(domain: "local.", type: "_echobean._tcp.", name: serviceName)
            let resolverId = ObjectIdentifier(resolver)
            resolver.delegate = self
            activeNetServiceResolutions[resolverId] = NetServiceResolutionEntry(
                service: resolver,
                gate: gate,
                continuation: continuation
            )
            resolver.resolve(withTimeout: 3.0)

            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                guard let self,
                      let entry = self.activeNetServiceResolutions.removeValue(forKey: resolverId) else {
                    return
                }
                entry.service.stop()
                if entry.gate.claim() {
                    entry.continuation.resume(returning: nil)
                }
            }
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

    @Published var lastError: String?
    @Published var segmentInsightsCache: [String: MobileSegmentInsights] = [:]
    private var consecutiveSyncFailures: Int = 0
    private var nextAutoRetryAt: Date = .distantPast

    // MARK: - Health & Sync Engine

    private func recordSyncFailureBackoff() {
        consecutiveSyncFailures += 1
        let backoffSec = min(120.0, 10.0 * pow(2.0, Double(max(0, consecutiveSyncFailures - 1))))
        nextAutoRetryAt = Date().addingTimeInterval(backoffSec)
    }

    private func startSyncTaskIfNeeded() {
        if syncTask != nil {
            needsAnotherSyncPass = true
            return
        }
        syncTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.needsAnotherSyncPass = false
                _ = await self.checkHealthAndSyncIfReady()
            } while self.needsAnotherSyncPass && !Task.isCancelled
            self.syncTask = nil
        }
    }

    /// User-initiated or event-driven sync: clears backoff and syncs immediately.
    func triggerSync() {
        guard !isUITestSeedMode else { return }
        consecutiveSyncFailures = 0
        nextAutoRetryAt = .distantPast
        startSyncTaskIfNeeded()
    }

    /// Periodic auto-retry sync: respects exponential backoff without resetting failure count.
    func triggerPeriodicSyncIfDue() {
        guard !isUITestSeedMode else { return }
        guard Date() >= nextAutoRetryAt else { return }
        startSyncTaskIfNeeded()
    }

    @discardableResult
    func checkHealthAndSyncIfReady() async -> Bool {
        guard !isUITestSeedMode else { return false }
        guard !configuredHost.isEmpty else {
            connectionState = discoveredServices.isEmpty ? .unconfigured : .discovering
            return false
        }
        guard !isCheckingHealth else {
            needsAnotherSyncPass = true
            return connectionState.isConnected
        }
        isCheckingHealth = true
        defer { isCheckingHealth = false }

        let switchGen = endpointSwitchGeneration
        let displayName = configuredName.isEmpty ? configuredHost : configuredName
        if !connectionState.isConnected {
            connectionState = .connecting
        }

        guard let healthURL = buildURL(path: "/api/health") else {
            recordSyncFailureBackoff()
            connectionState = .offline(macName: displayName, host: configuredHost, port: configuredPort, reason: "无效主机地址")
            return false
        }

        var request = URLRequest(url: healthURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        applyAuthHeader(&request)

        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled, endpointSwitchGeneration == switchGen else { return false }
            guard let httpResponse = response as? HTTPURLResponse else {
                recordSyncFailureBackoff()
                connectionState = .offline(macName: displayName, host: configuredHost, port: configuredPort, reason: "无 HTTP 响应")
                return false
            }
            guard httpResponse.statusCode == 200 else {
                recordSyncFailureBackoff()
                let reason = httpResponse.statusCode == 401 ? "配对口令无效，请重新扫码配对" : "HTTP \(httpResponse.statusCode)"
                lastError = httpResponse.statusCode == 401
                    ? "配对口令无效，请重新扫码或在设置中更新口令"
                    : "电脑端服务响应异常（HTTP \(httpResponse.statusCode)），稍后自动重试"
                connectionState = .offline(macName: displayName, host: configuredHost, port: configuredPort, reason: reason)
                return false
            }

            guard let decoded = try? JSONDecoder().decode(ServerHealthInfo.self, from: data),
                  decoded.ok == true,
                  (decoded.service == nil || decoded.service == "echobean-backend") else {
                recordSyncFailureBackoff()
                let reason = "非 Echooooo 服务端响应（可能被网络认证页面拦截）"
                lastError = "当前网络返回了非 Echooooo 服务内容，已安全暂停同步"
                connectionState = .offline(macName: displayName, host: configuredHost, port: configuredPort, reason: reason)
                return false
            }

            serverHealth = decoded
            if let engine = decoded.asrEngine, !engine.isEmpty {
                remoteAsrEngine = engine
            }
            let resolvedMacName = configuredName.isEmpty ? (decoded.hostname ?? displayName) : configuredName
            if configuredName.isEmpty {
                configuredName = resolvedMacName
            }
            if decoded.tokenRequired == true && decoded.authOk == false {
                recordSyncFailureBackoff()
                let reason = "配对口令无效，请重新扫码配对"
                lastError = "电脑端已启用配对口令保护，请扫码或在设置中填写正确口令"
                connectionState = .offline(
                    macName: resolvedMacName,
                    host: configuredHost,
                    port: configuredPort,
                    reason: reason
                )
                return false
            }
            connectionState = .connected(macName: resolvedMacName, host: configuredHost, port: configuredPort)
            consecutiveSyncFailures = 0
            nextAutoRetryAt = .distantPast
            lastError = nil

            await syncPendingQueue()
            if !Task.isCancelled && endpointSwitchGeneration == switchGen && connectionState.isConnected {
                await fetchRemoteDailyAndTasks(includePastDays: remoteHistoryTasks.isEmpty)
            }
            return true
        } catch {
            guard !Task.isCancelled, endpointSwitchGeneration == switchGen else { return false }
            recordSyncFailureBackoff()
            let friendlyReason: String
            if let urlErr = error as? URLError,
               urlErr.code == .appTransportSecurityRequiresSecureConnection {
                friendlyReason = "iOS 要求异地连接使用 HTTPS（请在 Mac 执行 tailscale serve --bg 8765 或使用 *.ts.net）"
            } else {
                friendlyReason = error.localizedDescription
            }
            lastError = "暂无法连接电脑（\(friendlyReason)），已暂存在手机，稍后自动重试"
            connectionState = .offline(
                macName: displayName,
                host: configuredHost,
                port: configuredPort,
                reason: friendlyReason
            )
            return false
        }
    }

    private func markAuthInvalidOffline() {
        let displayName = configuredName.isEmpty ? configuredHost : configuredName
        recordSyncFailureBackoff()
        lastError = "配对口令无效，请重新扫码配对"
        connectionState = .offline(
            macName: displayName,
            host: configuredHost,
            port: configuredPort,
            reason: "配对口令无效，请重新扫码配对"
        )
    }

    private func markNetworkDroppedOffline(_ reason: String) {
        let displayName = configuredName.isEmpty ? configuredHost : configuredName
        recordSyncFailureBackoff()
        connectionState = .offline(
            macName: displayName,
            host: configuredHost,
            port: configuredPort,
            reason: reason
        )
    }

    func syncPendingQueue() async {
        guard !isUITestSeedMode else { return }
        guard connectionState.isConnected, !isSyncing else { return }
        isSyncing = true
        let bgTask = OneShotBackgroundTask(name: "EchoBeanSilentSync")
        defer {
            isSyncing = false
            reloadQueueState()
            bgTask.end()
        }

        var didUploadAny = false
        var attemptedIds = Set<UUID>()

        // Loop to drain any chunks finalized while earlier chunks were uploading.
        for _ in 0..<8 {
            guard !Task.isCancelled, connectionState.isConnected else { break }

            let pendingChunks = queueStore.pendingAudioChunks().filter { !attemptedIds.contains($0.chunkId) }
            let pendingClips = queueStore.pendingClips().filter { !attemptedIds.contains($0.clipId) }
            let pendingHighlights = queueStore.pendingHighlights().filter { !attemptedIds.contains($0.id) }

            if pendingChunks.isEmpty && pendingClips.isEmpty && pendingHighlights.isEmpty {
                break
            }

            for chunk in pendingChunks {
                guard !Task.isCancelled, connectionState.isConnected else { break }
                attemptedIds.insert(chunk.chunkId)
                if await uploadAudioChunk(chunk) {
                    didUploadAny = true
                }
            }

            for clip in pendingClips {
                guard !Task.isCancelled, connectionState.isConnected else { break }
                attemptedIds.insert(clip.clipId)
                if await uploadClip(clip) {
                    didUploadAny = true
                }
            }

            for highlight in pendingHighlights {
                guard !Task.isCancelled, connectionState.isConnected else { break }
                attemptedIds.insert(highlight.id)
                if await uploadHighlight(highlight) {
                    didUploadAny = true
                }
            }
        }

        if didUploadAny && connectionState.isConnected {
            await fetchRemoteDailyAndTasks()
        }
    }

    private struct UploadSyncResponse: Decodable {
        let ok: Bool?
        let duplicate: Bool?
        let status: String?
        let transcript: String?
        let error: String?
    }

    @discardableResult
    private func uploadAudioChunk(_ chunk: ChunkQueueItem) async -> Bool {
        guard !isUITestSeedMode else { return false }
        // Use `sync=0` for immediate non-blocking persistence ACK on Mac (<50ms) so live long recordings
        // never hit HTTP timeouts waiting on ASR inference.
        guard let url = buildURL(path: "/api/audio/upload?sync=0") else { return false }
        let fileURL = chunk.fileURL(in: queueStore.audioDirectoryURL)
        let boundary = "Boundary-\(UUID().uuidString)"
        let mimeType = EchoBeanTheme.audioMimeType(forFileName: chunk.fileName)
        let recordedAtISO = localISOString(from: chunk.recordedAt)

        var fields: [(String, String)] = [
            ("chunk_id", chunk.externalChunkId ?? chunk.chunkId.uuidString),
            ("recorded_at", recordedAtISO),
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
        if let deviceId = chunk.deviceId, !deviceId.isEmpty {
            fields.append(("device_id", deviceId))
        } else if chunk.deviceType == PassportBLEConstants.deviceType {
            fields.append(("device_id", "folotoy-passport-01"))
        }
        if let transport = chunk.transport, !transport.isEmpty {
            fields.append(("transport", transport))
        } else if chunk.deviceType == PassportBLEConstants.deviceType {
            fields.append(("transport", "ble_relay"))
        }
        if let seq = chunk.seq {
            fields.append(("seq", String(seq)))
        }
        if let batteryPct = chunk.batteryPct {
            fields.append(("battery_pct", String(batteryPct)))
        }
        if let fw = chunk.firmwareVersion, !fw.isEmpty {
            fields.append(("firmware_version", fw))
        }

        // Offload file read and multipart assembly off @MainActor
        let assembledBody: Data? = await Task.detached(priority: .userInitiated) {
            guard FileManager.default.fileExists(atPath: fileURL.path),
                  let audioData = try? Data(contentsOf: fileURL) else {
                return nil
            }
            var body = Data()
            body.reserveCapacity(audioData.count + 1024)
            for (name, value) in fields {
                body.append(Data("--\(boundary)\r\n".utf8))
                body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
                body.append(Data("\(value)\r\n".utf8))
            }
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(chunk.fileName)\"\r\n".utf8))
            body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
            body.append(audioData)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            return body
        }.value

        guard let body = assembledBody else {
            // Missing local audio file cannot self-heal via retries; quarantine permanently so 10s sync loop never spins forever.
            try? queueStore.markAudioPermanentlyFailed(chunkId: chunk.chunkId, error: "本地音频文件不存在")
            reloadQueueState()
            lastError = "部分本地音频文件已丢失，已停止重复重试"
            return false
        }

        try? queueStore.markAudioUploading(chunkId: chunk.chunkId)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)
        request.httpBody = body

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                try? queueStore.markAudioFailed(chunkId: chunk.chunkId, error: "无效响应")
                lastError = "同步响应异常，将在稍后自动重试"
                return false
            }
            if httpResponse.statusCode == 200 {
                // Verify JSON server ACK BEFORE deleting the local `.m4a` file so captive-portal
                // HTML 200 responses or malformed payloads can NEVER destroy un-transcribed recordings.
                guard let decoded = try? JSONDecoder().decode(UploadSyncResponse.self, from: data),
                      decoded.ok == true || decoded.duplicate == true else {
                    try? queueStore.markAudioFailed(chunkId: chunk.chunkId, error: "服务器确认报文无效，已保留本地录音")
                    reloadQueueState()
                    lastError = "未收到电脑端有效确认，已安全保留本地录音"
                    return false
                }
                _ = try? queueStore.markAudioUploaded(chunkId: chunk.chunkId)
                reloadQueueState()
                lastError = nil
                if let err = decoded.error, !err.isEmpty {
                    lastSyncMessage = "已上传，但转写异常：\(err)"
                } else if let text = decoded.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty {
                    let preview = text.count > 24 ? "\(text.prefix(24))…" : text
                    lastSyncMessage = "已转写：\(preview)"
                } else {
                    lastSyncMessage = "已静默同步录音（\(EchoBeanTheme.formatChineseDuration(chunk.durationSec))）"
                }
                return true
            } else if httpResponse.statusCode == 401 {
                try? queueStore.markAudioFailed(chunkId: chunk.chunkId, error: "配对口令无效 (HTTP 401)")
                markAuthInvalidOffline()
                return false
            } else {
                try? queueStore.markAudioFailed(chunkId: chunk.chunkId, error: "HTTP \(httpResponse.statusCode)")
                lastError = "录音上传受阻（HTTP \(httpResponse.statusCode)），稍后自动重试"
                return false
            }
        } catch {
            try? queueStore.markAudioFailed(chunkId: chunk.chunkId, error: error.localizedDescription)
            lastError = "录音同步中断，将在网络恢复后自动重试"
            markNetworkDroppedOffline(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    private func uploadClip(_ clip: ClipQueueItem) async -> Bool {
        guard !isUITestSeedMode else { return false }
        guard let url = buildURL(path: "/api/clip") else { return false }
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
            return false
        }
        request.httpBody = body

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                try? queueStore.markClipFailed(clipId: clip.clipId, error: "无效响应")
                lastError = "收藏同步响应异常，将在稍后自动重试"
                return false
            }
            if httpResponse.statusCode == 200 {
                guard let decoded = try? JSONDecoder().decode(UploadSyncResponse.self, from: data),
                      decoded.ok == true || decoded.duplicate == true else {
                    try? queueStore.markClipFailed(clipId: clip.clipId, error: "服务器确认报文无效，已保留本地收藏")
                    reloadQueueState()
                    lastError = "未收到电脑端有效确认，已安全保留收藏链接"
                    return false
                }
                try? queueStore.markClipUploaded(clipId: clip.clipId)
                reloadQueueState()
                lastError = nil
                lastSyncMessage = "已同步一条\(EchoBeanTheme.sourceDisplayName(clip.sourceApp))收藏"
                return true
            } else if httpResponse.statusCode == 401 {
                try? queueStore.markClipFailed(clipId: clip.clipId, error: "配对口令无效 (HTTP 401)")
                markAuthInvalidOffline()
                return false
            } else {
                try? queueStore.markClipFailed(clipId: clip.clipId, error: "HTTP \(httpResponse.statusCode)")
                lastError = "收藏上传受阻（HTTP \(httpResponse.statusCode)），稍后自动重试"
                return false
            }
        } catch {
            try? queueStore.markClipFailed(clipId: clip.clipId, error: error.localizedDescription)
            lastError = "收藏同步中断，将在网络恢复后自动重试"
            markNetworkDroppedOffline(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    private func uploadHighlight(_ highlight: HighlightQueueItem) async -> Bool {
        guard !isUITestSeedMode else { return false }
        guard let url = buildURL(path: "/api/highlight") else { return false }
        try? queueStore.markHighlightUploading(id: highlight.id)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)

        let payload: [String: Any] = [
            "timestamp": localISOString(from: highlight.timestamp),
            "note": highlight.note
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return false }
        request.httpBody = body

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                try? queueStore.markHighlightFailed(id: highlight.id, error: "无效响应")
                lastError = "重点标记同步响应异常，稍后自动重试"
                return false
            }
            if httpResponse.statusCode == 200 {
                guard let decoded = try? JSONDecoder().decode(UploadSyncResponse.self, from: data),
                      decoded.ok == true || decoded.duplicate == true else {
                    try? queueStore.markHighlightFailed(id: highlight.id, error: "服务器确认报文无效，已保留重点标记")
                    reloadQueueState()
                    lastError = "未收到电脑端有效确认，已安全保留重点标记"
                    return false
                }
                try? queueStore.markHighlightUploaded(id: highlight.id)
                reloadQueueState()
                lastError = nil
                lastSyncMessage = "已同步重点标记"
                return true
            } else if httpResponse.statusCode == 401 {
                try? queueStore.markHighlightFailed(id: highlight.id, error: "配对口令无效 (HTTP 401)")
                markAuthInvalidOffline()
                return false
            } else {
                try? queueStore.markHighlightFailed(id: highlight.id, error: "HTTP \(httpResponse.statusCode)")
                lastError = "重点标记同步受阻（HTTP \(httpResponse.statusCode)），稍后自动重试"
                return false
            }
        } catch {
            try? queueStore.markHighlightFailed(id: highlight.id, error: error.localizedDescription)
            lastError = "重点标记同步中断，将在网络恢复后自动重试"
            markNetworkDroppedOffline(error.localizedDescription)
            return false
        }
    }

    // MARK: - Live Remote Transcripts & Audio Streaming

    private struct RemoteTasksResponse: Decodable {
        let date: String?
        let tasks: [RemoteSegmentItem]?
    }

    func fetchRemoteDaily(for dateKey: String) async -> RemoteDailyResponse? {
        guard !isUITestSeedMode else { return nil }
        guard connectionState.isConnected, let url = buildURL(path: "/api/daily?date=\(dateKey)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        applyAuthHeader(&request)

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return nil
            }
            let decoded = try JSONDecoder().decode(RemoteDailyResponse.self, from: data)
            if let tasks = decoded.tasks, !tasks.isEmpty {
                var byId = Dictionary(uniqueKeysWithValues: remoteHistoryTasks.map { ($0.id, $0) })
                for task in tasks {
                    byId[task.id] = task
                }
                remoteHistoryTasks = byId.values.sorted { ($0.createdAt ?? "") > ($1.createdAt ?? "") }
            }
            return decoded
        } catch {
            return nil
        }
    }

    func fetchRemoteDailyAndTasks(includePastDays: Bool = false) async {
        guard !isUITestSeedMode else { return }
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

    func requestRemoteSummarize(date: String? = nil) async {
        guard connectionState.isConnected, !isGeneratingSummary else { return }
        guard let url = buildURL(path: "/api/summarize") else { return }

        let trimmedDate = date?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetDate = trimmedDate.isEmpty ? localDateKey() : trimmedDate

        isGeneratingSummary = true
        defer { isGeneratingSummary = false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)

        let bodyDict: [String: Any] = [
            "date": targetDate,
            "provider": "auto"
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: bodyDict)

        do {
            let (_, response) = try await session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                if targetDate == localDateKey() {
                    await fetchRemoteDailyAndTasks()
                }
                lastSyncMessage = "已更新 \(targetDate) 要点与待办"
            }
        } catch {
            lastSyncMessage = "生成要点失败，请稍后重试"
        }
    }

    // MARK: - v1.6.0 Per-Segment AI Insights, Follow-Up Chat, Related Memories & Highlight Sync

    func fetchSegmentInsights(segmentId: String, force: Bool = false) async -> MobileSegmentInsights? {
        guard connectionState.isConnected,
              let url = buildURL(path: "/api/segments/\(segmentId)/insights") else {
            return segmentInsightsCache[segmentId]
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["force": force])

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let decoded = try? JSONDecoder().decode(MobileSegmentInsightsResponse.self, from: data),
                  let insights = decoded.insights else {
                return nil
            }
            segmentInsightsCache[segmentId] = insights
            if let idx = remoteTasks.firstIndex(where: { $0.id == segmentId }) {
                remoteTasks[idx].insights = insights
            }
            if let idx = remoteHistoryTasks.firstIndex(where: { $0.id == segmentId }) {
                remoteHistoryTasks[idx].insights = insights
            }
            return insights
        } catch {
            return nil
        }
    }

    func chatWithSegment(
        segmentId: String,
        question: String,
        history: [MobileChatMessage] = []
    ) async throws -> MobileSegmentChatResponse {
        guard connectionState.isConnected,
              let url = buildURL(path: "/api/segments/\(segmentId)/chat") else {
            throw NSError(domain: "EchoBean.AI", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先连接电脑后再使用单条 AI 对话"])
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)

        let historyDicts = history.map { ["role": $0.role, "content": $0.content] }
        let body: [String: Any] = [
            "question": question,
            "history": historyDicts,
            "include_related": true
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "EchoBean.AI", code: code, userInfo: [NSLocalizedDescriptionKey: "AI 对话请求失败（HTTP \(code)）"])
        }
        return try JSONDecoder().decode(MobileSegmentChatResponse.self, from: data)
    }

    func fetchRelatedMemories(segmentId: String, limit: Int = 5) async -> [MobileRelatedMemoryItem] {
        guard connectionState.isConnected,
              let url = buildURL(path: "/api/segments/\(segmentId)/related?limit=\(max(1, min(15, limit)))") else {
            return []
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        applyAuthHeader(&request)

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let decoded = try? JSONDecoder().decode(MobileRelatedMemoriesResponse.self, from: data) else {
                return []
            }
            return decoded.related ?? []
        } catch {
            return []
        }
    }

    @discardableResult
    func setSegmentHighlight(segmentId: String, highlighted: Bool) async -> Bool {
        let taskIdx = remoteTasks.firstIndex(where: { $0.id == segmentId })
        let prevTaskHighlight = taskIdx.flatMap { remoteTasks[$0].highlighted }
        let historyIdx = remoteHistoryTasks.firstIndex(where: { $0.id == segmentId })
        let prevHistoryHighlight = historyIdx.flatMap { remoteHistoryTasks[$0].highlighted }

        let rollback = {
            if let idx = self.remoteTasks.firstIndex(where: { $0.id == segmentId }) {
                self.remoteTasks[idx].highlighted = prevTaskHighlight
            }
            if let idx = self.remoteHistoryTasks.firstIndex(where: { $0.id == segmentId }) {
                self.remoteHistoryTasks[idx].highlighted = prevHistoryHighlight
            }
        }

        if let idx = taskIdx {
            remoteTasks[idx].highlighted = highlighted
        }
        if let idx = historyIdx {
            remoteHistoryTasks[idx].highlighted = highlighted
        }
        guard connectionState.isConnected,
              let url = buildURL(path: "/api/segments/\(segmentId)/highlight") else {
            rollback()
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["highlighted": highlighted])

        do {
            let (_, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return true
            }
            rollback()
            return false
        } catch {
            rollback()
            return false
        }
    }

    @discardableResult
    func retranscribeSegment(_ segmentId: String) async -> Bool {
        guard !isUITestSeedMode else { return false }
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

        let contentDisposition = httpResponse.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let contentType = (httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let ext = Self.inferAudioExtension(contentType: contentType, contentDisposition: contentDisposition)
        return (data, ext)
    }

    private static func inferAudioExtension(contentType: String, contentDisposition: String) -> String {
        let supported: Set<String> = ["m4a", "wav", "mp3", "qta", "aac", "ogg", "opus", "flac", "caf", "aiff"]
        if let range = contentDisposition.range(of: #"filename="?([^";\r\n]+)"?"#, options: [.regularExpression, .caseInsensitive]) {
            let token = String(contentDisposition[range])
            let ext = URL(fileURLWithPath: token.replacingOccurrences(of: "\"", with: "")).pathExtension.lowercased()
            if supported.contains(ext) {
                return ext
            }
        }
        if contentType.contains("wav") { return "wav" }
        if contentType.contains("mpeg") || contentType.contains("mp3") { return "mp3" }
        if contentType.contains("quicktime") { return "qta" }
        if contentType.contains("aac") { return "aac" }
        if contentType.contains("opus") { return "opus" }
        if contentType.contains("ogg") { return "ogg" }
        if contentType.contains("flac") { return "flac" }
        if contentType.contains("x-caf") || contentType.contains("audio/caf") { return "caf" }
        if contentType.contains("aiff") { return "aiff" }
        return "m4a"
    }

    // MARK: - Ask My Echoes (Mac + Obsidian Online / Local Offline Fallback)

    func askMemories(
        question: String,
        history: [MobileChatMessage] = [],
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

            var payload: [String: Any] = [
                "question": trimmed,
                "days": max(1, min(365, days)),
                "limit": max(1, min(20, limit)),
                "include_obsidian": includeObsidian
            ]
            if !history.isEmpty {
                payload["history"] = history.map { ["role": $0.role, "content": $0.content] }
            }
            request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

            do {
                let (data, response) = try await session.data(for: request)
                if let httpResponse = response as? HTTPURLResponse {
                    if httpResponse.statusCode == 200,
                       let decoded = try? JSONDecoder().decode(MobileAskMemoryResponse.self, from: data) {
                        return decoded
                    }
                    let serverErr = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                        .flatMap { ($0["error"] as? String) ?? ($0["detail"] as? String) }
                    let errDetail = serverErr?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                        ? serverErr!
                        : "HTTP \(httpResponse.statusCode)"
                    let localFallback = searchLocalMemoriesOffline(question: trimmed, days: days, limit: limit)
                    let fallbackNote = localFallback.citations.isEmpty
                        ? "本机缓存中也暂未找到直接匹配的记录。"
                        : "已先为你展示手机本地缓存中的 \(localFallback.citations.count) 条相关片段供参考。"
                    return MobileAskMemoryResponse(
                        ok: false,
                        question: trimmed,
                        answer: "已连接 Mac，但服务端检索返回错误（\(errDetail)），请稍后重试或查看 Mac 端日志。\n\n\(fallbackNote)",
                        mode: "server_error",
                        citations: localFallback.citations
                    )
                }
            } catch {
                let localFallback = searchLocalMemoriesOffline(question: trimmed, days: days, limit: limit)
                let fallbackNote = localFallback.citations.isEmpty
                    ? "本机缓存中也暂未找到直接匹配的记录。"
                    : "已先为你展示手机本地缓存中的 \(localFallback.citations.count) 条相关片段供参考。"
                return MobileAskMemoryResponse(
                    ok: false,
                    question: trimmed,
                    answer: "已连接 Mac，但本次检索请求未完成（\(error.localizedDescription)），请稍后重试。\n\n\(fallbackNote)",
                    mode: "server_error",
                    citations: localFallback.citations
                )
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

    func buildURL(path: String) -> URL? {
        guard !configuredHost.isEmpty else { return nil }
        return EndpointURLResolver.buildHTTPURL(
            host: configuredHost,
            port: configuredPort,
            explicitPort: configuredExplicitPort,
            path: path
        )
    }

    func buildWebSocketURL(path: String) -> URL? {
        guard !configuredHost.isEmpty else { return nil }
        return EndpointURLResolver.buildWebSocketURL(
            host: configuredHost,
            port: configuredPort,
            explicitPort: configuredExplicitPort,
            path: path
        )
    }

    private func applyAuthHeader(_ request: inout URLRequest) {
        if !configuredToken.isEmpty {
            request.setValue(configuredToken, forHTTPHeaderField: "X-EchoBean-Token")
        }
    }

    private func startPeriodicSyncLoop() {
        guard !isUITestSeedMode else { return }
        periodicSyncTimer?.invalidate()
        periodicSyncTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard !self.configuredHost.isEmpty else { return }
                if self.totalPendingCount > 0 || !self.connectionState.isConnected {
                    self.triggerPeriodicSyncIfDue()
                } else {
                    await self.fetchRemoteDailyAndTasks()
                }
            }
        }
    }

    func triggerRemoteEnvironmentDeploy(target: String) async -> (ok: Bool, message: String) {
        guard !isUITestSeedMode else {
            return (false, "UI 测试预览模式已禁用远程同步")
        }
        guard let url = buildURL(path: "/api/environment/deploy") else {
            return (false, "尚未配置 Mac 工作台地址")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)
        let payload: [String: Any] = [
            "target": target,
            "method": "auto",
            "force": false,
            "sync": false
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return (false, "Mac 工作台接口暂不可用，请确认 Mac 端为最新 v1.6.0+")
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ok = obj["ok"] as? Bool {
                if ok {
                    _ = await checkHealthAndSyncIfReady()
                    return (true, "已向 Mac 工作台下发「\(target)」部署任务")
                }
                let err = (obj["error"] as? String) ?? "部署启动失败"
                return (false, err)
            }
            return (true, "已触发 Mac 端部署")
        } catch {
            return (false, error.localizedDescription)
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
        remoteAsrEngine = "sensevoice"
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
        let senderId = ObjectIdentifier(sender)
        Task { @MainActor [weak self] in
            guard let self,
                  let entry = self.activeNetServiceResolutions.removeValue(forKey: senderId) else {
                return
            }
            entry.service.stop()
            guard entry.gate.claim() else { return }
            if let hostName, !hostName.isEmpty, port > 0 {
                entry.continuation.resume(returning: (host: hostName, port: port))
            } else {
                entry.continuation.resume(returning: nil)
            }
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let senderId = ObjectIdentifier(sender)
        Task { @MainActor [weak self] in
            guard let self,
                  let entry = self.activeNetServiceResolutions.removeValue(forKey: senderId) else {
                return
            }
            entry.service.stop()
            guard entry.gate.claim() else { return }
            entry.continuation.resume(returning: nil)
        }
    }
}
