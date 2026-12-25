import CryptoKit
import Foundation

/// Testable, pure-Swift OTA update engine coordinating manifest discovery, cryptographic verification,
/// multi-mirror failover download, safe extraction, and detached atomic installation.
public final class EchoUpdateEngine: @unchecked Sendable {
    public struct Configuration: Sendable {
        public let currentVersion: String
        public let currentBuild: Int
        public let bundleIdentifier: String
        public let currentBundleURL: URL
        public let publicKeyOverrideBase64: String?
        public let feedURLsOverride: [URL]?
        public let allowLocalhost: Bool
        public let verifyCodeSignature: Bool
        public let currentTeamIdentifierOverride: String?
        public let currentOSVersion: OperatingSystemVersion

        public init(
            currentVersion: String? = nil,
            currentBuild: Int? = nil,
            bundleIdentifier: String? = nil,
            currentBundleURL: URL = Bundle.main.bundleURL,
            publicKeyOverrideBase64: String? = nil,
            feedURLsOverride: [URL]? = nil,
            allowLocalhost: Bool = ProcessInfo.processInfo.environment["ECHO_UPDATE_ALLOW_LOCALHOST_TEST"] == "1",
            verifyCodeSignature: Bool = true,
            currentTeamIdentifierOverride: String? = nil,
            currentOSVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
        ) {
            let info = Bundle.main.infoDictionary ?? [:]
            let resolvedVer = currentVersion
                ?? (info["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "1.6.1"
            let resolvedBuild = currentBuild
                ?? Int((info["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                ?? 10601
            let resolvedBundleID = bundleIdentifier
                ?? Bundle.main.bundleIdentifier
                ?? UpdateTrustAnchor.expectedBundleIdentifier

            self.currentVersion = resolvedVer.isEmpty ? "1.6.1" : resolvedVer
            self.currentBuild = resolvedBuild
            self.bundleIdentifier = resolvedBundleID
            self.currentBundleURL = currentBundleURL
            self.publicKeyOverrideBase64 = publicKeyOverrideBase64
            self.feedURLsOverride = feedURLsOverride
            self.allowLocalhost = allowLocalhost
            self.verifyCodeSignature = verifyCodeSignature
            self.currentTeamIdentifierOverride = currentTeamIdentifierOverride
            self.currentOSVersion = currentOSVersion
        }
    }

    public let configuration: Configuration
    public let preferences: UpdatePreferences
    public let networkClient: UpdateNetworkClient
    public let installer: EchoUpdateInstaller

    public init(
        configuration: Configuration = Configuration(),
        preferences: UpdatePreferences = UpdatePreferences(),
        networkClient: UpdateNetworkClient? = nil,
        installer: EchoUpdateInstaller = EchoUpdateInstaller()
    ) {
        self.configuration = configuration
        self.preferences = preferences
        self.networkClient = networkClient ?? UpdateNetworkClient(allowLocalhost: configuration.allowLocalhost)
        self.installer = installer
    }

    public func resolvedFeedURLs() -> [URL] {
        if let override = configuration.feedURLsOverride, !override.isEmpty {
            return override
        }
        return preferences.resolvedFeedURLs()
    }

    public func checkForUpdates(ignoreSkipped: Bool) async throws -> UpdateCheckOutcome {
        let pubKey = try UpdateTrustAnchor.publicKey(overrideBase64: configuration.publicKeyOverrideBase64)
        let fetched: FetchedSignedManifest
        do {
            fetched = try await networkClient.fetchVerifiedManifest(
                feedURLs: resolvedFeedURLs(),
                publicKey: pubKey
            )
        } catch UpdateError.feedNotPublished {
            preferences.lastCheckedAt = Date()
            return .upToDate(latestKnownVersion: nil)
        }
        preferences.lastCheckedAt = Date()

        let manifest = fetched.manifest

        guard preferences.channel.accepts(remoteChannel: manifest.channel) else {
            return .upToDate(latestKnownVersion: configuration.currentVersion)
        }

        // Strict upgrade check (reject downgrades & same-version loops)
        let isNewer = SemanticVersion.isNewer(
            remoteVersion: manifest.version,
            remoteBuild: manifest.build,
            thanCurrentVersion: configuration.currentVersion,
            currentBuild: configuration.currentBuild
        )
        guard isNewer else {
            return .upToDate(latestKnownVersion: manifest.version)
        }

        if !ignoreSkipped && preferences.isVersionSkipped(manifest.version) {
            return .upToDate(latestKnownVersion: manifest.version)
        }

        guard UpdateSecurityVerifier.isArchitectureCompatible(arch: manifest.arch) else {
            throw UpdateError.incompatibleArchitecture(manifest.arch)
        }

        guard UpdateSecurityVerifier.isMacOSCompatible(minMacOS: manifest.minMacOS, current: configuration.currentOSVersion) else {
            return .incompatibleOS(required: manifest.minMacOS, version: manifest.version)
        }

        return .updateAvailable(manifest)
    }

    public func downloadAndStage(
        manifest: UpdateManifest,
        onProgress: @escaping @Sendable (UpdateProgress) -> Void,
        onStageChanged: (@Sendable () -> Void)? = nil
    ) async throws -> StagedUpdate {
        // Defense-in-depth: refuse downgrades or same-version staging even on direct API calls
        guard SemanticVersion.isNewer(
            remoteVersion: manifest.version,
            remoteBuild: manifest.build,
            thanCurrentVersion: configuration.currentVersion,
            currentBuild: configuration.currentBuild
        ) else {
            throw UpdateError.invalidManifestSchema("目标版本不高于当前版本，已拦截降级安装")
        }

        let pubKey = try UpdateTrustAnchor.publicKey(overrideBase64: configuration.publicKeyOverrideBase64)

        let safeVersionTag = "\(manifest.version)-\(manifest.build)-\(UUID().uuidString.prefix(8))"
        let stagingRoot = installer.updatesRootURL
            .appendingPathComponent("staging-\(safeVersionTag)", isDirectory: true)
        let safeFilename = URL(fileURLWithPath: manifest.asset.filename).lastPathComponent
        let archiveURL = stagingRoot.appendingPathComponent(safeFilename, isDirectory: false)

        do {
            _ = try await networkClient.downloadArchive(
                manifest: manifest,
                destinationURL: archiveURL,
                onProgress: onProgress
            )

            if Task.isCancelled {
                throw UpdateError.cancelled
            }
            onStageChanged?()

            // Cryptographic size + streaming SHA-256 + Ed25519 archive verification
            try UpdateSecurityVerifier.verifyArchive(
                fileURL: archiveURL,
                expectedSize: manifest.asset.sizeBytes,
                expectedSHA256Hex: manifest.asset.sha256,
                signatureBase64: manifest.asset.ed25519Sig,
                publicKey: pubKey
            )

            let currentTeamID: String?
            if let overrideTeam = configuration.currentTeamIdentifierOverride {
                currentTeamID = UpdateSecurityVerifier.normalizedTeamIdentifier(overrideTeam)
            } else if configuration.verifyCodeSignature && configuration.currentBundleURL.pathExtension.lowercased() == "app" {
                currentTeamID = UpdateSecurityVerifier.queryTeamIdentifier(for: configuration.currentBundleURL)
            } else {
                currentTeamID = nil
            }

            let extractRoot = stagingRoot.appendingPathComponent("bundle", isDirectory: true)
            let verified = try UpdateSecurityVerifier.extractAndVerifyAppBundle(
                archiveURL: archiveURL,
                manifest: manifest,
                stagingRootURL: extractRoot,
                expectedBundleID: configuration.bundleIdentifier,
                currentTeamIdentifier: currentTeamID,
                verifyCodeSignature: configuration.verifyCodeSignature
            )

            return StagedUpdate(
                manifest: manifest,
                stagingRootURL: stagingRoot,
                stagedAppURL: verified.appURL,
                archiveURL: archiveURL,
                verifiedTeamIdentifier: verified.teamIdentifier
            )
        } catch {
            // Never leave orphan 100MB staging folders behind after cancel/tamper/verification failures
            try? FileManager.default.removeItem(at: stagingRoot)
            throw error
        }
    }

    public func cancelDownload() {
        networkClient.cancelActiveDownload()
    }

    public func makePendingReceipt(for manifest: UpdateManifest) -> UpdateReceipt {
        UpdateReceipt(
            fromVersion: configuration.currentVersion,
            fromBuild: configuration.currentBuild,
            toVersion: manifest.version,
            toBuild: manifest.build,
            releaseTitle: manifest.releaseTitle,
            highlights: manifest.highlights
        )
    }
}
