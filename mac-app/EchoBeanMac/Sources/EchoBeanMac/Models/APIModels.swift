import Foundation

// MARK: - GET /api/health

struct HealthResponse: Codable, Equatable {
    let ok: Bool
    let service: String
    let version: String
    let port: Int
    let lanIP: String
    let hostname: String
    let pairingURL: String
    let asrEngine: String
    let asrReady: Bool
    let asrModel: String
    let ytDlpReady: Bool
    let ffmpegReady: Bool
    let obsidianDir: String
    let notebooklmDir: String
    let cloudDirsDetected: [String]
    let syncDirs: [String]

    enum CodingKeys: String, CodingKey {
        case ok, service, version, port, hostname
        case lanIP = "lan_ip"
        case pairingURL = "pairing_url"
        case asrEngine = "asr_engine"
        case asrReady = "asr_ready"
        case asrModel = "asr_model"
        case ytDlpReady = "yt_dlp_ready"
        case ffmpegReady = "ffmpeg_ready"
        case obsidianDir = "obsidian_dir"
        case notebooklmDir = "notebooklm_dir"
        case cloudDirsDetected = "cloud_dirs_detected"
        case syncDirs = "sync_dirs"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        service = try c.decodeIfPresent(String.self, forKey: .service) ?? "echobean-backend"
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "1.0.0"
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 8765
        lanIP = try c.decodeIfPresent(String.self, forKey: .lanIP) ?? "127.0.0.1"
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ProcessInfo.processInfo.hostName
        pairingURL = try c.decodeIfPresent(String.self, forKey: .pairingURL) ?? ""
        asrEngine = try c.decodeIfPresent(String.self, forKey: .asrEngine) ?? "auto"
        asrReady = try c.decodeIfPresent(Bool.self, forKey: .asrReady) ?? false
        asrModel = try c.decodeIfPresent(String.self, forKey: .asrModel) ?? ""
        ytDlpReady = try c.decodeIfPresent(Bool.self, forKey: .ytDlpReady) ?? false
        ffmpegReady = try c.decodeIfPresent(Bool.self, forKey: .ffmpegReady) ?? false
        obsidianDir = try c.decodeIfPresent(String.self, forKey: .obsidianDir) ?? ""
        notebooklmDir = try c.decodeIfPresent(String.self, forKey: .notebooklmDir) ?? ""
        cloudDirsDetected = try c.decodeIfPresent([String].self, forKey: .cloudDirsDetected) ?? []
        syncDirs = try c.decodeIfPresent([String].self, forKey: .syncDirs) ?? []
    }
}

// MARK: - GET /api/tasks

struct TasksResponse: Codable, Equatable {
    let date: String
    let tasks: [TaskItem]
}

struct TaskItem: Codable, Identifiable, Equatable {
    let id: String
    let kind: String
    let status: String
    let title: String
    let sourceURL: String?
    let author: String?
    let transcript: String?
    let durationSec: Double?
    let savedSilenceSec: Double?
    let isHighlight: Bool
    let highlightNote: String?
    let createdAt: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, status, title, author, transcript, error
        case sourceURL = "source_url"
        case durationSec = "duration_sec"
        case savedSilenceSec = "saved_silence_sec"
        case isHighlight = "is_highlight"
        case highlightNote = "highlight_note"
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "audio"
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "queued"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未命名任务"
        sourceURL = try c.decodeIfPresent(String.self, forKey: .sourceURL)
        author = try c.decodeIfPresent(String.self, forKey: .author)
        transcript = try c.decodeIfPresent(String.self, forKey: .transcript)
        durationSec = try c.decodeIfPresent(Double.self, forKey: .durationSec)
        savedSilenceSec = try c.decodeIfPresent(Double.self, forKey: .savedSilenceSec)
        isHighlight = try c.decodeIfPresent(Bool.self, forKey: .isHighlight) ?? false
        highlightNote = try c.decodeIfPresent(String.self, forKey: .highlightNote)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    var inferredPlatform: String {
        guard let urlStr = sourceURL?.lowercased(), !urlStr.isEmpty else {
            return kind == "audio" ? "语音" : "网页"
        }
        if urlStr.contains("youtube.com") || urlStr.contains("youtu.be") { return "YouTube" }
        if urlStr.contains("bilibili.com") || urlStr.contains("b23.tv") { return "Bilibili" }
        if urlStr.contains("xiaohongshu.com") || urlStr.contains("xhslink.com") { return "小红书" }
        if urlStr.contains("douyin.com") || urlStr.contains("iesdouyin.com") { return "抖音" }
        if urlStr.contains("x.com") || urlStr.contains("twitter.com") { return "X" }
        return "网页视频"
    }
}

// MARK: - POST /api/clip & POST /api/highlight

struct ClipSubmitRequest: Codable {
    let url: String
    let sourceApp: String
    let note: String
    let clippedAt: String
    let sync: Bool

    enum CodingKeys: String, CodingKey {
        case url, note, sync
        case sourceApp = "source_app"
        case clippedAt = "clipped_at"
    }
}

struct ClipSubmitResponse: Codable {
    let ok: Bool
    let taskID: String?
    let clipID: String?
    let status: String?
    let url: String?

    enum CodingKeys: String, CodingKey {
        case ok, status, url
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

// MARK: - GET /api/daily

struct DailyResponse: Codable, Equatable {
    let date: String
    let stats: DailyStats
    let transcriptMarkdown: String
    let summaryMarkdown: String
    let obsidianDailyPath: String?
    let notebooklmDailyPath: String?

    enum CodingKeys: String, CodingKey {
        case date, stats
        case transcriptMarkdown = "transcript_markdown"
        case summaryMarkdown = "summary_markdown"
        case obsidianDailyPath = "obsidian_daily_path"
        case notebooklmDailyPath = "notebooklm_daily_path"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decodeIfPresent(String.self, forKey: .date) ?? ""
        stats = try c.decodeIfPresent(DailyStats.self, forKey: .stats) ?? .empty
        transcriptMarkdown = try c.decodeIfPresent(String.self, forKey: .transcriptMarkdown) ?? ""
        summaryMarkdown = try c.decodeIfPresent(String.self, forKey: .summaryMarkdown) ?? ""
        obsidianDailyPath = try c.decodeIfPresent(String.self, forKey: .obsidianDailyPath)
        notebooklmDailyPath = try c.decodeIfPresent(String.self, forKey: .notebooklmDailyPath)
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

struct SummarizeResponse: Codable {
    let ok: Bool
    let date: String
    let usedLLM: Bool
    let llmBackend: String?
    let llmError: String?
    let summaryMarkdown: String
    let writtenPaths: [String]

    enum CodingKeys: String, CodingKey {
        case ok, date
        case usedLLM = "used_llm"
        case llmBackend = "llm_backend"
        case llmError = "llm_error"
        case summaryMarkdown = "summary_markdown"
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
        writtenPaths = try c.decodeIfPresent([String].self, forKey: .writtenPaths) ?? []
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
        remoteFolder = try c.decodeIfPresent(String.self, forKey: .remoteFolder) ?? "EchoBean"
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

struct BackendConfig: Codable, Equatable {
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
    var llmProvider: String
    var llmBaseURL: String
    var llmModel: String
    var llmAPIKey: String?
    var pairingToken: String

    enum CodingKeys: String, CodingKey {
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
        case llmProvider = "llm_provider"
        case llmBaseURL = "llm_base_url"
        case llmModel = "llm_model"
        case llmAPIKey = "llm_api_key"
        case pairingToken = "pairing_token"
    }

    static let `default` = BackendConfig(
        obsidianVaultDir: "~/Documents/Obsidian Vault/EchoBean",
        syncDirs: [],
        notebooklmDir: "~/Workspace/echo-bean/data/NotebookLM_Sources",
        gdriveEnabled: true,
        gdriveMode: "auto",
        gdriveDesktopDir: "",
        gdriveRcloneRemote: "",
        gdriveRemoteFolder: "EchoBean",
        asrEngine: "auto",
        asrModel: "ggml-small.bin",
        llmProvider: "auto",
        llmBaseURL: "",
        llmModel: "",
        llmAPIKey: nil,
        pairingToken: ""
    )

    init(
        obsidianVaultDir: String,
        syncDirs: [String],
        notebooklmDir: String,
        gdriveEnabled: Bool? = true,
        gdriveMode: String? = "auto",
        gdriveDesktopDir: String? = "",
        gdriveRcloneRemote: String? = "",
        gdriveRemoteFolder: String? = "EchoBean",
        asrEngine: String,
        asrModel: String,
        llmProvider: String,
        llmBaseURL: String,
        llmModel: String,
        llmAPIKey: String?,
        pairingToken: String
    ) {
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
        self.llmProvider = llmProvider
        self.llmBaseURL = llmBaseURL
        self.llmModel = llmModel
        self.llmAPIKey = llmAPIKey
        self.pairingToken = pairingToken
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        obsidianVaultDir = try c.decodeIfPresent(String.self, forKey: .obsidianVaultDir) ?? "~/Documents/Obsidian Vault/EchoBean"
        syncDirs = try c.decodeIfPresent([String].self, forKey: .syncDirs) ?? []
        notebooklmDir = try c.decodeIfPresent(String.self, forKey: .notebooklmDir) ?? "~/Workspace/echo-bean/data/NotebookLM_Sources"
        gdriveEnabled = try c.decodeIfPresent(Bool.self, forKey: .gdriveEnabled)
        gdriveMode = try c.decodeIfPresent(String.self, forKey: .gdriveMode)
        gdriveDesktopDir = try c.decodeIfPresent(String.self, forKey: .gdriveDesktopDir)
        gdriveRcloneRemote = try c.decodeIfPresent(String.self, forKey: .gdriveRcloneRemote)
        gdriveRemoteFolder = try c.decodeIfPresent(String.self, forKey: .gdriveRemoteFolder)
        asrEngine = try c.decodeIfPresent(String.self, forKey: .asrEngine) ?? "auto"
        asrModel = try c.decodeIfPresent(String.self, forKey: .asrModel) ?? ""
        llmProvider = try c.decodeIfPresent(String.self, forKey: .llmProvider) ?? "auto"
        llmBaseURL = try c.decodeIfPresent(String.self, forKey: .llmBaseURL) ?? ""
        llmModel = try c.decodeIfPresent(String.self, forKey: .llmModel) ?? ""
        llmAPIKey = try c.decodeIfPresent(String.self, forKey: .llmAPIKey)
        pairingToken = try c.decodeIfPresent(String.self, forKey: .pairingToken) ?? ""
    }
}
