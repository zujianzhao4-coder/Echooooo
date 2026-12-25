import CryptoKit
import Foundation

/// Secure redirect-checking delegate preventing HTTPS downgrade or SSRF redirect to private/loopback IPs.
private final class SecureRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let allowLocalhost: Bool
    private let maxRedirects: Int
    private let lock = NSLock()
    private var redirectCount = 0
    private var _blockedError: Error?

    var blockedError: Error? {
        lock.withLock { _blockedError }
    }

    init(allowLocalhost: Bool, maxRedirects: Int = 10) {
        self.allowLocalhost = allowLocalhost
        self.maxRedirects = maxRedirects
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let exceeded = lock.withLock { () -> Bool in
            self.redirectCount += 1
            return self.redirectCount > self.maxRedirects
        }
        if exceeded {
            lock.withLock {
                self._blockedError = UpdateError.networkUnavailable("更新源重定向次数过多，已中止请求")
            }
            task.cancel()
            completionHandler(nil)
            return
        }

        guard let targetURL = request.url else {
            lock.withLock {
                self._blockedError = UpdateError.insecureOrBlockedURL("empty-redirect")
            }
            task.cancel()
            completionHandler(nil)
            return
        }
        do {
            try UpdateSecurityVerifier.validateURL(targetURL, allowLocalhost: allowLocalhost)
            completionHandler(request)
        } catch {
            lock.withLock {
                self._blockedError = error
            }
            task.cancel()
            completionHandler(nil)
        }
    }
}

/// Maps low-level URLSession / POSIX errors into crisp human Chinese copy (never leaking raw NSError/CFError text).
private func friendlyNetworkErrorMessage(for error: Error, fallback: String) -> String {
    if let updateErr = error as? UpdateError {
        return updateErr.localizedDescription
    }
    let nsErr = error as NSError
    if nsErr.domain == NSURLErrorDomain {
        switch nsErr.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
            return "当前网络未连接或连接已断开，请检查网络后重试。"
        case NSURLErrorTimedOut:
            return "连接更新服务器超时，请检查网络或代理设置后重试。"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return "无法解析更新服务器域名，请检查 DNS 或网络代理设置。"
        case NSURLErrorCannotConnectToHost:
            return "无法连接到更新服务器，请稍后重试或切换镜像源。"
        case NSURLErrorSecureConnectionFailed,
             NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid:
            return "更新服务器 HTTPS 证书校验失败，已自动拦截以保障安全。"
        default:
            return fallback
        }
    }
    return fallback
}

/// Download delegate tracking byte-level progress (throttled), smoothed throughput, ETA, stall detection, and redirect validation.
private final class MirrorDownloadSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let allowLocalhost: Bool
    private let activeHost: String?
    private let didFailover: Bool
    private let expectedTotalBytes: Int64
    private let stallTimeoutSeconds: TimeInterval
    private let progressThrottleSeconds: TimeInterval
    private let stagingDirectoryURL: URL
    private let onProgress: @Sendable (UpdateProgress) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var stallTimer: DispatchSourceTimer?
    private var lastByteAt: Date = Date()
    private var lastSampleAt: Date = Date()
    private var lastProgressEmitAt: Date?
    private var lastSampleBytes: Int64 = 0
    private var smoothedSpeed: Double = 0
    private var redirectCount = 0
    private let maxRedirects = 10
    private var didFinish = false
    private var downloadedPartURL: URL?

    init(
        allowLocalhost: Bool,
        activeHost: String?,
        didFailover: Bool,
        expectedTotalBytes: Int64,
        stallTimeoutSeconds: TimeInterval,
        progressThrottleSeconds: TimeInterval,
        stagingDirectoryURL: URL,
        onProgress: @escaping @Sendable (UpdateProgress) -> Void
    ) {
        self.allowLocalhost = allowLocalhost
        self.activeHost = activeHost
        self.didFailover = didFailover
        self.expectedTotalBytes = expectedTotalBytes
        self.stallTimeoutSeconds = stallTimeoutSeconds
        self.progressThrottleSeconds = progressThrottleSeconds
        self.stagingDirectoryURL = stagingDirectoryURL
        self.onProgress = onProgress
        super.init()
    }

    func start(url: URL, connectTimeout: TimeInterval) async throws -> URL {
        try UpdateSecurityVerifier.validateURL(url, allowLocalhost: allowLocalhost)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = connectTimeout
        config.timeoutIntervalForResource = 60 * 30
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData

        let createdSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        lock.withLock {
            self.session = createdSession
            self.lastByteAt = Date()
            self.lastSampleAt = Date()
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: connectTimeout)
                req.setValue("Echooooo-macOS-Updater/1.0", forHTTPHeaderField: "User-Agent")

                let task = createdSession.downloadTask(with: req)
                let alreadyFinished: Bool = lock.withLock {
                    if self.didFinish {
                        return true
                    }
                    self.continuation = cont
                    self.downloadTask = task
                    return false
                }
                if alreadyFinished {
                    createdSession.invalidateAndCancel()
                    cont.resume(throwing: UpdateError.cancelled)
                    return
                }
                startStallWatchdog()
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        let taskToCancel = lock.withLock { () -> URLSessionDownloadTask? in
            let t = self.downloadTask
            self.downloadTask = nil
            return t
        }
        taskToCancel?.cancel()
        finish(with: .failure(UpdateError.cancelled))
    }

    private func startStallWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let elapsed = self.lock.withLock { Date().timeIntervalSince(self.lastByteAt) }
            if elapsed >= self.stallTimeoutSeconds {
                let task = self.lock.withLock { self.downloadTask }
                task?.cancel()
                self.finish(with: .failure(UpdateError.networkUnavailable("下载连接超时或停滞，正在切换备用镜像...")))
            }
        }
        lock.withLock {
            self.stallTimer = timer
        }
        timer.resume()
    }

    private func finish(with result: Result<URL, Error>) {
        let (cont, sess, timer, stalePart) = lock.withLock { () -> (CheckedContinuation<URL, Error>?, URLSession?, DispatchSourceTimer?, URL?) in
            guard !self.didFinish else { return (nil, nil, nil, nil) }
            self.didFinish = true
            let c = self.continuation
            let s = self.session
            let t = self.stallTimer
            var partToClean: URL? = nil
            if case .failure = result {
                partToClean = self.downloadedPartURL
                self.downloadedPartURL = nil
            }
            self.continuation = nil
            self.session = nil
            self.stallTimer = nil
            self.downloadTask = nil
            return (c, s, t, partToClean)
        }
        timer?.cancel()
        sess?.invalidateAndCancel()
        if let stalePart {
            try? FileManager.default.removeItem(at: stalePart)
        }
        if let cont {
            switch result {
            case .success(let url):
                cont.resume(returning: url)
            case .failure(let error):
                cont.resume(throwing: error)
            }
        }
    }

    // MARK: URLSessionTaskDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let exceeded = lock.withLock { () -> Bool in
            self.redirectCount += 1
            return self.redirectCount > self.maxRedirects
        }
        if exceeded {
            task.cancel()
            completionHandler(nil)
            finish(with: .failure(UpdateError.networkUnavailable("下载源重定向次数过多，已中止请求")))
            return
        }

        guard let targetURL = request.url else {
            task.cancel()
            completionHandler(nil)
            finish(with: .failure(UpdateError.insecureOrBlockedURL("empty-redirect")))
            return
        }
        do {
            try UpdateSecurityVerifier.validateURL(targetURL, allowLocalhost: allowLocalhost)
            completionHandler(request)
        } catch {
            task.cancel()
            completionHandler(nil)
            finish(with: .failure(error))
        }
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date()
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedTotalBytes
        let (shouldEmit, speed, eta) = lock.withLock { () -> (Bool, Double, Double?) in
            self.lastByteAt = now
            let dt = now.timeIntervalSince(self.lastSampleAt)
            if dt >= 0.25 {
                let deltaBytes = Double(max(0, totalBytesWritten - self.lastSampleBytes))
                let instSpeed = deltaBytes / dt
                if self.smoothedSpeed <= 0 {
                    self.smoothedSpeed = instSpeed
                } else {
                    self.smoothedSpeed = 0.35 * instSpeed + 0.65 * self.smoothedSpeed
                }
                self.lastSampleAt = now
                self.lastSampleBytes = totalBytesWritten
            }
            let remaining = total > totalBytesWritten ? Double(total - totalBytesWritten) : 0
            let etaSec: Double? = (self.smoothedSpeed > 1_024 && remaining > 0) ? (remaining / self.smoothedSpeed) : nil

            let isComplete = (total > 0 && totalBytesWritten >= total)
            let emit: Bool
            if self.progressThrottleSeconds <= 0 {
                emit = true
            } else if let lastEmit = self.lastProgressEmitAt {
                emit = isComplete || now.timeIntervalSince(lastEmit) >= self.progressThrottleSeconds
            } else {
                emit = true
            }
            if emit {
                self.lastProgressEmitAt = now
            }
            return (emit, self.smoothedSpeed, etaSec)
        }

        guard shouldEmit else { return }

        let progress = UpdateProgress(
            bytesDownloaded: totalBytesWritten,
            totalBytes: total,
            bytesPerSecond: speed,
            estimatedSecondsRemaining: eta,
            activeMirrorHost: activeHost,
            didFailoverMirror: didFailover
        )
        onProgress(progress)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse {
            if let finalURL = http.url {
                do {
                    try UpdateSecurityVerifier.validateURL(finalURL, allowLocalhost: allowLocalhost)
                } catch {
                    finish(with: .failure(error))
                    return
                }
            }
            if !(200...299).contains(http.statusCode) {
                finish(with: .failure(UpdateError.networkUnavailable("镜像返回状态异常（HTTP \(http.statusCode)）")))
                return
            }
        }

        // Move directly into our private 0700 staging directory (never world-readable shared temp dir)
        let fm = FileManager.default
        let partURL = stagingDirectoryURL
            .appendingPathComponent(".dl-\(UUID().uuidString).part", isDirectory: false)
        do {
            try fm.createDirectory(
                at: stagingDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.moveItem(at: location, to: partURL)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: partURL.path)
            let alreadyFinished = lock.withLock { () -> Bool in
                if self.didFinish { return true }
                self.downloadedPartURL = partURL
                return false
            }
            if alreadyFinished {
                try? fm.removeItem(at: partURL)
                return
            }
            finish(with: .success(partURL))
        } catch {
            try? fm.removeItem(at: partURL)
            finish(with: .failure(UpdateError.networkUnavailable("保存下载文件失败，请检查磁盘空间后重试。")))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
            finish(with: .failure(UpdateError.cancelled))
        } else if nsErr.domain == NSURLErrorDomain && (
            nsErr.code == NSURLErrorUnsupportedURL
            || nsErr.code == NSURLErrorNoPermissionsToReadFile
            || nsErr.code == NSURLErrorBadURL
            || nsErr.code == NSURLErrorAppTransportSecurityRequiresSecureConnection
        ) {
            finish(with: .failure(UpdateError.insecureOrBlockedURL(task.currentRequest?.url?.absoluteString ?? "blocked-redirect")))
        } else {
            let msg = friendlyNetworkErrorMessage(for: error, fallback: "安装包下载中断，请检查网络后重试。")
            finish(with: .failure(UpdateError.networkUnavailable(msg)))
        }
    }
}

public struct FetchedSignedManifest: Equatable, Sendable {
    public let manifest: UpdateManifest
    public let sourceFeedURL: URL
    public let didFailover: Bool
}

public final class UpdateNetworkClient: @unchecked Sendable {
    public let allowLocalhost: Bool
    public let connectTimeout: TimeInterval
    public let checkTimeout: TimeInterval
    public let stallTimeout: TimeInterval
    public let progressThrottleSeconds: TimeInterval

    private static let maxManifestBytes = 2 * 1024 * 1024 // 2 MiB safety cap
    private static let maxSignatureBytes = 16 * 1024      // 16 KiB safety cap

    private let lock = NSLock()
    private var activeDownload: MirrorDownloadSession?

    public init(
        allowLocalhost: Bool = ProcessInfo.processInfo.environment["ECHO_UPDATE_ALLOW_LOCALHOST_TEST"] == "1",
        connectTimeout: TimeInterval = 8.0,
        checkTimeout: TimeInterval = 15.0,
        stallTimeout: TimeInterval = 15.0,
        progressThrottleSeconds: TimeInterval = 0.1
    ) {
        self.allowLocalhost = allowLocalhost
        self.connectTimeout = connectTimeout
        self.checkTimeout = checkTimeout
        self.stallTimeout = stallTimeout
        self.progressThrottleSeconds = progressThrottleSeconds
    }

    public func fetchVerifiedManifest(
        feedURLs: [URL],
        publicKey: Curve25519.Signing.PublicKey
    ) async throws -> FetchedSignedManifest {
        guard !feedURLs.isEmpty else {
            throw UpdateError.noFeedURLsConfigured
        }

        var lastError: Error = UpdateError.networkUnavailable("所有更新镜像均不可达")
        var sawNotPublished = false
        var sawOtherError = false

        for (index, feedURL) in feedURLs.enumerated() {
            if Task.isCancelled {
                throw UpdateError.cancelled
            }
            do {
                try UpdateSecurityVerifier.validateURL(feedURL, allowLocalhost: allowLocalhost)
                let (manifestData, httpResp) = try await fetchBytes(
                    from: feedURL,
                    maxBytes: Self.maxManifestBytes,
                    treatNotFoundAsUnpublished: true
                )
                let headerSig = httpResp.value(forHTTPHeaderField: "X-Echo-Signature")

                let signatureBase64: String
                if let siblingSigURL = makeSiblingSignatureURL(for: feedURL),
                   let (sigData, _) = try? await fetchBytes(from: siblingSigURL, maxBytes: Self.maxSignatureBytes),
                   let sigStr = String(data: sigData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !sigStr.isEmpty {
                    signatureBase64 = sigStr
                } else if let headerSig, !headerSig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    signatureBase64 = headerSig.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    throw UpdateError.signatureMissing
                }

                let manifest = try UpdateSecurityVerifier.decodeAndValidateManifest(
                    manifestData: manifestData,
                    signatureBase64: signatureBase64,
                    publicKey: publicKey
                )
                return FetchedSignedManifest(
                    manifest: manifest,
                    sourceFeedURL: feedURL,
                    didFailover: index > 0
                )
            } catch let updateErr as UpdateError {
                if updateErr == .cancelled {
                    throw updateErr
                }
                if case .feedNotPublished = updateErr {
                    sawNotPublished = true
                    if !sawOtherError {
                        lastError = updateErr
                    }
                } else {
                    sawOtherError = true
                    lastError = updateErr
                }
                // Continue failover to next mirror
            } catch {
                sawOtherError = true
                let msg = friendlyNetworkErrorMessage(for: error, fallback: "无法连接更新源，请检查网络后重试。")
                lastError = UpdateError.networkUnavailable(msg)
            }
        }

        if sawNotPublished && !sawOtherError {
            throw lastError
        }
        throw lastError
    }

    public func downloadArchive(
        manifest: UpdateManifest,
        destinationURL: URL,
        onProgress: @escaping @Sendable (UpdateProgress) -> Void
    ) async throws -> URL {
        let candidateURLs = manifest.asset.urls.compactMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard !candidateURLs.isEmpty else {
            throw UpdateError.invalidManifestSchema("缺少安装包下载地址")
        }

        let fm = FileManager.default
        let destDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destDir.path)

        var lastError: Error = UpdateError.networkUnavailable("无法从任何镜像下载安装包")

        for (index, assetURL) in candidateURLs.enumerated() {
            if Task.isCancelled {
                throw UpdateError.cancelled
            }
            do {
                try UpdateSecurityVerifier.validateURL(assetURL, allowLocalhost: allowLocalhost)
                let downloader = MirrorDownloadSession(
                    allowLocalhost: allowLocalhost,
                    activeHost: assetURL.host,
                    didFailover: index > 0,
                    expectedTotalBytes: manifest.asset.sizeBytes,
                    stallTimeoutSeconds: stallTimeout,
                    progressThrottleSeconds: progressThrottleSeconds,
                    stagingDirectoryURL: destDir,
                    onProgress: onProgress
                )
                lock.withLock {
                    self.activeDownload = downloader
                }
                defer {
                    lock.withLock {
                        if self.activeDownload === downloader {
                            self.activeDownload = nil
                        }
                    }
                }

                let partFile = try await downloader.start(url: assetURL, connectTimeout: connectTimeout)
                do {
                    if fm.fileExists(atPath: destinationURL.path) {
                        try fm.removeItem(at: destinationURL)
                    }
                    try fm.moveItem(at: partFile, to: destinationURL)
                } catch {
                    try? fm.removeItem(at: partFile)
                    throw UpdateError.networkUnavailable("保存更新包失败，请检查磁盘权限与剩余空间。")
                }
                return destinationURL
            } catch let updateErr as UpdateError {
                if updateErr == .cancelled {
                    throw updateErr
                }
                lastError = updateErr
            } catch {
                let msg = friendlyNetworkErrorMessage(for: error, fallback: "镜像下载失败，请稍后重试。")
                lastError = UpdateError.networkUnavailable(msg)
            }
        }

        throw lastError
    }

    public func cancelActiveDownload() {
        let current = lock.withLock { self.activeDownload }
        current?.cancel()
    }

    private func fetchBytes(
        from url: URL,
        maxBytes: Int,
        treatNotFoundAsUnpublished: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        try UpdateSecurityVerifier.validateURL(url, allowLocalhost: allowLocalhost)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = connectTimeout
        config.timeoutIntervalForResource = checkTimeout
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData

        let delegate = SecureRedirectDelegate(allowLocalhost: allowLocalhost)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: connectTimeout)
        req.httpMethod = "GET"
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("Echooooo-macOS-Updater/1.0", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            // Preserve exact SSRF / HTTP-downgrade rejection error raised inside redirect delegate
            if let blocked = delegate.blockedError {
                throw blocked
            }
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && (
                nsErr.code == NSURLErrorUnsupportedURL
                || nsErr.code == NSURLErrorNoPermissionsToReadFile
                || nsErr.code == NSURLErrorBadURL
                || nsErr.code == NSURLErrorAppTransportSecurityRequiresSecureConnection
            ) {
                throw UpdateError.insecureOrBlockedURL(url.absoluteString)
            }
            if Task.isCancelled {
                throw UpdateError.cancelled
            }
            throw error
        }

        if let blocked = delegate.blockedError {
            throw blocked
        }
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.networkUnavailable("更新服务器返回无效响应")
        }
        if let finalURL = http.url {
            try UpdateSecurityVerifier.validateURL(finalURL, allowLocalhost: allowLocalhost)
        }
        guard (200...299).contains(http.statusCode) else {
            if treatNotFoundAsUnpublished && http.statusCode == 404 {
                throw UpdateError.feedNotPublished(statusCode: 404)
            }
            throw UpdateError.networkUnavailable("更新服务器返回状态异常（HTTP \(http.statusCode)）")
        }
        guard data.count <= maxBytes else {
            throw UpdateError.invalidManifestSchema("更新清单体积超出安全上限")
        }
        return (data, http)
    }

    private func makeSiblingSignatureURL(for feedURL: URL) -> URL? {
        guard var components = URLComponents(url: feedURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.path = components.path + ".sig"
        return components.url
    }
}
