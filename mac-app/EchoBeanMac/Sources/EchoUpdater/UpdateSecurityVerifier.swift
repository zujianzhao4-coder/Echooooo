import CryptoKit
import Darwin
import Foundation

public struct VerifiedBundleInfo: Equatable, Sendable {
    public let appURL: URL
    public let bundleIdentifier: String
    public let shortVersion: String
    public let buildNumber: Int
    public let teamIdentifier: String?
}

public enum UpdateSecurityVerifier {
    // MARK: - URL & SSRF Validation

    /// Strict fail-closed URL validator for manifests, downloads, and redirect hops.
    /// Production mode requires HTTPS and blocks loopback, RFC1918, link-local, CGNAT,
    /// non-canonical IP literals (`0177.0.0.1`, `0x7f000001`, `127.1`), literal `198.18.0.0/15`,
    /// IPv6 zone IDs, and DNS rebinding to private/loopback IPs.
    /// Clash TUN Fake-IP compatibility: legitimate public hostnames whose DNS resolves to `198.18.0.0/15`
    /// are permitted, while literal `https://198.18.x.x/...` URLs are strictly blocked.
    /// Localhost HTTP (`http://127.0.0.1` / `http://[::1]` / `http://localhost`) is ONLY permitted when `allowLocalhost == true`
    /// (explicit test initializer or `ECHO_UPDATE_ALLOW_LOCALHOST_TEST=1`).
    public static func validateURL(
        _ url: URL,
        allowLocalhost: Bool = false,
        dnsResolver: ((String) -> [String])? = nil
    ) throws {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            throw UpdateError.insecureOrBlockedURL(url.absoluteString)
        }
        if url.user != nil || url.password != nil {
            throw UpdateError.insecureOrBlockedURL(url.absoluteString)
        }
        guard let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHost.isEmpty else {
            throw UpdateError.insecureOrBlockedURL(url.absoluteString)
        }

        // Reject IPv6 zone identifiers, embedded whitespace, control chars, or percent-encoding in host
        if rawHost.contains("%") || rawHost.contains(" ") || rawHost.rangeOfCharacter(from: .controlCharacters) != nil {
            throw UpdateError.insecureOrBlockedURL(url.absoluteString)
        }

        let unbracketed = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !unbracketed.isEmpty, !unbracketed.hasPrefix("."), !unbracketed.contains("..") else {
            throw UpdateError.insecureOrBlockedURL(url.absoluteString)
        }
        let host = unbracketed.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else {
            throw UpdateError.insecureOrBlockedURL(url.absoluteString)
        }

        if allowLocalhost && isExplicitLoopbackHost(host) && !unbracketed.hasSuffix(".") {
            guard scheme == "http" || scheme == "https" else {
                throw UpdateError.insecureOrBlockedURL(url.absoluteString)
            }
            return
        }

        // Strict HTTPS-only in production (and for all non-loopback hosts even in test mode)
        guard scheme == "https" else {
            throw UpdateError.insecureOrBlockedURL(url.absoluteString)
        }

        if isBlockedHostname(host) {
            throw UpdateError.insecureOrBlockedURL(url.absoluteString)
        }

        // Reject ALL non-canonical IPv4 literals (octal 0177.0.0.1, hex 0x7f000001, shorthand 127.1, integer 2130706433, numeric TLD)
        if isNonCanonicalOrMalformedIPv4Literal(host) {
            throw UpdateError.insecureOrBlockedURL(url.absoluteString)
        }

        // Literal canonical IPv4 / IPv6: block private, loopback, link-local, CGNAT, AND literal 198.18.0.0/15
        if isCanonicalIPLiteral(host) {
            if isPrivateOrSpecialIP(host, blockBenchmarkingRange: true) {
                throw UpdateError.insecureOrBlockedURL(url.absoluteString)
            }
            return
        }

        // Public DNS hostname must be multi-label (blocks single-label internal/cloud metadata names like `metadata`)
        guard host.contains(".") else {
            throw UpdateError.insecureOrBlockedURL(url.absoluteString)
        }

        // Guard against DNS rebinding to loopback / RFC1918 / link-local / cloud metadata IPs
        // Allow 198.18.0.0/15 ONLY when returned by DNS for a legitimate public hostname (Clash TUN Fake-IP compatibility)
        let resolvedIPs = dnsResolver?(host) ?? resolveHostAddresses(host)
        for resolvedIP in resolvedIPs {
            if isPrivateOrSpecialIP(resolvedIP, blockBenchmarkingRange: false) {
                throw UpdateError.insecureOrBlockedURL(url.absoluteString)
            }
        }
    }

    public static func isExplicitLoopbackHost(_ host: String) -> Bool {
        host == "127.0.0.1" || host == "::1" || host == "localhost"
    }

    private static func isBlockedHostname(_ host: String) -> Bool {
        if host == "localhost" || host == "localhost.localdomain" {
            return true
        }
        if host.hasSuffix(".local")
            || host.hasSuffix(".internal")
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".home.arpa")
            || host.hasSuffix(".localdomain") {
            return true
        }
        return false
    }

    private static func isCanonicalIPLiteral(_ host: String) -> Bool {
        if parseStrictCanonicalIPv4(host) != nil {
            return true
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return true
        }
        return false
    }

    /// Strict RFC-canonical dotted-quad IPv4 parser (exactly 4 decimal octets 0...255, NO leading zeros).
    /// Avoids Darwin's `inet_pton(AF_INET, ...)` quirk that parses octal `0177.0.0.1` as decimal `177.0.0.1`!
    private static func parseStrictCanonicalIPv4(_ host: String) -> UInt32? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var addr: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return nil
            }
            if part.count > 1 && part.first == "0" {
                // Leading zero (e.g., "0177", "00", "012") is non-canonical / octal-ambiguous!
                return nil
            }
            guard let octet = UInt32(part), octet <= 255 else {
                return nil
            }
            addr = (addr << 8) | octet
        }
        return addr
    }

    /// Detects octal (`0177.0.0.1`, `012.0.0.1`), hex (`0x7f000001`, `0x7f.0.0.1`), shorthand (`127.1`, `198.18.1`),
    /// decimal integer (`2130706433`), or malformed numeric-TLD IPv4 literals that bypass or confuse `inet_pton`.
    private static func isNonCanonicalOrMalformedIPv4Literal(_ host: String) -> Bool {
        // IPv6 contains ':' and is validated via inet_pton(AF_INET6)
        if host.contains(":") {
            var v6 = in6_addr()
            return inet_pton(AF_INET6, host, &v6) != 1
        }
        if parseStrictCanonicalIPv4(host) != nil {
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard let lastLabel = labels.last, !lastLabel.isEmpty else {
            return true
        }
        // RFC 1123 / ICANN: valid public TLDs are never purely numeric or 0x-hex.
        // Any host whose final label is numeric or 0x-hex (e.g., 127.1, 0177.0.0.1, 0x7f000001, 2130706433, 08.0.0.1)
        // is a non-canonical or malformed IPv4 literal and must be rejected.
        return isNumericOrHexToken(lastLabel)
    }

    private static func isNumericOrHexToken(_ token: Substring) -> Bool {
        guard !token.isEmpty else { return false }
        if token.hasPrefix("0x") || token.hasPrefix("0X") {
            let hexDigits = token.dropFirst(2)
            return !hexDigits.isEmpty && hexDigits.allSatisfy { $0.isHexDigit }
        }
        return token.allSatisfy { $0.isASCII && $0.isNumber }
    }

    public static func isPrivateOrSpecialIP(_ host: String, blockBenchmarkingRange: Bool = true) -> Bool {
        let stripped = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if stripped.contains("%") {
            return true
        }

        // Strict IPv4 check (rejects octal-ambiguous leading zeros fail-closed)
        if let addr = parseStrictCanonicalIPv4(stripped) {
            return isPrivateIPv4(addr, blockBenchmarkingRange: blockBenchmarkingRange)
        }
        if isNonCanonicalOrMalformedIPv4Literal(stripped) {
            return true
        }

        // IPv6 check
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, stripped, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
            guard bytes.count == 16 else { return true }

            // :: (unspecified) or ::1 (loopback)
            let first15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
            if first15Zero && (bytes[15] == 0 || bytes[15] == 1) {
                return true
            }
            // Unique local fc00::/7
            if (bytes[0] & 0xfe) == 0xfc {
                return true
            }
            // Link-local fe80::/10
            if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 {
                return true
            }
            // Multicast ff00::/8
            if bytes[0] == 0xff {
                return true
            }
            // Discard-only 100::/64
            if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<8].allSatisfy({ $0 == 0 }) {
                return true
            }
            // Documentation 2001:db8::/32
            if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 {
                return true
            }
            // IPv4-mapped IPv6 ::ffff:a.b.c.d
            let isMappedV4 = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
            if isMappedV4 {
                let mappedAddr = (UInt32(bytes[12]) << 24)
                    | (UInt32(bytes[13]) << 16)
                    | (UInt32(bytes[14]) << 8)
                    | UInt32(bytes[15])
                return isPrivateIPv4(mappedAddr, blockBenchmarkingRange: blockBenchmarkingRange)
            }
            // IPv4-compatible IPv6 ::a.b.c.d (deprecated)
            let isCompatV4 = bytes[0..<12].allSatisfy { $0 == 0 }
            if isCompatV4 {
                let compatAddr = (UInt32(bytes[12]) << 24)
                    | (UInt32(bytes[13]) << 16)
                    | (UInt32(bytes[14]) << 8)
                    | UInt32(bytes[15])
                return isPrivateIPv4(compatAddr, blockBenchmarkingRange: blockBenchmarkingRange)
            }
            // NAT64 well-known prefix 64:ff9b::/96
            let isNAT64 = bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b
                && bytes[4..<12].allSatisfy { $0 == 0 }
            if isNAT64 {
                let embeddedAddr = (UInt32(bytes[12]) << 24)
                    | (UInt32(bytes[13]) << 16)
                    | (UInt32(bytes[14]) << 8)
                    | UInt32(bytes[15])
                return isPrivateIPv4(embeddedAddr, blockBenchmarkingRange: blockBenchmarkingRange)
            }
            return false
        }

        return false
    }

    private static func isPrivateIPv4(_ addr: UInt32, blockBenchmarkingRange: Bool) -> Bool {
        let b0 = (addr >> 24) & 0xff
        let b1 = (addr >> 16) & 0xff
        let b2 = (addr >> 8) & 0xff
        // 0.0.0.0/8 (this network)
        if b0 == 0 { return true }
        // 10.0.0.0/8 (RFC1918)
        if b0 == 10 { return true }
        // 100.64.0.0/10 (CGNAT / Tailscale)
        if b0 == 100 && (b1 >= 64 && b1 <= 127) { return true }
        // 127.0.0.0/8 (loopback)
        if b0 == 127 { return true }
        // 169.254.0.0/16 (link-local / cloud metadata)
        if b0 == 169 && b1 == 254 { return true }
        // 172.16.0.0/12 (RFC1918)
        if b0 == 172 && (b1 >= 16 && b1 <= 31) { return true }
        // 192.0.0.0/24 (IETF protocol assignments) & 192.0.2.0/24 (TEST-NET-1)
        if b0 == 192 && b1 == 0 && (b2 == 0 || b2 == 2) { return true }
        // 192.168.0.0/16 (RFC1918)
        if b0 == 192 && b1 == 168 { return true }
        // 198.18.0.0/15 (RFC 2544 benchmarking / Clash TUN Fake-IP)
        if blockBenchmarkingRange && b0 == 198 && (b1 == 18 || b1 == 19) { return true }
        // 198.51.100.0/24 (TEST-NET-2) & 203.0.113.0/24 (TEST-NET-3)
        if b0 == 198 && b1 == 51 && b2 == 100 { return true }
        if b0 == 203 && b1 == 0 && b2 == 113 { return true }
        // 224.0.0.0/4 multicast & 240.0.0.0/4 reserved
        if b0 >= 224 { return true }
        return false
    }

    private static func resolveHostAddresses(_ host: String) -> [String] {
        // Skip DNS lookup for literal IPs (already validated above)
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1 {
            return []
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &result)
        guard status == 0, let head = result else {
            return []
        }
        defer { freeaddrinfo(head) }

        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let current = cursor {
            let family = current.pointee.ai_family
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if family == AF_INET, let sa = current.pointee.ai_addr {
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                if inet_ntop(AF_INET, &sin, &buffer, socklen_t(buffer.count)) != nil {
                    addresses.append(String(cString: buffer))
                }
            } else if family == AF_INET6, let sa = current.pointee.ai_addr {
                var sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                if inet_ntop(AF_INET6, &sin6, &buffer, socklen_t(buffer.count)) != nil {
                    addresses.append(String(cString: buffer))
                }
            }
            cursor = current.pointee.ai_next
        }
        return addresses
    }

    // MARK: - Cryptographic Verification (Ed25519 + Streaming SHA-256)

    public static func verifyManifestSignature(
        manifestData: Data,
        signatureBase64: String,
        publicKey: Curve25519.Signing.PublicKey
    ) throws {
        let trimmed = signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw UpdateError.signatureMissing
        }
        guard let sigData = Data(base64Encoded: trimmed), sigData.count == 64 else {
            throw UpdateError.invalidManifestSignature
        }
        guard publicKey.isValidSignature(sigData, for: manifestData) else {
            throw UpdateError.invalidManifestSignature
        }
    }

    public static func decodeAndValidateManifest(
        manifestData: Data,
        signatureBase64: String,
        publicKey: Curve25519.Signing.PublicKey
    ) throws -> UpdateManifest {
        // Step 1: Fail-closed Ed25519 verification BEFORE trusting or parsing any JSON field
        try verifyManifestSignature(
            manifestData: manifestData,
            signatureBase64: signatureBase64,
            publicKey: publicKey
        )

        let manifest: UpdateManifest
        do {
            manifest = try JSONDecoder().decode(UpdateManifest.self, from: manifestData)
        } catch {
            throw UpdateError.invalidManifestSchema("无法解析更新清单")
        }

        guard manifest.schemaVersion == 1 else {
            throw UpdateError.invalidManifestSchema("不支持的清单协议版本 \(manifest.schemaVersion)")
        }
        guard SemanticVersion(string: manifest.version) != nil, manifest.build > 0 else {
            throw UpdateError.invalidManifestSchema("版本号或构建号无效")
        }
        let shaTrimmed = manifest.asset.sha256.trimmingCharacters(in: .whitespacesAndNewlines)
        let sigTrimmed = manifest.asset.ed25519Sig.trimmingCharacters(in: .whitespacesAndNewlines)
        guard manifest.asset.sizeBytes > 0,
              shaTrimmed.count == 64,
              shaTrimmed.allSatisfy({ $0.isHexDigit }),
              !sigTrimmed.isEmpty,
              !manifest.asset.urls.isEmpty else {
            throw UpdateError.invalidManifestSchema("安装包元数据不完整")
        }
        return manifest
    }

    public static func verifyArchive(
        fileURL: URL,
        expectedSize: Int64,
        expectedSHA256Hex: String,
        signatureBase64: String,
        publicKey: Curve25519.Signing.PublicKey
    ) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        guard actualSize == expectedSize else {
            throw UpdateError.archiveSizeMismatch(expected: expectedSize, actual: actualSize)
        }

        let digestBytes = try computeStreamingSHA256(fileURL: fileURL)
        let actualHex = digestBytes.map { String(format: "%02x", $0) }.joined()
        guard actualHex.caseInsensitiveCompare(expectedSHA256Hex.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame else {
            throw UpdateError.archiveChecksumMismatch
        }

        let trimmedSig = signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sigData = Data(base64Encoded: trimmedSig),
              sigData.count == 64,
              publicKey.isValidSignature(sigData, for: digestBytes) else {
            throw UpdateError.invalidArchiveSignature
        }
    }

    public static func computeStreamingSHA256(fileURL: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        let chunkSize = 1_048_576 // 1 MiB
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: chunkSize) ?? Data()
            } catch {
                throw error
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }

    // MARK: - OS & Architecture Compatibility

    public static func isMacOSCompatible(
        minMacOS: String,
        current: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        let trimmed = minMacOS.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRequired: String
        if let singleMajor = Int(trimmed), singleMajor > 0 {
            normalizedRequired = "\(singleMajor).0.0"
        } else {
            normalizedRequired = trimmed
        }
        guard let required = SemanticVersion(string: normalizedRequired),
              let cur = SemanticVersion(string: "\(current.majorVersion).\(current.minorVersion).\(current.patchVersion)") else {
            // Fail closed on unparseable minimum OS requirement
            return false
        }
        return cur >= required
    }

    public static func isArchitectureCompatible(arch: String) -> Bool {
        let normalized = arch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "universal" || normalized == "universal2" {
            return true
        }
        #if arch(arm64)
        return normalized == "arm64"
        #elseif arch(x86_64)
        return normalized == "x86_64"
        #else
        return false
        #endif
    }

    // MARK: - Safe Extraction, Bundle & Codesign Verification

    public static func extractAndVerifyAppBundle(
        archiveURL: URL,
        manifest: UpdateManifest,
        stagingRootURL: URL,
        expectedBundleID: String = UpdateTrustAnchor.expectedBundleIdentifier,
        currentTeamIdentifier: String? = nil,
        verifyCodeSignature: Bool = true
    ) throws -> VerifiedBundleInfo {
        let fm = FileManager.default
        if fm.fileExists(atPath: stagingRootURL.path) {
            try fm.removeItem(at: stagingRootURL)
        }
        try fm.createDirectory(
            at: stagingRootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagingRootURL.path)

        let extractDir = stagingRootURL.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(
            at: extractDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        // Pre-validate ZIP entry paths BEFORE extraction (zip-slip defense-in-depth)
        try verifyZipArchiveEntryPaths(archiveURL: archiveURL)

        // Extract with ditto to preserve Mach-O permissions, extended attrs, and bundled Python symlinks
        let dittoResult = runProcessSync(
            executable: "/usr/bin/ditto",
            arguments: ["-x", "-k", archiveURL.path, extractDir.path]
        )
        guard dittoResult.exitCode == 0 else {
            throw UpdateError.extractionFailed("安装包解压失败，请重新下载后重试")
        }

        // Validate NO symlink escapes extractDir (zip-slip / symlink-escape protection)
        try verifyNoEscapingSymlinks(inside: extractDir)

        // Ensure strictly ONE top-level .app directory bundle (ignoring __MACOSX metadata dir if any)
        let topEntries = try fm.contentsOfDirectory(
            at: extractDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ).filter { $0.lastPathComponent != "__MACOSX" && $0.lastPathComponent != ".DS_Store" }

        let appBundles = topEntries.filter { $0.pathExtension.lowercased() == "app" }
        guard topEntries.count == 1, appBundles.count == 1, let appURL = appBundles.first else {
            throw UpdateError.invalidBundleStructure("期望包含 1 个独立 .app 应用包，实际找到 \(topEntries.count) 项")
        }
        let appResourceValues = try appURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard appResourceValues.isDirectory == true, appResourceValues.isSymbolicLink != true else {
            throw UpdateError.invalidBundleStructure("应用包根目录结构无效")
        }

        // Verify Info.plist fields
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard fm.fileExists(atPath: plistURL.path),
              let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            throw UpdateError.invalidBundleStructure("缺少有效的 Contents/Info.plist")
        }

        let actualBundleID = (plist["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard actualBundleID == expectedBundleID else {
            throw UpdateError.bundleIdentifierMismatch(expected: expectedBundleID, actual: actualBundleID)
        }

        let actualVersion = (plist["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let actualBuildStr = (plist["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let actualBuild = Int(actualBuildStr) ?? -1
        guard actualVersion == manifest.version, actualBuild == manifest.build else {
            throw UpdateError.bundleVersionMismatch(
                expected: "\(manifest.version) (\(manifest.build))",
                actual: "\(actualVersion) (\(actualBuildStr))"
            )
        }

        guard let executableName = plist["CFBundleExecutable"] as? String,
              !executableName.isEmpty,
              !executableName.contains("/"),
              !executableName.contains("\\"),
              executableName != ".",
              executableName != ".." else {
            throw UpdateError.invalidBundleStructure("缺少有效的 CFBundleExecutable 定义")
        }
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let executableURL = macOSDir.appendingPathComponent(executableName)
        let canonicalMacOSPrefix = macOSDir.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let resolvedExecPath = executableURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedExecPath.hasPrefix(canonicalMacOSPrefix),
              fm.isExecutableFile(atPath: executableURL.path) else {
            throw UpdateError.invalidBundleStructure("主程序二进制文件缺失或不可执行")
        }

        var stagedTeamID: String? = nil
        if verifyCodeSignature {
            let verifyRes = runProcessSync(
                executable: "/usr/bin/codesign",
                arguments: ["--verify", "--deep", "--strict", appURL.path]
            )
            guard verifyRes.exitCode == 0 else {
                throw UpdateError.codeSignatureInvalid("应用签名完整性校验未通过")
            }

            stagedTeamID = queryTeamIdentifier(for: appURL)
            if let expectedTeam = normalizedTeamIdentifier(currentTeamIdentifier) {
                let actualTeam = normalizedTeamIdentifier(stagedTeamID)
                guard actualTeam == expectedTeam else {
                    throw UpdateError.teamIdentifierMismatch(expected: expectedTeam, actual: actualTeam ?? "未签名")
                }
            }
        }

        return VerifiedBundleInfo(
            appURL: appURL,
            bundleIdentifier: actualBundleID,
            shortVersion: actualVersion,
            buildNumber: actualBuild,
            teamIdentifier: normalizedTeamIdentifier(stagedTeamID)
        )
    }

    public static func verifyZipArchiveEntryPaths(archiveURL: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/zipinfo") else {
            return
        }
        let res = runProcessSync(
            executable: "/usr/bin/zipinfo",
            arguments: ["-1", archiveURL.path]
        )
        guard res.exitCode == 0 else {
            throw UpdateError.extractionFailed("更新压缩包格式损坏或不受支持")
        }
        for rawLine in res.stdout.split(whereSeparator: \.isNewline) {
            let entry = String(rawLine)
            if entry.isEmpty { continue }
            if entry.hasPrefix("/") || entry.hasPrefix("\\") || entry.contains("\0") {
                throw UpdateError.unsafeArchiveSymlink(entry)
            }
            let components = entry.split(separator: "/")
            if components.contains("..") {
                throw UpdateError.unsafeArchiveSymlink(entry)
            }
        }
    }

    public static func verifyNoEscapingSymlinks(inside rootURL: URL) throws {
        let fm = FileManager.default
        let canonicalRootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRoot = canonicalRootURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        guard let enumerator = fm.enumerator(
            at: canonicalRootURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            return
        }

        for case let itemURL as URL in enumerator {
            let values = try itemURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values.isSymbolicLink == true else { continue }
            let destination = try fm.destinationOfSymbolicLink(atPath: itemURL.path)
            // Portable .app bundles must never contain absolute symlinks
            if destination.hasPrefix("/") {
                throw UpdateError.unsafeArchiveSymlink(itemURL.lastPathComponent)
            }
            let lexicalTarget = itemURL.deletingLastPathComponent()
                .appendingPathComponent(destination)
                .standardizedFileURL
            let lexicalPath = lexicalTarget.path
            if lexicalPath != canonicalRoot && !lexicalPath.hasPrefix(rootPrefix) {
                throw UpdateError.unsafeArchiveSymlink(itemURL.lastPathComponent)
            }
            let resolvedPath = lexicalTarget.resolvingSymlinksInPath().standardizedFileURL.path
            if resolvedPath != canonicalRoot && !resolvedPath.hasPrefix(rootPrefix) {
                throw UpdateError.unsafeArchiveSymlink(itemURL.lastPathComponent)
            }
        }
    }

    public static func queryTeamIdentifier(for bundleURL: URL) -> String? {
        let res = runProcessSync(
            executable: "/usr/bin/codesign",
            arguments: ["-dv", "--verbose=4", bundleURL.path]
        )
        for line in res.combinedOutput.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("TeamIdentifier=") {
                let value = String(trimmed.dropFirst("TeamIdentifier=".count))
                return normalizedTeamIdentifier(value)
            }
        }
        return nil
    }

    public static func normalizedTeamIdentifier(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "not set" {
            return nil
        }
        return trimmed
    }

    internal struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        var combinedOutput: String {
            [stdout, stderr]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }
    }

    internal static func runProcessSync(executable: String, arguments: [String]) -> ProcessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            // Drain stdout and stderr concurrently to avoid pipe-buffer deadlocks (>64 KB)
            let group = DispatchGroup()
            let lock = NSLock()
            var outData = Data()
            var errData = Data()

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                lock.withLock { outData = data }
                group.leave()
            }

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                lock.withLock { errData = data }
                group.leave()
            }

            proc.waitUntilExit()
            group.wait()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()

            return ProcessResult(
                exitCode: proc.terminationStatus,
                stdout: String(data: outData, encoding: .utf8) ?? "",
                stderr: String(data: errData, encoding: .utf8) ?? ""
            )
        } catch {
            return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }
    }
}
