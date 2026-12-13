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

    enum CodingKeys: String, CodingKey {
        case ok, service, version, port, hostname
        case lanIP = "lan_ip"
        case pairingURL = "pairing_url"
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
    let localHhmm: String?
    let sourceURL: String?
    let author: String?
    let platform: String?
    let transcript: String?
    let durationSec: Double?
    let savedSilenceSec: Double?
    let isHighlight: Bool
    let highlightNote: String?
    let hasAudio: Bool
    let audioURL: String?
    let asrEngine: String?
    let sessionId: String?
    let sessionLabel: String?
    let deviceType: String?
    let createdAt: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, status, title, author, platform, transcript, error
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
        durationSec: Double? = nil,
        savedSilenceSec: Double? = nil,
        isHighlight: Bool = false,
        highlightNote: String? = nil,
        hasAudio: Bool = false,
        audioURL: String? = nil,
        asrEngine: String? = nil,
        sessionId: String? = nil,
        sessionLabel: String? = nil,
        deviceType: String? = nil,
        createdAt: String? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.status = status
        self.title = title
        self.localHhmm = localHhmm
        self.sourceURL = sourceURL
        self.author = author
        self.platform = platform
        self.transcript = transcript
        self.durationSec = durationSec
        self.savedSilenceSec = savedSilenceSec
        self.isHighlight = isHighlight
        self.highlightNote = highlightNote
        self.hasAudio = hasAudio
        self.audioURL = audioURL
        self.asrEngine = asrEngine
        self.sessionId = sessionId
        self.sessionLabel = sessionLabel
        self.deviceType = deviceType
        self.createdAt = createdAt
        self.error = error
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
        durationSec = try c.decodeIfPresent(Double.self, forKey: .durationSec)
        savedSilenceSec = try c.decodeIfPresent(Double.self, forKey: .savedSilenceSec)
        isHighlight = try c.decodeIfPresent(Bool.self, forKey: .isHighlight) ?? false
        highlightNote = try c.decodeIfPresent(String.self, forKey: .highlightNote)
        hasAudio = try c.decodeIfPresent(Bool.self, forKey: .hasAudio) ?? false
        audioURL = try c.decodeIfPresent(String.self, forKey: .audioURL)
        asrEngine = try c.decodeIfPresent(String.self, forKey: .asrEngine)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        sessionLabel = try c.decodeIfPresent(String.self, forKey: .sessionLabel)
        deviceType = try c.decodeIfPresent(String.self, forKey: .deviceType)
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

    var displayDeviceType: String? {
        guard let raw = deviceType?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        switch raw.lowercased() {
        case "ios", "iphone":
            return "iPhone"
        case "esp32":
            return "ESP32"
        case "mac", "mac_app", "macos":
            return "Mac"
        default:
            return raw
        }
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
            candidate = lines.last ?? lines[0]
        } else if let errorLine = lines.first(where: { $0.hasPrefix("ERROR:") || $0.hasPrefix("Error:") }) {
            candidate = errorLine
        } else {
            candidate = lines[0]
        }

        for prefix in ["ERROR:", "Error:", "yt-dlp:", "RuntimeError:", "ValueError:", "Exception:"] {
            if candidate.hasPrefix(prefix) {
                candidate = String(candidate.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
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
        let suggestedNote: String
        let hadSurroundingCopy: Bool
    }

    static func extract(from rawInput: String) -> Result? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>"'\[\]（）【】《》「」]+"#, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(trimmed.startIndex..., in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, range: nsRange),
              let range = Range(match.range, in: trimmed) else {
            return nil
        }

        var urlStr = String(trimmed[range])
        let trailingTrimChars = CharacterSet(charactersIn: ".,!?;:。，！？、；：\"'”’）】》」")
        while let last = urlStr.unicodeScalars.last, trailingTrimChars.contains(last) {
            urlStr.removeLast()
        }
        guard !urlStr.isEmpty, URL(string: urlStr) != nil else { return nil }

        let platform = inferPlatform(from: urlStr)
        let hadSurrounding = trimmed != urlStr

        // Try extracting meaningful title from surrounding share copy
        var noteCandidate = ""
        if hadSurrounding {
            if let bracketRegex = try? NSRegularExpression(pattern: #"【([^】]{2,80})】"#),
               let bracketMatch = bracketRegex.firstMatch(in: trimmed, range: nsRange),
               let innerRange = Range(bracketMatch.range(at: 1), in: trimmed) {
                let inner = String(trimmed[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                let boilerplateBrackets = Set(["小红书", "抖音", "哔哩哔哩", "B站", "微信"])
                if !boilerplateBrackets.contains(inner) && !inner.hasPrefix("分享") {
                    noteCandidate = inner
                }
            }
            if noteCandidate.isEmpty {
                var leftover = trimmed.replacingOccurrences(of: urlStr, with: " ")
                let noisePatterns = [
                    #"\d+(\.\d+)?\s*复制打开抖音[，,]?\s*看看"#,
                    #"复制此链接[，,]?\s*打开(Dou音|抖音)搜索[，,]?\s*直接观看视频[!！]?"#,
                    #"复制本条信息[，,]?\s*打开【?小红书】?App查看精彩内容[!！]?"#,
                    #"打开【?小红书】?App查看精彩内容[!！]?"#,
                    #"😆\s*[A-Za-z0-9]+\s*😆"#
                ]
                for pat in noisePatterns {
                    leftover = leftover.replacingOccurrences(of: pat, with: " ", options: .regularExpression)
                }
                leftover = leftover
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if leftover.count >= 4 && leftover.count <= 90 {
                    noteCandidate = leftover
                }
            }
        }

        return Result(
            url: urlStr,
            platform: platform,
            suggestedNote: noteCandidate,
            hadSurroundingCopy: hadSurrounding
        )
    }

    static func inferPlatform(from urlStr: String) -> String {
        let lower = urlStr.lowercased()
        if lower.contains("youtube.com") || lower.contains("youtu.be") { return "YouTube" }
        if lower.contains("bilibili.com") || lower.contains("b23.tv") { return "Bilibili" }
        if lower.contains("xiaohongshu.com") || lower.contains("xhslink.com") { return "小红书" }
        if lower.contains("douyin.com") || lower.contains("iesdouyin.com") { return "抖音" }
        if lower.contains("x.com") || lower.contains("twitter.com") { return "X" }
        return "网页"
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
            title: "SiliconFlow · SenseVoiceSmall (极低成本)",
            baseURL: "https://api.siliconflow.cn/v1",
            model: "FunAudioLLM/SenseVoiceSmall"
        ),
        CloudPreset(
            id: "groq",
            title: "Groq · Whisper Large-v3-Turbo (极速)",
            baseURL: "https://api.groq.com/openai/v1",
            model: "whisper-large-v3-turbo"
        ),
        CloudPreset(
            id: "openai",
            title: "OpenAI · gpt-4o-mini-transcribe",
            baseURL: "https://api.openai.com/v1",
            model: "gpt-4o-mini-transcribe"
        ),
        CloudPreset(
            id: "custom",
            title: "自定义 OpenAI-Compatible 网关",
            baseURL: "",
            model: ""
        ),
    ]

    static let options: [Option] = [
        Option(id: "auto", title: "auto（推荐: SenseVoiceSmall → MLX Turbo）", shortName: "Auto"),
        Option(id: "sensevoice", title: "sensevoice（阿里 SenseVoiceSmall · 极速高精度）", shortName: "SenseVoice"),
        Option(id: "mlx-whisper", title: "mlx-whisper（MLX Large-v3-Turbo）", shortName: "MLX Turbo"),
        Option(id: "whisper-cli", title: "whisper-cli（Metal C++）", shortName: "Whisper Metal"),
        Option(id: "faster-whisper", title: "faster-whisper（CPU/CTranslate2）", shortName: "Faster-Whisper"),
        Option(id: "cloud", title: "cloud（云端 OpenAI-Compatible API）", shortName: "Cloud API")
    ]

    static func shortBadgeName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "sensevoice", "sensevoice-small", "sensevoicesmall":
            return "SenseVoice"
        case "mlx-whisper", "mlx":
            return "MLX Turbo"
        case "whisper-cli", "whisper.cpp":
            return "Whisper Metal"
        case "faster-whisper":
            return "Faster-Whisper"
        case "cloud", "cloud_openai_compat", "siliconflow", "groq", "openai":
            return "Cloud ASR"
        case "auto":
            return "Auto ASR"
        default:
            return raw
        }
    }

    static func headerBadgeName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "sensevoice", "sensevoice-small", "sensevoicesmall":
            return "SenseVoiceSmall"
        case "mlx-whisper", "mlx":
            return "MLX Turbo"
        case "whisper-cli", "whisper.cpp":
            return "Whisper Metal C++"
        case "faster-whisper":
            return "Faster-Whisper"
        case "cloud", "cloud_openai_compat":
            return "Cloud OpenAI-Compat ASR"
        case "auto":
            return "SenseVoiceSmall → MLX Turbo"
        default:
            return raw
        }
    }

    static func platformDisplayName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "youtube": return "YouTube"
        case "bilibili": return "Bilibili"
        case "xiaohongshu", "xhs": return "小红书"
        case "douyin": return "抖音"
        case "x", "twitter": return "X"
        default: return raw
        }
    }
}

enum EchoDateParser {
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

    static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let d = isoWithFrac.date(from: raw) { return d }
        if let d = isoStandard.date(from: raw) { return d }
        let fallback = DateFormatter()
        fallback.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss.SSSSSS"] {
            fallback.dateFormat = fmt
            if let d = fallback.date(from: raw) { return d }
        }
        return nil
    }

    static func formatLocalHHmm(from raw: String?) -> String? {
        guard let date = parseISO8601(raw) else { return nil }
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
    let tasks: [TaskItem]
    let transcriptMarkdown: String
    let summaryMarkdown: String
    let summaryStructured: SummaryStructured?
    let obsidianDailyPath: String?
    let notebooklmDailyPath: String?

    enum CodingKeys: String, CodingKey {
        case date, stats, tasks
        case transcriptMarkdown = "transcript_markdown"
        case summaryMarkdown = "summary_markdown"
        case summaryStructured = "summary_structured"
        case obsidianDailyPath = "obsidian_daily_path"
        case notebooklmDailyPath = "notebooklm_daily_path"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decodeIfPresent(String.self, forKey: .date) ?? ""
        stats = try c.decodeIfPresent(DailyStats.self, forKey: .stats) ?? .empty
        tasks = try c.decodeIfPresent([TaskItem].self, forKey: .tasks) ?? []
        transcriptMarkdown = try c.decodeIfPresent(String.self, forKey: .transcriptMarkdown) ?? ""
        summaryMarkdown = try c.decodeIfPresent(String.self, forKey: .summaryMarkdown) ?? ""
        summaryStructured = try c.decodeIfPresent(SummaryStructured.self, forKey: .summaryStructured)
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
        asrMode: String = "local",
        asrCloudPreset: String = "siliconflow",
        asrCloudBaseURL: String = "https://api.siliconflow.cn/v1",
        asrCloudModel: String = "FunAudioLLM/SenseVoiceSmall",
        asrCloudAPIKey: String? = nil,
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
    }
}
