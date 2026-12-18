import Foundation

/// Lightweight Server-Sent Events (`GET /api/events`) client powered by `URLSession.bytes`.
/// Automatically reconnects with exponential backoff and forwards live task stage / completion events.
@MainActor
final class SSEEventClient: ObservableObject {
    @Published private(set) var isConnected: Bool = false

    var onEvent: ((SSEEventMessage) -> Void)?

    private var streamTask: Task<Void, Never>?
    private var currentBaseURL: URL?
    private var currentToken: String = ""
    private var lastEventId: String?
    private var isActive: Bool = false

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    deinit {
        streamTask?.cancel()
        session.invalidateAndCancel()
    }

    func start(baseURL: URL, token: String) {
        if isActive, currentBaseURL == baseURL, currentToken == token, streamTask != nil {
            return
        }
        if currentBaseURL != baseURL {
            lastEventId = nil
        }
        currentBaseURL = baseURL
        currentToken = token
        isActive = true
        restartStream()
    }

    func updateEndpoint(baseURL: URL, token: String) {
        guard currentBaseURL != baseURL || currentToken != token else { return }
        if currentBaseURL != baseURL {
            lastEventId = nil
        }
        currentBaseURL = baseURL
        currentToken = token
        if isActive {
            restartStream()
        }
    }

    func resetCursor(reconnect: Bool = false) {
        lastEventId = nil
        if reconnect, isActive {
            restartStream()
        }
    }

    func stop() {
        isActive = false
        lastEventId = nil
        streamTask?.cancel()
        streamTask = nil
        isConnected = false
    }

    private func restartStream() {
        streamTask?.cancel()
        streamTask = nil
        isConnected = false

        guard let baseURL = currentBaseURL else { return }
        let token = currentToken

        streamTask = Task { [weak self] in
            var backoffSec: Double = 1.0
            let decoder = JSONDecoder()

            while !Task.isCancelled {
                guard let self, self.isActive else { break }

                var components = URLComponents(
                    url: baseURL.appendingPathComponent("api").appendingPathComponent("events"),
                    resolvingAgainstBaseURL: false
                )
                let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanToken.isEmpty {
                    components?.queryItems = [URLQueryItem(name: "token", value: cleanToken)]
                }
                guard let url = components?.url else { break }

                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                if !cleanToken.isEmpty {
                    req.setValue(cleanToken, forHTTPHeaderField: "X-EchoBean-Token")
                }
                if let lastId = self.lastEventId, !lastId.isEmpty {
                    req.setValue(lastId, forHTTPHeaderField: "Last-Event-ID")
                }

                do {
                    let (bytes, response) = try await self.session.bytes(for: req)
                    guard !Task.isCancelled else { return }
                    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                        guard !Task.isCancelled else { return }
                        self.isConnected = false
                        try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                        backoffSec = min(15.0, backoffSec * 1.8)
                        continue
                    }

                    self.isConnected = true
                    backoffSec = 1.0

                    var currentEventName = "message"
                    var currentEventId: String?
                    var dataLines: [String] = []
                    var lineBuffer: [UInt8] = []
                    lineBuffer.reserveCapacity(1024)
                    let maxFrameBytes = 256 * 1024

                    let dispatchFrame: () -> Void = {
                        defer {
                            dataLines.removeAll(keepingCapacity: true)
                            currentEventName = "message"
                            currentEventId = nil
                        }
                        if let eid = currentEventId, !eid.isEmpty {
                            self.lastEventId = eid
                        }
                        guard !dataLines.isEmpty else { return }
                        let joined = dataLines.joined(separator: "\n")
                        let evName = currentEventName
                        if evName != "ping",
                           let rawData = joined.data(using: .utf8),
                           let payload = try? decoder.decode(SSETaskPayload.self, from: rawData) {
                            self.onEvent?(SSEEventMessage(eventName: evName, payload: payload))
                        }
                    }

                    // Parse raw UTF-8 bytes line-by-line instead of `bytes.lines`:
                    // Foundation's `AsyncLineSequence` skips empty lines (`\n\n`), which breaks SSE framing.
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if byte == 0x0A { // '\n'
                            if lineBuffer.last == 0x0D { // strip trailing '\r'
                                lineBuffer.removeLast()
                            }
                            if lineBuffer.isEmpty {
                                dispatchFrame()
                                continue
                            }
                            let line = String(decoding: lineBuffer, as: UTF8.self)
                            lineBuffer.removeAll(keepingCapacity: true)

                            if line.hasPrefix(":") {
                                continue
                            }
                            if line.hasPrefix("event:") {
                                currentEventName = String(line.dropFirst(6))
                                    .trimmingCharacters(in: .whitespaces)
                            } else if line.hasPrefix("id:") {
                                currentEventId = String(line.dropFirst(3))
                                    .trimmingCharacters(in: .whitespaces)
                            } else if line.hasPrefix("data:") {
                                var value = String(line.dropFirst(5))
                                if value.hasPrefix(" ") {
                                    value.removeFirst()
                                }
                                dataLines.append(value)
                                if dataLines.count > 256 {
                                    dataLines.removeFirst(dataLines.count - 256)
                                }
                            }
                        } else {
                            if lineBuffer.count < maxFrameBytes {
                                lineBuffer.append(byte)
                            }
                        }
                    }
                    if !dataLines.isEmpty && !Task.isCancelled {
                        dispatchFrame()
                    }
                } catch {
                    if Task.isCancelled { return }
                }

                guard !Task.isCancelled, self.isActive else { return }
                self.isConnected = false
                try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                backoffSec = min(15.0, backoffSec * 1.8)
            }
        }
    }
}
