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

final class EchoBeanAPIClient: Sendable {
    private let session: URLSession
    let baseURL: URL

    init(port: Int = 8765) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 240
        self.session = URLSession(configuration: config)
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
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
            throw APIError.httpError(statusCode: http.statusCode, message: text)
        }

        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw APIError.decodingError(error)
        }
    }
}
