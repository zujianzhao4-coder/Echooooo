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
            return "服务返回 HTTP \(code): \(msg)"
        case .decodingError(let err):
            return "响应数据解析失败: \(err.localizedDescription)"
        case .networkError(let err):
            return "网络请求失败: \(err.localizedDescription)"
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
