import Foundation

/// Lightweight Server-Sent Events (`GET /api/events`) client powered by `URLSession.bytes`.
/// Automatically reconnects with exponential backoff and forwards live task stage / completion events.
@MainActor
final class SSEEventClient: ObservableObject {
    @Published private(set) var isConnected: Bool = false

    var onEvent: ((SSEEventMessage) -> Void)?
    var onFatalHTTPStatus: ((Int) -> Void)?

    private var streamTask: Task<Void, Never>?
    private var currentBaseURL: URL?
    private var currentToken: String = ""
    private var lastEventId: String?
    private var isActive: Bool = false
    private var streamGeneration: UInt64 = 0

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
        streamGeneration &+= 1
        lastEventId = nil
        streamTask?.cancel()
        streamTask = nil
        isConnected = false
    }

    private func isCurrentGenerationActive(_ generation: UInt64) -> Bool {
        isActive && streamGeneration == generation
    }

    private func setConnectedIfCurrent(_ connected: Bool, generation: UInt64) {
        guard isActive && streamGeneration == generation else { return }
        if isConnected != connected {
            isConnected = connected
        }
    }

    private func handleFrameOnMainActor(eventId: String?, message: SSEEventMessage?, generation: UInt64) {
        guard isActive && streamGeneration == generation else { return }
        if let eventId, !eventId.isEmpty {
            lastEventId = eventId
        }
        if let message {
            onEvent?(message)
        }
    }

    private func handleFatalStatusOnMainActor(_ statusCode: Int, generation: UInt64) {
        guard isActive && streamGeneration == generation else { return }
        isConnected = false
        isActive = false
        streamTask = nil
        onFatalHTTPStatus?(statusCode)
    }

    private func restartStream() {
        streamTask?.cancel()
        streamTask = nil
        isConnected = false

        guard let baseURL = currentBaseURL else { return }
        streamGeneration &+= 1
        let generation = streamGeneration
        let token = currentToken
        let initialLastId = lastEventId
        let urlSession = session

        streamTask = Task.detached(priority: .utility) { [weak self] in
            var backoffSec: Double = 1.0
            var cursorId: String? = initialLastId
            let decoder = JSONDecoder()

            while !Task.isCancelled {
                guard let client = self else { break }
                let stillActive = await MainActor.run {
                    client.isCurrentGenerationActive(generation)
                }
                guard stillActive else { break }

                let url = baseURL.appendingPathComponent("api").appendingPathComponent("events")
                let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)

                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                if !cleanToken.isEmpty {
                    req.setValue(cleanToken, forHTTPHeaderField: "X-EchoBean-Token")
                }
                if let lastId = cursorId, !lastId.isEmpty {
                    req.setValue(lastId, forHTTPHeaderField: "Last-Event-ID")
                }

                do {
                    let (bytes, response) = try await urlSession.bytes(for: req)
                    guard !Task.isCancelled else { return }
                    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                        guard !Task.isCancelled else { return }
                        if let statusCode = (response as? HTTPURLResponse)?.statusCode,
                           statusCode == 401 || statusCode == 403 || statusCode == 404 {
                            await MainActor.run {
                                client.handleFatalStatusOnMainActor(statusCode, generation: generation)
                            }
                            return
                        }
                        await MainActor.run {
                            client.setConnectedIfCurrent(false, generation: generation)
                        }
                        try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                        backoffSec = min(15.0, backoffSec * 1.8)
                        continue
                    }

                    await MainActor.run {
                        client.setConnectedIfCurrent(true, generation: generation)
                    }
                    backoffSec = 1.0

                    var currentEventName = "message"
                    var currentEventId: String?
                    var dataLines: [String] = []
                    var lineBuffer: [UInt8] = []
                    lineBuffer.reserveCapacity(1024)
                    let maxFrameBytes = 256 * 1024

                    let dispatchFrame: () async -> Void = {
                        defer {
                            dataLines.removeAll(keepingCapacity: true)
                            currentEventName = "message"
                            currentEventId = nil
                        }
                        guard !Task.isCancelled else { return }
                        let eid = currentEventId
                        if let eid, !eid.isEmpty {
                            cursorId = eid
                        }
                        guard !dataLines.isEmpty else {
                            if let eid, !eid.isEmpty {
                                await MainActor.run {
                                    client.handleFrameOnMainActor(eventId: eid, message: nil, generation: generation)
                                }
                            }
                            return
                        }
                        let joined = dataLines.joined(separator: "\n")
                        let evName = currentEventName
                        let parsedMessage: SSEEventMessage?
                        if evName != "ping",
                           let rawData = joined.data(using: .utf8),
                           let payload = try? decoder.decode(SSETaskPayload.self, from: rawData) {
                            parsedMessage = SSEEventMessage(eventName: evName, payload: payload)
                        } else {
                            parsedMessage = nil
                        }
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            client.handleFrameOnMainActor(eventId: eid, message: parsedMessage, generation: generation)
                        }
                    }

                    // Parse raw UTF-8 bytes off MainActor line-by-line instead of `bytes.lines`:
                    // Foundation's `AsyncLineSequence` skips empty lines (`\n\n`), which breaks SSE framing.
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if byte == 0x0A { // '\n'
                            if lineBuffer.last == 0x0D { // strip trailing '\r'
                                lineBuffer.removeLast()
                            }
                            if lineBuffer.isEmpty {
                                await dispatchFrame()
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
                        await dispatchFrame()
                    }
                } catch {
                    if Task.isCancelled { return }
                }

                guard !Task.isCancelled else { return }
                let activeAfter = await MainActor.run {
                    client.isCurrentGenerationActive(generation)
                }
                guard activeAfter else { return }
                await MainActor.run {
                    client.setConnectedIfCurrent(false, generation: generation)
                }
                try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                backoffSec = min(15.0, backoffSec * 1.8)
            }
        }
    }
}
