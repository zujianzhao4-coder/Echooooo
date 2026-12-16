import Foundation

enum APIError: LocalizedError {
    case invalidURL
    case httpError(statusCode: Int, message: String)
    case decodingError(Error)
    case networkError(Error)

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

    init(port: Int = 8765) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 240
        self.session = URLSession(configuration: config)
        self._baseURL = URL(string: "http://127.0.0.1:\(port)")!
    }

    func updatePort(_ port: Int) {
        portLock.lock()
        _baseURL = URL(string: "http://127.0.0.1:\(port)")!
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
        days: Int = 90,
        limit: Int = 8,
        includeObsidian: Bool = true,
        token: String = ""
    ) async throws -> AskMemoryResponse {
        let payload = AskMemoryRequest(
            question: question,
            days: max(1, min(365, days)),
            limit: max(1, min(20, limit)),
            includeObsidian: includeObsidian
        )
        return try await request(path: "/api/ask", method: "POST", token: token, body: payload, timeout: 45)
    }

    func submitClip(url clipURL: String, note: String, sourceApp: String = "mac_app", token: String = "") async throws -> ClipSubmitResponse {
        let iso = ISO8601DateFormatter()
        iso.timeZone = TimeZone.current
        iso.formatOptions = [.withInternetDateTime]
        let payload = ClipSubmitRequest(
            url: clipURL,
            sourceApp: sourceApp,
            note: note,
            clippedAt: iso.string(from: Date()),
            sync: false
        )
        return try await request(path: "/api/clip", method: "POST", token: token, body: payload)
    }

    func submitHighlight(note: String, token: String = "") async throws -> HighlightSubmitResponse {
        let iso = ISO8601DateFormatter()
        iso.timeZone = TimeZone.current
        iso.formatOptions = [.withInternetDateTime]
        let payload = HighlightSubmitRequest(
            timestamp: iso.string(from: Date()),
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
        return try await request(
            path: "/api/hardware/events?limit=\(clamped)",
            method: "GET",
            token: token,
            body: Optional<String>.none
        )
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

        let iso = ISO8601DateFormatter()
        iso.timeZone = TimeZone.current
        iso.formatOptions = [.withInternetDateTime]
        let recordedAt = iso.string(from: Date())

        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? Int64(fileData.count)
        let hardwareFileId = "\(vendor)_\(UUID().uuidString.prefix(12))_\(fileSize)"
        let resolvedDeviceName = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? deviceName!
            : (Host.current().localizedName ?? "Mac")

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
            ("is_highlight", "false"),
            ("highlight_note", "")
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
                ("device_type", vendor),
                ("device_id", deviceId),
                ("device_name", resolvedDeviceName),
                ("codec", ext.isEmpty ? "m4a" : ext),
                ("recorded_at", recordedAt),
                ("is_highlight", "false")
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
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        let safeFilename = filename.replacingOccurrences(of: "\"", with: "_")
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(safeFilename)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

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

    // MARK: - Helpers

    private func request<Body: Encodable, Response: Decodable>(
        path: String,
        method: String,
        token: String,
        body: Body?,
        timeout: TimeInterval = 15
    ) async throws -> Response {
        let url = baseURL.appendingPathComponent(path)
        var data: Data?
        if let body {
            data = try JSONEncoder().encode(body)
        }
        return try await perform(url: url, method: method, token: token, bodyData: data, timeout: timeout)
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
