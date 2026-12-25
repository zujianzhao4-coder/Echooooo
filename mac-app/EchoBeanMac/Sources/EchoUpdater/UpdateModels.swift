import Foundation

public enum UpdateChannel: String, Codable, CaseIterable, Identifiable, Sendable {
    case stable
    case beta

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .stable: return "稳定版"
        case .beta: return "抢先体验 Beta"
        }
    }

    public var subtitle: String {
        switch self {
        case .stable: return "经过完整验证的正式版本（推荐）"
        case .beta: return "提前体验最新功能，仍接受正式版推送"
        }
    }

    public func accepts(remoteChannel: UpdateChannel) -> Bool {
        switch self {
        case .stable:
            return remoteChannel == .stable
        case .beta:
            return true
        }
    }
}

public struct SemanticVersion: Comparable, Equatable, Hashable, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init?(string: String) {
        let cleaned = string
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^[vV]"#, with: "", options: .regularExpression)
        guard !cleaned.isEmpty else { return nil }

        let parts = cleaned.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreTokens = parts[0].split(separator: ".")
        guard coreTokens.count >= 2 && coreTokens.count <= 3 else { return nil }
        guard let maj = Int(coreTokens[0]), maj >= 0,
              let min = Int(coreTokens[1]), min >= 0 else {
            return nil
        }
        let pat: Int
        if coreTokens.count == 3 {
            guard let parsed = Int(coreTokens[2]), parsed >= 0 else { return nil }
            pat = parsed
        } else {
            pat = 0
        }

        self.major = maj
        self.minor = min
        self.patch = pat
        if parts.count == 2 {
            let pre = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            self.prerelease = pre.isEmpty ? nil : pre
        } else {
            self.prerelease = nil
        }
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (_?, nil):
            // Prerelease is lower precedence than final release (e.g., 1.7.0-beta.1 < 1.7.0)
            return true
        case (nil, _?):
            return false
        case let (l?, r?):
            return l.localizedStandardCompare(r) == .orderedAscending
        }
    }

    public static func isNewer(
        remoteVersion: String,
        remoteBuild: Int,
        thanCurrentVersion currentVersion: String,
        currentBuild: Int
    ) -> Bool {
        guard let remote = SemanticVersion(string: remoteVersion),
              let current = SemanticVersion(string: currentVersion) else {
            return false
        }
        if remote > current { return true }
        if remote < current { return false }
        return remoteBuild > currentBuild
    }
}

public struct UpdateAsset: Codable, Equatable, Sendable {
    public let filename: String
    public let sizeBytes: Int64
    public let sha256: String
    public let ed25519Sig: String
    public let urls: [String]

    enum CodingKeys: String, CodingKey {
        case filename
        case sizeBytes = "size_bytes"
        case sha256
        case ed25519Sig = "ed25519_sig"
        case urls
    }

    public init(
        filename: String,
        sizeBytes: Int64,
        sha256: String,
        ed25519Sig: String,
        urls: [String]
    ) {
        self.filename = filename
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.ed25519Sig = ed25519Sig
        self.urls = urls
    }
}

public struct UpdateManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let version: String
    public let build: Int
    public let channel: UpdateChannel
    public let publishedAt: String
    public let minMacOS: String
    public let arch: String
    public let critical: Bool
    public let releaseTitle: String
    public let highlights: [String]
    public let notesMarkdown: String
    public let asset: UpdateAsset

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case version
        case build
        case channel
        case publishedAt = "published_at"
        case minMacOS = "min_macos"
        case arch
        case critical
        case releaseTitle = "release_title"
        case highlights
        case notesMarkdown = "notes_markdown"
        case asset
    }

    public init(
        schemaVersion: Int = 1,
        version: String,
        build: Int,
        channel: UpdateChannel = .stable,
        publishedAt: String,
        minMacOS: String = "14.0",
        arch: String = "arm64",
        critical: Bool = false,
        releaseTitle: String,
        highlights: [String],
        notesMarkdown: String = "",
        asset: UpdateAsset
    ) {
        self.schemaVersion = schemaVersion
        self.version = version
        self.build = build
        self.channel = channel
        self.publishedAt = publishedAt
        self.minMacOS = minMacOS
        self.arch = arch
        self.critical = critical
        self.releaseTitle = releaseTitle
        self.highlights = highlights
        self.notesMarkdown = notesMarkdown
        self.asset = asset
    }

    public var formattedPublishedDate: String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = iso.date(from: publishedAt) ?? ISO8601DateFormatter().date(from: publishedAt)
        guard let date else {
            return String(publishedAt.prefix(10))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return formatter.string(from: date)
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: asset.sizeBytes, countStyle: .file)
    }
}

public struct UpdateReceipt: Codable, Equatable, Sendable {
    public let fromVersion: String
    public let fromBuild: Int
    public let toVersion: String
    public let toBuild: Int
    public let releaseTitle: String
    public let highlights: [String]
    public let updatedAt: String

    public init(
        fromVersion: String,
        fromBuild: Int,
        toVersion: String,
        toBuild: Int,
        releaseTitle: String,
        highlights: [String],
        updatedAt: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.fromVersion = fromVersion
        self.fromBuild = fromBuild
        self.toVersion = toVersion
        self.toBuild = toBuild
        self.releaseTitle = releaseTitle
        self.highlights = highlights
        self.updatedAt = updatedAt
    }
}

public struct UpdateProgress: Equatable, Sendable {
    public let bytesDownloaded: Int64
    public let totalBytes: Int64
    public let fractionCompleted: Double
    public let bytesPerSecond: Double
    public let estimatedSecondsRemaining: Double?
    public let activeMirrorHost: String?
    public let didFailoverMirror: Bool

    public init(
        bytesDownloaded: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double = 0,
        estimatedSecondsRemaining: Double? = nil,
        activeMirrorHost: String? = nil,
        didFailoverMirror: Bool = false
    ) {
        self.bytesDownloaded = max(0, bytesDownloaded)
        self.totalBytes = max(0, totalBytes)
        if totalBytes > 0 {
            self.fractionCompleted = min(1.0, max(0.0, Double(bytesDownloaded) / Double(totalBytes)))
        } else {
            self.fractionCompleted = 0
        }
        self.bytesPerSecond = max(0, bytesPerSecond)
        self.estimatedSecondsRemaining = estimatedSecondsRemaining
        self.activeMirrorHost = activeMirrorHost
        self.didFailoverMirror = didFailoverMirror
    }

    public var formattedTransferred: String {
        let done = ByteCountFormatter.string(fromByteCount: bytesDownloaded, countStyle: .file)
        if totalBytes > 0 {
            let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            return "\(done) / \(total)"
        }
        return done
    }

    public var formattedSpeed: String? {
        guard bytesPerSecond >= 1_024 else { return nil }
        let mbps = bytesPerSecond / (1024 * 1024)
        if mbps >= 0.1 {
            return String(format: "%.1f MB/s", mbps)
        }
        return String(format: "%.0f KB/s", bytesPerSecond / 1024)
    }

    public var formattedETA: String? {
        guard let eta = estimatedSecondsRemaining, eta.isFinite, eta >= 1 else { return nil }
        let sec = Int(eta.rounded())
        if sec < 60 {
            return "约剩 \(sec) 秒"
        }
        let min = sec / 60
        let rem = sec % 60
        return rem > 0 ? "约剩 \(min) 分 \(rem) 秒" : "约剩 \(min) 分钟"
    }
}

public struct StagedUpdate: Equatable, Sendable {
    public let manifest: UpdateManifest
    public let stagingRootURL: URL
    public let stagedAppURL: URL
    public let archiveURL: URL
    public let verifiedTeamIdentifier: String?

    public init(
        manifest: UpdateManifest,
        stagingRootURL: URL,
        stagedAppURL: URL,
        archiveURL: URL,
        verifiedTeamIdentifier: String?
    ) {
        self.manifest = manifest
        self.stagingRootURL = stagingRootURL
        self.stagedAppURL = stagedAppURL
        self.archiveURL = archiveURL
        self.verifiedTeamIdentifier = verifiedTeamIdentifier
    }
}

public enum UpdateActivityBlocker: Equatable, Sendable {
    case recording
    case uploading(pendingCount: Int)

    public var bannerTitle: String {
        switch self {
        case .recording:
            return "正在录音中，更新已就绪待安装"
        case .uploading(let count):
            return count > 1 ? "正在同步 \(count) 段内容，更新已就绪待安装" : "正在转写或同步内容，更新已就绪待安装"
        }
    }

    public var bannerSubtitle: String {
        switch self {
        case .recording:
            return "为确保您的语音内容零丢失，Echooooo 不会在录音期间自动重启。"
        case .uploading:
            return "为确保转写与笔记写入完整无损，建议等待同步完成后再重启安装。"
        }
    }
}

public enum InstallTargetContext: Equatable, Sendable {
    case writableTarget(URL)
    case requiresAdminElevation(URL)
    case readOnlyVolume(currentBundleURL: URL, recommendedDestination: URL)
    case notAppBundle(URL)
}

public enum UpdateCheckOutcome: Equatable, Sendable {
    case upToDate(latestKnownVersion: String?)
    case updateAvailable(UpdateManifest)
    case incompatibleOS(required: String, version: String)
}

public enum UpdateError: LocalizedError, Equatable, Sendable {
    case invalidTrustAnchor
    case noFeedURLsConfigured
    case insecureOrBlockedURL(String)
    case feedNotPublished(statusCode: Int)
    case networkUnavailable(String)
    case signatureMissing
    case invalidManifestSignature
    case invalidManifestSchema(String)
    case incompatibleArchitecture(String)
    case incompatibleMacOS(required: String)
    case archiveSizeMismatch(expected: Int64, actual: Int64)
    case archiveChecksumMismatch
    case invalidArchiveSignature
    case extractionFailed(String)
    case unsafeArchiveSymlink(String)
    case invalidBundleStructure(String)
    case bundleIdentifierMismatch(expected: String, actual: String)
    case bundleVersionMismatch(expected: String, actual: String)
    case codeSignatureInvalid(String)
    case teamIdentifierMismatch(expected: String, actual: String)
    case installTargetUnavailable(String)
    case swapperLaunchFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidTrustAnchor:
            return "应用内置更新公钥配置异常，已安全中止更新。"
        case .noFeedURLsConfigured:
            return "尚未配置可用的更新源地址。"
        case .insecureOrBlockedURL:
            return "更新源地址不符合安全校验规则（仅支持受信任的 HTTPS 地址）。"
        case .feedNotPublished:
            return "云端暂未发布可用更新包，请稍后再试。"
        case .networkUnavailable(let detail):
            return detail.isEmpty ? "暂时无法连接到更新服务器，请检查网络后重试。" : detail
        case .signatureMissing:
            return "更新清单缺少数字签名，已拒绝加载。"
        case .invalidManifestSignature:
            return "更新清单数字签名校验失败，已自动拦截以保护设备安全。"
        case .invalidManifestSchema(let reason):
            return "更新清单格式不受支持：\(reason)"
        case .incompatibleArchitecture(let arch):
            return "该更新包面向 \(arch) 架构，与当前 Mac 不兼容。"
        case .incompatibleMacOS(let required):
            return "新版本需要 macOS \(required) 或更高系统版本。"
        case .archiveSizeMismatch:
            return "下载的安装包大小与签名清单不一致，请重新下载。"
        case .archiveChecksumMismatch:
            return "安装包完整性校验（SHA-256）未通过，请重试下载。"
        case .invalidArchiveSignature:
            return "安装包 Ed25519 数字签名校验失败，已自动中止安装。"
        case .extractionFailed(let detail):
            return "解压更新包失败：\(detail)"
        case .unsafeArchiveSymlink:
            return "更新包包含不安全的路径链接，已拦截安装。"
        case .invalidBundleStructure(let detail):
            return "更新包内部应用结构异常：\(detail)"
        case .bundleIdentifierMismatch:
            return "新版本应用标识符不匹配，已拒绝替换。"
        case .bundleVersionMismatch:
            return "新版本内部版本号与签名清单不一致，已拒绝安装。"
        case .codeSignatureInvalid(let detail):
            return "新版本代码签名完整性校验未通过：\(detail)"
        case .teamIdentifierMismatch:
            return "新版本开发者团队签名与当前版本不一致，已拦截替换。"
        case .installTargetUnavailable(let detail):
            return detail
        case .swapperLaunchFailed(let detail):
            return "无法启动后台更新安装器：\(detail)"
        case .cancelled:
            return "已取消更新下载。"
        }
    }
}
