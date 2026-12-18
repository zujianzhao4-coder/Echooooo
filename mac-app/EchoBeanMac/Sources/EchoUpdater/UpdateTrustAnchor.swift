import CryptoKit
import Foundation

/// Cryptographic trust anchor and default release feed configuration for Echooooo macOS OTA updates.
///
/// Only the raw 32-byte Ed25519 PUBLIC key is embedded here. The corresponding private key lives strictly
/// outside the repository (`~/.config/echobean/release_ed25519.key` chmod 0600 or CI secret).
public enum UpdateTrustAnchor {
    public static let githubRepoSlug = "zujianzhao4-coder/Echooooo"
    public static let expectedBundleIdentifier = "com.echobean.mac"

    // ECHO_UPDATE_PUBLIC_KEY_BEGIN
    public static let pinnedPublicKeyBase64 = "ahJ0MYSB3Vk2UHTa+GMhJmDS44kxF8ohktnMFfXmaEc="
    // ECHO_UPDATE_PUBLIC_KEY_END

    public static let defaultStableFeedURLStrings: [String] = [
        "https://github.com/zujianzhao4-coder/Echooooo/releases/latest/download/latest-mac.json"
    ]

    public static let defaultBetaFeedURLStrings: [String] = [
        "https://github.com/zujianzhao4-coder/Echooooo/releases/download/beta/latest-mac.json",
        "https://github.com/zujianzhao4-coder/Echooooo/releases/latest/download/latest-mac.json"
    ]

    /// Resolves the Ed25519 verification public key.
    /// Production calls always use the compile-time pinned public key; `overrideBase64` is strictly for tests.
    public static func publicKey(overrideBase64: String? = nil) throws -> Curve25519.Signing.PublicKey {
        let rawBase64 = (overrideBase64 ?? pinnedPublicKeyBase64)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawBase64.isEmpty,
              let keyData = Data(base64Encoded: rawBase64),
              keyData.count == 32 else {
            throw UpdateError.invalidTrustAnchor
        }
        // Reject all-zero placeholder keys fail-closed
        if keyData.allSatisfy({ $0 == 0 }) {
            throw UpdateError.invalidTrustAnchor
        }
        do {
            return try Curve25519.Signing.PublicKey(rawRepresentation: keyData)
        } catch {
            throw UpdateError.invalidTrustAnchor
        }
    }

    /// Reads optional feed URLs declared in Info.plist (`EchoUpdateFeedURLs` / `EchoUpdateBetaFeedURLs`).
    public static func bundleConfiguredFeedURLs(
        channel: UpdateChannel,
        bundle: Bundle = .main
    ) -> [URL] {
        let key = channel == .beta ? "EchoUpdateBetaFeedURLs" : "EchoUpdateFeedURLs"
        guard let list = bundle.object(forInfoDictionaryKey: key) as? [String] else {
            return []
        }
        return list.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URL(string: trimmed)
        }
    }
}
