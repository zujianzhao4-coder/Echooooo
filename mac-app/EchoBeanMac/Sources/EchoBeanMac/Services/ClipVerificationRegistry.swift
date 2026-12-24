import Foundation

/// 等待用户在确认窗口完成验证的请求记录，超时窗口与后端 needs_human 保持一致。
struct PendingVerifyRequest: Equatable {
    let request: WebViewExtractRequest
    let createdAt: Date

    func isExpired(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(createdAt) > request.effectiveNeedsHumanTimeout
    }

    var isExpired: Bool { isExpired(at: Date()) }
}

/// Tracks pending confirmations by task id while controllers are keyed by request id.
struct ClipVerificationRegistry: Equatable {
    private(set) var pendingByTask: [String: PendingVerifyRequest] = [:]
    private(set) var activeRequestIdByTask: [String: String] = [:]

    func activeRequestId(for taskId: String) -> String? {
        activeRequestIdByTask[taskId]
    }

    func pending(for taskId: String) -> PendingVerifyRequest? {
        pendingByTask[taskId]
    }

    func hasOpenableVerification(for taskId: String, now: Date = Date()) -> Bool {
        guard let pending = pendingByTask[taskId] else { return false }
        return !pending.isExpired(at: now)
    }

    /// Registers a new confirmation request. Returns the previous request id for the same task
    /// when it differs and its window/controller must be closed immediately.
    @discardableResult
    mutating func begin(for request: WebViewExtractRequest, now: Date = Date()) -> String? {
        let previous = activeRequestIdByTask[request.taskId]
        pendingByTask[request.taskId] = PendingVerifyRequest(request: request, createdAt: now)
        activeRequestIdByTask[request.taskId] = request.requestId
        return previous == request.requestId ? nil : previous
    }

    /// Clears all state for a task (task.done / task.error / retry / delete / new request).
    @discardableResult
    mutating func clearTask(_ taskId: String) -> String? {
        let previous = activeRequestIdByTask.removeValue(forKey: taskId)
            ?? pendingByTask[taskId]?.request.requestId
        pendingByTask.removeValue(forKey: taskId)
        return previous
    }

    /// Clears state only when the request id still matches the active/pending one.
    @discardableResult
    mutating func clear(taskId: String, requestId: String) -> String? {
        let active = activeRequestIdByTask[taskId]
        let pendingId = pendingByTask[taskId]?.request.requestId
        guard active == requestId || (active == nil && pendingId == requestId) else {
            return nil
        }
        return clearTask(taskId)
    }

    @discardableResult
    mutating func clearAll() -> [String] {
        let ids = Set(activeRequestIdByTask.values).union(pendingByTask.values.map(\.request.requestId))
        activeRequestIdByTask.removeAll()
        pendingByTask.removeAll()
        return Array(ids)
    }
}

/// Decides whether a WebView ack failure should stop processing; a 404 means the backend
/// already ended or timed out the request (for example a stale SSE replay).
enum WebViewAckPolicy {
    static func shouldContinue(after error: Error?) -> Bool {
        guard let error else { return true }
        if case APIError.httpError(let statusCode, _) = error, statusCode == 404 {
            return false
        }
        return true
    }
}
