import EchoBeanCore
import Foundation

// MARK: - GET /api/health

struct HealthResponse: Codable, Equatable {
    let ok: Bool
    let service: String
    let version: String
    let tokenRequired: Bool
    let authOk: Bool
    let port: Int
    let lanIP: String
    let tailscaleIP: String?
    let tailscaleDNSName: String?
    let tailscaleHTTPSURL: String?
    let hostname: String
    let pairingURL: String
    let tailscalePairingURL: String?
    let asrMode: String
    let asrEngine: String
    let asrReady: Bool
    let asrModel: String
    let asrCloudPreset: String
    let ytDlpReady: Bool
    let ffmpegReady: Bool
    let obsidianDir: String
    let notebooklmDir: String
    let cloudDirsDetected: [String]
    let syncDirs: [String]
    let watchFolderEnabled: Bool
    let watchFolders: [String]
    let watchFolderPollSec: Int
    let runtimeMode: String?
    let bonjourService: String
    let mdnsHostname: String
    let autoSummarizeEnabled: Bool
    let autoSummarizeDebounceSec: Int
    let autoSummarizeStatus: AutoSummarizeStatus?

    enum CodingKeys: String, CodingKey {
        case ok, service, version, port, hostname
        case tokenRequired = "token_required"
        case authOk = "auth_ok"
        case lanIP = "lan_ip"
        case tailscaleIP = "tailscale_ip"
        case tailscaleDNSName = "tailscale_dns_name"
        case tailscaleHTTPSURL = "tailscale_https_url"
        case pairingURL = "pairing_url"
        case tailscalePairingURL = "tailscale_pairing_url"
        case asrMode = "asr_mode"
        case asrEngine = "asr_engine"
        case asrReady = "asr_ready"
        case asrModel = "asr_model"
        case asrCloudPreset = "asr_cloud_preset"
        case ytDlpReady = "yt_dlp_ready"
        case ffmpegReady = "ffmpeg_ready"
        case obsidianDir = "obsidian_dir"
        case notebooklmDir = "notebooklm_dir"
        case cloudDirsDetected = "cloud_dirs_detected"
        case syncDirs = "sync_dirs"
        case watchFolderEnabled = "watch_folder_enabled"
        case watchFolders = "watch_folders"
        case watchFolderPollSec = "watch_folder_poll_sec"
        case runtimeMode = "runtime_mode"
        case bonjourService = "bonjour_service"
        case mdnsHostname = "mdns_hostname"
        case autoSummarizeEnabled = "auto_summarize_enabled"
        case autoSummarizeDebounceSec = "auto_summarize_debounce_sec"
        case autoSummarizeStatus = "auto_summarize_status"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        service = try c.decodeIfPresent(String.self, forKey: .service) ?? "echobean-backend"
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "1.0.0"
        tokenRequired = try c.decodeIfPresent(Bool.self, forKey: .tokenRequired) ?? false
        authOk = try c.decodeIfPresent(Bool.self, forKey: .authOk) ?? true
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 8765
        lanIP = try c.decodeIfPresent(String.self, forKey: .lanIP) ?? "127.0.0.1"
        let rawTSIP = try c.decodeIfPresent(String.self, forKey: .tailscaleIP)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        tailscaleIP = rawTSIP.isEmpty ? nil : rawTSIP
        let rawTSDNS = try c.decodeIfPresent(String.self, forKey: .tailscaleDNSName)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        tailscaleDNSName = rawTSDNS.isEmpty ? nil : rawTSDNS
        let rawTSHTTPS = try c.decodeIfPresent(String.self, forKey: .tailscaleHTTPSURL)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        tailscaleHTTPSURL = rawTSHTTPS.isEmpty ? nil : rawTSHTTPS
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ProcessInfo.processInfo.hostName
        pairingURL = try c.decodeIfPresent(String.self, forKey: .pairingURL) ?? ""
        let rawTSPair = try c.decodeIfPresent(String.self, forKey: .tailscalePairingURL)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        tailscalePairingURL = rawTSPair.isEmpty ? nil : rawTSPair
        asrMode = try c.decodeIfPresent(String.self, forKey: .asrMode) ?? "local"
        asrEngine = try c.decodeIfPresent(String.self, forKey: .asrEngine) ?? "auto"
        asrReady = try c.decodeIfPresent(Bool.self, forKey: .asrReady) ?? false
        asrModel = try c.decodeIfPresent(String.self, forKey: .asrModel) ?? ""
        asrCloudPreset = try c.decodeIfPresent(String.self, forKey: .asrCloudPreset) ?? "siliconflow"
        ytDlpReady = try c.decodeIfPresent(Bool.self, forKey: .ytDlpReady) ?? false
        ffmpegReady = try c.decodeIfPresent(Bool.self, forKey: .ffmpegReady) ?? false
        obsidianDir = try c.decodeIfPresent(String.self, forKey: .obsidianDir) ?? ""
        notebooklmDir = try c.decodeIfPresent(String.self, forKey: .notebooklmDir) ?? ""
        cloudDirsDetected = try c.decodeIfPresent([String].self, forKey: .cloudDirsDetected) ?? []
        syncDirs = try c.decodeIfPresent([String].self, forKey: .syncDirs) ?? []
        watchFolderEnabled = try c.decodeIfPresent(Bool.self, forKey: .watchFolderEnabled) ?? false
        watchFolders = try c.decodeIfPresent([String].self, forKey: .watchFolders) ?? []
        watchFolderPollSec = try c.decodeIfPresent(Int.self, forKey: .watchFolderPollSec) ?? 10
        runtimeMode = try c.decodeIfPresent(String.self, forKey: .runtimeMode)
        bonjourService = try c.decodeIfPresent(String.self, forKey: .bonjourService) ?? "_echobean._tcp.local."
        let fallbackShort = hostname.split(separator: ".").first.map(String.init) ?? hostname
        mdnsHostname = try c.decodeIfPresent(String.self, forKey: .mdnsHostname) ?? "\(fallbackShort).local"
        autoSummarizeEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoSummarizeEnabled) ?? true
        autoSummarizeDebounceSec = try c.decodeIfPresent(Int.self, forKey: .autoSummarizeDebounceSec) ?? 45
        autoSummarizeStatus = try c.decodeIfPresent(AutoSummarizeStatus.self, forKey: .autoSummarizeStatus)
    }

    var hasTailscale: Bool {
        tailscalePairingURL != nil || tailscaleIP != nil || tailscaleHTTPSURL != nil
    }
}

// MARK: - GET /api/tasks

struct TasksResponse: Codable, Equatable {
    let date: String
    let tasks: [TaskItem]
}

struct MemoryFlashcard: Codable, Identifiable, Equatable, Hashable {
    let front: String
    let back: String

    var id: String { "\(front)||\(back)" }

    init(front: String, back: String) {
        self.front = front
        self.back = back
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        front = try c.decodeIfPresent(String.self, forKey: .front) ?? ""
        back = try c.decodeIfPresent(String.self, forKey: .back) ?? ""
    }
}

struct SegmentInsights: Codable, Equatable {
    let oneLiner: String
    let keyPoints: [String]
    let goldenQuotes: [String]
    let actionItems: [String]
    let tags: [String]
    let flashcards: [MemoryFlashcard]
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

    init(
        oneLiner: String = "",
        keyPoints: [String] = [],
        goldenQuotes: [String] = [],
        actionItems: [String] = [],
        tags: [String] = [],
        flashcards: [MemoryFlashcard] = [],
        generatedAt: String? = nil,
        mode: String? = nil
    ) {
        self.oneLiner = oneLiner
        self.keyPoints = keyPoints
        self.goldenQuotes = goldenQuotes
        self.actionItems = actionItems
        self.tags = tags
        self.flashcards = flashcards
        self.generatedAt = generatedAt
        self.mode = mode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        oneLiner = try c.decodeIfPresent(String.self, forKey: .oneLiner) ?? ""
        keyPoints = try c.decodeIfPresent([String].self, forKey: .keyPoints) ?? []
        goldenQuotes = try c.decodeIfPresent([String].self, forKey: .goldenQuotes) ?? []
        actionItems = try c.decodeIfPresent([String].self, forKey: .actionItems) ?? []
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        flashcards = try c.decodeIfPresent([MemoryFlashcard].self, forKey: .flashcards) ?? []
        generatedAt = try c.decodeIfPresent(String.self, forKey: .generatedAt)
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
    }

    var isMeaningful: Bool {
        !oneLiner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !keyPoints.isEmpty
            || !goldenQuotes.isEmpty
            || !actionItems.isEmpty
            || !flashcards.isEmpty
    }
}

struct TaskItem: Codable, Identifiable, Equatable {
    let id: String
    let kind: String
    var status: String
    var title: String
    let localHhmm: String?
    let sourceURL: String?
    let author: String?
    let platform: String?
    let transcript: String?
    let polishedTranscript: String?
    let polishModel: String?
    let polishedAt: String?
    let polishDiffTerms: [PolishDiffTerm]?
    let durationSec: Double?
    let savedSilenceSec: Double?
    let isHighlight: Bool
    let highlightNote: String?
    let hasAudio: Bool
    let audioURL: String?
    let asrEngine: String?
    let sessionId: String?
    let sessionLabel: String?
    let seq: Int?
    let deviceType: String?
    let createdAt: String?
    var error: String?
    var stage: String?
    var stageLabel: String?
    var progressPct: Int?
    var coverUrl: String?
    var highlighted: Bool?
    var insights: SegmentInsights?
    var clipMeta: ClipTaskMetadata?

    enum CodingKeys: String, CodingKey {
        case id, kind, status, title, author, platform, transcript, error
        case stage, highlighted, insights, seq
        case clipMeta = "clip_meta"
        case polishedTranscript = "polished_transcript"
        case polishModel = "polish_model"
        case polishedAt = "polished_at"
        case polishDiffTerms = "polish_diff_terms"
        case localHhmm = "local_hhmm"
        case sourceURL = "source_url"
        case durationSec = "duration_sec"
        case savedSilenceSec = "saved_silence_sec"
        case isHighlight = "is_highlight"
        case highlightNote = "highlight_note"
        case hasAudio = "has_audio"
        case audioURL = "audio_url"
        case asrEngine = "asr_engine"
        case sessionId = "session_id"
        case sessionLabel = "session_label"
        case deviceType = "device_type"
        case createdAt = "created_at"
        case stageLabel = "stage_label"
        case progressPct = "progress_pct"
        case coverUrl = "cover_url"
    }

    init(
        id: String,
        kind: String,
        status: String,
        title: String,
        localHhmm: String? = nil,
        sourceURL: String? = nil,
        author: String? = nil,
        platform: String? = nil,
        transcript: String? = nil,
        polishedTranscript: String? = nil,
        polishModel: String? = nil,
        polishedAt: String? = nil,
        polishDiffTerms: [PolishDiffTerm]? = nil,
        durationSec: Double? = nil,
        savedSilenceSec: Double? = nil,
        isHighlight: Bool = false,
        highlightNote: String? = nil,
        hasAudio: Bool = false,
        audioURL: String? = nil,
        asrEngine: String? = nil,
        sessionId: String? = nil,
        sessionLabel: String? = nil,
        seq: Int? = nil,
        deviceType: String? = nil,
        createdAt: String? = nil,
        error: String? = nil,
        stage: String? = nil,
        stageLabel: String? = nil,
        progressPct: Int? = nil,
        coverUrl: String? = nil,
        highlighted: Bool? = nil,
        insights: SegmentInsights? = nil,
        clipMeta: ClipTaskMetadata? = nil
    ) {
        self.id = id
        self.kind = kind
        self.status = status
        self.title = title
        self.clipMeta = clipMeta
        self.localHhmm = localHhmm
        self.sourceURL = sourceURL
        self.author = author
        self.platform = platform
        self.transcript = transcript
        self.polishedTranscript = polishedTranscript
        self.polishModel = polishModel
        self.polishedAt = polishedAt
        self.polishDiffTerms = polishDiffTerms
        self.durationSec = durationSec
        self.savedSilenceSec = savedSilenceSec
        self.isHighlight = isHighlight
        self.highlightNote = highlightNote
        self.hasAudio = hasAudio
        self.audioURL = audioURL
        self.asrEngine = asrEngine
        self.sessionId = sessionId
        self.sessionLabel = sessionLabel
        self.seq = seq
        self.deviceType = deviceType
        self.createdAt = createdAt
        self.error = error
        self.stage = stage
        self.stageLabel = stageLabel
        self.progressPct = progressPct
        self.coverUrl = coverUrl
        self.highlighted = highlighted
        self.insights = insights
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "audio"
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "queued"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未命名任务"
        localHhmm = try c.decodeIfPresent(String.self, forKey: .localHhmm)
        sourceURL = try c.decodeIfPresent(String.self, forKey: .sourceURL)
        author = try c.decodeIfPresent(String.self, forKey: .author)
        platform = try c.decodeIfPresent(String.self, forKey: .platform)
        transcript = try c.decodeIfPresent(String.self, forKey: .transcript)
        polishedTranscript = try c.decodeIfPresent(String.self, forKey: .polishedTranscript)
        polishModel = try c.decodeIfPresent(String.self, forKey: .polishModel)
        polishedAt = try c.decodeIfPresent(String.self, forKey: .polishedAt)
        polishDiffTerms = try c.decodeIfPresent([PolishDiffTerm].self, forKey: .polishDiffTerms)
        durationSec = try c.decodeIfPresent(Double.self, forKey: .durationSec)
        savedSilenceSec = try c.decodeIfPresent(Double.self, forKey: .savedSilenceSec)
        isHighlight = try c.decodeIfPresent(Bool.self, forKey: .isHighlight) ?? false
        highlightNote = try c.decodeIfPresent(String.self, forKey: .highlightNote)
        hasAudio = try c.decodeIfPresent(Bool.self, forKey: .hasAudio) ?? false
        audioURL = try c.decodeIfPresent(String.self, forKey: .audioURL)
        asrEngine = try c.decodeIfPresent(String.self, forKey: .asrEngine)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        sessionLabel = try c.decodeIfPresent(String.self, forKey: .sessionLabel)
        seq = try c.decodeIfPresent(Int.self, forKey: .seq)
        deviceType = try c.decodeIfPresent(String.self, forKey: .deviceType)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        stage = try c.decodeIfPresent(String.self, forKey: .stage)
        stageLabel = try c.decodeIfPresent(String.self, forKey: .stageLabel)
        progressPct = try c.decodeIfPresent(Int.self, forKey: .progressPct)
        coverUrl = try c.decodeIfPresent(String.self, forKey: .coverUrl)
        highlighted = try c.decodeIfPresent(Bool.self, forKey: .highlighted)
        insights = try c.decodeIfPresent(SegmentInsights.self, forKey: .insights)
        if let stored = try? c.decodeIfPresent(ClipTaskMetadata.self, forKey: .clipMeta) {
            clipMeta = stored
        } else if let flat = try? ClipTaskMetadata(from: decoder), !flat.isEmpty {
            clipMeta = flat
        } else {
            clipMeta = nil
        }
    }

    // MARK: Clip metadata (top-level keys or nested `metadata`)

    var clipErrorCode: String? { clipMeta?.clipErrorCode }
    var textQuality: String? { clipMeta?.textQuality }
    var webviewRequestId: String? { clipMeta?.webviewRequestId }
    var webviewUrl: String? { clipMeta?.webviewUrl }
    var clipTrack: String? { clipMeta?.track }

    /// Task is paused until the user finishes a one-time confirmation in the in-app web page.
    var isAwaitingUserVerification: Bool {
        if (stage ?? "").lowercased() == "awaiting_user" { return true }
        return (clipErrorCode ?? "").lowercased() == "needs_human"
    }

    /// Small label shown next to the title when the body is a caption rather than a spoken transcript.
    var textSourceBadgeLabel: String? {
        guard kind == "clip" else { return nil }
        let hasBody = !(transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(polishedTranscript ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasBody else { return nil }
        let track = (clipTrack ?? "").lowercased()
        if track == "douyin-note-text" { return "图文文案" }
        let quality = (textQuality ?? "").lowercased()
        if quality == "caption_only" || quality == "meta_only" || track == "meta-only" {
            return "作者配文"
        }
        return nil
    }

    var isProcessingActive: Bool {
        let s = status.lowercased()
        return s == "queued" || s == "processing" || s == "pending" || s == "running"
    }

    var isError: Bool {
        let s = status.lowercased()
        return s == "error" || s == "failed"
    }

    var displayStageLabel: String {
        if let label = stageLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        switch (stage ?? "").lowercased() {
        case "queued": return "排队处理中..."
        case "awaiting_user": return "需要完成一次确认"
        case "resolving_url": return "解析链接中..."
        case "fetching_metadata": return "获取封面与标题..."
        case "extracting_audio": return "提取音轨中..."
        case "transcribing": return "语音转文字中..."
        case "generating_insights": return "AI 提炼洞察中..."
        case "exporting": return "写入知识库中..."
        case "done": return "已完成"
        case "error": return "处理异常"
        default: return isProcessingActive ? "整理中..." : ""
        }
    }

    var inferredPlatform: String {
        guard let urlStr = sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !urlStr.isEmpty else {
            return kind == "audio" ? "语音" : "网页"
        }
        let source = URLSchemeParser.inferSourceApp(for: urlStr)
        return source == "web" ? "网页视频" : URLSchemeParser.platformDisplayName(for: source)
    }

    var displayPlatform: String {
        if let platform = platform?.trimmingCharacters(in: .whitespacesAndNewlines), !platform.isEmpty {
            return ASREngineCatalog.platformDisplayName(platform)
        }
        return inferredPlatform
    }

    var displayLocalTime: String {
        if let hhmm = localHhmm?.trimmingCharacters(in: .whitespacesAndNewlines), !hhmm.isEmpty {
            return hhmm
        }
        return EchoDateParser.formatLocalHHmm(from: createdAt) ?? "--:--"
    }

    var displayASREngine: String? {
        guard let raw = asrEngine?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return ASREngineCatalog.shortBadgeName(raw)
    }

    var displaySessionLabel: String? {
        guard let raw = sessionLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    var sourceBadge: TaskSourceBadge? {
        if let rawDevice = deviceType?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDevice.isEmpty {
            return TaskSourceBadge.from(rawSource: rawDevice)
        }
        if let rawPlatform = platform?.trimmingCharacters(in: .whitespacesAndNewlines),
           rawPlatform.lowercased() == "webhook" {
            return TaskSourceBadge.from(rawSource: rawPlatform)
        }
        return nil
    }

    var displayDeviceType: String? {
        sourceBadge?.label
    }

    var cleanedError: String? {
        ErrorMessageCleaner.clean(error)
    }
}

// MARK: - Error Cleanup & Share-Text Extraction

enum ErrorMessageCleaner {
    static func clean(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }

        // Unwrap JSON error payloads like {"detail":"..."}
        if text.hasPrefix("{"),
           let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["detail", "message", "error"] {
                if let val = obj[key] as? String, !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    text = val.trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
        }

        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return nil }

        // Strip Python tracebacks to the final exception message
        var candidate: String
        if lines.contains(where: { $0.hasPrefix("Traceback (most recent call last)") || $0.hasPrefix("File \"") }) {
            let nonTraceLines = lines.filter { !$0.hasPrefix("Traceback (most recent call last)") && !$0.hasPrefix("File \"") }
            candidate = nonTraceLines.last ?? lines.last ?? lines[0]
        } else if let errorLine = lines.first(where: { $0.hasPrefix("ERROR:") || $0.hasPrefix("Error:") }) {
            candidate = errorLine
        } else {
            candidate = lines[0]
        }

        for prefix in [
            "ERROR:", "Error:", "yt-dlp:", "RuntimeError:", "ValueError:",
            "Exception:", "OSError:", "TimeoutError:", "httpx.ConnectError:",
            "httpx.ReadTimeout:", "httpx.ConnectTimeout:", "sqlite3.OperationalError:"
        ] {
            if candidate.hasPrefix(prefix) {
                candidate = String(candidate.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Normalize common low-level transport errors into concise Chinese copy
        let lower = candidate.lowercased()
        if lower.contains("connection refused") || lower.contains("could not connect to the server") || lower.contains("failed to establish a new connection") {
            return "无法连接到目标服务，请确认服务已启动或网络正常"
        }
        if lower.contains("timed out") || lower.contains("request timeout") || lower.contains("readtimeout") {
            return "请求响应超时，请检查网络或稍后重试"
        }
        if lower.contains("invalid or missing echobean pairing token") {
            return "设备配对安全口令校验未通过，请在「设置」确认口令配置"
        }
        if lower == "internal server error" {
            return "服务内部处理异常，请稍后重试"
        }

        if candidate.isEmpty {
            candidate = lines[0]
        }

        if candidate.count > 180 {
            candidate = String(candidate.prefix(177)) + "..."
        }
        return candidate
    }
}

enum ShareTextExtractor {
    struct Result: Equatable {
        let url: String
        let platform: String
        let sourceApp: String
        let suggestedNote: String
        let hadSurroundingCopy: Bool
        let isRecognizedMediaSource: Bool
        /// Original pasted text, forwarded to the backend as `raw_share_text`.
        let rawText: String
    }

    static func extract(from rawInput: String) -> Result? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let payload = URLSchemeParser.extractSharePayload(from: trimmed) else {
            return nil
        }
        return Result(
            url: payload.url,
            platform: payload.platformLabel,
            sourceApp: payload.sourceApp,
            suggestedNote: payload.formattedNote,
            hadSurroundingCopy: trimmed != payload.url,
            isRecognizedMediaSource: payload.isRecognizedMediaSource,
            rawText: trimmed
        )
    }

    static func inferPlatform(from urlStr: String) -> String {
        URLSchemeParser.platformDisplayName(for: URLSchemeParser.inferSourceApp(for: urlStr))
    }
}

// MARK: - ASR Engine Metadata & Date Formatting

enum ASREngineCatalog {
    struct Option: Identifiable, Hashable {
        let id: String
        let title: String
        let shortName: String
    }

    struct CloudPreset: Identifiable, Hashable {
        let id: String
        let title: String
        let baseURL: String
        let model: String
    }

    static let cloudPresets: [CloudPreset] = [
        CloudPreset(
            id: "siliconflow",
            title: "SiliconFlow（推荐）",
            baseURL: "https://api.siliconflow.cn/v1",
            model: "FunAudioLLM/SenseVoiceSmall"
        ),
        CloudPreset(
            id: "groq",
            title: "Groq（极速）",
            baseURL: "https://api.groq.com/openai/v1",
            model: "whisper-large-v3-turbo"
        ),
        CloudPreset(
            id: "openai",
            title: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            model: "gpt-4o-mini-transcribe"
        ),
        CloudPreset(
            id: "custom",
            title: "自定义接口",
            baseURL: "",
            model: ""
        ),
    ]

    static let options: [Option] = [
        Option(id: "auto", title: "自动选择（推荐）", shortName: "自动"),
        Option(id: "sensevoice", title: "轻量高速离线模型", shortName: "本地模型"),
        Option(id: "mlx-whisper", title: "Apple 芯片增强模型", shortName: "增强模型"),
        Option(id: "whisper-cli", title: "通用离线模型", shortName: "离线模型"),
        Option(id: "faster-whisper", title: "标准离线模型", shortName: "离线模型"),
        Option(id: "cloud", title: "云端增强服务", shortName: "云端")
    ]

    static func shortBadgeName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "sensevoice", "sensevoice-small", "sensevoicesmall":
            return "本机离线"
        case "mlx-whisper", "mlx":
            return "本机增强"
        case "whisper-cli", "whisper.cpp":
            return "本机离线"
        case "faster-whisper":
            return "本机离线"
        case "cloud", "cloud_openai_compat", "siliconflow", "groq", "openai":
            return "云端增强"
        case "auto":
            return "自动"
        default:
            return raw
        }
    }

    static func headerBadgeName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "sensevoice", "sensevoice-small", "sensevoicesmall":
            return "本地离线模型"
        case "mlx-whisper", "mlx":
            return "本地增强模型"
        case "whisper-cli", "whisper.cpp":
            return "本地通用模型"
        case "faster-whisper":
            return "本地离线模型"
        case "cloud", "cloud_openai_compat":
            return "云端增强"
        case "auto":
            return "自动匹配"
        default:
            return raw
        }
    }

    static func platformDisplayName(_ raw: String) -> String {
        URLSchemeParser.platformDisplayName(for: raw)
    }
}

enum SourceBadgeTone: Equatable {
    case indigo
    case teal
    case blue
    case orange
    case purple
    case pink
    case red
    case gray
}

struct TaskSourceBadge: Equatable {
    let label: String
    let icon: String
    let tone: SourceBadgeTone

    static func from(rawSource: String) -> TaskSourceBadge {
        let trimmed = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasSuffix(".local") || lower.contains(".local") {
            return TaskSourceBadge(label: "iPhone", icon: "iphone", tone: .blue)
        }
        switch lower {
        case "mac_mic", "mac-mic", "mac", "mac_app", "macos":
            return TaskSourceBadge(label: "本机录音", icon: "mic.fill", tone: .teal)
        case "ios", "iphone", "ipad":
            return TaskSourceBadge(label: "iPhone", icon: "iphone", tone: .blue)
        case "folotoy", "folotoy_passport", "ai_passport", "esp32", "esp32c3", "esp32-c3", "esp32s3", "esp32-s3":
            return TaskSourceBadge(label: "随身录音器", icon: "waveform.and.mic", tone: .indigo)
        case "omi":
            return TaskSourceBadge(label: "Omi", icon: "dot.radiowaves.left.and.right", tone: .teal)
        case "plaud":
            return TaskSourceBadge(label: "Plaud", icon: "creditcard.fill", tone: .blue)
        case "apple_voicememos", "voicememos":
            return TaskSourceBadge(label: "语音备忘录", icon: "waveform", tone: .red)
        case "apple_watch", "watchos":
            return TaskSourceBadge(label: "Apple Watch", icon: "applewatch", tone: .indigo)
        case "feishu", "lark":
            return TaskSourceBadge(label: "飞书", icon: "doc.text.fill", tone: .blue)
        case "watch_folder", "watch":
            return TaskSourceBadge(label: "自动导入", icon: "folder.badge.gearshape", tone: .orange)
        case "mac_drop":
            return TaskSourceBadge(label: "本地导入", icon: "tray.and.arrow.down.fill", tone: .teal)
        case "webhook":
            return TaskSourceBadge(label: "快捷推送", icon: "bolt.horizontal.fill", tone: .purple)
        case "generic", "custom", "other":
            return TaskSourceBadge(label: "外部设备", icon: "externaldrive", tone: .gray)
        default:
            return TaskSourceBadge(label: "外部设备", icon: "externaldrive", tone: .gray)
        }
    }
}

enum EchoDateParser {
    private static let lock = NSLock()

    private static let isoWithFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let localTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeZone = .current
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let fallbackFormatters: [DateFormatter] = {
        ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss.SSSSSS"].map { fmt in
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = fmt
            return f
        }
    }()

    static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        if let d = isoWithFrac.date(from: raw) { return d }
        if let d = isoStandard.date(from: raw) { return d }
        for fallback in fallbackFormatters {
            if let d = fallback.date(from: raw) { return d }
        }
        return nil
    }

    static func formatLocalHHmm(from raw: String?) -> String? {
        guard let date = parseISO8601(raw) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        localTimeFormatter.timeZone = .current
        return localTimeFormatter.string(from: date)
    }
}

// MARK: - Segment Actions

struct RetranscribeRequest: Codable {
    let engine: String?
}

struct RetranscribeResponse: Codable {
    let ok: Bool
    let task: TaskItem?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        task = try c.decodeIfPresent(TaskItem.self, forKey: .task)
    }
}

struct DeleteSegmentResponse: Codable {
    let ok: Bool
    let deletedId: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case deletedId = "deleted_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        deletedId = try c.decodeIfPresent(String.self, forKey: .deletedId)
    }
}

// MARK: - POST /api/clip & POST /api/highlight

struct ClipSubmitRequest: Codable {
    let url: String
    let sourceApp: String
    let note: String
    let clippedAt: String
    let sync: Bool
    var rawShareText: String? = nil

    enum CodingKeys: String, CodingKey {
        case url, note, sync
        case sourceApp = "source_app"
        case clippedAt = "clipped_at"
        case rawShareText = "raw_share_text"
    }
}

struct ClipSubmitResponse: Codable {
    let ok: Bool
    let taskID: String?
    let clipID: String?
    let status: String?
    let url: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case ok, status, url, error
        case taskID = "task_id"
        case clipID = "clip_id"
    }
}

struct HighlightSubmitRequest: Codable {
    let timestamp: String
    let note: String
}

struct HighlightSubmitResponse: Codable {
    let ok: Bool
    let taskID: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case taskID = "task_id"
    }
}

// MARK: - Structured Summary Models

struct SummaryTodoItem: Codable, Equatable, Hashable {
    let text: String
    var done: Bool

    init(text: String, done: Bool = false) {
        self.text = text
        self.done = done
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
    }
}

struct SummaryVideoCard: Codable, Equatable, Hashable {
    let title: String
    let author: String
    let platform: String
    let url: String
    let takeaway: String

    init(title: String = "", author: String = "", platform: String = "", url: String = "", takeaway: String = "") {
        self.title = title
        self.author = author
        self.platform = platform
        self.url = url
        self.takeaway = takeaway
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        takeaway = try c.decodeIfPresent(String.self, forKey: .takeaway) ?? ""
    }
}

struct SummaryHighlightItem: Codable, Equatable, Hashable {
    let time: String
    let note: String
    let transcript: String

    init(time: String = "", note: String = "", transcript: String = "") {
        self.time = time
        self.note = note
        self.transcript = transcript
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        time = try c.decodeIfPresent(String.self, forKey: .time) ?? ""
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        transcript = try c.decodeIfPresent(String.self, forKey: .transcript) ?? ""
    }
}

struct SummaryStructured: Codable, Equatable {
    let overview: String
    let keyPoints: [String]
    let todos: [SummaryTodoItem]
    let videoCards: [SummaryVideoCard]
    let highlights: [SummaryHighlightItem]
    let tags: [String]

    enum CodingKeys: String, CodingKey {
        case overview, todos, highlights, tags
        case keyPoints = "key_points"
        case videoCards = "video_cards"
    }

    init(
        overview: String = "",
        keyPoints: [String] = [],
        todos: [SummaryTodoItem] = [],
        videoCards: [SummaryVideoCard] = [],
        highlights: [SummaryHighlightItem] = [],
        tags: [String] = []
    ) {
        self.overview = overview
        self.keyPoints = keyPoints
        self.todos = todos
        self.videoCards = videoCards
        self.highlights = highlights
        self.tags = tags
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        overview = try c.decodeIfPresent(String.self, forKey: .overview) ?? ""
        keyPoints = try c.decodeIfPresent([String].self, forKey: .keyPoints) ?? []
        todos = try c.decodeIfPresent([SummaryTodoItem].self, forKey: .todos) ?? []
        videoCards = try c.decodeIfPresent([SummaryVideoCard].self, forKey: .videoCards) ?? []
        highlights = try c.decodeIfPresent([SummaryHighlightItem].self, forKey: .highlights) ?? []
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
    }

    var isEmpty: Bool {
        overview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && keyPoints.isEmpty
            && todos.isEmpty
            && videoCards.isEmpty
            && highlights.isEmpty
            && tags.isEmpty
    }
}

// MARK: - GET /api/daily

struct DailyResponse: Codable, Equatable {
    let date: String
    let stats: DailyStats
    var tasks: [TaskItem]
    var sessions: [SessionRecord]?
    let transcriptMarkdown: String
    let summaryMarkdown: String
    let summaryStructured: SummaryStructured?
    let obsidianDailyPath: String?
    let notebooklmDailyPath: String?
    var todoStates: [String: Bool]?

    enum CodingKeys: String, CodingKey {
        case date, stats, tasks, sessions
        case transcriptMarkdown = "transcript_markdown"
        case summaryMarkdown = "summary_markdown"
        case summaryStructured = "summary_structured"
        case obsidianDailyPath = "obsidian_daily_path"
        case notebooklmDailyPath = "notebooklm_daily_path"
        case todoStates = "todo_states"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decodeIfPresent(String.self, forKey: .date) ?? ""
        stats = try c.decodeIfPresent(DailyStats.self, forKey: .stats) ?? .empty
        tasks = try c.decodeIfPresent([TaskItem].self, forKey: .tasks) ?? []
        sessions = try c.decodeIfPresent([SessionRecord].self, forKey: .sessions)
        transcriptMarkdown = try c.decodeIfPresent(String.self, forKey: .transcriptMarkdown) ?? ""
        summaryMarkdown = try c.decodeIfPresent(String.self, forKey: .summaryMarkdown) ?? ""
        summaryStructured = try c.decodeIfPresent(SummaryStructured.self, forKey: .summaryStructured)
        obsidianDailyPath = try c.decodeIfPresent(String.self, forKey: .obsidianDailyPath)
        notebooklmDailyPath = try c.decodeIfPresent(String.self, forKey: .notebooklmDailyPath)
        todoStates = try c.decodeIfPresent([String: Bool].self, forKey: .todoStates)
    }
}

struct DailyStats: Codable, Equatable {
    let audioChunks: Int
    let speechSec: Double
    let savedSilenceSec: Double
    let clipsCount: Int
    let highlightsCount: Int

    enum CodingKeys: String, CodingKey {
        case audioChunks = "audio_chunks"
        case speechSec = "speech_sec"
        case savedSilenceSec = "saved_silence_sec"
        case clipsCount = "clips_count"
        case highlightsCount = "highlights_count"
    }

    static let empty = DailyStats(
        audioChunks: 0,
        speechSec: 0,
        savedSilenceSec: 0,
        clipsCount: 0,
        highlightsCount: 0
    )

    init(audioChunks: Int, speechSec: Double, savedSilenceSec: Double, clipsCount: Int, highlightsCount: Int) {
        self.audioChunks = audioChunks
        self.speechSec = speechSec
        self.savedSilenceSec = savedSilenceSec
        self.clipsCount = clipsCount
        self.highlightsCount = highlightsCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        audioChunks = try c.decodeIfPresent(Int.self, forKey: .audioChunks) ?? 0
        speechSec = try c.decodeIfPresent(Double.self, forKey: .speechSec) ?? 0
        savedSilenceSec = try c.decodeIfPresent(Double.self, forKey: .savedSilenceSec) ?? 0
        clipsCount = try c.decodeIfPresent(Int.self, forKey: .clipsCount) ?? 0
        highlightsCount = try c.decodeIfPresent(Int.self, forKey: .highlightsCount) ?? 0
    }
}

// MARK: - POST /api/summarize

struct SummarizeRequest: Codable {
    let date: String
    let provider: String?

    init(date: String, provider: String? = nil) {
        self.date = date
        self.provider = provider
    }
}

struct SummarizeResponse: Codable, Equatable {
    let ok: Bool
    let date: String
    let usedLLM: Bool
    let llmBackend: String?
    let llmError: String?
    let summaryMarkdown: String
    let summaryStructured: SummaryStructured?
    let writtenPaths: [String]

    enum CodingKeys: String, CodingKey {
        case ok, date
        case usedLLM = "used_llm"
        case llmBackend = "llm_backend"
        case llmError = "llm_error"
        case summaryMarkdown = "summary_markdown"
        case summaryStructured = "summary_structured"
        case writtenPaths = "written_paths"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        date = try c.decodeIfPresent(String.self, forKey: .date) ?? ""
        usedLLM = try c.decodeIfPresent(Bool.self, forKey: .usedLLM) ?? false
        llmBackend = try c.decodeIfPresent(String.self, forKey: .llmBackend)
        llmError = try c.decodeIfPresent(String.self, forKey: .llmError)
        summaryMarkdown = try c.decodeIfPresent(String.self, forKey: .summaryMarkdown) ?? ""
        summaryStructured = try c.decodeIfPresent(SummaryStructured.self, forKey: .summaryStructured)
        writtenPaths = try c.decodeIfPresent([String].self, forKey: .writtenPaths) ?? []
    }
}

// MARK: - POST /api/asr/test

struct ASRTestRequest: Codable {
    let mode: String?
    let engine: String?
    let preset: String?
    let baseURL: String?
    let model: String?
    let apiKey: String?

    enum CodingKeys: String, CodingKey {
        case mode, engine, preset, model
        case baseURL = "base_url"
        case apiKey = "api_key"
    }
}

struct ASRTestResponse: Codable, Equatable {
    let ok: Bool
    let asrMode: String
    let asrEngine: String
    let asrModel: String
    let message: String
    let latencyMs: Int
    let error: String

    enum CodingKeys: String, CodingKey {
        case ok, message, error
        case asrMode = "asr_mode"
        case asrEngine = "asr_engine"
        case asrModel = "asr_model"
        case latencyMs = "latency_ms"
    }

    init(ok: Bool, asrMode: String, asrEngine: String, asrModel: String, message: String, latencyMs: Int, error: String) {
        self.ok = ok
        self.asrMode = asrMode
        self.asrEngine = asrEngine
        self.asrModel = asrModel
        self.message = message
        self.latencyMs = latencyMs
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        asrMode = try c.decodeIfPresent(String.self, forKey: .asrMode) ?? "local"
        asrEngine = try c.decodeIfPresent(String.self, forKey: .asrEngine) ?? ""
        asrModel = try c.decodeIfPresent(String.self, forKey: .asrModel) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        if let intVal = try? c.decodeIfPresent(Int.self, forKey: .latencyMs) {
            latencyMs = intVal
        } else if let doubleVal = try? c.decodeIfPresent(Double.self, forKey: .latencyMs) {
            latencyMs = Int(doubleVal.rounded())
        } else {
            latencyMs = 0
        }
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}

// MARK: - POST /api/llm/test

struct LLMTestRequest: Codable {
    let provider: String?
    let baseURL: String?
    let model: String?
    let apiKey: String?

    enum CodingKeys: String, CodingKey {
        case provider
        case baseURL = "base_url"
        case model
        case apiKey = "api_key"
    }
}

struct LLMTestResponse: Codable, Equatable {
    let ok: Bool
    let llmBackend: String
    let reply: String
    let latencyMs: Int
    let error: String

    enum CodingKeys: String, CodingKey {
        case ok, reply, error
        case llmBackend = "llm_backend"
        case latencyMs = "latency_ms"
    }

    init(
        ok: Bool,
        llmBackend: String,
        reply: String,
        latencyMs: Int,
        error: String
    ) {
        self.ok = ok
        self.llmBackend = llmBackend
        self.reply = reply
        self.latencyMs = latencyMs
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        llmBackend = try c.decodeIfPresent(String.self, forKey: .llmBackend) ?? ""
        reply = try c.decodeIfPresent(String.self, forKey: .reply) ?? ""
        if let intVal = try? c.decodeIfPresent(Int.self, forKey: .latencyMs) {
            latencyMs = intVal
        } else if let doubleVal = try? c.decodeIfPresent(Double.self, forKey: .latencyMs) {
            latencyMs = Int(doubleVal.rounded())
        } else {
            latencyMs = 0
        }
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}

// MARK: - Google Drive (/api/gdrive/status & /api/gdrive/sync)

struct GDriveStatusResponse: Codable, Equatable {
    let desktopAvailable: Bool
    let desktopDirs: [String]
    let rcloneAvailable: Bool
    let rcloneRemotes: [String]
    let activeMode: String
    let remoteFolder: String
    let setupHint: String

    enum CodingKeys: String, CodingKey {
        case desktopAvailable = "desktop_available"
        case desktopDirs = "desktop_dirs"
        case rcloneAvailable = "rclone_available"
        case rcloneRemotes = "rclone_remotes"
        case activeMode = "active_mode"
        case remoteFolder = "remote_folder"
        case setupHint = "setup_hint"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        desktopAvailable = try c.decodeIfPresent(Bool.self, forKey: .desktopAvailable) ?? false
        desktopDirs = try c.decodeIfPresent([String].self, forKey: .desktopDirs) ?? []
        rcloneAvailable = try c.decodeIfPresent(Bool.self, forKey: .rcloneAvailable) ?? false
        rcloneRemotes = try c.decodeIfPresent([String].self, forKey: .rcloneRemotes) ?? []
        activeMode = try c.decodeIfPresent(String.self, forKey: .activeMode) ?? "disabled"
        remoteFolder = try c.decodeIfPresent(String.self, forKey: .remoteFolder) ?? "Echooooo"
        setupHint = try c.decodeIfPresent(String.self, forKey: .setupHint) ?? ""
    }
}

struct GDriveSyncRequest: Codable {
    let date: String?
    let mode: String?
}

struct GDriveSyncResponse: Codable, Equatable {
    let ok: Bool
    let mode: String
    let syncedFiles: [String]
    let errors: [String]

    enum CodingKeys: String, CodingKey {
        case ok, mode, errors
        case syncedFiles = "synced_files"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? ""
        syncedFiles = try c.decodeIfPresent([String].self, forKey: .syncedFiles) ?? []
        errors = try c.decodeIfPresent([String].self, forKey: .errors) ?? []
    }
}

// MARK: - POST /api/notebooklm/export

struct NotebookLMExportRequest: Codable {
    let date: String
    let days: Int
}

struct NotebookLMExportResponse: Codable {
    let ok: Bool
    let exportDir: String
    let files: [String]

    enum CodingKeys: String, CodingKey {
        case ok
        case exportDir = "export_dir"
        case files
    }
}

// MARK: - GET / POST /api/config

typealias EchoBeanConfigPayload = BackendConfig

struct ConfigPatchPayload: Encodable {
    var obsidianEnabled: Bool?
    var obsidianVaultDir: String?
    var notebooklmDir: String?
    var syncDirs: [String]?
    var gdriveEnabled: Bool?
    var gdriveMode: String?
    var gdriveDesktopDir: String?
    var gdriveRcloneRemote: String?
    var gdriveRemoteFolder: String?
    var asrMode: String?
    var asrEngine: String?
    var asrCloudPreset: String?
    var asrCloudBaseURL: String?
    var asrCloudModel: String?
    var asrCloudAPIKey: String?
    var llmProvider: String?
    var llmBaseURL: String?
    var llmModel: String?
    var llmAPIKey: String?
    var autoSummarizeEnabled: Bool?
    var autoSummarizeDebounceSec: Int?
    var autoPolishAfterTranscribe: Bool?
    var sessionGapMinutes: Int?
    var glossaryEnabled: Bool?
    var recognitionLanguage: String?
    var plaudAutoSyncEnabled: Bool?
    var plaudPreferLocalAsr: Bool?
    var voiceMemosEnabled: Bool?
    var voiceMemosDir: String?
    var voiceMemosSinceTs: Double?
    var voiceMemosPreferAppleTranscript: Bool?
    var voiceMemosPollSec: Int?
    var feishuEnabled: Bool?
    var feishuWebhookUrl: String?
    var feishuWebhookSecret: String?
    var feishuAutoPushDaily: Bool?
    var feishuAppId: String?
    var feishuAppSecret: String?
    var feishuDomain: String?
    var feishuBitableAppToken: String?
    var feishuBitableTableId: String?
    var feishuDocFolderToken: String?
    var feishuUseLarkCli: Bool?
    var genericWebhookUrl: String?

    enum CodingKeys: String, CodingKey {
        case obsidianEnabled = "obsidian_enabled"
        case obsidianVaultDir = "obsidian_vault_dir"
        case notebooklmDir = "notebooklm_dir"
        case syncDirs = "sync_dirs"
        case gdriveEnabled = "gdrive_enabled"
        case gdriveMode = "gdrive_mode"
        case gdriveDesktopDir = "gdrive_desktop_dir"
        case gdriveRcloneRemote = "gdrive_rclone_remote"
        case gdriveRemoteFolder = "gdrive_remote_folder"
        case asrMode = "asr_mode"
        case asrEngine = "asr_engine"
        case asrCloudPreset = "asr_cloud_preset"
        case asrCloudBaseURL = "asr_cloud_base_url"
        case asrCloudModel = "asr_cloud_model"
        case asrCloudAPIKey = "asr_cloud_api_key"
        case llmProvider = "llm_provider"
        case llmBaseURL = "llm_base_url"
        case llmModel = "llm_model"
        case llmAPIKey = "llm_api_key"
        case autoSummarizeEnabled = "auto_summarize_enabled"
        case autoSummarizeDebounceSec = "auto_summarize_debounce_sec"
        case autoPolishAfterTranscribe = "auto_polish_after_transcribe"
        case sessionGapMinutes = "session_gap_minutes"
        case glossaryEnabled = "glossary_enabled"
        case recognitionLanguage = "recognition_language"
        case plaudAutoSyncEnabled = "plaud_auto_sync_enabled"
        case plaudPreferLocalAsr = "plaud_prefer_local_asr"
        case voiceMemosEnabled = "voice_memos_enabled"
        case voiceMemosDir = "voice_memos_dir"
        case voiceMemosSinceTs = "voice_memos_since_ts"
        case voiceMemosPreferAppleTranscript = "voice_memos_prefer_apple_transcript"
        case voiceMemosPollSec = "voice_memos_poll_sec"
        case feishuEnabled = "feishu_enabled"
        case feishuWebhookUrl = "feishu_webhook_url"
        case feishuWebhookSecret = "feishu_webhook_secret"
        case feishuAutoPushDaily = "feishu_auto_push_daily"
        case feishuAppId = "feishu_app_id"
        case feishuAppSecret = "feishu_app_secret"
        case feishuDomain = "feishu_domain"
        case feishuBitableAppToken = "feishu_bitable_app_token"
        case feishuBitableTableId = "feishu_bitable_table_id"
        case feishuDocFolderToken = "feishu_doc_folder_token"
        case feishuUseLarkCli = "feishu_use_lark_cli"
        case genericWebhookUrl = "generic_webhook_url"
    }
}

struct BackendConfig: Codable, Equatable {
    var obsidianEnabled: Bool?
    var obsidianVaultDir: String
    var syncDirs: [String]
    var notebooklmDir: String
    var gdriveEnabled: Bool?
    var gdriveMode: String?
    var gdriveDesktopDir: String?
    var gdriveRcloneRemote: String?
    var gdriveRemoteFolder: String?
    var asrEngine: String
    var asrModel: String
    var asrMode: String
    var asrCloudPreset: String
    var asrCloudBaseURL: String
    var asrCloudModel: String
    var asrCloudAPIKey: String?
    var llmProvider: String
    var llmBaseURL: String
    var llmModel: String
    var llmAPIKey: String?
    var pairingToken: String
    var watchFolderEnabled: Bool?
    var watchFolders: [String]?
    var watchFolderPollSec: Int?
    var plaudClientId: String?
    var plaudApiKey: String?
    var plaudApiBase: String?
    var plaudUserId: String?
    var plaudMcpUrl: String?
    var plaudAutoSyncEnabled: Bool?
    var plaudPreferLocalAsr: Bool?
    var voiceMemosEnabled: Bool?
    var voiceMemosDir: String?
    var voiceMemosSinceTs: Double?
    var voiceMemosPreferAppleTranscript: Bool?
    var voiceMemosPollSec: Int?
    var feishuEnabled: Bool?
    var feishuWebhookUrl: String?
    var feishuWebhookSecret: String?
    var feishuAutoPushDaily: Bool?
    var feishuAppId: String?
    var feishuAppSecret: String?
    var feishuDomain: String?
    var feishuBitableAppToken: String?
    var feishuBitableTableId: String?
    var feishuDocFolderToken: String?
    var feishuUseLarkCli: Bool?
    var genericWebhookUrl: String?
    var autoSummarizeEnabled: Bool?
    var autoSummarizeDebounceSec: Int?
    var autoPolishAfterTranscribe: Bool?
    var sessionGapMinutes: Int?
    var glossaryEnabled: Bool?
    var recognitionLanguage: String?

    enum CodingKeys: String, CodingKey {
        case obsidianEnabled = "obsidian_enabled"
        case obsidianVaultDir = "obsidian_vault_dir"
        case syncDirs = "sync_dirs"
        case notebooklmDir = "notebooklm_dir"
        case gdriveEnabled = "gdrive_enabled"
        case gdriveMode = "gdrive_mode"
        case gdriveDesktopDir = "gdrive_desktop_dir"
        case gdriveRcloneRemote = "gdrive_rclone_remote"
        case gdriveRemoteFolder = "gdrive_remote_folder"
        case asrEngine = "asr_engine"
        case asrModel = "asr_model"
        case asrMode = "asr_mode"
        case asrCloudPreset = "asr_cloud_preset"
        case asrCloudBaseURL = "asr_cloud_base_url"
        case asrCloudModel = "asr_cloud_model"
        case asrCloudAPIKey = "asr_cloud_api_key"
        case llmProvider = "llm_provider"
        case llmBaseURL = "llm_base_url"
        case llmModel = "llm_model"
        case llmAPIKey = "llm_api_key"
        case pairingToken = "pairing_token"
        case watchFolderEnabled = "watch_folder_enabled"
        case watchFolders = "watch_folders"
        case watchFolderPollSec = "watch_folder_poll_sec"
        case plaudClientId = "plaud_client_id"
        case plaudApiKey = "plaud_api_key"
        case plaudApiBase = "plaud_api_base"
        case plaudUserId = "plaud_user_id"
        case plaudMcpUrl = "plaud_mcp_url"
        case plaudAutoSyncEnabled = "plaud_auto_sync_enabled"
        case plaudPreferLocalAsr = "plaud_prefer_local_asr"
        case voiceMemosEnabled = "voice_memos_enabled"
        case voiceMemosDir = "voice_memos_dir"
        case voiceMemosSinceTs = "voice_memos_since_ts"
        case voiceMemosPreferAppleTranscript = "voice_memos_prefer_apple_transcript"
        case voiceMemosPollSec = "voice_memos_poll_sec"
        case feishuEnabled = "feishu_enabled"
        case feishuWebhookUrl = "feishu_webhook_url"
        case feishuWebhookSecret = "feishu_webhook_secret"
        case feishuAutoPushDaily = "feishu_auto_push_daily"
        case feishuAppId = "feishu_app_id"
        case feishuAppSecret = "feishu_app_secret"
        case feishuDomain = "feishu_domain"
        case feishuBitableAppToken = "feishu_bitable_app_token"
        case feishuBitableTableId = "feishu_bitable_table_id"
        case feishuDocFolderToken = "feishu_doc_folder_token"
        case feishuUseLarkCli = "feishu_use_lark_cli"
        case genericWebhookUrl = "generic_webhook_url"
        case autoSummarizeEnabled = "auto_summarize_enabled"
        case autoSummarizeDebounceSec = "auto_summarize_debounce_sec"
        case autoPolishAfterTranscribe = "auto_polish_after_transcribe"
        case sessionGapMinutes = "session_gap_minutes"
        case glossaryEnabled = "glossary_enabled"
        case recognitionLanguage = "recognition_language"
    }

    static let `default` = BackendConfig(
        obsidianEnabled: true,
        obsidianVaultDir: "~/Documents/Obsidian Vault/Echooooo",
        syncDirs: [],
        notebooklmDir: "~/Documents/Echooooo/NotebookLM",
        gdriveEnabled: true,
        gdriveMode: "auto",
        gdriveDesktopDir: "",
        gdriveRcloneRemote: "",
        gdriveRemoteFolder: "Echooooo",
        asrEngine: "auto",
        asrModel: "",
        asrMode: "local",
        asrCloudPreset: "siliconflow",
        asrCloudBaseURL: "https://api.siliconflow.cn/v1",
        asrCloudModel: "FunAudioLLM/SenseVoiceSmall",
        asrCloudAPIKey: nil,
        llmProvider: "auto",
        llmBaseURL: "",
        llmModel: "",
        llmAPIKey: nil,
        pairingToken: "",
        watchFolderEnabled: false,
        watchFolders: [],
        watchFolderPollSec: 10,
        plaudClientId: "",
        plaudApiKey: nil,
        plaudApiBase: "https://platform.plaud.ai/developer/api",
        plaudUserId: "echobean-user",
        plaudMcpUrl: "https://mcp.plaud.ai/mcp",
        plaudAutoSyncEnabled: false,
        plaudPreferLocalAsr: false,
        voiceMemosEnabled: false,
        voiceMemosDir: "",
        voiceMemosSinceTs: 0,
        voiceMemosPreferAppleTranscript: true,
        voiceMemosPollSec: 15,
        feishuEnabled: false,
        feishuWebhookUrl: "",
        feishuWebhookSecret: nil,
        feishuAutoPushDaily: false,
        feishuAppId: "",
        feishuAppSecret: nil,
        feishuDomain: "feishu",
        feishuBitableAppToken: "",
        feishuBitableTableId: "",
        feishuDocFolderToken: "",
        feishuUseLarkCli: true,
        genericWebhookUrl: "",
        autoSummarizeEnabled: true,
        autoSummarizeDebounceSec: 45,
        autoPolishAfterTranscribe: false,
        sessionGapMinutes: 15,
        glossaryEnabled: true,
        recognitionLanguage: "auto"
    )

    init(
        obsidianEnabled: Bool? = true,
        obsidianVaultDir: String,
        syncDirs: [String],
        notebooklmDir: String,
        gdriveEnabled: Bool? = true,
        gdriveMode: String? = "auto",
        gdriveDesktopDir: String? = "",
        gdriveRcloneRemote: String? = "",
        gdriveRemoteFolder: String? = "Echooooo",
        asrEngine: String,
        asrModel: String,
        asrMode: String = "local",
        asrCloudPreset: String = "siliconflow",
        asrCloudBaseURL: String = "https://api.siliconflow.cn/v1",
        asrCloudModel: String = "FunAudioLLM/SenseVoiceSmall",
        asrCloudAPIKey: String? = nil,
        llmProvider: String,
        llmBaseURL: String,
        llmModel: String,
        llmAPIKey: String?,
        pairingToken: String,
        watchFolderEnabled: Bool? = false,
        watchFolders: [String]? = [],
        watchFolderPollSec: Int? = 10,
        plaudClientId: String? = "",
        plaudApiKey: String? = nil,
        plaudApiBase: String? = "",
        plaudUserId: String? = "echobean-user",
        plaudMcpUrl: String? = "https://mcp.plaud.ai/mcp",
        plaudAutoSyncEnabled: Bool? = false,
        plaudPreferLocalAsr: Bool? = false,
        voiceMemosEnabled: Bool? = false,
        voiceMemosDir: String? = "",
        voiceMemosSinceTs: Double? = 0,
        voiceMemosPreferAppleTranscript: Bool? = true,
        voiceMemosPollSec: Int? = 15,
        feishuEnabled: Bool? = false,
        feishuWebhookUrl: String? = "",
        feishuWebhookSecret: String? = nil,
        feishuAutoPushDaily: Bool? = false,
        feishuAppId: String? = "",
        feishuAppSecret: String? = nil,
        feishuDomain: String? = "feishu",
        feishuBitableAppToken: String? = "",
        feishuBitableTableId: String? = "",
        feishuDocFolderToken: String? = "",
        feishuUseLarkCli: Bool? = true,
        genericWebhookUrl: String? = "",
        autoSummarizeEnabled: Bool? = true,
        autoSummarizeDebounceSec: Int? = 45,
        autoPolishAfterTranscribe: Bool? = false,
        sessionGapMinutes: Int? = 15,
        glossaryEnabled: Bool? = true,
        recognitionLanguage: String? = "auto"
    ) {
        self.obsidianEnabled = obsidianEnabled
        self.obsidianVaultDir = obsidianVaultDir
        self.syncDirs = syncDirs
        self.notebooklmDir = notebooklmDir
        self.gdriveEnabled = gdriveEnabled
        self.gdriveMode = gdriveMode
        self.gdriveDesktopDir = gdriveDesktopDir
        self.gdriveRcloneRemote = gdriveRcloneRemote
        self.gdriveRemoteFolder = gdriveRemoteFolder
        self.asrEngine = asrEngine
        self.asrModel = asrModel
        self.asrMode = asrMode
        self.asrCloudPreset = asrCloudPreset
        self.asrCloudBaseURL = asrCloudBaseURL
        self.asrCloudModel = asrCloudModel
        self.asrCloudAPIKey = asrCloudAPIKey
        self.llmProvider = llmProvider
        self.llmBaseURL = llmBaseURL
        self.llmModel = llmModel
        self.llmAPIKey = llmAPIKey
        self.pairingToken = pairingToken
        self.watchFolderEnabled = watchFolderEnabled
        self.watchFolders = watchFolders
        self.watchFolderPollSec = watchFolderPollSec
        self.plaudClientId = plaudClientId
        self.plaudApiKey = plaudApiKey
        self.plaudApiBase = plaudApiBase
        self.plaudUserId = plaudUserId
        self.plaudMcpUrl = plaudMcpUrl
        self.plaudAutoSyncEnabled = plaudAutoSyncEnabled
        self.plaudPreferLocalAsr = plaudPreferLocalAsr
        self.voiceMemosEnabled = voiceMemosEnabled
        self.voiceMemosDir = voiceMemosDir
        self.voiceMemosSinceTs = voiceMemosSinceTs
        self.voiceMemosPreferAppleTranscript = voiceMemosPreferAppleTranscript
        self.voiceMemosPollSec = voiceMemosPollSec
        self.feishuEnabled = feishuEnabled
        self.feishuWebhookUrl = feishuWebhookUrl
        self.feishuWebhookSecret = feishuWebhookSecret
        self.feishuAutoPushDaily = feishuAutoPushDaily
        self.feishuAppId = feishuAppId
        self.feishuAppSecret = feishuAppSecret
        self.feishuDomain = feishuDomain
        self.feishuBitableAppToken = feishuBitableAppToken
        self.feishuBitableTableId = feishuBitableTableId
        self.feishuDocFolderToken = feishuDocFolderToken
        self.feishuUseLarkCli = feishuUseLarkCli
        self.genericWebhookUrl = genericWebhookUrl
        self.autoSummarizeEnabled = autoSummarizeEnabled
        self.autoSummarizeDebounceSec = autoSummarizeDebounceSec
        self.autoPolishAfterTranscribe = autoPolishAfterTranscribe
        self.sessionGapMinutes = sessionGapMinutes
        self.glossaryEnabled = glossaryEnabled
        self.recognitionLanguage = recognitionLanguage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        obsidianEnabled = try c.decodeIfPresent(Bool.self, forKey: .obsidianEnabled)
        obsidianVaultDir = try c.decodeIfPresent(String.self, forKey: .obsidianVaultDir) ?? "~/Documents/Obsidian Vault/Echooooo"
        syncDirs = try c.decodeIfPresent([String].self, forKey: .syncDirs) ?? []
        notebooklmDir = try c.decodeIfPresent(String.self, forKey: .notebooklmDir) ?? "~/Documents/Echooooo/NotebookLM"
        gdriveEnabled = try c.decodeIfPresent(Bool.self, forKey: .gdriveEnabled)
        gdriveMode = try c.decodeIfPresent(String.self, forKey: .gdriveMode)
        gdriveDesktopDir = try c.decodeIfPresent(String.self, forKey: .gdriveDesktopDir)
        gdriveRcloneRemote = try c.decodeIfPresent(String.self, forKey: .gdriveRcloneRemote)
        gdriveRemoteFolder = try c.decodeIfPresent(String.self, forKey: .gdriveRemoteFolder)
        asrEngine = try c.decodeIfPresent(String.self, forKey: .asrEngine) ?? "auto"
        asrModel = try c.decodeIfPresent(String.self, forKey: .asrModel) ?? ""
        asrMode = try c.decodeIfPresent(String.self, forKey: .asrMode) ?? "local"
        asrCloudPreset = try c.decodeIfPresent(String.self, forKey: .asrCloudPreset) ?? "siliconflow"
        asrCloudBaseURL = try c.decodeIfPresent(String.self, forKey: .asrCloudBaseURL) ?? "https://api.siliconflow.cn/v1"
        asrCloudModel = try c.decodeIfPresent(String.self, forKey: .asrCloudModel) ?? "FunAudioLLM/SenseVoiceSmall"
        asrCloudAPIKey = try c.decodeIfPresent(String.self, forKey: .asrCloudAPIKey)
        llmProvider = try c.decodeIfPresent(String.self, forKey: .llmProvider) ?? "auto"
        llmBaseURL = try c.decodeIfPresent(String.self, forKey: .llmBaseURL) ?? ""
        llmModel = try c.decodeIfPresent(String.self, forKey: .llmModel) ?? ""
        llmAPIKey = try c.decodeIfPresent(String.self, forKey: .llmAPIKey)
        pairingToken = try c.decodeIfPresent(String.self, forKey: .pairingToken) ?? ""
        watchFolderEnabled = try c.decodeIfPresent(Bool.self, forKey: .watchFolderEnabled)
        watchFolders = try c.decodeIfPresent([String].self, forKey: .watchFolders)
        watchFolderPollSec = try c.decodeIfPresent(Int.self, forKey: .watchFolderPollSec)
        plaudClientId = try c.decodeIfPresent(String.self, forKey: .plaudClientId)
        plaudApiKey = try c.decodeIfPresent(String.self, forKey: .plaudApiKey)
        plaudApiBase = try c.decodeIfPresent(String.self, forKey: .plaudApiBase)
        plaudUserId = try c.decodeIfPresent(String.self, forKey: .plaudUserId)
        plaudMcpUrl = try c.decodeIfPresent(String.self, forKey: .plaudMcpUrl)
        plaudAutoSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .plaudAutoSyncEnabled)
        plaudPreferLocalAsr = try c.decodeIfPresent(Bool.self, forKey: .plaudPreferLocalAsr)
        voiceMemosEnabled = try c.decodeIfPresent(Bool.self, forKey: .voiceMemosEnabled)
        voiceMemosDir = try c.decodeIfPresent(String.self, forKey: .voiceMemosDir)
        voiceMemosSinceTs = try c.decodeIfPresent(Double.self, forKey: .voiceMemosSinceTs)
        voiceMemosPreferAppleTranscript = try c.decodeIfPresent(Bool.self, forKey: .voiceMemosPreferAppleTranscript)
        voiceMemosPollSec = try c.decodeIfPresent(Int.self, forKey: .voiceMemosPollSec)
        feishuEnabled = try c.decodeIfPresent(Bool.self, forKey: .feishuEnabled)
        feishuWebhookUrl = try c.decodeIfPresent(String.self, forKey: .feishuWebhookUrl)
        feishuWebhookSecret = try c.decodeIfPresent(String.self, forKey: .feishuWebhookSecret)
        feishuAutoPushDaily = try c.decodeIfPresent(Bool.self, forKey: .feishuAutoPushDaily)
        feishuAppId = try c.decodeIfPresent(String.self, forKey: .feishuAppId)
        feishuAppSecret = try c.decodeIfPresent(String.self, forKey: .feishuAppSecret)
        feishuDomain = try c.decodeIfPresent(String.self, forKey: .feishuDomain)
        feishuBitableAppToken = try c.decodeIfPresent(String.self, forKey: .feishuBitableAppToken)
        feishuBitableTableId = try c.decodeIfPresent(String.self, forKey: .feishuBitableTableId)
        feishuDocFolderToken = try c.decodeIfPresent(String.self, forKey: .feishuDocFolderToken)
        feishuUseLarkCli = try c.decodeIfPresent(Bool.self, forKey: .feishuUseLarkCli)
        genericWebhookUrl = try c.decodeIfPresent(String.self, forKey: .genericWebhookUrl)
        autoSummarizeEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoSummarizeEnabled)
        autoSummarizeDebounceSec = try c.decodeIfPresent(Int.self, forKey: .autoSummarizeDebounceSec)
        autoPolishAfterTranscribe = try c.decodeIfPresent(Bool.self, forKey: .autoPolishAfterTranscribe)
        sessionGapMinutes = try c.decodeIfPresent(Int.self, forKey: .sessionGapMinutes)
        glossaryEnabled = try c.decodeIfPresent(Bool.self, forKey: .glossaryEnabled)
        recognitionLanguage = try c.decodeIfPresent(String.self, forKey: .recognitionLanguage)
    }
}

// MARK: - Stage 11 Hardware Bus, Watch Folder, Plaud & Audio File Ingest

struct DevicesListResponse: Codable, Equatable {
    let ok: Bool
    let onlineCount: Int
    let devices: [HardwareDeviceItem]

    enum CodingKeys: String, CodingKey {
        case ok, devices
        case onlineCount = "online_count"
    }

    init(ok: Bool = true, onlineCount: Int = 0, devices: [HardwareDeviceItem] = []) {
        self.ok = ok
        self.onlineCount = onlineCount
        self.devices = devices
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        devices = try c.decodeIfPresent([HardwareDeviceItem].self, forKey: .devices) ?? []
        onlineCount = try c.decodeIfPresent(Int.self, forKey: .onlineCount) ?? devices.filter(\.online).count
    }
}

struct HardwareDeviceItem: Codable, Identifiable, Equatable {
    var id: String { deviceId }
    let deviceId: String
    let vendor: String
    let deviceName: String
    let firmwareVersion: String
    let batteryPct: Int?
    let storageFreeMb: Double?
    let transport: String
    let ipAddress: String
    let chunksIngested: Int
    let lastSeenAt: String
    let lastSyncAt: String?
    let online: Bool

    enum CodingKeys: String, CodingKey {
        case vendor, transport, online
        case deviceId = "device_id"
        case deviceName = "device_name"
        case firmwareVersion = "firmware_version"
        case batteryPct = "battery_pct"
        case storageFreeMb = "storage_free_mb"
        case ipAddress = "ip_address"
        case chunksIngested = "chunks_ingested"
        case lastSeenAt = "last_seen_at"
        case lastSyncAt = "last_sync_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? UUID().uuidString
        deviceId = decodedId
        vendor = try c.decodeIfPresent(String.self, forKey: .vendor) ?? "generic"
        let rawName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        deviceName = rawName.isEmpty ? decodedId : rawName
        firmwareVersion = try c.decodeIfPresent(String.self, forKey: .firmwareVersion) ?? ""
        if let intBat = try? c.decodeIfPresent(Int.self, forKey: .batteryPct) {
            batteryPct = intBat
        } else if let dblBat = try? c.decodeIfPresent(Double.self, forKey: .batteryPct) {
            batteryPct = Int(dblBat.rounded())
        } else {
            batteryPct = nil
        }
        storageFreeMb = try c.decodeIfPresent(Double.self, forKey: .storageFreeMb)
        transport = try c.decodeIfPresent(String.self, forKey: .transport) ?? ""
        ipAddress = try c.decodeIfPresent(String.self, forKey: .ipAddress) ?? ""
        chunksIngested = try c.decodeIfPresent(Int.self, forKey: .chunksIngested) ?? 0
        lastSeenAt = try c.decodeIfPresent(String.self, forKey: .lastSeenAt) ?? ""
        lastSyncAt = try c.decodeIfPresent(String.self, forKey: .lastSyncAt)
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
    }

    var isLocalMacVirtualDevice: Bool {
        let v = vendor.lowercased()
        let id = deviceId.lowercased()
        return v == "mac_mic" || v == "mac_drop" || id == "mac-mic" || id == "mac-dragdrop"
    }

    var displayDeviceName: String {
        let clean = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty || clean.lowercased().contains(".local") {
            return vendorDisplayName
        }
        return clean
    }

    var vendorDisplayName: String {
        switch vendor.lowercased() {
        case "folotoy", "folotoy_passport", "ai_passport", "esp32", "esp32c3", "esp32-c3", "esp32s3", "esp32-s3":
            return "随身录音器"
        case "omi": return "Omi 穿戴设备"
        case "plaud": return "Plaud 录音卡"
        case "watch_folder": return "自动同步文件夹"
        case "mac_drop": return "本地导入"
        case "mac_mic": return "本机麦克风"
        case "webhook": return "快捷推送"
        case "ios", "iphone": return "iPhone"
        default: return "录音设备"
        }
    }

    var vendorIcon: String {
        switch vendor.lowercased() {
        case "folotoy", "folotoy_passport", "ai_passport", "esp32", "esp32c3", "esp32-c3", "esp32s3", "esp32-s3":
            return "waveform.and.mic"
        case "omi": return "dot.radiowaves.left.and.right"
        case "plaud": return "creditcard.fill"
        case "watch_folder": return "folder.badge.gearshape"
        case "mac_drop": return "tray.and.arrow.down.fill"
        case "mac_mic": return "mic.fill"
        case "webhook": return "bolt.horizontal.fill"
        case "ios", "iphone": return "iphone"
        default: return "externaldrive.fill"
        }
    }

    var batteryIconName: String {
        guard let pct = batteryPct else { return "battery.100" }
        switch pct {
        case 85...: return "battery.100"
        case 60..<85: return "battery.75"
        case 35..<60: return "battery.50"
        case 15..<35: return "battery.25"
        default: return "battery.0"
        }
    }

    var displaySyncTime: String {
        EchoDateParser.formatLocalHHmm(from: lastSyncAt ?? lastSeenAt) ?? "--:--"
    }
}

struct WatchFolderFileItem: Codable, Identifiable, Equatable {
    var id: String { "\(path)|\(filename)|\(taskId ?? "")|\(ingestedAt ?? "")" }
    let filename: String
    let path: String
    let taskId: String?
    let status: String
    let ingestedAt: String?

    enum CodingKeys: String, CodingKey {
        case filename, path, status
        case fileName = "file_name"
        case filePath = "file_path"
        case taskId = "task_id"
        case ingestedAt = "ingested_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        filename = try c.decodeIfPresent(String.self, forKey: .fileName)
            ?? c.decodeIfPresent(String.self, forKey: .filename)
            ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .filePath)
            ?? c.decodeIfPresent(String.self, forKey: .path)
            ?? ""
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "queued"
        ingestedAt = try c.decodeIfPresent(String.self, forKey: .ingestedAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(filename, forKey: .fileName)
        try c.encode(path, forKey: .filePath)
        try c.encodeIfPresent(taskId, forKey: .taskId)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(ingestedAt, forKey: .ingestedAt)
    }

    var displayStatusLabel: String {
        switch status.lowercased() {
        case "done", "completed": return "已完成"
        case "queued", "pending": return "排队中"
        case "processing", "running": return "转写中"
        case "skipped", "duplicate": return "已跳过"
        case "error", "failed": return "异常"
        default: return status
        }
    }
}

struct WatchFolderStatus: Codable, Equatable {
    let ok: Bool
    let enabled: Bool
    let running: Bool
    let folders: [String]
    let pollSec: Int
    let processedCount: Int
    let lastScanAt: String?
    let lastError: String
    let recentFiles: [WatchFolderFileItem]

    enum CodingKeys: String, CodingKey {
        case ok, enabled, running, folders
        case pollSec = "poll_sec"
        case processedCount = "processed_count"
        case lastScanAt = "last_scan_at"
        case lastError = "last_error"
        case recentFiles = "recent_files"
    }

    init(
        ok: Bool = true,
        enabled: Bool = false,
        running: Bool = false,
        folders: [String] = [],
        pollSec: Int = 10,
        processedCount: Int = 0,
        lastScanAt: String? = nil,
        lastError: String = "",
        recentFiles: [WatchFolderFileItem] = []
    ) {
        self.ok = ok
        self.enabled = enabled
        self.running = running
        self.folders = folders
        self.pollSec = pollSec
        self.processedCount = processedCount
        self.lastScanAt = lastScanAt
        self.lastError = lastError
        self.recentFiles = recentFiles
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        folders = try c.decodeIfPresent([String].self, forKey: .folders) ?? []
        pollSec = try c.decodeIfPresent(Int.self, forKey: .pollSec) ?? 10
        processedCount = try c.decodeIfPresent(Int.self, forKey: .processedCount) ?? 0
        lastScanAt = try c.decodeIfPresent(String.self, forKey: .lastScanAt)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
        recentFiles = try c.decodeIfPresent([WatchFolderFileItem].self, forKey: .recentFiles) ?? []
    }
}

struct WatchFolderScanRequest: Codable {
    let sync: Bool
}

struct WatchFolderScanResponse: Codable, Equatable {
    let ok: Bool
    let scannedFiles: Int
    let ingestedCount: Int
    let skippedCount: Int
    let status: WatchFolderStatus?

    enum CodingKeys: String, CodingKey {
        case ok, status
        case scannedFiles = "scanned_files"
        case ingestedCount = "ingested_count"
        case skippedCount = "skipped_count"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        scannedFiles = try c.decodeIfPresent(Int.self, forKey: .scannedFiles) ?? 0
        ingestedCount = try c.decodeIfPresent(Int.self, forKey: .ingestedCount) ?? 0
        skippedCount = try c.decodeIfPresent(Int.self, forKey: .skippedCount) ?? 0
        status = try c.decodeIfPresent(WatchFolderStatus.self, forKey: .status)
    }
}

struct WatchFolderConfigRequest: Codable {
    let enabled: Bool
    let folders: [String]
    let pollSec: Int

    enum CodingKeys: String, CodingKey {
        case enabled, folders
        case pollSec = "poll_sec"
    }
}

struct PlaudTokenTestRequest: Codable {
    let clientId: String?
    let apiKey: String?

    enum CodingKeys: String, CodingKey {
        case clientId = "client_id"
        case apiKey = "api_key"
    }
}

struct PlaudTokenTestResponse: Codable, Equatable {
    let ok: Bool
    let configured: Bool
    let error: String?
    let setupGuide: String?
    let hint: String?

    enum CodingKeys: String, CodingKey {
        case ok, configured, error, hint
        case setupGuide = "setup_guide"
    }

    init(ok: Bool, configured: Bool, error: String? = nil, setupGuide: String? = nil, hint: String? = nil) {
        self.ok = ok
        self.configured = configured
        self.error = error
        self.setupGuide = setupGuide
        self.hint = hint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        configured = try c.decodeIfPresent(Bool.self, forKey: .configured) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error)
        setupGuide = try c.decodeIfPresent(String.self, forKey: .setupGuide)
        hint = try c.decodeIfPresent(String.self, forKey: .hint)
    }
}

struct PlaudOAuthStatusResponse: Codable, Equatable {
    let ok: Bool
    let connected: Bool
    let flowStatus: String
    let flowError: String
    let authUrl: String
    let userLabel: String
    let expiresAt: Double
    let expired: Bool
    let scopes: String

    enum CodingKeys: String, CodingKey {
        case ok, connected, expired, scopes
        case flowStatus = "flow_status"
        case flowError = "flow_error"
        case authUrl = "auth_url"
        case userLabel = "user_label"
        case expiresAt = "expires_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        connected = try c.decodeIfPresent(Bool.self, forKey: .connected) ?? false
        flowStatus = try c.decodeIfPresent(String.self, forKey: .flowStatus) ?? "idle"
        flowError = try c.decodeIfPresent(String.self, forKey: .flowError) ?? ""
        authUrl = try c.decodeIfPresent(String.self, forKey: .authUrl) ?? ""
        userLabel = try c.decodeIfPresent(String.self, forKey: .userLabel) ?? ""
        expiresAt = try c.decodeIfPresent(Double.self, forKey: .expiresAt) ?? 0
        expired = try c.decodeIfPresent(Bool.self, forKey: .expired) ?? false
        scopes = try c.decodeIfPresent(String.self, forKey: .scopes) ?? ""
    }
}

struct PlaudOAuthStartRequest: Codable {
    let openBrowser: Bool

    enum CodingKeys: String, CodingKey {
        case openBrowser = "open_browser"
    }
}

struct PlaudOAuthStartResponse: Codable, Equatable {
    let ok: Bool
    let flowStatus: String
    let authUrl: String

    enum CodingKeys: String, CodingKey {
        case ok
        case flowStatus = "flow_status"
        case authUrl = "auth_url"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        flowStatus = try c.decodeIfPresent(String.self, forKey: .flowStatus) ?? ""
        authUrl = try c.decodeIfPresent(String.self, forKey: .authUrl) ?? ""
    }
}

struct PlaudRecordingItem: Codable, Identifiable, Equatable {
    var id: String { fileId }
    let fileId: String
    let title: String
    let durationSec: Double
    let recordedAt: String
    let alreadySynced: Bool
    let hasTranscript: Bool

    enum CodingKeys: String, CodingKey {
        case title
        case fileId = "file_id"
        case durationSec = "duration_sec"
        case recordedAt = "recorded_at"
        case alreadySynced = "already_synced"
        case hasTranscript = "has_transcript"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fileId = try c.decodeIfPresent(String.self, forKey: .fileId) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Plaud 录音"
        durationSec = try c.decodeIfPresent(Double.self, forKey: .durationSec) ?? 0
        recordedAt = try c.decodeIfPresent(String.self, forKey: .recordedAt) ?? ""
        alreadySynced = try c.decodeIfPresent(Bool.self, forKey: .alreadySynced) ?? false
        hasTranscript = try c.decodeIfPresent(Bool.self, forKey: .hasTranscript) ?? false
    }
}

struct PlaudRecordingsResponse: Codable, Equatable {
    let ok: Bool
    let items: [PlaudRecordingItem]
    let nextCursor: String

    enum CodingKeys: String, CodingKey {
        case ok, items
        case nextCursor = "next_cursor"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        items = try c.decodeIfPresent([PlaudRecordingItem].self, forKey: .items) ?? []
        nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor) ?? ""
    }
}

struct PlaudSyncRequest: Codable {
    let fileIds: [String]
    let limit: Int
    let sync: Bool

    enum CodingKeys: String, CodingKey {
        case limit, sync
        case fileIds = "file_ids"
    }
}

struct PlaudSyncResponse: Codable, Equatable {
    let ok: Bool
    let ingestedCount: Int
    let skippedCount: Int
    let errors: [String]

    enum CodingKeys: String, CodingKey {
        case ok, errors
        case ingestedCount = "ingested_count"
        case skippedCount = "skipped_count"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        ingestedCount = try c.decodeIfPresent(Int.self, forKey: .ingestedCount) ?? 0
        skippedCount = try c.decodeIfPresent(Int.self, forKey: .skippedCount) ?? 0
        errors = try c.decodeIfPresent([String].self, forKey: .errors) ?? []
    }
}

struct VoiceMemosStatusResponse: Codable, Equatable {
    let ok: Bool
    let available: Bool
    let readable: Bool
    let folder: String
    let dbPresent: Bool
    let audioCount: Int
    let permissionDenied: Bool
    let error: String
    let enabled: Bool
    let running: Bool
    let pollSec: Int
    let sinceEpoch: Double
    let lastScanAt: String?
    let syncedCount: Int
    let lastError: String

    enum CodingKeys: String, CodingKey {
        case ok, available, readable, folder, error, enabled, running
        case dbPresent = "db_present"
        case audioCount = "audio_count"
        case permissionDenied = "permission_denied"
        case pollSec = "poll_sec"
        case sinceEpoch = "since_epoch"
        case lastScanAt = "last_scan_at"
        case syncedCount = "synced_count"
        case lastError = "last_error"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? false
        readable = try c.decodeIfPresent(Bool.self, forKey: .readable) ?? false
        folder = try c.decodeIfPresent(String.self, forKey: .folder) ?? ""
        dbPresent = try c.decodeIfPresent(Bool.self, forKey: .dbPresent) ?? false
        audioCount = try c.decodeIfPresent(Int.self, forKey: .audioCount) ?? 0
        permissionDenied = try c.decodeIfPresent(Bool.self, forKey: .permissionDenied) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        pollSec = try c.decodeIfPresent(Int.self, forKey: .pollSec) ?? 15
        sinceEpoch = try c.decodeIfPresent(Double.self, forKey: .sinceEpoch) ?? 0
        lastScanAt = try c.decodeIfPresent(String.self, forKey: .lastScanAt)
        syncedCount = try c.decodeIfPresent(Int.self, forKey: .syncedCount) ?? 0
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
    }
}

struct VoiceMemoItem: Codable, Identifiable, Equatable {
    var id: String { uniqueId }
    let uniqueId: String
    let hardwareFileId: String
    let filename: String
    let fileExt: String
    let title: String
    let folderName: String
    let recordedAt: String
    let epochTs: Double
    let durationSec: Double
    let sizeBytes: Int
    let alreadySynced: Bool
    let hasTranscript: Bool
    let transcriptPreview: String

    enum CodingKeys: String, CodingKey {
        case filename, title
        case uniqueId = "unique_id"
        case hardwareFileId = "hardware_file_id"
        case fileExt = "file_ext"
        case folderName = "folder_name"
        case recordedAt = "recorded_at"
        case epochTs = "recorded_epoch"
        case legacyEpochTs = "epoch_ts"
        case durationSec = "duration_sec"
        case sizeBytes = "file_size"
        case legacySizeBytes = "size_bytes"
        case alreadySynced = "already_synced"
        case hasTranscript = "has_apple_transcript"
        case legacyHasTranscript = "has_transcript"
        case transcriptPreview = "apple_transcript_preview"
        case legacyTranscriptPreview = "transcript_preview"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uniqueId = try c.decodeIfPresent(String.self, forKey: .uniqueId) ?? ""
        hardwareFileId = try c.decodeIfPresent(String.self, forKey: .hardwareFileId) ?? ""
        filename = try c.decodeIfPresent(String.self, forKey: .filename) ?? ""
        fileExt = try c.decodeIfPresent(String.self, forKey: .fileExt) ?? "m4a"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "语音备忘录"
        folderName = try c.decodeIfPresent(String.self, forKey: .folderName) ?? ""
        recordedAt = try c.decodeIfPresent(String.self, forKey: .recordedAt) ?? ""
        epochTs = try c.decodeIfPresent(Double.self, forKey: .epochTs)
            ?? c.decodeIfPresent(Double.self, forKey: .legacyEpochTs)
            ?? 0
        durationSec = try c.decodeIfPresent(Double.self, forKey: .durationSec) ?? 0
        sizeBytes = try c.decodeIfPresent(Int.self, forKey: .sizeBytes)
            ?? c.decodeIfPresent(Int.self, forKey: .legacySizeBytes)
            ?? 0
        alreadySynced = try c.decodeIfPresent(Bool.self, forKey: .alreadySynced) ?? false
        hasTranscript = try c.decodeIfPresent(Bool.self, forKey: .hasTranscript)
            ?? c.decodeIfPresent(Bool.self, forKey: .legacyHasTranscript)
            ?? false
        transcriptPreview = try c.decodeIfPresent(String.self, forKey: .transcriptPreview)
            ?? c.decodeIfPresent(String.self, forKey: .legacyTranscriptPreview)
            ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(uniqueId, forKey: .uniqueId)
        try c.encode(hardwareFileId, forKey: .hardwareFileId)
        try c.encode(filename, forKey: .filename)
        try c.encode(fileExt, forKey: .fileExt)
        try c.encode(title, forKey: .title)
        try c.encode(folderName, forKey: .folderName)
        try c.encode(recordedAt, forKey: .recordedAt)
        try c.encode(epochTs, forKey: .epochTs)
        try c.encode(durationSec, forKey: .durationSec)
        try c.encode(sizeBytes, forKey: .sizeBytes)
        try c.encode(alreadySynced, forKey: .alreadySynced)
        try c.encode(hasTranscript, forKey: .hasTranscript)
        try c.encode(transcriptPreview, forKey: .transcriptPreview)
    }
}

struct VoiceMemosListResponse: Codable, Equatable {
    let ok: Bool
    let readable: Bool
    let folder: String
    let audioCount: Int
    let error: String
    let items: [VoiceMemoItem]

    enum CodingKeys: String, CodingKey {
        case ok, readable, folder, error, items
        case audioCount = "audio_count"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        readable = try c.decodeIfPresent(Bool.self, forKey: .readable) ?? false
        folder = try c.decodeIfPresent(String.self, forKey: .folder) ?? ""
        audioCount = try c.decodeIfPresent(Int.self, forKey: .audioCount) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        items = try c.decodeIfPresent([VoiceMemoItem].self, forKey: .items) ?? []
    }
}

struct VoiceMemosSyncRequest: Codable {
    let uniqueIds: [String]
    let limit: Int
    let sinceEpoch: Double
    let sync: Bool

    enum CodingKeys: String, CodingKey {
        case limit, sync
        case uniqueIds = "unique_ids"
        case sinceEpoch = "since_epoch"
    }
}

struct VoiceMemosSyncResponse: Codable, Equatable {
    let ok: Bool
    let ingestedCount: Int
    let skippedCount: Int
    let error: String
    let errors: [String]

    enum CodingKeys: String, CodingKey {
        case ok, error, errors
        case ingestedCount = "ingested_count"
        case skippedCount = "skipped_count"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        ingestedCount = try c.decodeIfPresent(Int.self, forKey: .ingestedCount) ?? 0
        skippedCount = try c.decodeIfPresent(Int.self, forKey: .skippedCount) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        errors = try c.decodeIfPresent([String].self, forKey: .errors) ?? []
    }
}

struct FeishuLarkCLIStatus: Codable, Equatable {
    let installed: Bool
    let authenticated: Bool
    let binary: String
}

struct FeishuStatusResponse: Codable, Equatable {
    let ok: Bool
    let enabled: Bool
    let webhookConfigured: Bool
    let genericWebhookConfigured: Bool
    let openapiConfigured: Bool
    let bitableConfigured: Bool
    let autoPushDaily: Bool
    let domain: String
    let useLarkCli: Bool
    let larkCli: FeishuLarkCLIStatus?

    enum CodingKeys: String, CodingKey {
        case ok, enabled, domain
        case webhookConfigured = "webhook_configured"
        case genericWebhookConfigured = "generic_webhook_configured"
        case openapiConfigured = "openapi_configured"
        case bitableConfigured = "bitable_configured"
        case autoPushDaily = "auto_push_daily"
        case useLarkCli = "use_lark_cli"
        case larkCli = "lark_cli"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        webhookConfigured = try c.decodeIfPresent(Bool.self, forKey: .webhookConfigured) ?? false
        genericWebhookConfigured = try c.decodeIfPresent(Bool.self, forKey: .genericWebhookConfigured) ?? false
        openapiConfigured = try c.decodeIfPresent(Bool.self, forKey: .openapiConfigured) ?? false
        bitableConfigured = try c.decodeIfPresent(Bool.self, forKey: .bitableConfigured) ?? false
        autoPushDaily = try c.decodeIfPresent(Bool.self, forKey: .autoPushDaily) ?? false
        domain = try c.decodeIfPresent(String.self, forKey: .domain) ?? "feishu"
        useLarkCli = try c.decodeIfPresent(Bool.self, forKey: .useLarkCli) ?? true
        larkCli = try c.decodeIfPresent(FeishuLarkCLIStatus.self, forKey: .larkCli)
    }
}

struct FeishuWebhookRequest: Codable {
    let date: String?
    let webhookUrl: String?
    let secret: String?
    let includeGeneric: Bool?

    enum CodingKeys: String, CodingKey {
        case date, secret
        case webhookUrl = "webhook_url"
        case includeGeneric = "include_generic"
    }
}

struct FeishuActionResponse: Codable, Equatable {
    let ok: Bool
    let date: String?
    let taskCount: Int?
    let targets: [String]
    let documentId: String?
    let recordId: String?
    let title: String?
    let url: String?
    let duplicate: Bool?
    let minuteToken: String?

    enum CodingKeys: String, CodingKey {
        case ok, date, targets, title, url, duplicate
        case taskCount = "task_count"
        case documentId = "document_id"
        case recordId = "record_id"
        case minuteToken = "minute_token"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        date = try c.decodeIfPresent(String.self, forKey: .date)
        taskCount = try c.decodeIfPresent(Int.self, forKey: .taskCount)
        targets = try c.decodeIfPresent([String].self, forKey: .targets) ?? []
        documentId = try c.decodeIfPresent(String.self, forKey: .documentId)
        recordId = try c.decodeIfPresent(String.self, forKey: .recordId)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        duplicate = try c.decodeIfPresent(Bool.self, forKey: .duplicate)
        minuteToken = try c.decodeIfPresent(String.self, forKey: .minuteToken)
    }
}

struct FeishuMinuteItem: Codable, Identifiable, Equatable {
    var id: String { minuteToken }
    let minuteToken: String
    let title: String
    let url: String
    let durationSec: Double
    let createTime: String
    let alreadySynced: Bool

    enum CodingKeys: String, CodingKey {
        case title, url
        case minuteToken = "minute_token"
        case durationSec = "duration_sec"
        case createTime = "create_time"
        case alreadySynced = "already_synced"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        minuteToken = try c.decodeIfPresent(String.self, forKey: .minuteToken) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "飞书妙记"
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        durationSec = try c.decodeIfPresent(Double.self, forKey: .durationSec) ?? 0
        createTime = try c.decodeIfPresent(String.self, forKey: .createTime) ?? ""
        alreadySynced = try c.decodeIfPresent(Bool.self, forKey: .alreadySynced) ?? false
    }
}

struct FeishuMinutesListResponse: Codable, Equatable {
    let ok: Bool
    let items: [FeishuMinuteItem]
}

struct FeishuSyncMinuteRequest: Codable {
    let urlOrToken: String

    enum CodingKeys: String, CodingKey {
        case urlOrToken = "url_or_token"
    }
}

struct FeishuDateRequest: Codable {
    let date: String?
}

struct BasicOKResponse: Codable, Equatable {
    let ok: Bool
}

struct IngestFileResponse: Decodable, Equatable {
    let ok: Bool
    let segmentId: String?
    let taskId: String?
    let hardwareFileId: String?
    let duplicate: Bool
    let status: String?
    let captureMode: String?
    let safeToDelete: Bool?
    let transcript: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case ok, duplicate, status, transcript, error
        case segmentId = "segment_id"
        case taskId = "task_id"
        case hardwareFileId = "hardware_file_id"
        case captureMode = "capture_mode"
        case safeToDelete = "safe_to_delete"
        case audioSaved = "audio_saved"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        segmentId = try c.decodeIfPresent(String.self, forKey: .segmentId)
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId)
        hardwareFileId = try c.decodeIfPresent(String.self, forKey: .hardwareFileId)
        duplicate = try c.decodeIfPresent(Bool.self, forKey: .duplicate) ?? false
        status = try c.decodeIfPresent(String.self, forKey: .status)
        captureMode = try c.decodeIfPresent(String.self, forKey: .captureMode)
        safeToDelete = try c.decodeIfPresent(Bool.self, forKey: .safeToDelete)
            ?? c.decodeIfPresent(Bool.self, forKey: .audioSaved)
        transcript = try c.decodeIfPresent(String.self, forKey: .transcript)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

// MARK: - Stage 12 First-Run Model Auto-Init (/api/models/status & /api/models/download)

struct ModelStatusResponse: Codable, Equatable {
    let ok: Bool
    let modelsDir: String
    let sensevoiceReady: Bool
    let sensevoiceDir: String
    let modelSizeMb: Double
    let downloading: Bool
    let progressPct: Double
    let downloadedBytes: Int64
    let totalBytes: Int64
    let currentFile: String
    let sourceURL: String
    let error: String
    let ffmpegReady: Bool
    let runtimeMode: String

    enum CodingKeys: String, CodingKey {
        case ok, downloading, error
        case modelsDir = "models_dir"
        case sensevoiceReady = "sensevoice_ready"
        case sensevoiceDir = "sensevoice_dir"
        case modelSizeMb = "model_size_mb"
        case progressPct = "progress_pct"
        case downloadedBytes = "downloaded_bytes"
        case totalBytes = "total_bytes"
        case currentFile = "current_file"
        case sourceURL = "source_url"
        case ffmpegReady = "ffmpeg_ready"
        case runtimeMode = "runtime_mode"
    }

    init(
        ok: Bool = true,
        modelsDir: String = "",
        sensevoiceReady: Bool = false,
        sensevoiceDir: String = "",
        modelSizeMb: Double = 228.0,
        downloading: Bool = false,
        progressPct: Double = 0.0,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        currentFile: String = "",
        sourceURL: String = "",
        error: String = "",
        ffmpegReady: Bool = false,
        runtimeMode: String = ""
    ) {
        self.ok = ok
        self.modelsDir = modelsDir
        self.sensevoiceReady = sensevoiceReady
        self.sensevoiceDir = sensevoiceDir
        self.modelSizeMb = modelSizeMb
        self.downloading = downloading
        self.progressPct = progressPct
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.currentFile = currentFile
        self.sourceURL = sourceURL
        self.error = error
        self.ffmpegReady = ffmpegReady
        self.runtimeMode = runtimeMode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        modelsDir = try c.decodeIfPresent(String.self, forKey: .modelsDir) ?? ""
        sensevoiceReady = try c.decodeIfPresent(Bool.self, forKey: .sensevoiceReady) ?? false
        sensevoiceDir = try c.decodeIfPresent(String.self, forKey: .sensevoiceDir) ?? ""
        modelSizeMb = try c.decodeIfPresent(Double.self, forKey: .modelSizeMb) ?? 0.0
        downloading = try c.decodeIfPresent(Bool.self, forKey: .downloading) ?? false
        progressPct = try c.decodeIfPresent(Double.self, forKey: .progressPct) ?? 0.0
        downloadedBytes = try c.decodeIfPresent(Int64.self, forKey: .downloadedBytes) ?? 0
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes) ?? 0
        currentFile = try c.decodeIfPresent(String.self, forKey: .currentFile) ?? ""
        sourceURL = try c.decodeIfPresent(String.self, forKey: .sourceURL) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        ffmpegReady = try c.decodeIfPresent(Bool.self, forKey: .ffmpegReady) ?? false
        runtimeMode = try c.decodeIfPresent(String.self, forKey: .runtimeMode) ?? ""
    }
}

struct ModelDownloadRequest: Codable {
    let force: Bool
}

struct ModelDownloadResponse: Codable, Equatable {
    let ok: Bool
    let started: Bool
    let message: String
    let error: String
    let status: ModelStatusResponse?

    enum CodingKeys: String, CodingKey {
        case ok, started, message, error, status
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        started = try c.decodeIfPresent(Bool.self, forKey: .started) ?? false
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        if let nested = try c.decodeIfPresent(ModelStatusResponse.self, forKey: .status) {
            status = nested
        } else if let direct = try? ModelStatusResponse(from: decoder) {
            status = direct
        } else {
            status = nil
        }
    }
}

// MARK: - Auto-Summarize Status & Hardware Live Diagnostics

struct AutoSummarizeStatus: Codable, Equatable {
    let enabled: Bool
    let debounceSec: Int
    let pendingDates: [String]
    let running: Bool
    let lastTriggeredAt: String?
    let lastDate: String?
    let lastError: String

    enum CodingKeys: String, CodingKey {
        case enabled, running
        case debounceSec = "debounce_sec"
        case pendingDates = "pending_dates"
        case lastTriggeredAt = "last_triggered_at"
        case lastDate = "last_date"
        case lastError = "last_error"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        debounceSec = try c.decodeIfPresent(Int.self, forKey: .debounceSec) ?? 45
        pendingDates = try c.decodeIfPresent([String].self, forKey: .pendingDates) ?? []
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        lastTriggeredAt = try c.decodeIfPresent(String.self, forKey: .lastTriggeredAt)
        lastDate = try c.decodeIfPresent(String.self, forKey: .lastDate)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
    }
}

struct HardwareEventItem: Codable, Identifiable, Equatable {
    let id: String
    let timestamp: String
    let kind: String
    let deviceId: String
    let deviceName: String
    let summary: String
    let status: String

    enum CodingKeys: String, CodingKey {
        case id, timestamp, kind, summary, status
        case deviceId = "device_id"
        case deviceName = "device_name"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        timestamp = try c.decodeIfPresent(String.self, forKey: .timestamp) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "event"
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "ok"
    }

    var displayTime: String {
        EchoDateParser.formatLocalHHmm(from: timestamp) ?? "--:--"
    }

    var kindLabel: String {
        switch kind.lowercased() {
        case "device_register": return "设备注册"
        case "heartbeat": return "心跳"
        case "ingest": return "音频回传"
        case "webhook": return "Webhook"
        case "watch_folder": return "目录同步"
        case "auto_summary": return "自动总结"
        case "simulate": return "链路自检"
        default: return kind
        }
    }
}

struct HardwareEventsResponse: Codable, Equatable {
    let ok: Bool
    let events: [HardwareEventItem]
    let autoSummarize: AutoSummarizeStatus?

    enum CodingKeys: String, CodingKey {
        case ok, events
        case autoSummarize = "auto_summarize"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        events = try c.decodeIfPresent([HardwareEventItem].self, forKey: .events) ?? []
        autoSummarize = try c.decodeIfPresent(AutoSummarizeStatus.self, forKey: .autoSummarize)
    }
}

struct SimulateDeviceRequest: Encodable {
    let deviceId: String
    let deviceName: String
    let vendor: String
    let triggerSummary: Bool

    enum CodingKeys: String, CodingKey {
        case vendor
        case deviceId = "device_id"
        case deviceName = "device_name"
        case triggerSummary = "trigger_summary"
    }
}

struct SimulateDeviceResponse: Codable, Equatable {
    let ok: Bool
    let device: HardwareDeviceItem?
    let taskId: String?
    let date: String?
    let obsidianSynced: Bool
    let summaryTriggered: Bool

    enum CodingKeys: String, CodingKey {
        case ok, device, date
        case taskId = "task_id"
        case obsidianSynced = "obsidian_synced"
        case summaryTriggered = "summary_triggered"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        device = try c.decodeIfPresent(HardwareDeviceItem.self, forKey: .device)
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId)
        date = try c.decodeIfPresent(String.self, forKey: .date)
        obsidianSynced = try c.decodeIfPresent(Bool.self, forKey: .obsidianSynced) ?? false
        summaryTriggered = try c.decodeIfPresent(Bool.self, forKey: .summaryTriggered) ?? false
    }
}

// MARK: - GET /api/activity (Acoustic Memory Heatmap)

struct ActivityDayItem: Codable, Identifiable, Equatable {
    let date: String
    let count: Int
    let speechSec: Double
    let highlights: Int
    let clips: Int
    let level: Int

    var id: String { date }

    enum CodingKeys: String, CodingKey {
        case date, count, highlights, clips, level
        case speechSec = "speech_sec"
    }

    init(
        date: String,
        count: Int = 0,
        speechSec: Double = 0,
        highlights: Int = 0,
        clips: Int = 0,
        level: Int = 0
    ) {
        self.date = date
        self.count = count
        self.speechSec = speechSec
        self.highlights = highlights
        self.clips = clips
        self.level = level
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decodeIfPresent(String.self, forKey: .date) ?? ""
        count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 0
        speechSec = try c.decodeIfPresent(Double.self, forKey: .speechSec) ?? 0
        highlights = try c.decodeIfPresent(Int.self, forKey: .highlights) ?? 0
        clips = try c.decodeIfPresent(Int.self, forKey: .clips) ?? 0
        level = try c.decodeIfPresent(Int.self, forKey: .level) ?? 0
    }
}

struct ActivityResponse: Codable, Equatable {
    let ok: Bool
    let days: Int
    let totalRecords: Int
    let totalSpeechSec: Double
    let activeDays: Int
    let streakDays: Int
    let items: [ActivityDayItem]

    enum CodingKeys: String, CodingKey {
        case ok, days, items
        case totalRecords = "total_records"
        case totalSpeechSec = "total_speech_sec"
        case activeDays = "active_days"
        case streakDays = "streak_days"
    }

    init(
        ok: Bool = true,
        days: Int = 84,
        totalRecords: Int = 0,
        totalSpeechSec: Double = 0,
        activeDays: Int = 0,
        streakDays: Int = 0,
        items: [ActivityDayItem] = []
    ) {
        self.ok = ok
        self.days = days
        self.totalRecords = totalRecords
        self.totalSpeechSec = totalSpeechSec
        self.activeDays = activeDays
        self.streakDays = streakDays
        self.items = items
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        days = try c.decodeIfPresent(Int.self, forKey: .days) ?? 84
        totalRecords = try c.decodeIfPresent(Int.self, forKey: .totalRecords) ?? 0
        totalSpeechSec = try c.decodeIfPresent(Double.self, forKey: .totalSpeechSec) ?? 0
        activeDays = try c.decodeIfPresent(Int.self, forKey: .activeDays) ?? 0
        streakDays = try c.decodeIfPresent(Int.self, forKey: .streakDays) ?? 0
        items = try c.decodeIfPresent([ActivityDayItem].self, forKey: .items) ?? []
    }
}

// MARK: - POST /api/ask (Ask My Echoes)

struct ChatHistoryMessage: Codable, Equatable, Identifiable {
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
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? "user"
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(role, forKey: .role)
        try c.encode(content, forKey: .content)
    }
}

struct AskMemoryRequest: Encodable {
    let question: String
    let days: Int
    let limit: Int
    let includeObsidian: Bool
    let history: [ChatHistoryMessage]?
    let sessionId: String?

    enum CodingKeys: String, CodingKey {
        case question, days, limit, history
        case includeObsidian = "include_obsidian"
        case sessionId = "session_id"
    }
}

struct AskCitationItem: Codable, Identifiable, Equatable {
    let date: String
    let time: String
    let taskId: String
    let kind: String
    let title: String
    let snippet: String
    let score: Double
    let sourcePath: String?
    let obsidianURL: String?

    var id: String {
        if let sp = sourcePath, !sp.isEmpty {
            return "obs_\(sp)"
        }
        let key = taskId.isEmpty ? "\(date)_\(kind)_\(title)" : taskId
        return "\(date)_\(time)_\(key)"
    }

    var isObsidian: Bool {
        kind.lowercased() == "obsidian"
    }

    enum CodingKeys: String, CodingKey {
        case date, time, kind, title, snippet, score
        case taskId = "task_id"
        case sourcePath = "source_path"
        case obsidianURL = "obsidian_url"
    }

    init(
        date: String,
        time: String,
        taskId: String,
        kind: String,
        title: String,
        snippet: String,
        score: Double,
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
        self.sourcePath = sourcePath
        self.obsidianURL = obsidianURL
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decodeIfPresent(String.self, forKey: .date) ?? ""
        time = try c.decodeIfPresent(String.self, forKey: .time) ?? ""
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "audio"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        snippet = try c.decodeIfPresent(String.self, forKey: .snippet) ?? ""
        score = try c.decodeIfPresent(Double.self, forKey: .score) ?? 0
        sourcePath = try c.decodeIfPresent(String.self, forKey: .sourcePath)
        obsidianURL = try c.decodeIfPresent(String.self, forKey: .obsidianURL)
    }

    var kindDisplayLabel: String {
        switch kind.lowercased() {
        case "audio": return "录音"
        case "clip": return "剪藏"
        case "highlight": return "重点"
        case "summary": return "每日总结"
        case "obsidian": return "Obsidian 笔记"
        default: return kind
        }
    }

    var kindIconName: String {
        switch kind.lowercased() {
        case "audio": return "waveform"
        case "clip": return "link"
        case "highlight": return "star.fill"
        case "summary": return "doc.text.fill"
        case "obsidian": return "book.closed.fill"
        default: return "text.quote"
        }
    }
}

struct AskMemoryResponse: Codable, Equatable {
    let ok: Bool
    let question: String
    let answer: String
    let mode: String
    let citations: [AskCitationItem]
    let obsidianMatched: Int?
    let obsidianScanned: Int?
    let suggestedFollowups: [String]?

    enum CodingKeys: String, CodingKey {
        case ok, question, answer, mode, citations
        case obsidianMatched = "obsidian_matched"
        case obsidianScanned = "obsidian_scanned"
        case suggestedFollowups = "suggested_followups"
    }

    init(
        ok: Bool = true,
        question: String = "",
        answer: String = "",
        mode: String = "local",
        citations: [AskCitationItem] = [],
        obsidianMatched: Int? = nil,
        obsidianScanned: Int? = nil,
        suggestedFollowups: [String]? = nil
    ) {
        self.ok = ok
        self.question = question
        self.answer = answer
        self.mode = mode
        self.citations = citations
        self.obsidianMatched = obsidianMatched
        self.obsidianScanned = obsidianScanned
        self.suggestedFollowups = suggestedFollowups
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        answer = try c.decodeIfPresent(String.self, forKey: .answer) ?? ""
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "local"
        citations = try c.decodeIfPresent([AskCitationItem].self, forKey: .citations) ?? []
        obsidianMatched = try c.decodeIfPresent(Int.self, forKey: .obsidianMatched)
        obsidianScanned = try c.decodeIfPresent(Int.self, forKey: .obsidianScanned)
        suggestedFollowups = try c.decodeIfPresent([String].self, forKey: .suggestedFollowups)
    }
}

// MARK: - v1.6.0 AI-Native Memory, Diagnostics, SSE & Persistence Models

struct SegmentInsightsRequest: Encodable {
    let force: Bool
}

struct SegmentInsightsResponse: Codable, Equatable {
    let ok: Bool
    let taskId: String
    let insights: SegmentInsights?

    enum CodingKeys: String, CodingKey {
        case ok, insights
        case taskId = "task_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId) ?? ""
        insights = try c.decodeIfPresent(SegmentInsights.self, forKey: .insights)
    }
}

struct SegmentChatRequest: Encodable {
    let question: String
    let history: [ChatHistoryMessage]
    let includeRelated: Bool

    enum CodingKeys: String, CodingKey {
        case question, history
        case includeRelated = "include_related"
    }
}

struct SegmentChatResponse: Codable, Equatable {
    let ok: Bool
    let taskId: String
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
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId) ?? ""
        answer = try c.decodeIfPresent(String.self, forKey: .answer) ?? ""
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "local"
        model = try c.decodeIfPresent(String.self, forKey: .model)
        suggestedFollowups = try c.decodeIfPresent([String].self, forKey: .suggestedFollowups) ?? []
        relatedIds = try c.decodeIfPresent([String].self, forKey: .relatedIds) ?? []
    }
}

struct RelatedMemoryItem: Codable, Identifiable, Equatable {
    let taskId: String
    let date: String
    let title: String
    let kind: String
    let platform: String?
    let snippet: String
    let score: Double
    let sharedTerms: [String]

    var id: String { "\(date)_\(taskId)" }

    enum CodingKeys: String, CodingKey {
        case date, title, kind, platform, snippet, score
        case taskId = "task_id"
        case sharedTerms = "shared_terms"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId) ?? ""
        date = try c.decodeIfPresent(String.self, forKey: .date) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "audio"
        platform = try c.decodeIfPresent(String.self, forKey: .platform)
        snippet = try c.decodeIfPresent(String.self, forKey: .snippet) ?? ""
        score = try c.decodeIfPresent(Double.self, forKey: .score) ?? 0
        sharedTerms = try c.decodeIfPresent([String].self, forKey: .sharedTerms) ?? []
    }
}

struct RelatedMemoriesResponse: Codable, Equatable {
    let ok: Bool
    let taskId: String
    let related: [RelatedMemoryItem]

    enum CodingKeys: String, CodingKey {
        case ok, related
        case taskId = "task_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId) ?? ""
        related = try c.decodeIfPresent([RelatedMemoryItem].self, forKey: .related) ?? []
    }
}

struct DiagnosticCheckItem: Codable, Identifiable, Equatable {
    let code: String
    let severity: String
    let title: String
    let detail: String
    let repairAction: String?

    var id: String { code.isEmpty ? title : code }

    enum CodingKeys: String, CodingKey {
        case code, severity, title, detail
        case repairAction = "repair_action"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? ""
        severity = try c.decodeIfPresent(String.self, forKey: .severity) ?? "ok"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        repairAction = try c.decodeIfPresent(String.self, forKey: .repairAction)
    }
}

struct DiagnosticsResponse: Codable, Equatable {
    let status: String
    let version: String
    let checks: [DiagnosticCheckItem]
    let stuckTasksCount: Int
    let ytDlpMode: String?

    enum CodingKeys: String, CodingKey {
        case status, version, checks
        case stuckTasksCount = "stuck_tasks_count"
        case ytDlpMode = "yt_dlp_mode"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "ok"
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        checks = try c.decodeIfPresent([DiagnosticCheckItem].self, forKey: .checks) ?? []
        stuckTasksCount = try c.decodeIfPresent(Int.self, forKey: .stuckTasksCount) ?? 0
        ytDlpMode = try c.decodeIfPresent(String.self, forKey: .ytDlpMode)
    }

    var hasIssues: Bool {
        status.lowercased() != "ok" || stuckTasksCount > 0 || checks.contains {
            let sev = $0.severity.lowercased()
            return sev == "warning" || sev == "warn" || sev == "error"
        }
    }
}

struct DiagnosticsRepairRequest: Encodable {
    let action: String
}

struct DiagnosticsRepairResponse: Codable, Equatable {
    let ok: Bool
    let actionsRun: [String]
    let recoveredTasks: Int
    let message: String

    enum CodingKeys: String, CodingKey {
        case ok, message
        case actionsRun = "actions_run"
        case recoveredTasks = "recovered_tasks"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        actionsRun = try c.decodeIfPresent([String].self, forKey: .actionsRun) ?? []
        recoveredTasks = try c.decodeIfPresent(Int.self, forKey: .recoveredTasks) ?? 0
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}

struct ClipPreviewRequest: Encodable {
    let text: String
}

struct ClipPreviewResponse: Codable, Equatable {
    let ok: Bool
    let url: String?
    let platform: String?
    let platformLabel: String?
    let supported: Bool
    let suggestedTitle: String?

    enum CodingKeys: String, CodingKey {
        case ok, url, platform, supported
        case platformLabel = "platform_label"
        case suggestedTitle = "suggested_title"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        url = try c.decodeIfPresent(String.self, forKey: .url)
        platform = try c.decodeIfPresent(String.self, forKey: .platform)
        platformLabel = try c.decodeIfPresent(String.self, forKey: .platformLabel)
        supported = try c.decodeIfPresent(Bool.self, forKey: .supported) ?? false
        suggestedTitle = try c.decodeIfPresent(String.self, forKey: .suggestedTitle)
    }
}

struct SegmentHighlightRequest: Encodable {
    let highlighted: Bool
}

struct SegmentHighlightResponse: Codable, Equatable {
    let ok: Bool
    let taskId: String
    let highlighted: Bool

    enum CodingKeys: String, CodingKey {
        case ok, highlighted
        case taskId = "task_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId) ?? ""
        highlighted = try c.decodeIfPresent(Bool.self, forKey: .highlighted) ?? false
    }
}

struct DailyTodoPatchRequest: Encodable {
    let todoKey: String
    let completed: Bool

    enum CodingKeys: String, CodingKey {
        case completed
        case todoKey = "todo_key"
    }
}

struct DailyTodoPatchResponse: Codable, Equatable {
    let ok: Bool
    let date: String
    let todoStates: [String: Bool]

    enum CodingKeys: String, CodingKey {
        case ok, date
        case todoStates = "todo_states"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        date = try c.decodeIfPresent(String.self, forKey: .date) ?? ""
        todoStates = try c.decodeIfPresent([String: Bool].self, forKey: .todoStates) ?? [:]
    }
}

struct SSETaskPayload: Codable, Equatable, Sendable {
    let taskId: String?
    let status: String?
    let stage: String?
    let stageLabel: String?
    let progressPct: Int?
    let title: String?
    let coverUrl: String?
    let error: String?
    let date: String?
    let target: String?
    let method: String?
    let message: String?
    let deviceId: String?
    // `clip.webview_request` fields
    let requestId: String?
    let url: String?
    let platform: String?
    let mode: String?
    let ua: String?
    let timeoutSec: Double?
    let needsHumanTimeoutSec: Double?
    let hint: String?

    enum CodingKeys: String, CodingKey {
        case status, stage, title, error, date, target, method, message
        case url, platform, mode, ua, hint
        case requestId = "request_id"
        case timeoutSec = "timeout_sec"
        case needsHumanTimeoutSec = "needs_human_timeout_sec"
        case taskId = "task_id"
        case stageLabel = "stage_label"
        case progressPct = "progress_pct"
        case coverUrl = "cover_url"
        case deviceId = "device_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        stage = try c.decodeIfPresent(String.self, forKey: .stage)
        stageLabel = try c.decodeIfPresent(String.self, forKey: .stageLabel)
        if let intPct = try? c.decodeIfPresent(Int.self, forKey: .progressPct) {
            progressPct = intPct
        } else if let dblPct = try? c.decodeIfPresent(Double.self, forKey: .progressPct) {
            progressPct = Int(dblPct.rounded())
        } else {
            progressPct = nil
        }
        title = try c.decodeIfPresent(String.self, forKey: .title)
        coverUrl = try c.decodeIfPresent(String.self, forKey: .coverUrl)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        date = try c.decodeIfPresent(String.self, forKey: .date)
        target = try c.decodeIfPresent(String.self, forKey: .target)
        method = try c.decodeIfPresent(String.self, forKey: .method)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        requestId = try? c.decodeIfPresent(String.self, forKey: .requestId)
        url = try? c.decodeIfPresent(String.self, forKey: .url)
        platform = try? c.decodeIfPresent(String.self, forKey: .platform)
        mode = try? c.decodeIfPresent(String.self, forKey: .mode)
        ua = try? c.decodeIfPresent(String.self, forKey: .ua)
        timeoutSec = try? c.decodeIfPresent(Double.self, forKey: .timeoutSec)
        needsHumanTimeoutSec = try? c.decodeIfPresent(Double.self, forKey: .needsHumanTimeoutSec)
        hint = try? c.decodeIfPresent(String.self, forKey: .hint)
    }

    /// Non-nil only for a complete `clip.webview_request` payload.
    var webViewRequest: WebViewExtractRequest? {
        guard let taskId, !taskId.isEmpty,
              let requestId, !requestId.isEmpty,
              let url, !url.isEmpty else { return nil }
        return WebViewExtractRequest(
            taskId: taskId,
            requestId: requestId,
            url: url,
            platform: platform ?? "web",
            mode: mode ?? "silent",
            ua: ua ?? "mobile",
            timeoutSec: timeoutSec ?? 20,
            hint: hint,
            needsHumanTimeoutSec: needsHumanTimeoutSec ?? WebViewExtractRequest.defaultNeedsHumanTimeoutSec
        )
    }
}

struct SSEEventMessage: Equatable, Sendable {
    let eventName: String
    let payload: SSETaskPayload
}

// MARK: - Lossless JSON value (web page extraction payloads)

/// Minimal JSON tree used to forward page data to the backend without reshaping it.
enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Int64.self) {
            self = .int(v)
        } else if let v = try? c.decode(Double.self) {
            self = .double(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode([JSONValue].self) {
            self = .array(v)
        } else if let v = try? c.decode([String: JSONValue].self) {
            self = .object(v)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    /// Parses a JSON document (object, array or scalar) from text.
    init?(jsonString: String) {
        guard let data = jsonString.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        self = JSONValue(any: any)
    }

    /// Converts `JSONSerialization` output into a `JSONValue`.
    init(any: Any) {
        switch any {
        case is NSNull:
            self = .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                self = .bool(n.boolValue)
            } else if CFNumberIsFloatType(n) {
                self = .double(n.doubleValue)
            } else {
                self = .int(n.int64Value)
            }
        case let s as String:
            self = .string(s)
        case let a as [Any]:
            self = .array(a.map { JSONValue(any: $0) })
        case let d as [String: Any]:
            self = .object(d.mapValues { JSONValue(any: $0) })
        default:
            self = .null
        }
    }

    var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    var isEmptyContainer: Bool {
        switch self {
        case .array(let v): return v.isEmpty
        case .object(let v): return v.isEmpty
        case .null: return true
        default: return false
        }
    }

    subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }
}

// MARK: - Backend <-> App web page extraction contract (`clip.webview_request`)

struct WebViewExtractRequest: Codable, Equatable, Sendable {
    static let defaultNeedsHumanTimeoutSec: TimeInterval = 300

    let taskId: String
    let requestId: String
    let url: String
    let platform: String
    let mode: String
    let ua: String
    let timeoutSec: Double
    let hint: String?
    let needsHumanTimeoutSec: Double

    enum CodingKeys: String, CodingKey {
        case url, platform, mode, ua, hint
        case taskId = "task_id"
        case requestId = "request_id"
        case timeoutSec = "timeout_sec"
        case needsHumanTimeoutSec = "needs_human_timeout_sec"
    }

    init(
        taskId: String,
        requestId: String,
        url: String,
        platform: String = "web",
        mode: String = "silent",
        ua: String = "mobile",
        timeoutSec: Double = 20,
        hint: String? = nil,
        needsHumanTimeoutSec: Double = WebViewExtractRequest.defaultNeedsHumanTimeoutSec
    ) {
        self.taskId = taskId
        self.requestId = requestId
        self.url = url
        self.platform = platform
        self.mode = mode
        self.ua = ua
        self.timeoutSec = timeoutSec
        self.hint = hint
        self.needsHumanTimeoutSec = needsHumanTimeoutSec
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try c.decode(String.self, forKey: .taskId)
        requestId = try c.decode(String.self, forKey: .requestId)
        url = try c.decode(String.self, forKey: .url)
        platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? "web"
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "silent"
        ua = try c.decodeIfPresent(String.self, forKey: .ua) ?? "mobile"
        if let d = try? c.decodeIfPresent(Double.self, forKey: .timeoutSec) {
            timeoutSec = d
        } else {
            timeoutSec = 20
        }
        hint = try c.decodeIfPresent(String.self, forKey: .hint)
        if let nh = try? c.decodeIfPresent(Double.self, forKey: .needsHumanTimeoutSec) {
            needsHumanTimeoutSec = nh
        } else {
            needsHumanTimeoutSec = Self.defaultNeedsHumanTimeoutSec
        }
    }

    /// Silent mode never needs a visible window; any other mode asks the user directly.
    var isSilent: Bool { mode.lowercased() == "silent" }

    var effectiveTimeout: TimeInterval {
        timeoutSec.isFinite && timeoutSec > 0 ? min(timeoutSec, 120) : 20
    }

    /// Confirmation-window wait window shared with the backend (`needs_human_timeout_sec`).
    var effectiveNeedsHumanTimeout: TimeInterval {
        needsHumanTimeoutSec.isFinite && needsHumanTimeoutSec > 0
            ? needsHumanTimeoutSec
            : Self.defaultNeedsHumanTimeoutSec
    }
}

struct WebViewAckPayload: Codable, Equatable, Sendable {
    let requestId: String
    let phase: String?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case phase
    }

    init(requestId: String, phase: String? = nil) {
        self.requestId = requestId
        self.phase = phase
    }
}

struct WebViewAckResponse: Decodable, Sendable {
    let ok: Bool?
    let timeoutSec: Double?

    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c?.decodeIfPresent(Bool.self, forKey: .ok)) ?? nil
        timeoutSec = (try? c?.decodeIfPresent(Double.self, forKey: .timeoutSec)) ?? nil
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case timeoutSec = "timeout_sec"
    }
}

struct WebViewExtractResultPayload: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case ok
        case needsHuman = "needs_human"
        case cancelled
        case failed
    }

    let requestId: String
    let status: Status
    var routerData: JSONValue?
    var html: String?
    var mediaUrls: [String]
    var pageTitle: String?
    var pageText: String?
    var errorCode: String?

    enum CodingKeys: String, CodingKey {
        case status, html
        case requestId = "request_id"
        case routerData = "router_data"
        case mediaUrls = "media_urls"
        case pageTitle = "page_title"
        case pageText = "page_text"
        case errorCode = "error_code"
    }

    init(
        requestId: String,
        status: Status,
        routerData: JSONValue? = nil,
        html: String? = nil,
        mediaUrls: [String] = [],
        pageTitle: String? = nil,
        pageText: String? = nil,
        errorCode: String? = nil
    ) {
        self.requestId = requestId
        self.status = status
        self.routerData = routerData
        self.html = html
        self.mediaUrls = mediaUrls
        self.pageTitle = pageTitle
        self.pageText = pageText
        self.errorCode = errorCode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try c.decode(String.self, forKey: .requestId)
        status = try c.decode(Status.self, forKey: .status)
        routerData = try c.decodeIfPresent(JSONValue.self, forKey: .routerData)
        html = try c.decodeIfPresent(String.self, forKey: .html)
        mediaUrls = try c.decodeIfPresent([String].self, forKey: .mediaUrls) ?? []
        pageTitle = try c.decodeIfPresent(String.self, forKey: .pageTitle)
        pageText = try c.decodeIfPresent(String.self, forKey: .pageText)
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
    }

    /// Always writes every contract key, using explicit `null` for absent values.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(requestId, forKey: .requestId)
        try c.encode(status, forKey: .status)
        if let routerData { try c.encode(routerData, forKey: .routerData) } else { try c.encodeNil(forKey: .routerData) }
        if let html { try c.encode(html, forKey: .html) } else { try c.encodeNil(forKey: .html) }
        try c.encode(mediaUrls, forKey: .mediaUrls)
        if let pageTitle { try c.encode(pageTitle, forKey: .pageTitle) } else { try c.encodeNil(forKey: .pageTitle) }
        if let pageText { try c.encode(pageText, forKey: .pageText) } else { try c.encodeNil(forKey: .pageText) }
        if let errorCode { try c.encode(errorCode, forKey: .errorCode) } else { try c.encodeNil(forKey: .errorCode) }
    }
}

// MARK: - Clip task metadata exposed by the backend

struct ClipTaskMetadata: Codable, Equatable, Sendable {
    var clipErrorCode: String?
    var textQuality: String?
    var webviewRequestId: String?
    var webviewUrl: String?
    var track: String?

    init(
        clipErrorCode: String? = nil,
        textQuality: String? = nil,
        webviewRequestId: String? = nil,
        webviewUrl: String? = nil,
        track: String? = nil
    ) {
        self.clipErrorCode = clipErrorCode
        self.textQuality = textQuality
        self.webviewRequestId = webviewRequestId
        self.webviewUrl = webviewUrl
        self.track = track
    }

    var isEmpty: Bool {
        clipErrorCode == nil && textQuality == nil && webviewRequestId == nil && webviewUrl == nil && track == nil
    }

    private enum FlatKeys: String, CodingKey {
        case clipErrorCode = "clip_error_code"
        case textQuality = "text_quality"
        case webviewRequestId = "webview_request_id"
        case webviewUrl = "webview_url"
        case track
        case metadata
    }

    /// Reads the standard keys from the top level and falls back to a nested `metadata` object.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: FlatKeys.self)
        func clean(_ v: String?) -> String? {
            guard let t = v?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        var nested: KeyedDecodingContainer<FlatKeys>?
        if c.contains(.metadata) {
            nested = try? c.nestedContainer(keyedBy: FlatKeys.self, forKey: .metadata)
        }
        func read(_ key: FlatKeys) -> String? {
            if let v = clean((try? c.decodeIfPresent(String.self, forKey: key)) ?? nil) { return v }
            if let n = nested { return clean((try? n.decodeIfPresent(String.self, forKey: key)) ?? nil) }
            return nil
        }
        clipErrorCode = read(.clipErrorCode)
        textQuality = read(.textQuality)
        webviewRequestId = read(.webviewRequestId)
        webviewUrl = read(.webviewUrl)
        track = read(.track)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: FlatKeys.self)
        try c.encodeIfPresent(clipErrorCode, forKey: .clipErrorCode)
        try c.encodeIfPresent(textQuality, forKey: .textQuality)
        try c.encodeIfPresent(webviewRequestId, forKey: .webviewRequestId)
        try c.encodeIfPresent(webviewUrl, forKey: .webviewUrl)
        try c.encodeIfPresent(track, forKey: .track)
    }
}
