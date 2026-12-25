import CryptoKit
import Darwin
import Foundation
import Testing
@testable import EchoUpdater

// MARK: - Local Ephemeral HTTP Fixture Server for Real Network & Mirror Failover Tests

private final class LocalMockHTTPServer: @unchecked Sendable {
    struct ResponseSpec {
        let status: Int
        let body: Data
        let headers: [String: String]
    }

    private let listenFD: Int32
    let port: UInt16
    private let routesLock = NSLock()
    private var routes: [String: ResponseSpec]
    private var stopped = false

    init(routes: [String: ResponseSpec]) throws {
        self.routes = routes

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }

        var yes: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EIO)
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    deinit {
        stop()
    }

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() {
        routesLock.withLock {
            if !stopped {
                stopped = true
                Darwin.shutdown(listenFD, SHUT_RDWR)
                Darwin.close(listenFD)
            }
        }
    }

    private func acceptLoop() {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                break
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ clientFD: Int32) {
        defer { Darwin.close(clientFD) }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.recv(clientFD, &buf, buf.count, 0)
        guard n > 0 else { return }
        let reqText = String(decoding: buf[0..<n], as: UTF8.self)
        let firstLine = reqText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
        let cleanPath = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

        let spec = routesLock.withLock { routes[cleanPath] }
            ?? ResponseSpec(status: 404, body: Data("Not Found".utf8), headers: [:])

        let statusText: String
        switch spec.status {
        case 200: statusText = "OK"
        case 302: statusText = "Found"
        case 404: statusText = "Not Found"
        case 500: statusText = "Internal Server Error"
        default: statusText = "Status"
        }

        var headerLines = [
            "HTTP/1.1 \(spec.status) \(statusText)",
            "Content-Length: \(spec.body.count)",
            "Connection: close"
        ]
        for (k, v) in spec.headers {
            headerLines.append("\(k): \(v)")
        }
        let headerData = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        let payload = headerData + spec.body

        payload.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < payload.count {
                let sent = Darwin.send(clientFD, ptr.advanced(by: offset), payload.count - offset, 0)
                if sent <= 0 { break }
                offset += sent
            }
        }
    }
}

// MARK: - Helper Factory for Ad-Hoc Signed Test .app Bundles & Archives

private struct SignedTestFixture {
    let tempRoot: URL
    let privateKey: Curve25519.Signing.PrivateKey
    let publicKeyBase64: String
    let appURL: URL
    let zipURL: URL
    let zipSHA256Hex: String
    let zipSignatureBase64: String
    let zipSize: Int64

    static func create(
        version: String,
        build: Int,
        bundleID: String = UpdateTrustAnchor.expectedBundleIdentifier,
        signBundle: Bool = true
    ) throws -> SignedTestFixture {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("echobean-updater-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let appURL = root.appendingPathComponent("Echooooo.app", isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)

        // Executable script stub
        let execURL = macOSDir.appendingPathComponent("EchoBeanMac")
        try "#!/bin/sh\necho Echooooo \(version)\n".write(to: execURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

        // Info.plist
        let plist: [String: Any] = [
            "CFBundleDevelopmentRegion": "zh_CN",
            "CFBundleDisplayName": "Echooooo",
            "CFBundleExecutable": "EchoBeanMac",
            "CFBundleIdentifier": bundleID,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "Echooooo",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": String(build),
            "LSMinimumSystemVersion": "14.0"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: appURL.appendingPathComponent("Contents/Info.plist"))

        if signBundle {
            let cs = UpdateSecurityVerifier.runProcessSync(
                executable: "/usr/bin/codesign",
                arguments: ["--force", "--sign", "-", appURL.path]
            )
            #expect(cs.exitCode == 0, "Ad-hoc codesign failed: \(cs.combinedOutput)")
        }

        let zipURL = root.appendingPathComponent("Echooooo-macOS-arm64.zip")
        let ditto = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", appURL.path, zipURL.path]
        )
        #expect(ditto.exitCode == 0, "ditto pack failed: \(ditto.combinedOutput)")

        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
        let shaBytes = try UpdateSecurityVerifier.computeStreamingSHA256(fileURL: zipURL)
        let shaHex = shaBytes.map { String(format: "%02x", $0) }.joined()
        let zipSig = try priv.signature(for: shaBytes).base64EncodedString()
        let attrs = try fm.attributesOfItem(atPath: zipURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        return SignedTestFixture(
            tempRoot: root,
            privateKey: priv,
            publicKeyBase64: pubB64,
            appURL: appURL,
            zipURL: zipURL,
            zipSHA256Hex: shaHex,
            zipSignatureBase64: zipSig,
            zipSize: size
        )
    }

    func makeSignedManifest(
        version: String,
        build: Int,
        channel: UpdateChannel = .stable,
        minMacOS: String = "14.0",
        assetURLs: [String]
    ) throws -> (manifest: UpdateManifest, rawBytes: Data, signatureBase64: String) {
        let manifest = UpdateManifest(
            schemaVersion: 1,
            version: version,
            build: build,
            channel: channel,
            publishedAt: "2026-12-18T00:00:00Z",
            minMacOS: minMacOS,
            arch: "arm64",
            critical: false,
            releaseTitle: "Echooooo v\(version) 测试更新",
            highlights: ["优化语音转写速度", "新增应用内平滑更新"],
            notesMarkdown: "- 优化语音转写速度",
            asset: UpdateAsset(
                filename: "Echooooo-macOS-arm64.zip",
                sizeBytes: zipSize,
                sha256: zipSHA256Hex,
                ed25519Sig: zipSignatureBase64,
                urls: assetURLs
            )
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let rawBytes = try encoder.encode(manifest)
        let sig = try privateKey.signature(for: rawBytes).base64EncodedString()
        return (manifest, rawBytes, sig)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: tempRoot)
    }
}

// MARK: - Test Suite

@Suite("EchoUpdater Cryptographic, Network, Security & Atomic Swap Tests")
struct EchoUpdaterTests {

    @Test("SemVer + build comparison enforces strict upgrades and rejects downgrades and loops")
    func semVerUpgradeComparison() {
        #expect(SemanticVersion.isNewer(remoteVersion: "1.6.1", remoteBuild: 161, thanCurrentVersion: "1.6.0", currentBuild: 160))
        #expect(SemanticVersion.isNewer(remoteVersion: "1.6.0", remoteBuild: 161, thanCurrentVersion: "1.6.0", currentBuild: 160))
        #expect(SemanticVersion.isNewer(remoteVersion: "2.0.0", remoteBuild: 200, thanCurrentVersion: "1.9.9", currentBuild: 199))

        // Reject same-version loop and downgrades
        #expect(!SemanticVersion.isNewer(remoteVersion: "1.6.0", remoteBuild: 160, thanCurrentVersion: "1.6.0", currentBuild: 160))
        #expect(!SemanticVersion.isNewer(remoteVersion: "1.6.0", remoteBuild: 159, thanCurrentVersion: "1.6.0", currentBuild: 160))
        #expect(!SemanticVersion.isNewer(remoteVersion: "1.5.9", remoteBuild: 999, thanCurrentVersion: "1.6.0", currentBuild: 160))

        // Prerelease < final release
        #expect(SemanticVersion(string: "1.7.0-beta.1")! < SemanticVersion(string: "1.7.0")!)
    }

    @Test("Valid Ed25519 manifest signature passes; 1-byte tampered manifest or wrong key is rejected")
    func manifestEd25519VerificationAndTamperRejection() throws {
        let fixture = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer { fixture.cleanup() }

        let (_, rawBytes, sigB64) = try fixture.makeSignedManifest(
            version: "1.6.1",
            build: 161,
            assetURLs: ["https://github.com/zujianzhao4-coder/Echooooo/releases/download/v1.6.1/Echooooo-macOS-arm64.zip"]
        )
        let pubKey = try UpdateTrustAnchor.publicKey(overrideBase64: fixture.publicKeyBase64)

        // Valid signature passes
        let decoded = try UpdateSecurityVerifier.decodeAndValidateManifest(
            manifestData: rawBytes,
            signatureBase64: sigB64,
            publicKey: pubKey
        )
        #expect(decoded.version == "1.6.1")
        #expect(decoded.build == 161)

        // 1-byte tamper in manifest MUST fail before trusting JSON
        var tampered = rawBytes
        tampered[tampered.count / 2] ^= 0x01
        #expect(throws: UpdateError.invalidManifestSignature) {
            _ = try UpdateSecurityVerifier.decodeAndValidateManifest(
                manifestData: tampered,
                signatureBase64: sigB64,
                publicKey: pubKey
            )
        }

        // Wrong public key MUST fail
        let otherPub = Curve25519.Signing.PrivateKey().publicKey
        #expect(throws: UpdateError.invalidManifestSignature) {
            _ = try UpdateSecurityVerifier.decodeAndValidateManifest(
                manifestData: rawBytes,
                signatureBase64: sigB64,
                publicKey: otherPub
            )
        }
    }

    @Test("Archive SHA-256 + Ed25519 verification passes intact archive and rejects 1-byte tamper")
    func archiveVerificationAndTamperRejection() throws {
        let fixture = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer { fixture.cleanup() }

        let pubKey = try UpdateTrustAnchor.publicKey(overrideBase64: fixture.publicKeyBase64)

        try UpdateSecurityVerifier.verifyArchive(
            fileURL: fixture.zipURL,
            expectedSize: fixture.zipSize,
            expectedSHA256Hex: fixture.zipSHA256Hex,
            signatureBase64: fixture.zipSignatureBase64,
            publicKey: pubKey
        )

        // Flip 1 byte while keeping exact file size -> SHA-256 mismatch
        let tamperedZip = fixture.tempRoot.appendingPathComponent("tampered.zip")
        var bytes = try Data(contentsOf: fixture.zipURL)
        bytes[bytes.count - 1] ^= 0xFF
        try bytes.write(to: tamperedZip)

        #expect(throws: UpdateError.archiveChecksumMismatch) {
            try UpdateSecurityVerifier.verifyArchive(
                fileURL: tamperedZip,
                expectedSize: fixture.zipSize,
                expectedSHA256Hex: fixture.zipSHA256Hex,
                signatureBase64: fixture.zipSignatureBase64,
                publicKey: pubKey
            )
        }

        // Even if attacker updates SHA-256 to tampered file's hash, Ed25519 signature MUST fail
        let tamperedSHA = try UpdateSecurityVerifier.computeStreamingSHA256(fileURL: tamperedZip)
            .map { String(format: "%02x", $0) }.joined()
        #expect(throws: UpdateError.invalidArchiveSignature) {
            try UpdateSecurityVerifier.verifyArchive(
                fileURL: tamperedZip,
                expectedSize: fixture.zipSize,
                expectedSHA256Hex: tamperedSHA,
                signatureBase64: fixture.zipSignatureBase64,
                publicKey: pubKey
            )
        }
    }

    @Test("Production URL validator enforces HTTPS and blocks SSRF private, loopback, metadata & local hosts")
    func urlSecurityAndSSRFValidation() throws {
        // Valid public HTTPS URL passes
        try UpdateSecurityVerifier.validateURL(
            URL(string: "https://github.com/zujianzhao4-coder/Echooooo/releases/latest/download/latest-mac.json")!,
            allowLocalhost: false
        )

        let blockedInProd = [
            "http://github.com/zujianzhao4-coder/Echooooo/releases/latest/download/latest-mac.json",
            "file:///etc/passwd",
            "http://127.0.0.1:8765/latest-mac.json",
            "https://127.0.0.1/latest-mac.json",
            "https://localhost/latest-mac.json",
            "https://10.0.0.1/latest-mac.json",
            "https://172.16.0.5/latest-mac.json",
            "https://192.168.1.10/latest-mac.json",
            "https://169.254.169.254/latest/meta-data/",
            "https://100.64.0.1/latest-mac.json",
            "https://[::1]/latest-mac.json",
            "https://[fe80::1]/latest-mac.json",
            "https://[fc00::1]/latest-mac.json",
            "https://echo.local/latest-mac.json",
            "https://user:pass@example.com/latest-mac.json"
        ]

        for raw in blockedInProd {
            let url = URL(string: raw)!
            #expect(throws: UpdateError.self) {
                try UpdateSecurityVerifier.validateURL(url, allowLocalhost: false)
            }
        }

        // Localhost HTTP allowed ONLY when allowLocalhost == true, while RFC1918 still blocked
        try UpdateSecurityVerifier.validateURL(URL(string: "http://127.0.0.1:18888/latest-mac.json")!, allowLocalhost: true)
        #expect(throws: UpdateError.self) {
            try UpdateSecurityVerifier.validateURL(URL(string: "https://192.168.1.10/latest-mac.json")!, allowLocalhost: true)
        }
    }

    @Test("Extraction rejects wrong Bundle ID and wrong version mismatch")
    func extractionRejectsWrongBundleIDAndVersion() throws {
        let wrongBIDFixture = try SignedTestFixture.create(
            version: "1.6.1",
            build: 161,
            bundleID: "com.evil.impostor"
        )
        defer { wrongBIDFixture.cleanup() }

        let (manifest, _, _) = try wrongBIDFixture.makeSignedManifest(
            version: "1.6.1",
            build: 161,
            assetURLs: ["https://example.com/a.zip"]
        )
        let stageDir = wrongBIDFixture.tempRoot.appendingPathComponent("stage-bid", isDirectory: true)

        #expect(throws: UpdateError.bundleIdentifierMismatch(expected: UpdateTrustAnchor.expectedBundleIdentifier, actual: "com.evil.impostor")) {
            _ = try UpdateSecurityVerifier.extractAndVerifyAppBundle(
                archiveURL: wrongBIDFixture.zipURL,
                manifest: manifest,
                stagingRootURL: stageDir,
                expectedBundleID: UpdateTrustAnchor.expectedBundleIdentifier
            )
        }

        // Now test version mismatch (manifest says 1.6.2, plist inside zip is 1.6.1)
        let validBIDFixture = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer { validBIDFixture.cleanup() }
        let (mismatchManifest, _, _) = try validBIDFixture.makeSignedManifest(
            version: "1.6.2",
            build: 162,
            assetURLs: ["https://example.com/a.zip"]
        )
        let stageDir2 = validBIDFixture.tempRoot.appendingPathComponent("stage-ver", isDirectory: true)
        #expect(throws: UpdateError.bundleVersionMismatch(expected: "1.6.2 (162)", actual: "1.6.1 (161)")) {
            _ = try UpdateSecurityVerifier.extractAndVerifyAppBundle(
                archiveURL: validBIDFixture.zipURL,
                manifest: mismatchManifest,
                stagingRootURL: stageDir2
            )
        }
    }

    @Test("Symlink escape guard rejects symlinks resolving outside staging directory")
    func symlinkEscapeGuardRejectsTraversal() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("echobean-symlink-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // Internal relative symlink passes
        let innerFile = root.appendingPathComponent("ok.txt")
        try Data("ok".utf8).write(to: innerFile)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("safe-link").path,
            withDestinationPath: "ok.txt"
        )
        try UpdateSecurityVerifier.verifyNoEscapingSymlinks(inside: root)

        // Escaping symlink MUST throw unsafeArchiveSymlink
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("evil-escape").path,
            withDestinationPath: "/etc/hosts"
        )
        #expect(throws: UpdateError.unsafeArchiveSymlink("evil-escape")) {
            try UpdateSecurityVerifier.verifyNoEscapingSymlinks(inside: root)
        }
    }

    @Test("Multi-mirror failover recovers from broken mirror 1 to healthy mirror 2 for both manifest and archive")
    func multiMirrorFailoverForManifestAndArchive() async throws {
        let fixture = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer { fixture.cleanup() }

        let zipData = try Data(contentsOf: fixture.zipURL)

        // Broken mirror 1 (returns 500 for both manifest & zip)
        let brokenServer = try LocalMockHTTPServer(routes: [
            "/latest-mac.json": .init(status: 500, body: Data("mirror down".utf8), headers: [:]),
            "/Echooooo-macOS-arm64.zip": .init(status: 500, body: Data("mirror down".utf8), headers: [:])
        ])
        defer { brokenServer.stop() }

        // Healthy mirror 2 (serves real zip)
        let healthyAssetServer = try LocalMockHTTPServer(routes: [
            "/Echooooo-macOS-arm64.zip": .init(status: 200, body: zipData, headers: ["Content-Type": "application/zip"])
        ])
        defer { healthyAssetServer.stop() }

        let (_, manifestBytes, manifestSig) = try fixture.makeSignedManifest(
            version: "1.6.1",
            build: 161,
            assetURLs: [
                "\(brokenServer.baseURL.absoluteString)/Echooooo-macOS-arm64.zip",
                "\(healthyAssetServer.baseURL.absoluteString)/Echooooo-macOS-arm64.zip"
            ]
        )

        let healthyFeedServer = try LocalMockHTTPServer(routes: [
            "/latest-mac.json": .init(status: 200, body: manifestBytes, headers: ["Content-Type": "application/json"]),
            "/latest-mac.json.sig": .init(status: 200, body: Data(manifestSig.utf8), headers: ["Content-Type": "text/plain"])
        ])
        defer { healthyFeedServer.stop() }

        let suiteName = "echobean.updater.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let updatesRoot = fixture.tempRoot.appendingPathComponent("updates-root", isDirectory: true)
        let logFile = fixture.tempRoot.appendingPathComponent("updater.log")
        let engine = EchoUpdateEngine(
            configuration: .init(
                currentVersion: "1.6.0",
                currentBuild: 160,
                currentBundleURL: fixture.appURL,
                publicKeyOverrideBase64: fixture.publicKeyBase64,
                feedURLsOverride: [
                    URL(string: "\(brokenServer.baseURL.absoluteString)/latest-mac.json")!,
                    URL(string: "\(healthyFeedServer.baseURL.absoluteString)/latest-mac.json")!
                ],
                allowLocalhost: true
            ),
            preferences: UpdatePreferences(defaults: defaults),
            installer: EchoUpdateInstaller(updatesRootURL: updatesRoot, logFileURL: logFile)
        )

        let outcome = try await engine.checkForUpdates(ignoreSkipped: false)
        guard case .updateAvailable(let manifest) = outcome else {
            Issue.record("Expected .updateAvailable, got \(outcome)")
            return
        }
        #expect(manifest.version == "1.6.1")

        let staged = try await engine.downloadAndStage(
            manifest: manifest,
            onProgress: { _ in }
        )
        #expect(FileManager.default.fileExists(atPath: staged.stagedAppURL.appendingPathComponent("Contents/Info.plist").path))
    }

    @Test("Skip-version hides update from silent checks while manual check still reveals it")
    func skipVersionBehavior() async throws {
        let fixture = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer { fixture.cleanup() }

        let (_, manifestBytes, manifestSig) = try fixture.makeSignedManifest(
            version: "1.6.1",
            build: 161,
            assetURLs: ["https://github.com/zujianzhao4-coder/Echooooo/releases/download/v1.6.1/Echooooo-macOS-arm64.zip"]
        )
        let server = try LocalMockHTTPServer(routes: [
            "/latest-mac.json": .init(status: 200, body: manifestBytes, headers: [:]),
            "/latest-mac.json.sig": .init(status: 200, body: Data(manifestSig.utf8), headers: [:])
        ])
        defer { server.stop() }

        let suiteName = "echobean.updater.skip.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = UpdatePreferences(defaults: defaults)
        prefs.skippedVersion = "1.6.1"

        let engine = EchoUpdateEngine(
            configuration: .init(
                currentVersion: "1.6.0",
                currentBuild: 160,
                publicKeyOverrideBase64: fixture.publicKeyBase64,
                feedURLsOverride: [URL(string: "\(server.baseURL.absoluteString)/latest-mac.json")!],
                allowLocalhost: true
            ),
            preferences: prefs
        )

        let silentOutcome = try await engine.checkForUpdates(ignoreSkipped: false)
        #expect(silentOutcome == .upToDate(latestKnownVersion: "1.6.1"))

        let manualOutcome = try await engine.checkForUpdates(ignoreSkipped: true)
        guard case .updateAvailable(let found) = manualOutcome else {
            Issue.record("Expected manual check to ignore skippedVersion, got \(manualOutcome)")
            return
        }
        #expect(found.version == "1.6.1")
    }

    @Test("Pending receipt round-trip persists atomically and deletes cleanly on consume")
    func receiptRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("echobean-receipt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let installer = EchoUpdateInstaller(
            updatesRootURL: root.appendingPathComponent("updates", isDirectory: true),
            logFileURL: root.appendingPathComponent("updater.log")
        )

        #expect(installer.peekPendingReceipt() == nil)

        let receipt = UpdateReceipt(
            fromVersion: "1.6.0",
            fromBuild: 160,
            toVersion: "1.6.1",
            toBuild: 161,
            releaseTitle: "Echooooo v1.6.1 更新",
            highlights: ["亮点 A", "亮点 B"]
        )
        try installer.writePendingReceipt(receipt)

        #expect(installer.peekPendingReceipt() == receipt)
        let consumed = installer.consumePendingReceipt()
        #expect(consumed == receipt)
        #expect(installer.peekPendingReceipt() == nil)
    }

    @Test("Detached atomic swapper performs real upgrade and cleanly rolls back on simulated swap failure")
    func realAtomicSwapAndRollbackProof() throws {
        let v160 = try SignedTestFixture.create(version: "1.6.0", build: 160)
        let v161 = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer {
            v160.cleanup()
            v161.cleanup()
        }

        let fm = FileManager.default
        let sandbox = v160.tempRoot.appendingPathComponent("sandbox", isDirectory: true)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)

        let targetApp = sandbox.appendingPathComponent("Echooooo.app", isDirectory: true)
        try fm.copyItem(at: v160.appURL, to: targetApp)

        let updatesRoot = sandbox.appendingPathComponent("updates", isDirectory: true)
        let logFile = sandbox.appendingPathComponent("updater.log")
        let installer = EchoUpdateInstaller(updatesRootURL: updatesRoot, logFileURL: logFile)

        // 1. First test ROLLBACK when swap fails after moving original to backup
        let rollbackStage = updatesRoot.appendingPathComponent("stage-rollback", isDirectory: true)
        let rollbackStagedApp = rollbackStage.appendingPathComponent("Echooooo.app", isDirectory: true)
        try fm.createDirectory(at: rollbackStage, withIntermediateDirectories: true)
        try fm.copyItem(at: v161.appURL, to: rollbackStagedApp)
        try installer.writePendingReceipt(UpdateReceipt(
            fromVersion: "1.6.0", fromBuild: 160, toVersion: "1.6.1", toBuild: 161,
            releaseTitle: "Rollback Test", highlights: []
        ))

        let rbExit = try installer.launchDetachedSwapper(
            stagedAppURL: rollbackStagedApp,
            targetAppURL: targetApp,
            cleanupRootURL: rollbackStage,
            waitPID: 0,
            relaunch: false,
            waitForCompletion: true,
            extraEnvironment: ["ECHO_UPDATER_TEST_FAIL_AFTER_BACKUP": "1"]
        )
        #expect(rbExit == 13)
        // Original 1.6.0 must be restored completely intact & pending receipt cleared!
        let plistAfterRB = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist")),
            format: nil
        ) as! [String: Any]
        #expect((plistAfterRB["CFBundleShortVersionString"] as? String) == "1.6.0")
        #expect(installer.peekPendingReceipt() == nil)

        // 2. Now test real ATOMIC SWAP 1.6.0 -> 1.6.1
        let swapStage = updatesRoot.appendingPathComponent("stage-swap", isDirectory: true)
        let swapStagedApp = swapStage.appendingPathComponent("Echooooo.app", isDirectory: true)
        try fm.createDirectory(at: swapStage, withIntermediateDirectories: true)
        try fm.copyItem(at: v161.appURL, to: swapStagedApp)
        let receipt = UpdateReceipt(
            fromVersion: "1.6.0", fromBuild: 160, toVersion: "1.6.1", toBuild: 161,
            releaseTitle: "Swap Success", highlights: ["原子替换验证成功"]
        )
        try installer.writePendingReceipt(receipt)

        let swapExit = try installer.launchDetachedSwapper(
            stagedAppURL: swapStagedApp,
            targetAppURL: targetApp,
            cleanupRootURL: swapStage,
            waitPID: 0,
            relaunch: false,
            waitForCompletion: true
        )
        #expect(swapExit == 0)

        let plistAfterSwap = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist")),
            format: nil
        ) as! [String: Any]
        #expect((plistAfterSwap["CFBundleShortVersionString"] as? String) == "1.6.1")
        #expect((plistAfterSwap["CFBundleVersion"] as? String) == "161")
        #expect(installer.peekPendingReceipt() == receipt)
        #expect(!fm.fileExists(atPath: swapStage.path))

        // Verify codesign passes on swapped bundle
        let csVerify = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", targetApp.path]
        )
        #expect(csVerify.exitCode == 0)
    }

    @Test("Activity blocker messages and incompatible macOS check degrade gracefully")
    func activityGuardAndOSCompatibility() {
        let recBlocker = UpdateActivityBlocker.recording
        #expect(recBlocker.bannerTitle.contains("录音"))
        let upBlocker = UpdateActivityBlocker.uploading(pendingCount: 2)
        #expect(upBlocker.bannerTitle.contains("2"))

        let mac14 = OperatingSystemVersion(majorVersion: 14, minorVersion: 5, patchVersion: 0)
        let mac15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        #expect(UpdateSecurityVerifier.isMacOSCompatible(minMacOS: "14.0", current: mac14))
        #expect(!UpdateSecurityVerifier.isMacOSCompatible(minMacOS: "15.0", current: mac14))
        // Single-component major version and malformed strings fail closed
        #expect(!UpdateSecurityVerifier.isMacOSCompatible(minMacOS: "15", current: mac14))
        #expect(UpdateSecurityVerifier.isMacOSCompatible(minMacOS: "15", current: mac15))
        #expect(!UpdateSecurityVerifier.isMacOSCompatible(minMacOS: "invalid-os", current: mac15))
    }

    @Test("Adversarial SSRF: blocks non-canonical IPs, literal 198.18.x.x, DNS rebinding, while allowing Clash TUN Fake-IP for public domains")
    func adversarialNonCanonicalIPAndClashFakeIP() throws {
        let blockedHosts = [
            "https://0177.0.0.1/latest-mac.json",
            "https://0x7f000001/latest-mac.json",
            "https://127.1/latest-mac.json",
            "https://2130706433/latest-mac.json",
            "https://0xc6120001/latest-mac.json",
            "https://198.18.0.1/latest-mac.json",
            "https://198.19.255.254/latest-mac.json",
            "https://198.18.1/latest-mac.json",
            "https://[::ffff:127.0.0.1]/latest-mac.json",
            "https://[::ffff:198.18.0.1]/latest-mac.json",
            "https://[fe80::1%25en0]/latest-mac.json",
            "https://localhost./latest-mac.json",
            "https://echo.local./latest-mac.json",
            "https://router.home.arpa/latest-mac.json",
            "https://metadata/computeMetadata/v1/",
            "ftp://github.com/latest-mac.json",
            "javascript:alert(1)"
        ]

        for raw in blockedHosts {
            guard let url = URL(string: raw) else { continue }
            #expect(throws: UpdateError.self) {
                try UpdateSecurityVerifier.validateURL(url, allowLocalhost: false, dnsResolver: { _ in [] })
            }
            // Literal 198.18.x.x and non-canonical loopback stay blocked even in localhost test mode
            #expect(throws: UpdateError.self) {
                try UpdateSecurityVerifier.validateURL(url, allowLocalhost: true, dnsResolver: { _ in [] })
            }
        }

        // Clash TUN Fake-IP compatibility: real public hostname resolving to 198.18.0.0/15 MUST pass
        let githubURL = URL(string: "https://github.com/zujianzhao4-coder/Echooooo/releases/latest/download/latest-mac.json")!
        try UpdateSecurityVerifier.validateURL(
            githubURL,
            allowLocalhost: false,
            dnsResolver: { _ in ["198.18.0.42"] }
        )

        // DNS rebinding to loopback / RFC1918 / link-local / CGNAT MUST be blocked
        let rebindURL = URL(string: "https://updates.example.com/latest-mac.json")!
        for evilResolved in [["127.0.0.1"], ["169.254.169.254"], ["10.0.0.9"], ["100.64.0.2"], ["::1"], ["fc00::1"]] {
            #expect(throws: UpdateError.self) {
                try UpdateSecurityVerifier.validateURL(
                    rebindURL,
                    allowLocalhost: false,
                    dnsResolver: { _ in evilResolved }
                )
            }
        }
    }

    @Test("Adversarial redirects: blocks HTTP downgrade and SSRF redirects while preserving UpdateError.insecureOrBlockedURL")
    func redirectSecurityRejectsDowngradeAndSSRF() async throws {
        let fixture = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer { fixture.cleanup() }
        let pubKey = try UpdateTrustAnchor.publicKey(overrideBase64: fixture.publicKeyBase64)

        let (_, manifestBytes, manifestSig) = try fixture.makeSignedManifest(
            version: "1.6.1",
            build: 161,
            assetURLs: ["https://github.com/zujianzhao4-coder/Echooooo/releases/download/v1.6.1/Echooooo-macOS-arm64.zip"]
        )

        let server = try LocalMockHTTPServer(routes: [
            "/redir-http": .init(status: 302, body: Data(), headers: ["Location": "http://example.com/latest-mac.json"]),
            "/redir-meta": .init(status: 302, body: Data(), headers: ["Location": "https://169.254.169.254/latest/meta-data/"]),
            "/redir-fakeip": .init(status: 302, body: Data(), headers: ["Location": "https://198.18.0.1/latest-mac.json"]),
            "/redir-file": .init(status: 302, body: Data(), headers: ["Location": "file:///etc/passwd"]),
            "/redir-ok": .init(status: 302, body: Data(), headers: ["Location": "/real-manifest.json"]),
            "/redir-ok.sig": .init(status: 302, body: Data(), headers: ["Location": "/real-manifest.json.sig"]),
            "/real-manifest.json": .init(status: 200, body: manifestBytes, headers: ["Content-Type": "application/json"]),
            "/real-manifest.json.sig": .init(status: 200, body: Data(manifestSig.utf8), headers: ["Content-Type": "text/plain"])
        ])
        defer { server.stop() }

        let client = UpdateNetworkClient(allowLocalhost: true, connectTimeout: 5, checkTimeout: 8, stallTimeout: 8)

        for path in ["/redir-http", "/redir-meta", "/redir-fakeip", "/redir-file"] {
            let feedURL = URL(string: "\(server.baseURL.absoluteString)\(path)")!
            do {
                _ = try await client.fetchVerifiedManifest(feedURLs: [feedURL], publicKey: pubKey)
                Issue.record("Expected redirect \(path) to be rejected with insecureOrBlockedURL")
            } catch let err as UpdateError {
                if case .insecureOrBlockedURL = err {
                    // Expected fail-closed security error preserved
                } else {
                    Issue.record("Expected UpdateError.insecureOrBlockedURL for \(path), got \(err)")
                }
            }
        }

        // Legitimate redirect in allowed scope succeeds
        let okFeedURL = URL(string: "\(server.baseURL.absoluteString)/redir-ok")!
        let fetched = try await client.fetchVerifiedManifest(feedURLs: [okFeedURL], publicKey: pubKey)
        #expect(fetched.manifest.version == "1.6.1")
    }

    @Test("Adversarial crypto & downgrade: rejects missing/malformed sigs, broken codesign, zip-slip, relative symlink escape, and cleans failed staging")
    func adversarialCryptoCodesignZipSlipAndStagingCleanup() async throws {
        let fixture = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer { fixture.cleanup() }
        let pubKey = try UpdateTrustAnchor.publicKey(overrideBase64: fixture.publicKeyBase64)

        // 1. Missing signature & malformed signature fail closed
        let (_, manifestBytes, _) = try fixture.makeSignedManifest(
            version: "1.6.1",
            build: 161,
            assetURLs: ["https://example.com/a.zip"]
        )
        #expect(throws: UpdateError.signatureMissing) {
            _ = try UpdateSecurityVerifier.decodeAndValidateManifest(
                manifestData: manifestBytes,
                signatureBase64: "   ",
                publicKey: pubKey
            )
        }
        #expect(throws: UpdateError.invalidManifestSignature) {
            _ = try UpdateSecurityVerifier.decodeAndValidateManifest(
                manifestData: manifestBytes,
                signatureBase64: "not-valid-base64!!!",
                publicKey: pubKey
            )
        }

        // 2. Direct downloadAndStage refuses downgrade/equal version (defense-in-depth)
        let (downgradeManifest, _, _) = try fixture.makeSignedManifest(
            version: "1.5.9",
            build: 159,
            assetURLs: ["http://127.0.0.1:9/a.zip"]
        )
        let updatesRoot = fixture.tempRoot.appendingPathComponent("adv-updates", isDirectory: true)
        let engine = EchoUpdateEngine(
            configuration: .init(
                currentVersion: "1.6.0",
                currentBuild: 160,
                publicKeyOverrideBase64: fixture.publicKeyBase64,
                allowLocalhost: true
            ),
            installer: EchoUpdateInstaller(
                updatesRootURL: updatesRoot,
                logFileURL: fixture.tempRoot.appendingPathComponent("adv.log")
            )
        )
        do {
            _ = try await engine.downloadAndStage(manifest: downgradeManifest, onProgress: { _ in })
            Issue.record("Expected downgrade manifest to be rejected in downloadAndStage")
        } catch let err as UpdateError {
            if case .invalidManifestSchema = err {
                // Expected
            } else {
                Issue.record("Unexpected error for downgrade: \(err)")
            }
        }

        // 3. Broken codesign inside signed archive MUST be rejected
        let fm = FileManager.default
        let tamperedAppDir = fixture.tempRoot.appendingPathComponent("tampered-codesign-src/Echooooo.app", isDirectory: true)
        try fm.createDirectory(at: tamperedAppDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: fixture.appURL, to: tamperedAppDir)
        let execFile = tamperedAppDir.appendingPathComponent("Contents/MacOS/EchoBeanMac")
        try "#!/bin/sh\necho PWNED\n".write(to: execFile, atomically: true, encoding: .utf8)
        let brokenZip = fixture.tempRoot.appendingPathComponent("broken-codesign.zip")
        let ditto = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", tamperedAppDir.path, brokenZip.path]
        )
        #expect(ditto.exitCode == 0)
        let brokenSHA = try UpdateSecurityVerifier.computeStreamingSHA256(fileURL: brokenZip)
        let brokenSig = try fixture.privateKey.signature(for: brokenSHA).base64EncodedString()
        let brokenSize = ((try fm.attributesOfItem(atPath: brokenZip.path))[.size] as? NSNumber)?.int64Value ?? 0

        let brokenServer = try LocalMockHTTPServer(routes: [
            "/broken.zip": .init(status: 200, body: try Data(contentsOf: brokenZip), headers: [:])
        ])
        defer { brokenServer.stop() }

        let brokenManifest = UpdateManifest(
            version: "1.6.1",
            build: 161,
            publishedAt: "2026-12-18T00:00:00Z",
            releaseTitle: "Broken Codesign",
            highlights: [],
            asset: UpdateAsset(
                filename: "Echooooo-macOS-arm64.zip",
                sizeBytes: brokenSize,
                sha256: brokenSHA.map { String(format: "%02x", $0) }.joined(),
                ed25519Sig: brokenSig,
                urls: ["\(brokenServer.baseURL.absoluteString)/broken.zip"]
            )
        )
        do {
            _ = try await engine.downloadAndStage(manifest: brokenManifest, onProgress: { _ in })
            Issue.record("Expected broken codesign bundle to be rejected")
        } catch let err as UpdateError {
            if case .codeSignatureInvalid = err {
                // Expected
            } else {
                Issue.record("Expected codeSignatureInvalid, got \(err)")
            }
        }
        // Failed staging directory MUST be cleaned up automatically (no orphan staging-* directories)
        let remaining = (try? fm.contentsOfDirectory(atPath: updatesRoot.path)) ?? []
        #expect(remaining.filter { $0.hasPrefix("staging-") }.isEmpty)

        // 4. Relative escaping symlink AND absolute internal symlink MUST both be rejected
        let symRoot = fixture.tempRoot.appendingPathComponent("sym-adv", isDirectory: true)
        let nestedDir = symRoot.appendingPathComponent("Echooooo.app/Contents/Resources/backend-runtime/_internal", isDirectory: true)
        let pilDylibs = nestedDir.appendingPathComponent("PIL/.dylibs", isDirectory: true)
        try fm.createDirectory(at: pilDylibs, withIntermediateDirectories: true)
        try Data("dylib".utf8).write(to: pilDylibs.appendingPathComponent("libpng16.16.dylib"))
        // Legitimate PyInstaller relative symlink MUST pass
        try fm.createSymbolicLink(
            atPath: nestedDir.appendingPathComponent("libpng16.16.dylib").path,
            withDestinationPath: "PIL/.dylibs/libpng16.16.dylib"
        )
        try UpdateSecurityVerifier.verifyNoEscapingSymlinks(inside: symRoot)

        // Relative escape via ../../../../tmp/evil MUST fail
        let relEscape = nestedDir.appendingPathComponent("rel-escape")
        try fm.createSymbolicLink(atPath: relEscape.path, withDestinationPath: "../../../../../../../../tmp/evil")
        #expect(throws: UpdateError.unsafeArchiveSymlink("rel-escape")) {
            try UpdateSecurityVerifier.verifyNoEscapingSymlinks(inside: symRoot)
        }
        try fm.removeItem(at: relEscape)

        // Even an absolute symlink pointing inside symRoot MUST fail
        let absInternal = nestedDir.appendingPathComponent("abs-internal")
        try fm.createSymbolicLink(atPath: absInternal.path, withDestinationPath: pilDylibs.appendingPathComponent("libpng16.16.dylib").path)
        #expect(throws: UpdateError.unsafeArchiveSymlink("abs-internal")) {
            try UpdateSecurityVerifier.verifyNoEscapingSymlinks(inside: symRoot)
        }
    }

    @Test("Download progress callbacks are throttled and staging permissions are strictly 0700")
    func downloadProgressThrottlingAndStagingPermissions() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("echobean-throttle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data(repeating: 0xAB, count: 2 * 1024 * 1024) // 2 MiB
        let server = try LocalMockHTTPServer(routes: [
            "/big.zip": .init(status: 200, body: payload, headers: ["Content-Type": "application/octet-stream"])
        ])
        defer { server.stop() }

        let manifest = UpdateManifest(
            version: "1.6.1",
            build: 161,
            publishedAt: "2026-12-18T00:00:00Z",
            releaseTitle: "Throttle Test",
            highlights: [],
            asset: UpdateAsset(
                filename: "big.zip",
                sizeBytes: Int64(payload.count),
                sha256: String(repeating: "0", count: 64),
                ed25519Sig: "AAAA",
                urls: ["\(server.baseURL.absoluteString)/big.zip"]
            )
        )

        let client = UpdateNetworkClient(allowLocalhost: true, progressThrottleSeconds: 0.15)
        let stageDir = root.appendingPathComponent("stage-priv", isDirectory: true)
        let dest = stageDir.appendingPathComponent("big.zip")

        final class ProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            private var lastFraction = 0.0

            func record(_ progress: UpdateProgress) {
                lock.withLock {
                    count += 1
                    lastFraction = progress.fractionCompleted
                }
            }

            func snapshot() -> (Int, Double) {
                lock.withLock { (count, lastFraction) }
            }
        }

        let recorder = ProgressRecorder()
        _ = try await client.downloadArchive(manifest: manifest, destinationURL: dest) { progress in
            recorder.record(progress)
        }

        let (count, finalFrac) = recorder.snapshot()
        #expect(count >= 1)
        #expect(count <= 25)
        #expect(finalFrac == 1.0)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: stageDir.path)
        let perms = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((perms & 0o777) == 0o700)

        // Ensure zero leaked .part files remain in stageDir
        let files = try FileManager.default.contentsOfDirectory(atPath: stageDir.path)
        #expect(files == ["big.zip"])
    }

    @Test("Post-update receipt verifies running version/build and refuses false success after rollback")
    func postUpdateReceiptIntegrityVerification() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("echobean-receipt-verify-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let installer = EchoUpdateInstaller(
            updatesRootURL: root.appendingPathComponent("updates", isDirectory: true),
            logFileURL: root.appendingPathComponent("updater.log")
        )
        let receipt = UpdateReceipt(
            fromVersion: "1.6.0",
            fromBuild: 160,
            toVersion: "1.6.1",
            toBuild: 161,
            releaseTitle: "Echooooo v1.6.1",
            highlights: ["修复回滚后误报"]
        )

        // Case 1: Old version relaunched after rollback -> MUST report mismatchOrRollback and delete receipt
        try installer.writePendingReceipt(receipt)
        let rollbackOutcome = installer.consumePendingReceipt(currentVersion: "1.6.0", currentBuild: 160)
        #expect(rollbackOutcome == .mismatchOrRollback(expected: receipt, actualVersion: "1.6.0", actualBuild: 160))
        #expect(installer.peekPendingReceipt() == nil)
        #expect(installer.consumePendingReceipt(currentVersion: "1.6.1", currentBuild: 161) == .none)

        // Case 2: New version launched -> MUST report verifiedUpgrade once, then delete receipt
        try installer.writePendingReceipt(receipt)
        let okOutcome = installer.consumePendingReceipt(currentVersion: "1.6.1", currentBuild: 161)
        #expect(okOutcome == .verifiedUpgrade(receipt))
        #expect(installer.peekPendingReceipt() == nil)
        #expect(installer.consumePendingReceipt(currentVersion: "1.6.1", currentBuild: 161) == .none)
    }

    @Test("Swapper handles hostile paths with spaces, quotes, $() and backticks with zero shell injection")
    func swapperSpecialCharPathsAndInjectionImmunity() throws {
        let v160 = try SignedTestFixture.create(version: "1.6.0", build: 160)
        let v161 = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer {
            v160.cleanup()
            v161.cleanup()
        }

        let fm = FileManager.default
        let pwnMarker1 = v160.tempRoot.appendingPathComponent("pwn1").path
        let pwnMarker2 = v160.tempRoot.appendingPathComponent("pwn2").path
        let hostileFolderName = "Bob's \"Apps\" $(touch \(pwnMarker1)) `touch \(pwnMarker2)`"
        let hostileParent = v160.tempRoot.appendingPathComponent(hostileFolderName, isDirectory: true)
        try fm.createDirectory(at: hostileParent, withIntermediateDirectories: true)

        let targetApp = hostileParent.appendingPathComponent("Echooooo.app", isDirectory: true)
        try fm.copyItem(at: v160.appURL, to: targetApp)

        let updatesRoot = v160.tempRoot.appendingPathComponent("updates' $(id)", isDirectory: true)
        let logFile = v160.tempRoot.appendingPathComponent("logs/updater.log")
        let installer = EchoUpdateInstaller(updatesRootURL: updatesRoot, logFileURL: logFile)

        // 1. Rollback under hostile path
        let rbStage = updatesRoot.appendingPathComponent("stage-rb", isDirectory: true)
        try fm.createDirectory(at: rbStage, withIntermediateDirectories: true)
        let rbStagedApp = rbStage.appendingPathComponent("Echooooo.app", isDirectory: true)
        try fm.copyItem(at: v161.appURL, to: rbStagedApp)
        let rbExit = try installer.launchDetachedSwapper(
            stagedAppURL: rbStagedApp,
            targetAppURL: targetApp,
            cleanupRootURL: rbStage,
            waitPID: 0,
            relaunch: false,
            waitForCompletion: true,
            extraEnvironment: ["ECHO_UPDATER_TEST_FAIL_AFTER_BACKUP": "1"]
        )
        #expect(rbExit == 13)
        #expect(!fm.fileExists(atPath: pwnMarker1))
        #expect(!fm.fileExists(atPath: pwnMarker2))

        // 2. Real atomic swap under hostile path
        let swapStage = updatesRoot.appendingPathComponent("stage-ok", isDirectory: true)
        try fm.createDirectory(at: swapStage, withIntermediateDirectories: true)
        let swapStagedApp = swapStage.appendingPathComponent("Echooooo.app", isDirectory: true)
        try fm.copyItem(at: v161.appURL, to: swapStagedApp)
        let swapExit = try installer.launchDetachedSwapper(
            stagedAppURL: swapStagedApp,
            targetAppURL: targetApp,
            cleanupRootURL: swapStage,
            waitPID: 0,
            relaunch: false,
            waitForCompletion: true
        )
        #expect(swapExit == 0)
        #expect(!fm.fileExists(atPath: pwnMarker1))
        #expect(!fm.fileExists(atPath: pwnMarker2))

        let plistData = try Data(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        #expect((plist?["CFBundleShortVersionString"] as? String) == "1.6.1")

        // Verify zero stale .bak.* bundles left behind in hostileParent
        let siblings = try fm.contentsOfDirectory(atPath: hostileParent.path)
        #expect(siblings == ["Echooooo.app"])

        // Verify codesign integrity on swapped hostile-path bundle
        let cs = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", targetApp.path]
        )
        #expect(cs.exitCode == 0)

        // Verify osascript quoted-form escaping executes ZERO shell expansion on hostile paths
        let osaRes = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/osascript",
            arguments: [
                "-e",
                "on run argv\nset p to item 1 of argv\nreturn do shell script \"/bin/echo \" & quoted form of p\nend run",
                "--",
                targetApp.path
            ]
        )
        #expect(osaRes.exitCode == 0)
        #expect(osaRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == targetApp.path)
        #expect(!fm.fileExists(atPath: pwnMarker1))
        #expect(!fm.fileExists(atPath: pwnMarker2))
    }

    @Test("Live sandbox E2E self-update harness (opt-in via ECHO_OTA_E2E_FEED_URL)")
    func liveSandboxE2ESelfUpdateHarness() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let feedURLStr = env["ECHO_OTA_E2E_FEED_URL"],
              let feedURL = URL(string: feedURLStr),
              let targetAppPath = env["ECHO_OTA_E2E_TARGET_APP"],
              let updatesRootPath = env["ECHO_OTA_E2E_UPDATES_ROOT"],
              let logFilePath = env["ECHO_OTA_E2E_LOG_FILE"] else {
            return
        }

        let targetAppURL = URL(fileURLWithPath: targetAppPath)
        let updatesRootURL = URL(fileURLWithPath: updatesRootPath)
        let logFileURL = URL(fileURLWithPath: logFilePath)
        let simulateRollback = env["ECHO_OTA_E2E_SIMULATE_ROLLBACK"] == "1"

        let suiteName = "echobean.ota.e2e.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Uses the REAL compile-time pinned public key from UpdateTrustAnchor.swift (NO key override!)
        let engine = EchoUpdateEngine(
            configuration: .init(
                currentVersion: "1.6.0",
                currentBuild: 160,
                bundleIdentifier: UpdateTrustAnchor.expectedBundleIdentifier,
                currentBundleURL: targetAppURL,
                publicKeyOverrideBase64: nil,
                feedURLsOverride: [feedURL],
                allowLocalhost: true,
                verifyCodeSignature: true
            ),
            preferences: UpdatePreferences(defaults: defaults),
            installer: EchoUpdateInstaller(updatesRootURL: updatesRootURL, logFileURL: logFileURL)
        )

        let outcome = try await engine.checkForUpdates(ignoreSkipped: true)
        guard case .updateAvailable(let manifest) = outcome else {
            Issue.record("Live E2E expected .updateAvailable, got \(outcome)")
            return
        }
        #expect(manifest.version == "1.6.1")
        #expect(manifest.build == 161)

        let staged = try await engine.downloadAndStage(manifest: manifest, onProgress: { _ in })
        let receipt = engine.makePendingReceipt(for: manifest)
        try engine.installer.writePendingReceipt(receipt)

        let exitCode = try engine.installer.launchDetachedSwapper(
            stagedAppURL: staged.stagedAppURL,
            targetAppURL: targetAppURL,
            cleanupRootURL: staged.stagingRootURL,
            waitPID: 0,
            relaunch: false,
            waitForCompletion: true,
            extraEnvironment: simulateRollback ? ["ECHO_UPDATER_TEST_FAIL_AFTER_BACKUP": "1"] : [:]
        )

        if simulateRollback {
            #expect(exitCode == 13)
            #expect(engine.installer.peekPendingReceipt() == nil)
        } else {
            #expect(exitCode == 0)
            #expect(engine.installer.peekPendingReceipt() == receipt)
        }
    }

    @Test("Swapper strips stray top-level com.apple.FinderInfo and preserves strict codesign")
    func swapperStripsFinderInfoOnSwap() throws {
        let v160 = try SignedTestFixture.create(version: "1.6.0", build: 160)
        let v161 = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer {
            v160.cleanup()
            v161.cleanup()
        }

        let fm = FileManager.default
        let targetApp = v160.tempRoot.appendingPathComponent("Target.app", isDirectory: true)
        try fm.copyItem(at: v160.appURL, to: targetApp)

        let updatesRoot = v160.tempRoot.appendingPathComponent("updates-finderinfo", isDirectory: true)
        let stageDir = updatesRoot.appendingPathComponent("stage-fi", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let stagedApp = stageDir.appendingPathComponent("Echooooo.app", isDirectory: true)
        try fm.copyItem(at: v161.appURL, to: stagedApp)

        // Attach a synthetic 32-byte FinderInfo xattr on the staged app root
        let setAttr = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/xattr",
            arguments: ["-wx", "com.apple.FinderInfo", String(repeating: "00", count: 32), stagedApp.path]
        )
        #expect(setAttr.exitCode == 0, "Failed to attach test FinderInfo: \(setAttr.combinedOutput)")

        let installer = EchoUpdateInstaller(
            updatesRootURL: updatesRoot,
            logFileURL: v160.tempRoot.appendingPathComponent("fi-updater.log")
        )
        let exitCode = try installer.launchDetachedSwapper(
            stagedAppURL: stagedApp,
            targetAppURL: targetApp,
            cleanupRootURL: stageDir,
            waitPID: 0,
            relaunch: false,
            waitForCompletion: true
        )
        #expect(exitCode == 0)

        let checkAttr = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/xattr",
            arguments: ["-p", "com.apple.FinderInfo", targetApp.path]
        )
        #expect(checkAttr.exitCode != 0, "Expected com.apple.FinderInfo to be stripped after swap")

        let csVerify = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", targetApp.path]
        )
        #expect(csVerify.exitCode == 0)
    }

    @Test("Swapper updates existing bundle in place preserving root inode and rolls back on codesign failure")
    func swapperPreservesRootInodeAndRollsBackOnInvalidSignature() throws {
        let v160 = try SignedTestFixture.create(version: "1.6.0", build: 160)
        let v161 = try SignedTestFixture.create(version: "1.6.1", build: 161)
        defer {
            v160.cleanup()
            v161.cleanup()
        }

        let fm = FileManager.default
        let targetApp = v160.tempRoot.appendingPathComponent("InPlaceTarget.app", isDirectory: true)
        try fm.copyItem(at: v160.appURL, to: targetApp)
        let originalInode = (try fm.attributesOfItem(atPath: targetApp.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        #expect(originalInode != nil)

        let updatesRoot = v160.tempRoot.appendingPathComponent("updates-inplace", isDirectory: true)
        let installer = EchoUpdateInstaller(
            updatesRootURL: updatesRoot,
            logFileURL: v160.tempRoot.appendingPathComponent("inplace-updater.log")
        )

        // 1. Privileged + writable swapper source must both use in-place ditto backup, rsync -ac Contents/, and codesign rollback
        let script = EchoUpdateInstaller.swapperScriptSource
        #expect(script.contains("/usr/bin/ditto --norsrc \"$TARGET_APP\" \"$BACKUP_APP\""))
        #expect(script.contains("/usr/bin/rsync -ac --delete \"$STAGED_APP/Contents/\" \"$TARGET_APP/Contents/\""))
        #expect(script.contains("/usr/bin/codesign --verify --deep --strict \"$TARGET_APP\""))
        #expect(script.contains("/usr/bin/rsync -ac --delete \"$BACKUP_APP/Contents/\" \"$TARGET_APP/Contents/\""))
        #expect(script.contains("/usr/bin/ditto --norsrc \"$TARGET\" \"$BACKUP\""))
        #expect(script.contains("/usr/bin/rsync -ac --delete \"$STAGED/Contents/\" \"$TARGET/Contents/\""))
        #expect(script.contains("/usr/bin/codesign --verify --deep --strict \"$TARGET\""))
        #expect(script.contains("/usr/bin/rsync -ac --delete \"$BACKUP/Contents/\" \"$TARGET/Contents/\""))

        // 2. Tampered staged bundle fails codesign verification and rolls back in place (inode + v1.6.0 preserved)
        let badStage = updatesRoot.appendingPathComponent("stage-bad", isDirectory: true)
        try fm.createDirectory(at: badStage, withIntermediateDirectories: true)
        let badStagedApp = badStage.appendingPathComponent("Echooooo.app", isDirectory: true)
        try fm.copyItem(at: v161.appURL, to: badStagedApp)
        let execURL = badStagedApp.appendingPathComponent("Contents/MacOS/EchoBeanMac")
        var tampered = try Data(contentsOf: execURL)
        tampered.append(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        try tampered.write(to: execURL)
        try installer.writePendingReceipt(UpdateReceipt(
            fromVersion: "1.6.0", fromBuild: 160, toVersion: "1.6.1", toBuild: 161,
            releaseTitle: "Tampered Test", highlights: []
        ))

        let badExit = try installer.launchDetachedSwapper(
            stagedAppURL: badStagedApp,
            targetAppURL: targetApp,
            cleanupRootURL: badStage,
            waitPID: 0,
            relaunch: false,
            waitForCompletion: true
        )
        #expect(badExit == 15)
        let inodeAfterRollback = (try fm.attributesOfItem(atPath: targetApp.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        #expect(inodeAfterRollback == originalInode)
        let plistAfterRollback = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist")),
            format: nil
        ) as! [String: Any]
        #expect((plistAfterRollback["CFBundleShortVersionString"] as? String) == "1.6.0")
        #expect(installer.peekPendingReceipt() == nil)
        let csAfterRollback = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", targetApp.path]
        )
        #expect(csAfterRollback.exitCode == 0)

        // 3. Valid upgrade replaces Contents/ in place and keeps the exact same root inode
        let goodStage = updatesRoot.appendingPathComponent("stage-good", isDirectory: true)
        try fm.createDirectory(at: goodStage, withIntermediateDirectories: true)
        let goodStagedApp = goodStage.appendingPathComponent("Echooooo.app", isDirectory: true)
        try fm.copyItem(at: v161.appURL, to: goodStagedApp)

        let goodExit = try installer.launchDetachedSwapper(
            stagedAppURL: goodStagedApp,
            targetAppURL: targetApp,
            cleanupRootURL: goodStage,
            waitPID: 0,
            relaunch: false,
            waitForCompletion: true
        )
        #expect(goodExit == 0)
        let inodeAfterUpgrade = (try fm.attributesOfItem(atPath: targetApp.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        #expect(inodeAfterUpgrade == originalInode)
        let plistAfterUpgrade = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist")),
            format: nil
        ) as! [String: Any]
        #expect((plistAfterUpgrade["CFBundleShortVersionString"] as? String) == "1.6.1")
        let csAfterUpgrade = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", targetApp.path]
        )
        #expect(csAfterUpgrade.exitCode == 0)
    }

    @Test("TeamIdentifier upgrade verifier allows adhoc -> TeamID and TeamID -> TeamID, rejects mismatches")
    func teamIdentifierUpgradePaths() throws {
        // Dynamically discover local Apple Development identity if present (never hardcode personal certs)
        let identRes = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/security",
            arguments: ["find-identity", "-v", "-p", "codesigning"]
        )
        let pattern = try NSRegularExpression(pattern: #""(Apple Development:[^"]+)""#)
        let range = NSRange(identRes.stdout.startIndex..<identRes.stdout.endIndex, in: identRes.stdout)
        guard let match = pattern.firstMatch(in: identRes.stdout, range: range),
              let idRange = Range(match.range(at: 1), in: identRes.stdout) else {
            return
        }
        let identity = String(identRes.stdout[idRange])

        let fixture = try SignedTestFixture.create(version: "1.6.1", build: 161, signBundle: false)
        defer { fixture.cleanup() }

        let cs = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/codesign",
            arguments: ["--force", "--options", "runtime", "--sign", identity, fixture.appURL.path]
        )
        #expect(cs.exitCode == 0, "Failed to sign fixture with local Apple Development identity: \(cs.combinedOutput)")

        guard let signedTeamID = UpdateSecurityVerifier.queryTeamIdentifier(for: fixture.appURL) else {
            Issue.record("Expected non-nil TeamIdentifier on Apple Development signed bundle")
            return
        }

        let fm = FileManager.default
        let signedZip = fixture.tempRoot.appendingPathComponent("signed-dev.zip")
        let ditto = UpdateSecurityVerifier.runProcessSync(
            executable: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", fixture.appURL.path, signedZip.path]
        )
        #expect(ditto.exitCode == 0)

        let shaBytes = try UpdateSecurityVerifier.computeStreamingSHA256(fileURL: signedZip)
        let shaHex = shaBytes.map { String(format: "%02x", $0) }.joined()
        let sig = try fixture.privateKey.signature(for: shaBytes).base64EncodedString()
        let size = ((try fm.attributesOfItem(atPath: signedZip.path))[.size] as? NSNumber)?.int64Value ?? 0
        let manifest = UpdateManifest(
            version: "1.6.1",
            build: 161,
            publishedAt: "2026-12-25T00:00:00Z",
            releaseTitle: "TeamID Test",
            highlights: [],
            asset: UpdateAsset(
                filename: "signed-dev.zip",
                sizeBytes: size,
                sha256: shaHex,
                ed25519Sig: sig,
                urls: ["https://example.com/signed-dev.zip"]
            )
        )

        // 1. adhoc (currentTeamIdentifier: nil) -> TeamID MUST pass
        let adhocUpgrade = try UpdateSecurityVerifier.extractAndVerifyAppBundle(
            archiveURL: signedZip,
            manifest: manifest,
            stagingRootURL: fixture.tempRoot.appendingPathComponent("stage-adhoc-to-team", isDirectory: true),
            currentTeamIdentifier: nil,
            verifyCodeSignature: true
        )
        #expect(adhocUpgrade.teamIdentifier == signedTeamID)

        // 2. TeamID -> same TeamID MUST pass
        let sameTeamUpgrade = try UpdateSecurityVerifier.extractAndVerifyAppBundle(
            archiveURL: signedZip,
            manifest: manifest,
            stagingRootURL: fixture.tempRoot.appendingPathComponent("stage-team-to-team", isDirectory: true),
            currentTeamIdentifier: signedTeamID,
            verifyCodeSignature: true
        )
        #expect(sameTeamUpgrade.teamIdentifier == signedTeamID)

        // 3. TeamID -> different TeamID MUST fail
        #expect(throws: UpdateError.teamIdentifierMismatch(expected: "OTHER00000", actual: signedTeamID)) {
            _ = try UpdateSecurityVerifier.extractAndVerifyAppBundle(
                archiveURL: signedZip,
                manifest: manifest,
                stagingRootURL: fixture.tempRoot.appendingPathComponent("stage-team-mismatch", isDirectory: true),
                currentTeamIdentifier: "OTHER00000",
                verifyCodeSignature: true
            )
        }

        // 4. TeamID -> adhoc MUST fail
        let adhocFixture = try SignedTestFixture.create(version: "1.6.1", build: 161, signBundle: true)
        defer { adhocFixture.cleanup() }
        let (adhocManifest, _, _) = try adhocFixture.makeSignedManifest(
            version: "1.6.1",
            build: 161,
            assetURLs: ["https://example.com/adhoc.zip"]
        )
        #expect(throws: UpdateError.teamIdentifierMismatch(expected: signedTeamID, actual: "未签名")) {
            _ = try UpdateSecurityVerifier.extractAndVerifyAppBundle(
                archiveURL: adhocFixture.zipURL,
                manifest: adhocManifest,
                stagingRootURL: fixture.tempRoot.appendingPathComponent("stage-team-to-adhoc", isDirectory: true),
                currentTeamIdentifier: signedTeamID,
                verifyCodeSignature: true
            )
        }
    }

    @Test("HTTP 404 feed returns friendly upToDate(nil), fails over to healthy mirror, and never masks signature errors")
    func feedNotPublished404Handling() async throws {
        let fixture = try SignedTestFixture.create(version: "1.6.2", build: 162)
        defer { fixture.cleanup() }

        let (_, manifestBytes, manifestSig) = try fixture.makeSignedManifest(
            version: "1.6.2",
            build: 162,
            assetURLs: ["https://github.com/zujianzhao4-coder/Echooooo/releases/download/v1.6.2/Echooooo-macOS-arm64.zip"]
        )
        var tamperedBytes = manifestBytes
        tamperedBytes[tamperedBytes.count / 2] ^= 0x01

        let server = try LocalMockHTTPServer(routes: [
            "/healthy/latest-mac.json": .init(status: 200, body: manifestBytes, headers: [:]),
            "/healthy/latest-mac.json.sig": .init(status: 200, body: Data(manifestSig.utf8), headers: [:]),
            "/tampered/latest-mac.json": .init(status: 200, body: tamperedBytes, headers: [:]),
            "/tampered/latest-mac.json.sig": .init(status: 200, body: Data(manifestSig.utf8), headers: [:])
        ])
        defer { server.stop() }

        let suiteName = "echobean.updater.404.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = UpdatePreferences(defaults: defaults)

        let missingURL = URL(string: "\(server.baseURL.absoluteString)/missing/latest-mac.json")!
        let healthyURL = URL(string: "\(server.baseURL.absoluteString)/healthy/latest-mac.json")!
        let tamperedURL = URL(string: "\(server.baseURL.absoluteString)/tampered/latest-mac.json")!

        // 1. All feeds return 404 -> friendly .upToDate(latestKnownVersion: nil), NO thrown error
        let engine404 = EchoUpdateEngine(
            configuration: .init(
                currentVersion: "1.6.1",
                currentBuild: 10601,
                publicKeyOverrideBase64: fixture.publicKeyBase64,
                feedURLsOverride: [missingURL],
                allowLocalhost: true
            ),
            preferences: prefs
        )
        let outcome404 = try await engine404.checkForUpdates(ignoreSkipped: true)
        #expect(outcome404 == .upToDate(latestKnownVersion: nil))
        #expect(prefs.lastCheckedAt != nil)

        // 2. Mirror 1 is 404, Mirror 2 is healthy -> failover succeeds and discovers update
        let engineFailover = EchoUpdateEngine(
            configuration: .init(
                currentVersion: "1.6.1",
                currentBuild: 10601,
                publicKeyOverrideBase64: fixture.publicKeyBase64,
                feedURLsOverride: [missingURL, healthyURL],
                allowLocalhost: true
            ),
            preferences: prefs
        )
        let outcomeFailover = try await engineFailover.checkForUpdates(ignoreSkipped: true)
        guard case .updateAvailable(let found) = outcomeFailover else {
            Issue.record("Expected failover from 404 mirror to healthy mirror, got \(outcomeFailover)")
            return
        }
        #expect(found.version == "1.6.2")

        // 3. Mirror 1 is 404, Mirror 2 has tampered signature -> MUST throw invalidManifestSignature
        let engineTampered = EchoUpdateEngine(
            configuration: .init(
                currentVersion: "1.6.1",
                currentBuild: 10601,
                publicKeyOverrideBase64: fixture.publicKeyBase64,
                feedURLsOverride: [missingURL, tamperedURL],
                allowLocalhost: true
            ),
            preferences: prefs
        )
        do {
            _ = try await engineTampered.checkForUpdates(ignoreSkipped: true)
            Issue.record("Expected invalidManifestSignature when mirror 2 is tampered")
        } catch let err as UpdateError {
            #expect(err == .invalidManifestSignature)
        }
    }
}
