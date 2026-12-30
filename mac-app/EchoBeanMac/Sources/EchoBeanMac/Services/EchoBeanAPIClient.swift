import Foundation

enum APIError: LocalizedError {
    case invalidURL
    case httpError(statusCode: Int, message: String)
    case decodingError(Error)
    case networkError(Error)

    /// Only file-specific HTTP rejections count toward the per-recording quarantine budget.
    var rejectsAudioFile: Bool {
        guard case .httpError(let status, _) = self else { return false }
        return [400, 413, 415, 422].contains(status)
    }

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "无效的服务地址"
        case .httpError(let code, let msg):
            let cleaned = ErrorMessageCleaner.clean(msg) ?? ""
            if cleaned.isEmpty {
                return "服务暂时无法处理该请求（HTTP \(code)）"
            }
            return cleaned
        case .decodingError:
            return "服务返回数据格式暂时无法解析，请刷新或检查版本"
        case .networkError(let err):
            if let urlErr = err as? URLError {
                switch urlErr.code {
                case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost:
                    return "无法连接本地 Echooooo 服务，请确认服务正在运行"
                case .timedOut:
                    return "请求响应超时，请稍后再试"
                default:
                    break
                }
            }
            return ErrorMessageCleaner.clean(err.localizedDescription) ?? "网络请求失败，请检查服务连接"
        }
    }
}

final class EchoBeanAPIClient: @unchecked Sendable {
    private let session: URLSession
    private let portLock = NSLock()
    private var _baseURL: URL

    var baseURL: URL {
        portLock.lock()
        defer { portLock.unlock() }
        return _baseURL
    }

    private static func makeLocalBaseURL(port: Int) -> URL {
        let safePort = (1...65_535).contains(port) ? port : 8765
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = safePort
        return components.url ?? URL(fileURLWithPath: "/")
    }

    init(port: Int = 8765, configuration: URLSessionConfiguration = .default) {
        let config = configuration
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 240
        self.session = URLSession(configuration: config)
        self._baseURL = Self.makeLocalBaseURL(port: port)
    }

    func updatePort(_ port: Int) {
        portLock.lock()
        _baseURL = Self.makeLocalBaseURL(port: port)
        portLock.unlock()
    }

    func fetchHealth(token: String = "") async throws -> HealthResponse {
        try await request(path: "/api/health", method: "GET", token: token, body: Optional<String>.none)
    }

    // MARK: - Stage 12 Model Auto-Init

    func fetchModelStatus(token: String = "") async throws -> ModelStatusResponse {
        try await request(path: "/api/models/status", method: "GET", token: token, body: Optional<String>.none)
    }

    func startModelDownload(force: Bool = false, token: String = "") async throws -> ModelDownloadResponse {
        let payload = ModelDownloadRequest(force: force)
        return try await request(path: "/api/models/download", method: "POST", token: token, body: payload, timeout: 30)
    }

    func fetchTasks(date: String, limit: Int = 50, token: String = "") async throws -> TasksResponse {
        var components = URLComponents(url: baseURL.appendingPathComponent("/api/tasks"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "date", value: date),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        guard let url = components?.url else { throw APIError.invalidURL }
        return try await perform(url: url, method: "GET", token: token, bodyData: nil)
    }

    func fetchDaily(date: String, token: String = "") async throws -> DailyResponse {
        var components = URLComponents(url: baseURL.appendingPathComponent("/api/daily"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "date", value: date)]
        guard let url = components?.url else { throw APIError.invalidURL }
        return try await perform(url: url, method: "GET", token: token, bodyData: nil)
    }

    func fetchActivity(days: Int = 84, token: String = "") async throws -> ActivityResponse {
        let clamped = max(7, min(365, days))
        var components = URLComponents(url: baseURL.appendingPathComponent("/api/activity"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "days", value: String(clamped))]
        guard let url = components?.url else { throw APIError.invalidURL }
        return try await perform(url: url, method: "GET", token: token, bodyData: nil)
    }

    func askMemories(
        question: String,
        history: [ChatHistoryMessage] = [],
        days: Int = 90,
        limit: Int = 8,
        includeObsidian: Bool = true,
        sessionId: String? = nil,
        token: String = ""
    ) async throws -> AskMemoryResponse {
        let payload = AskMemoryRequest(
            question: question,
            days: max(1, min(365, days)),
            limit: max(1, min(20, limit)),
            includeObsidian: includeObsidian,
            history: history.isEmpty ? nil : history,
            sessionId: sessionId
        )
        return try await request(path: "/api/ask", method: "POST", token: token, body: payload, timeout: 45)
    }

    // MARK: - v1.6.0 Diagnostics, AI Insights, Per-Memory Chat & Persistence

    func fetchDiagnostics(token: String = "") async throws -> DiagnosticsResponse {
        try await request(path: "/api/diagnostics", method: "GET", token: token, body: Optional<String>.none, timeout: 15)
    }

    func repairDiagnostics(action: String = "all", token: String = "") async throws -> DiagnosticsRepairResponse {
        let payload = DiagnosticsRepairRequest(action: action)
        return try await request(path: "/api/diagnostics/repair", method: "POST", token: token, body: payload, timeout: 60)
    }

    func fetchEnvironmentStatus(token: String = "") async throws -> EnvironmentStatusResponse {
        do {
            return try await request(
                path: "/api/environment/preflight",
                method: "GET",
                token: token,
                body: Optional<String>.none,
                timeout: 15
            )
        } catch APIError.httpError(let code, _) where code == 404 {
            return try await request(
                path: "/api/environment/status",
                method: "GET",
                token: token,
                body: Optional<String>.none,
                timeout: 15
            )
        }
    }

    func deployEnvironmentTarget(
        target: String,
        method: String = "auto",
        force: Bool = false,
        sync: Bool = false,
        token: String = ""
    ) async throws -> EnvironmentDeployResponse {
        let payload = EnvironmentDeployRequest(target: target, method: method, force: force, sync: sync)
        return try await request(path: "/api/environment/deploy", method: "POST", token: token, body: payload, timeout: 120)
    }

    func deployMissingEnvironment(
        includeOptional: Bool = false,
        targets: [String]? = nil,
        force: Bool = false,
        sync: Bool = false,
        token: String = ""
    ) async throws -> EnvironmentDeployMissingResponse {
        let payload = EnvironmentDeployMissingRequest(
            includeOptional: includeOptional,
            targets: targets,
            force: force,
            sync: sync
        )
        return try await request(
            path: "/api/environment/deploy-missing",
            method: "POST",
            token: token,
            body: payload,
            timeout: 180
        )
    }

    func fetchSegmentInsights(
        segmentId: String,
        force: Bool = false,
        token: String = ""
    ) async throws -> SegmentInsightsResponse {
        let cleanId = segmentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { throw APIError.invalidURL }
        let url = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("segments")
            .appendingPathComponent(cleanId)
            .appendingPathComponent("insights")
        let bodyData = try JSONEncoder().encode(SegmentInsightsRequest(force: force))
        return try await perform(url: url, method: "POST", token: token, bodyData: bodyData, timeout: 90)
    }

    func chatWithSegment(
        segmentId: String,
        question: String,
        history: [ChatHistoryMessage] = [],
        includeRelated: Bool = true,
        token: String = ""
    ) async throws -> SegmentChatResponse {
        let cleanId = segmentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { throw APIError.invalidURL }
        let url = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("segments")
            .appendingPathComponent(cleanId)
            .appendingPathComponent("chat")
        let payload = SegmentChatRequest(question: question, history: history, includeRelated: includeRelated)
        let bodyData = try JSONEncoder().encode(payload)
        return try await perform(url: url, method: "POST", token: token, bodyData: bodyData, timeout: 60)
    }

    func fetchRelatedMemories(
        segmentId: String,
        limit: Int = 5,
        token: String = ""
    ) async throws -> RelatedMemoriesResponse {
        let cleanId = segmentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { throw APIError.invalidURL }
        let urlPath = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("segments")
            .appendingPathComponent(cleanId)
            .appendingPathComponent("related")
        var components = URLComponents(url: urlPath, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "limit", value: String(max(1, min(15, limit))))]
        guard let url = components?.url else { throw APIError.invalidURL }
        return try await perform(url: url, method: "GET", token: token, bodyData: nil, timeout: 15)
    }

    func setSegmentHighlight(
        segmentId: String,
        highlighted: Bool,
        token: String = ""
    ) async throws -> SegmentHighlightResponse {
        let cleanId = segmentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { throw APIError.invalidURL }
        let url = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("segments")
            .appendingPathComponent(cleanId)
            .appendingPathComponent("highlight")
        let bodyData = try JSONEncoder().encode(SegmentHighlightRequest(highlighted: highlighted))
        return try await perform(url: url, method: "POST", token: token, bodyData: bodyData, timeout: 15)
    }

    func updateDailyTodo(
        date: String,
        todoKey: String,
        completed: Bool,
        token: String = ""
    ) async throws -> DailyTodoPatchResponse {
        let cleanDate = date.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanDate.isEmpty else { throw APIError.invalidURL }
        let url = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("daily")
            .appendingPathComponent(cleanDate)
            .appendingPathComponent("todos")
        let bodyData = try JSONEncoder().encode(DailyTodoPatchRequest(todoKey: todoKey, completed: completed))
        return try await perform(url: url, method: "PATCH", token: token, bodyData: bodyData, timeout: 15)
    }

    func previewClip(text: String, token: String = "") async throws -> ClipPreviewResponse {
        let payload = ClipPreviewRequest(text: text)
        return try await request(path: "/api/clip/preview", method: "POST", token: token, body: payload, timeout: 15)
    }

    private static let isoFormatterLock = NSLock()
    private static let localISOFormatter: ISO8601DateFormatter = {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        return iso
    }()

    private static func localISO8601String(_ date: Date = Date()) -> String {
        isoFormatterLock.lock()
        defer { isoFormatterLock.unlock() }
        localISOFormatter.timeZone = .current
        return localISOFormatter.string(from: date)
    }

    func submitClip(
        url clipURL: String,
        note: String,
        sourceApp: String = "mac_app",
        rawShareText: String? = nil,
        token: String = ""
    ) async throws -> ClipSubmitResponse {
        let trimmedRaw = rawShareText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = ClipSubmitRequest(
            url: clipURL,
            sourceApp: sourceApp,
            note: note,
            clippedAt: Self.localISO8601String(),
            sync: false,
            rawShareText: (trimmedRaw?.isEmpty ?? true) ? nil : trimmedRaw
        )
        return try await request(path: "/api/clip", method: "POST", token: token, body: payload)
    }

    private func clipTaskURL(taskId: String, action: String) throws -> URL {
        let clean = taskId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw APIError.invalidURL }
        return baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("clip")
            .appendingPathComponent(clean)
            .appendingPathComponent(action)
    }

    /// Tells the backend this Mac is online and has accepted the page extraction request.
    /// `phase` is `queued` immediately after SSE delivery and `running` right before the hidden page loads.
    func ackWebViewRequest(
        taskId: String,
        requestId: String,
        phase: String? = nil,
        token: String = ""
    ) async throws {
        let url = try clipTaskURL(taskId: taskId, action: "webview_ack")
        let bodyData = try JSONEncoder().encode(WebViewAckPayload(requestId: requestId, phase: phase))
        let _: WebViewAckResponse = try await perform(url: url, method: "POST", token: token, bodyData: bodyData, timeout: 10)
    }

    /// Sends the page extraction outcome (`ok`, `needs_human`, `cancelled`, `failed`).
    func submitWebViewResult(taskId: String, payload: WebViewExtractResultPayload, token: String = "") async throws {
        let url = try clipTaskURL(taskId: taskId, action: "webview_result")
        let bodyData = try JSONEncoder().encode(payload)
        let _: WebViewAckResponse = try await perform(url: url, method: "POST", token: token, bodyData: bodyData, timeout: 30)
    }

    func submitHighlight(note: String, token: String = "") async throws -> HighlightSubmitResponse {
        let payload = HighlightSubmitRequest(
            timestamp: Self.localISO8601String(),
            note: note
        )
        return try await request(path: "/api/highlight", method: "POST", token: token, body: payload)
    }

    func summarize(date: String, provider: String? = nil, token: String = "") async throws -> SummarizeResponse {
        let payload = SummarizeRequest(date: date, provider: provider)
        return try await request(path: "/api/summarize", method: "POST", token: token, body: payload, timeout: 120)
    }

    func testASRConnection(
        mode: String? = nil,
        engine: String? = nil,
        preset: String? = nil,
        baseURL: String? = nil,
        model: String? = nil,
        apiKey: String? = nil,
        token: String = ""
    ) async throws -> ASRTestResponse {
        let payload = ASRTestRequest(
            mode: mode,
            engine: engine,
            preset: preset,
            baseURL: baseURL,
            model: model,
            apiKey: apiKey
        )
        return try await request(path: "/api/asr/test", method: "POST", token: token, body: payload, timeout: 60)
    }

    func testLLMConnection(
        provider: String? = nil,
        baseURL: String? = nil,
        model: String? = nil,
        apiKey: String? = nil,
        token: String = ""
    ) async throws -> LLMTestResponse {
        let payload = LLMTestRequest(
            provider: provider,
            baseURL: baseURL,
            model: model,
            apiKey: apiKey
        )
        return try await request(path: "/api/llm/test", method: "POST", token: token, body: payload, timeout: 60)
    }

    func fetchGDriveStatus(token: String = "") async throws -> GDriveStatusResponse {
        try await request(path: "/api/gdrive/status", method: "GET", token: token, body: Optional<String>.none)
    }

    func syncGDriveNow(date: String? = nil, mode: String? = nil, token: String = "") async throws -> GDriveSyncResponse {
        let payload = GDriveSyncRequest(date: date, mode: mode)
        return try await request(path: "/api/gdrive/sync", method: "POST", token: token, body: payload, timeout: 180)
    }

    func exportNotebookLM(date: String, days: Int = 7, token: String = "") async throws -> NotebookLMExportResponse {
        let payload = NotebookLMExportRequest(date: date, days: days)
        return try await request(path: "/api/notebooklm/export", method: "POST", token: token, body: payload)
    }

    func fetchConfig(token: String = "") async throws -> BackendConfig {
        try await request(path: "/api/config", method: "GET", token: token, body: Optional<String>.none)
    }

    func updateConfig(_ config: BackendConfig, token: String = "") async throws -> BackendConfig {
        try await request(path: "/api/config", method: "POST", token: token, body: config)
    }

    func patchConfig(_ patch: ConfigPatchPayload, token: String = "") async throws -> BackendConfig {
        try await request(path: "/api/config", method: "POST", token: token, body: patch)
    }

    // MARK: - Stage 11 Hardware Bus, Watch Folder, Plaud & File Ingest

    func fetchDevices(token: String = "") async throws -> DevicesListResponse {
        try await request(path: "/api/devices", method: "GET", token: token, body: Optional<String>.none)
    }

    func fetchHardwareEvents(limit: Int = 30, token: String = "") async throws -> HardwareEventsResponse {
        let clamped = max(1, min(60, limit))
        var components = URLComponents(
            url: baseURL
                .appendingPathComponent("api")
                .appendingPathComponent("hardware")
                .appendingPathComponent("events"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "limit", value: String(clamped))]
        guard let url = components?.url else { throw APIError.invalidURL }
        return try await perform(url: url, method: "GET", token: token, bodyData: nil)
    }

    func simulateHardwareDevice(
        deviceId: String = "sim-passport-01",
        deviceName: String = "模拟随身录音器 (测试)",
        vendor: String = "folotoy",
        triggerSummary: Bool = false,
        token: String = ""
    ) async throws -> SimulateDeviceResponse {
        let payload = SimulateDeviceRequest(
            deviceId: deviceId,
            deviceName: deviceName,
            vendor: vendor,
            triggerSummary: triggerSummary
        )
        return try await request(
            path: "/api/devices/simulate",
            method: "POST",
            token: token,
            body: payload,
            timeout: 45
        )
    }

    func fetchWatchFolderStatus(token: String = "") async throws -> WatchFolderStatus {
        try await request(path: "/api/watch-folder/status", method: "GET", token: token, body: Optional<String>.none)
    }

    func scanWatchFolders(sync: Bool = false, token: String = "") async throws -> WatchFolderScanResponse {
        let payload = WatchFolderScanRequest(sync: sync)
        return try await request(path: "/api/watch-folder/scan", method: "POST", token: token, body: payload, timeout: 60)
    }

    func updateWatchFolderConfig(
        enabled: Bool,
        folders: [String],
        pollSec: Int = 10,
        token: String = ""
    ) async throws -> WatchFolderStatus {
        let payload = WatchFolderConfigRequest(enabled: enabled, folders: folders, pollSec: pollSec)
        return try await request(path: "/api/watch-folder/config", method: "PUT", token: token, body: payload)
    }

    func testPlaudToken(clientId: String?, apiKey: String?, token: String = "") async throws -> PlaudTokenTestResponse {
        let cleanClientId = clientId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanApiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = PlaudTokenTestRequest(
            clientId: (cleanClientId?.isEmpty == false) ? cleanClientId : nil,
            apiKey: (cleanApiKey?.isEmpty == false && cleanApiKey != "***") ? cleanApiKey : nil
        )
        return try await request(path: "/api/integrations/plaud/token", method: "POST", token: token, body: payload, timeout: 30)
    }

    func ingestAudioFile(
        fileURL: URL,
        vendor: String = "mac_drop",
        deviceId: String = "mac-dragdrop",
        deviceName: String? = nil,
        captureMode: String = "ambient",
        isHighlight: Bool = false,
        highlightNote: String = "",
        sync: Bool = false,
        token: String = ""
    ) async throws -> IngestFileResponse {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }

        let fileData = try Data(contentsOf: fileURL)
        let filename = fileURL.lastPathComponent.isEmpty ? "audio.m4a" : fileURL.lastPathComponent
        let ext = fileURL.pathExtension.lowercased()
        let mimeType = Self.audioMimeType(for: ext)

        let startDate = vendor == "mac_mic" ? MacAudioRecorder.recordingStartDate(from: fileURL) : nil
        let recordedAt = Self.localISO8601String(startDate ?? Date())

        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? Int64(fileData.count)
        let modSec = Int(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0).rounded())
        let rawStem = fileURL.deletingPathExtension().lastPathComponent
        let safeStem = rawStem.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" ? Character($0) : "_" }
        let stemToken = String(String(safeStem).prefix(40))
        let hardwareFileId = "\(vendor)_\(stemToken.isEmpty ? "audio" : stemToken)_\(modSec)_\(fileSize)"
        let trimmedDeviceName = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedDeviceName = trimmedDeviceName.isEmpty
            ? (Host.current().localizedName ?? "Mac")
            : trimmedDeviceName

        var components = URLComponents(url: baseURL.appendingPathComponent("/api/ingest/file"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "vendor", value: vendor),
            URLQueryItem(name: "device_id", value: deviceId),
            URLQueryItem(name: "sync", value: sync ? "1" : "0")
        ]
        guard let url = components?.url else { throw APIError.invalidURL }

        let fields: [(String, String)] = [
            ("hardware_file_id", hardwareFileId),
            ("device_id", deviceId),
            ("vendor", vendor),
            ("device_name", resolvedDeviceName),
            ("recorded_at", recordedAt),
            ("capture_mode", captureMode),
            ("is_highlight", isHighlight ? "true" : "false"),
            ("highlight_note", highlightNote)
        ]

        do {
            return try await performMultipart(
                url: url,
                fields: fields,
                fileField: "file",
                filename: filename,
                mimeType: mimeType,
                fileData: fileData,
                token: token,
                timeout: sync ? 240 : 120
            )
        } catch APIError.httpError(let code, _) where code == 404 {
            // Graceful fallback when connected to an older Stage 10 backend without /api/ingest/file
            var legacyComponents = URLComponents(url: baseURL.appendingPathComponent("/api/ingest/audio"), resolvingAgainstBaseURL: false)
            legacyComponents?.queryItems = [URLQueryItem(name: "sync", value: sync ? "1" : "0")]
            guard let legacyURL = legacyComponents?.url else { throw APIError.invalidURL }
            let legacyFields: [(String, String)] = [
                // Use the same chunk key as /api/ingest/file even if a reply was lost.
                ("chunk_id", "hw_\(vendor)_\(deviceId.isEmpty ? "node" : deviceId)_\(hardwareFileId)"),
                ("device_type", vendor),
                ("device_id", deviceId),
                ("device_name", resolvedDeviceName),
                ("codec", ext.isEmpty ? "m4a" : ext),
                ("recorded_at", recordedAt),
                ("is_highlight", isHighlight ? "true" : "false"),
                ("highlight_note", highlightNote)
            ]
            return try await performMultipart(
                url: legacyURL,
                fields: legacyFields,
                fileField: "file",
                filename: filename,
                mimeType: mimeType,
                fileData: fileData,
                token: token,
                timeout: sync ? 240 : 120
            )
        }
    }

    /// The microphone recorder owns files in PendingUploads. Dropped/imported files never use this cleanup path.
    func ingestPendingMicRecording(
        _ fileURL: URL,
        deviceName: String = "本机麦克风",
        isHighlight: Bool = false,
        highlightNote: String = "",
        sync: Bool = false,
        token: String = ""
    ) async throws -> IngestFileResponse {
        let receipt = try await ingestAudioFile(
            fileURL: fileURL, vendor: "mac_mic", deviceId: "mac-mic",
            deviceName: deviceName, isHighlight: isHighlight, highlightNote: highlightNote,
            sync: sync, token: token
        )
        if receipt.safeToDelete == true {
            try FileManager.default.removeItem(at: fileURL)
        }
        return receipt
    }

    func ingestOfflineADPCMSlot(
        adpcmData: Data,
        deviceId: String,
        deviceName: String,
        firmwareVersion: String,
        seq: Int,
        sampleRate: Int,
        crc32Hex: String,
        isHighlight: Bool,
        transport: String = "usb_serial",
        sync: Bool = false,
        token: String = ""
    ) async throws -> IngestFileResponse {
        var components = URLComponents(url: baseURL.appendingPathComponent("/api/ingest/audio"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "sync", value: sync ? "1" : "0")]
        guard let url = components?.url else { throw APIError.invalidURL }

        let safeSr = max(8000, sampleRate)
        let durationSec = Double(adpcmData.count * 2) / Double(safeSr)
        let cleanDev = deviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "folotoy-passport-01"
            : deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCRC = crc32Hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let chunkId = cleanCRC.isEmpty
            ? "offline_\(cleanDev)_s\(seq)"
            : "offline_\(cleanDev)_s\(seq)_\(cleanCRC)"

        let fields: [(String, String)] = [
            ("device_type", "esp32"),
            ("device_id", cleanDev),
            ("device_name", deviceName.isEmpty ? "FoloToy AI Passport" : deviceName),
            ("firmware_version", firmwareVersion.isEmpty ? "1.6.1" : firmwareVersion),
            ("transport", transport),
            ("codec", "adpcm"),
            ("sample_rate", String(safeSr)),
            ("channels", "1"),
            ("session_id", "offline_\(cleanDev)"),
            ("seq", String(seq)),
            ("chunk_id", chunkId),
            ("duration_sec", String(format: "%.2f", durationSec)),
            ("is_highlight", isHighlight ? "true" : "false"),
            ("highlight_note", isHighlight ? "offline_up_key" : "")
        ]

        return try await performMultipart(
            url: url,
            fields: fields,
            fileField: "file",
            filename: "offline_\(seq).adpcm",
            mimeType: "application/octet-stream",
            fileData: adpcmData,
            token: token,
            timeout: sync ? 240 : 120
        )
    }

    func sendPassportHeartbeat(
        deviceId: String = "folotoy-passport-01",
        deviceName: String = "Echooooo-Passport",
        firmwareVersion: String = "1.6.1",
        batteryPct: Int,
        transport: String = "ble_relay",
        offlinePending: Int? = nil,
        isRecording: Bool? = nil,
        token: String = ""
    ) async throws {
        struct HeartbeatBody: Encodable {
            let battery_pct: Int
            let firmware_version: String
            let transport: String
            let vendor: String
            let device_name: String
            let metadata: [String: String]?
        }
        struct HeartbeatResp: Decodable {
            let ok: Bool
        }
        let cleanId = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return }
        var meta: [String: String] = [:]
        if let offlinePending {
            meta["offline_pending"] = String(offlinePending)
        }
        if let isRecording {
            meta["is_recording"] = isRecording ? "true" : "false"
        }
        let body = HeartbeatBody(
            battery_pct: max(0, min(100, batteryPct)),
            firmware_version: firmwareVersion.isEmpty ? "1.6.1" : firmwareVersion,
            transport: transport,
            vendor: "folotoy",
            device_name: deviceName.isEmpty ? "Echooooo-Passport" : deviceName,
            metadata: meta.isEmpty ? nil : meta
        )
        let _: HeartbeatResp = try await request(
            path: "/api/devices/\(cleanId)/heartbeat",
            method: "POST",
            token: token,
            body: body
        )
    }

    func ingestPassportBLEWAV(
        wavData: Data,
        durationSec: TimeInterval,
        isHighlight: Bool,
        highlightNote: String,
        deviceId: String = "folotoy-passport-01",
        deviceName: String = "Echooooo-Passport",
        firmwareVersion: String = "1.6.1",
        batteryPct: Int? = nil,
        sessionId: String = "",
        sessionLabel: String = "",
        seq: Int? = nil,
        crc32Hex: String = "",
        isOfflineTransfer: Bool = false,
        sync: Bool = false,
        token: String = ""
    ) async throws -> IngestFileResponse {
        var components = URLComponents(url: baseURL.appendingPathComponent("/api/ingest/audio"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "sync", value: sync ? "1" : "0")]
        guard let url = components?.url else { throw APIError.invalidURL }

        let recordedAt = Self.localISO8601String()

        let cleanDev = deviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "folotoy-passport-01"
            : deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCRC = crc32Hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let chunkId: String = {
            if isOfflineTransfer, let seq {
                return cleanCRC.isEmpty
                    ? "offline_\(cleanDev)_s\(seq)"
                    : "offline_\(cleanDev)_s\(seq)_\(cleanCRC)"
            }
            return "ble_\(cleanDev)_\(UUID().uuidString.prefix(12).lowercased())"
        }()

        var fields: [(String, String)] = [
            ("device_type", "folotoy-ble"),
            ("device_id", cleanDev),
            ("device_name", deviceName.isEmpty ? "Echooooo-Passport (BLE)" : deviceName),
            ("firmware_version", firmwareVersion.isEmpty ? "1.6.1" : firmwareVersion),
            ("transport", "ble_relay"),
            ("codec", "wav"),
            ("sample_rate", "16000"),
            ("channels", "1"),
            ("recorded_at", recordedAt),
            ("duration_sec", String(format: "%.2f", max(0.1, durationSec))),
            ("session_id", sessionId),
            ("session_label", sessionLabel.isEmpty ? (isOfflineTransfer ? "AI工牌离线同步 (Mac蓝牙)" : "AI工牌蓝牙录音 (Mac)") : sessionLabel),
            ("chunk_id", chunkId),
            ("is_highlight", isHighlight ? "true" : "false"),
            ("highlight_note", highlightNote)
        ]
        if let seq {
            fields.append(("seq", String(seq)))
        }
        if let batteryPct {
            fields.append(("battery_pct", String(max(0, min(100, batteryPct)))))
        }

        return try await performMultipart(
            url: url,
            fields: fields,
            fileField: "file",
            filename: "\(chunkId).wav",
            mimeType: "audio/wav",
            fileData: wavData,
            token: token,
            timeout: sync ? 240 : 120
        )
    }

    private static func audioMimeType(for ext: String) -> String {
        switch ext {
        case "m4a", "aac": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ogg": return "audio/ogg"
        case "opus": return "audio/opus"
        case "flac": return "audio/flac"
        default: return "application/octet-stream"
        }
    }

    private func performMultipart<Response: Decodable>(
        url: URL,
        fields: [(String, String)],
        fileField: String,
        filename: String,
        mimeType: String,
        fileData: Data,
        token: String,
        timeout: TimeInterval = 120
    ) async throws -> Response {
        let boundary = "EchoBeanBoundary-\(UUID().uuidString)"
        var body = Data()
        for (name, value) in fields {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        let safeFilename = filename.replacingOccurrences(of: "\"", with: "_")
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(safeFilename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            req.setValue(token, forHTTPHeaderField: "X-EchoBean-Token")
        }
        req.httpBody = body

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw APIError.networkError(error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw APIError.httpError(statusCode: -1, message: "非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw APIError.httpError(statusCode: http.statusCode, message: ErrorMessageCleaner.clean(text) ?? text)
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw APIError.decodingError(error)
        }
    }

    // MARK: - Plaud OAuth & Cloud Sync, Apple Voice Memos, Feishu

    private func makeQueryURL(path: String, queryItems: [URLQueryItem]) -> URL {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let base = baseURL.appendingPathComponent(cleanPath)
        guard !queryItems.isEmpty,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        components.queryItems = queryItems
        return components.url ?? base
    }

    func fetchPlaudOAuthStatus(token: String = "") async throws -> PlaudOAuthStatusResponse {
        try await request(path: "/api/integrations/plaud/oauth/status", method: "GET", token: token, body: Optional<String>.none)
    }

    func startPlaudOAuth(openBrowser: Bool = true, token: String = "") async throws -> PlaudOAuthStartResponse {
        try await request(
            path: "/api/integrations/plaud/oauth/start",
            method: "POST",
            token: token,
            body: PlaudOAuthStartRequest(openBrowser: openBrowser),
            timeout: 20
        )
    }

    func disconnectPlaudOAuth(token: String = "") async throws -> BasicOKResponse {
        try await request(path: "/api/integrations/plaud/oauth/disconnect", method: "POST", token: token, body: Optional<String>.none)
    }

    func fetchPlaudRecordings(limit: Int = 25, token: String = "") async throws -> PlaudRecordingsResponse {
        let url = makeQueryURL(
            path: "/api/integrations/plaud/recordings",
            queryItems: [URLQueryItem(name: "limit", value: "\(limit)")]
        )
        return try await perform(url: url, method: "GET", token: token, bodyData: nil, timeout: 30)
    }

    func syncPlaudRecordings(fileIds: [String] = [], limit: Int = 10, token: String = "") async throws -> PlaudSyncResponse {
        try await request(
            path: "/api/integrations/plaud/sync",
            method: "POST",
            token: token,
            body: PlaudSyncRequest(fileIds: fileIds, limit: limit, sync: false),
            timeout: 120
        )
    }

    func fetchVoiceMemosStatus(token: String = "") async throws -> VoiceMemosStatusResponse {
        try await request(path: "/api/integrations/voice-memos/status", method: "GET", token: token, body: Optional<String>.none)
    }

    func fetchVoiceMemosList(limit: Int = 40, sinceEpoch: Double = 0, includeTranscripts: Bool = false, token: String = "") async throws -> VoiceMemosListResponse {
        let url = makeQueryURL(
            path: "/api/integrations/voice-memos/list",
            queryItems: [
                URLQueryItem(name: "limit", value: "\(limit)"),
                URLQueryItem(name: "since_epoch", value: "\(sinceEpoch)"),
                URLQueryItem(name: "include_transcripts", value: includeTranscripts ? "true" : "false"),
            ]
        )
        return try await perform(url: url, method: "GET", token: token, bodyData: nil, timeout: 30)
    }

    func syncVoiceMemos(uniqueIds: [String] = [], limit: Int = 15, sinceEpoch: Double = 0, token: String = "") async throws -> VoiceMemosSyncResponse {
        try await request(
            path: "/api/integrations/voice-memos/sync",
            method: "POST",
            token: token,
            body: VoiceMemosSyncRequest(uniqueIds: uniqueIds, limit: limit, sinceEpoch: sinceEpoch, sync: false),
            timeout: 90
        )
    }

    func fetchFeishuStatus(verifyLarkCLI: Bool = false, token: String = "") async throws -> FeishuStatusResponse {
        let url = makeQueryURL(
            path: "/api/integrations/feishu/status",
            queryItems: [URLQueryItem(name: "verify_lark_cli", value: verifyLarkCLI ? "true" : "false")]
        )
        return try await perform(url: url, method: "GET", token: token, bodyData: nil, timeout: 12)
    }

    func testFeishuWebhook(webhookURL: String? = nil, secret: String? = nil, token: String = "") async throws -> FeishuActionResponse {
        try await request(
            path: "/api/integrations/feishu/test",
            method: "POST",
            token: token,
            body: FeishuWebhookRequest(date: nil, webhookUrl: webhookURL, secret: secret, includeGeneric: nil),
            timeout: 15
        )
    }

    func pushDailyToFeishu(date: String? = nil, webhookURL: String? = nil, secret: String? = nil, includeGeneric: Bool = true, token: String = "") async throws -> FeishuActionResponse {
        try await request(
            path: "/api/integrations/feishu/push-daily",
            method: "POST",
            token: token,
            body: FeishuWebhookRequest(date: date, webhookUrl: webhookURL, secret: secret, includeGeneric: includeGeneric),
            timeout: 20
        )
    }

    func fetchFeishuMinutes(query: String = "", count: Int = 12, token: String = "") async throws -> FeishuMinutesListResponse {
        let url = makeQueryURL(
            path: "/api/integrations/feishu/minutes",
            queryItems: [
                URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "count", value: "\(count)"),
            ]
        )
        return try await perform(url: url, method: "GET", token: token, bodyData: nil, timeout: 20)
    }

    func syncFeishuMinute(urlOrToken: String, token: String = "") async throws -> FeishuActionResponse {
        try await request(
            path: "/api/integrations/feishu/sync-minute",
            method: "POST",
            token: token,
            body: FeishuSyncMinuteRequest(urlOrToken: urlOrToken),
            timeout: 45
        )
    }

    func exportDailyToFeishuDoc(date: String? = nil, token: String = "") async throws -> FeishuActionResponse {
        try await request(
            path: "/api/integrations/feishu/export-doc",
            method: "POST",
            token: token,
            body: FeishuDateRequest(date: date),
            timeout: 30
        )
    }

    func exportDailyToFeishuBitable(date: String? = nil, token: String = "") async throws -> FeishuActionResponse {
        try await request(
            path: "/api/integrations/feishu/export-bitable",
            method: "POST",
            token: token,
            body: FeishuDateRequest(date: date),
            timeout: 30
        )
    }

    // MARK: - Segment Audio, Retranscribe & Delete

    func segmentAudioURL(segmentId: String) -> URL? {
        let cleanId = segmentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return nil }
        return baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("segments")
            .appendingPathComponent(cleanId)
            .appendingPathComponent("audio")
    }

    func fetchSegmentAudioData(segmentId: String, audioPath: String? = nil, token: String = "") async throws -> Data {
        let targetURL: URL
        if let audioPath = audioPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !audioPath.isEmpty,
           let resolved = URL(string: audioPath, relativeTo: baseURL)?.absoluteURL {
            targetURL = resolved
        } else if let url = segmentAudioURL(segmentId: segmentId) {
            targetURL = url
        } else {
            throw APIError.invalidURL
        }

        var req = URLRequest(url: targetURL, timeoutInterval: 30)
        req.httpMethod = "GET"
        if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            req.setValue(token, forHTTPHeaderField: "X-EchoBean-Token")
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw APIError.networkError(error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw APIError.httpError(statusCode: -1, message: "非 HTTP 响应")
        }

        guard (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw APIError.httpError(statusCode: http.statusCode, message: ErrorMessageCleaner.clean(text) ?? text)
        }

        return data
    }

    func retranscribeSegment(segmentId: String, engine: String? = nil, token: String = "") async throws -> TaskItem {
        let cleanId = segmentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { throw APIError.invalidURL }
        let url = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("segments")
            .appendingPathComponent(cleanId)
            .appendingPathComponent("retranscribe")
        let payload = RetranscribeRequest(engine: engine)
        let bodyData = try JSONEncoder().encode(payload)
        let res: RetranscribeResponse = try await perform(url: url, method: "POST", token: token, bodyData: bodyData, timeout: 120)
        guard let task = res.task else {
            throw APIError.httpError(statusCode: 500, message: "重新解析未返回有效任务数据")
        }
        return task
    }

    func deleteSegment(segmentId: String, token: String = "") async throws {
        let cleanId = segmentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { throw APIError.invalidURL }
        let url = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("segments")
            .appendingPathComponent(cleanId)
        let res: DeleteSegmentResponse = try await perform(url: url, method: "DELETE", token: token, bodyData: nil, timeout: 30)
        if !res.ok {
            throw APIError.httpError(statusCode: 500, message: "删除记录失败")
        }
    }

    // MARK: - Sessions, Polishing, Grouped Search & Glossary

    func fetchSessions(date: String? = nil, token: String = "") async throws -> [SessionRecord] {
        var components = URLComponents(url: baseURL.appendingPathComponent("/api/sessions"), resolvingAgainstBaseURL: false)
        if let date, !date.isEmpty {
            components?.queryItems = [URLQueryItem(name: "date", value: date)]
        }
        guard let url = components?.url else { throw APIError.invalidURL }
        let res: SessionsListResponse = try await perform(url: url, method: "GET", token: token, bodyData: nil)
        return res.sessions
    }

    func updateSession(
        sessionId: String,
        title: String? = nil,
        todoStates: [String: Bool]? = nil,
        dateStr: String? = nil,
        token: String = ""
    ) async throws -> SessionRecord? {
        struct Payload: Encodable {
            let title: String?
            let todoStates: [String: Bool]?
            let dateStr: String?
            enum CodingKeys: String, CodingKey {
                case title
                case todoStates = "todo_states"
                case dateStr = "date_str"
            }
        }
        let url = baseURL.appendingPathComponent("api").appendingPathComponent("sessions").appendingPathComponent(sessionId)
        let res: SessionResponseEnvelope = try await request(
            url: url,
            method: "PATCH",
            token: token,
            body: Payload(title: title, todoStates: todoStates, dateStr: dateStr)
        )
        return res.session
    }

    func summarizeSession(
        sessionId: String,
        force: Bool = false,
        date: String? = nil,
        token: String = ""
    ) async throws -> SessionResponseEnvelope {
        struct Payload: Encodable {
            let force: Bool
            let date: String?
        }
        let url = baseURL.appendingPathComponent("api").appendingPathComponent("sessions").appendingPathComponent(sessionId).appendingPathComponent("summarize")
        return try await request(
            url: url,
            method: "POST",
            token: token,
            body: Payload(force: force, date: date),
            timeout: 75
        )
    }

    func polishSession(
        sessionId: String,
        force: Bool = false,
        applyGlossary: Bool = true,
        saveSuggestions: Bool = true,
        date: String? = nil,
        token: String = ""
    ) async throws -> SessionPolishResponse {
        struct Payload: Encodable {
            let force: Bool
            let applyGlossary: Bool
            let saveSuggestions: Bool
            let date: String?
            enum CodingKeys: String, CodingKey {
                case force, date
                case applyGlossary = "apply_glossary"
                case saveSuggestions = "save_suggestions"
            }
        }
        let url = baseURL.appendingPathComponent("api").appendingPathComponent("sessions").appendingPathComponent(sessionId).appendingPathComponent("polish")
        return try await request(
            url: url,
            method: "POST",
            token: token,
            body: Payload(force: force, applyGlossary: applyGlossary, saveSuggestions: saveSuggestions, date: date),
            timeout: 180
        )
    }

    func splitSession(
        sessionId: String,
        splitTaskId: String,
        date: String? = nil,
        token: String = ""
    ) async throws -> SessionSplitResponse {
        struct Payload: Encodable {
            let splitTaskId: String
            let date: String?
            enum CodingKeys: String, CodingKey {
                case date
                case splitTaskId = "split_task_id"
            }
        }
        let url = baseURL.appendingPathComponent("api").appendingPathComponent("sessions").appendingPathComponent(sessionId).appendingPathComponent("split")
        return try await request(
            url: url,
            method: "POST",
            token: token,
            body: Payload(splitTaskId: splitTaskId, date: date)
        )
    }

    func mergeSessions(
        sessionIds: [String],
        title: String = "",
        date: String? = nil,
        token: String = ""
    ) async throws -> SessionMergeResponse {
        struct Payload: Encodable {
            let sessionIds: [String]
            let title: String
            let date: String?
            enum CodingKeys: String, CodingKey {
                case title, date
                case sessionIds = "session_ids"
            }
        }
        return try await request(
            path: "/api/sessions/merge",
            method: "POST",
            token: token,
            body: Payload(sessionIds: sessionIds, title: title, date: date)
        )
    }

    func polishSegment(
        segmentId: String,
        applyGlossary: Bool = true,
        saveSuggestions: Bool = true,
        token: String = ""
    ) async throws -> SegmentPolishResponse {
        struct Payload: Encodable {
            let applyGlossary: Bool
            let saveSuggestions: Bool
            enum CodingKeys: String, CodingKey {
                case applyGlossary = "apply_glossary"
                case saveSuggestions = "save_suggestions"
            }
        }
        let url = baseURL.appendingPathComponent("api").appendingPathComponent("segments").appendingPathComponent(segmentId).appendingPathComponent("polish")
        return try await request(
            url: url,
            method: "POST",
            token: token,
            body: Payload(applyGlossary: applyGlossary, saveSuggestions: saveSuggestions),
            timeout: 60
        )
    }

    func patchSegmentTranscript(
        segmentId: String,
        polishedTranscript: String? = nil,
        learnAlias: String? = nil,
        learnCanonical: String? = nil,
        learnCategory: String = "",
        token: String = ""
    ) async throws -> TranscriptPatchResponse {
        struct Payload: Encodable {
            let polishedTranscript: String?
            let learnAlias: String?
            let learnCanonical: String?
            let learnCategory: String
            enum CodingKeys: String, CodingKey {
                case polishedTranscript = "polished_transcript"
                case learnAlias = "learn_alias"
                case learnCanonical = "learn_canonical"
                case learnCategory = "learn_category"
            }
        }
        let url = baseURL.appendingPathComponent("api").appendingPathComponent("segments").appendingPathComponent(segmentId).appendingPathComponent("transcript")
        return try await request(
            url: url,
            method: "PATCH",
            token: token,
            body: Payload(
                polishedTranscript: polishedTranscript,
                learnAlias: learnAlias,
                learnCanonical: learnCanonical,
                learnCategory: learnCategory
            )
        )
    }

    func searchGrouped(
        query: String,
        scope: String = "day",
        date: String? = nil,
        sessionId: String? = nil,
        days: Int = 180,
        limit: Int = 50,
        useGlossary: Bool = true,
        token: String = ""
    ) async throws -> GroupedSearchResponse {
        var components = URLComponents(url: baseURL.appendingPathComponent("/api/search"), resolvingAgainstBaseURL: false)
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "days", value: String(days)),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "use_glossary", value: useGlossary ? "true" : "false")
        ]
        if let date, !date.isEmpty { items.append(URLQueryItem(name: "date", value: date)) }
        if let sessionId, !sessionId.isEmpty { items.append(URLQueryItem(name: "session_id", value: sessionId)) }
        components?.queryItems = items
        guard let url = components?.url else { throw APIError.invalidURL }
        return try await perform(url: url, method: "GET", token: token, bodyData: nil, timeout: 20)
    }

    func fetchGlossary(approvedOnly: Bool = false, includePending: Bool = true, token: String = "") async throws -> GlossaryListResponse {
        var components = URLComponents(url: baseURL.appendingPathComponent("/api/glossary"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "approved_only", value: approvedOnly ? "true" : "false"),
            URLQueryItem(name: "include_pending", value: includePending ? "true" : "false")
        ]
        guard let url = components?.url else { throw APIError.invalidURL }
        return try await perform(url: url, method: "GET", token: token, bodyData: nil)
    }

    func createGlossaryTerm(
        canonical: String,
        aliases: [String] = [],
        category: String = "",
        note: String = "",
        approved: Bool = true,
        token: String = ""
    ) async throws -> GlossaryTerm {
        struct Payload: Encodable {
            let canonical: String
            let aliases: [String]
            let category: String
            let note: String
            let approved: Bool
        }
        let res: GlossaryTermResponse = try await request(
            path: "/api/glossary",
            method: "POST",
            token: token,
            body: Payload(canonical: canonical, aliases: aliases, category: category, note: note, approved: approved)
        )
        return res.term
    }

    func updateGlossaryTerm(
        termId: String,
        canonical: String? = nil,
        aliases: [String]? = nil,
        category: String? = nil,
        note: String? = nil,
        approved: Bool? = nil,
        token: String = ""
    ) async throws -> GlossaryTerm {
        struct Payload: Encodable {
            let canonical: String?
            let aliases: [String]?
            let category: String?
            let note: String?
            let approved: Bool?
        }
        let url = baseURL.appendingPathComponent("api").appendingPathComponent("glossary").appendingPathComponent(termId)
        let res: GlossaryTermResponse = try await request(
            url: url,
            method: "PATCH",
            token: token,
            body: Payload(canonical: canonical, aliases: aliases, category: category, note: note, approved: approved)
        )
        return res.term
    }

    func deleteGlossaryTerm(termId: String, token: String = "") async throws {
        let url = baseURL.appendingPathComponent("api").appendingPathComponent("glossary").appendingPathComponent(termId)
        let _: BasicOKResponse = try await request(
            url: url,
            method: "DELETE",
            token: token,
            body: Optional<String>.none
        )
    }

    // MARK: - Helpers

    private func request<Body: Encodable, Response: Decodable>(
        url: URL,
        method: String,
        token: String,
        body: Body?,
        timeout: TimeInterval = 15
    ) async throws -> Response {
        var data: Data?
        if let body {
            data = try JSONEncoder().encode(body)
        }
        return try await perform(url: url, method: method, token: token, bodyData: data, timeout: timeout)
    }

    private func request<Body: Encodable, Response: Decodable>(
        path: String,
        method: String,
        token: String,
        body: Body?,
        timeout: TimeInterval = 15
    ) async throws -> Response {
        let url = baseURL.appendingPathComponent(path)
        return try await request(url: url, method: method, token: token, body: body, timeout: timeout)
    }

    private func perform<Response: Decodable>(
        url: URL,
        method: String,
        token: String,
        bodyData: Data?,
        timeout: TimeInterval = 15
    ) async throws -> Response {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            req.setValue(token, forHTTPHeaderField: "X-EchoBean-Token")
        }
        if let bodyData {
            req.httpBody = bodyData
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw APIError.networkError(error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw APIError.httpError(statusCode: -1, message: "非 HTTP 响应")
        }

        guard (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw APIError.httpError(statusCode: http.statusCode, message: ErrorMessageCleaner.clean(text) ?? text)
        }

        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw APIError.decodingError(error)
        }
    }
}
