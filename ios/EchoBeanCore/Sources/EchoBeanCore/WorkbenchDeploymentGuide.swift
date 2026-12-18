import Foundation

public enum WorkbenchAvailabilityState: Equatable, Sendable {
    case connectedHealthy
    case connectedNeedsSetup(missingComponents: [String])
    case needsPairing(serviceName: String)
    case notDetectedOnLAN
}

public struct WorkbenchEnvironmentSnapshot: Equatable, Sendable {
    public let version: String
    public let runtimeMode: String
    public let asrReady: Bool
    public let ffmpegReady: Bool
    public let ytDlpReady: Bool

    public init(
        version: String,
        runtimeMode: String,
        asrReady: Bool,
        ffmpegReady: Bool,
        ytDlpReady: Bool
    ) {
        self.version = version
        self.runtimeMode = runtimeMode
        self.asrReady = asrReady
        self.ffmpegReady = ffmpegReady
        self.ytDlpReady = ytDlpReady
    }

    public var missingComponents: [String] {
        var missing: [String] = []
        if !ffmpegReady { missing.append("ffmpeg") }
        if !asrReady { missing.append("sensevoice_model") }
        if !ytDlpReady { missing.append("yt_dlp") }
        return missing
    }

    public var missingRequiredComponents: [String] {
        var missing: [String] = []
        if !ffmpegReady { missing.append("ffmpeg") }
        if !asrReady { missing.append("sensevoice_model") }
        return missing
    }
}

public enum WorkbenchDeploymentSpec {
    public static let releasesPageURL = URL(string: "https://github.com/zujianzhao4-coder/Echooooo/releases/latest")!
    public static let macDmgDownloadURL = URL(string: "https://github.com/zujianzhao4-coder/Echooooo/releases/latest/download/Echooooo-macOS-arm64.dmg")!
    public static let homebrewInstallCommand = "curl -fL https://github.com/zujianzhao4-coder/Echooooo/releases/latest/download/Echooooo-macOS-arm64.dmg -o ~/Downloads/Echooooo.dmg && open ~/Downloads/Echooooo.dmg"
    public static let sourceDeployCommand =
        "git clone https://github.com/zujianzhao4-coder/Echooooo.git && cd Echooooo && python3 -m venv .venv && ./.venv/bin/pip install -r backend/requirements.txt && ./.venv/bin/python -m backend"

    public static func evaluateAvailability(
        isConnected: Bool,
        discoveredServiceNames: [String],
        needsPairingServiceName: String?,
        environment: WorkbenchEnvironmentSnapshot?
    ) -> WorkbenchAvailabilityState {
        if isConnected {
            let missing = environment?.missingRequiredComponents ?? []
            return missing.isEmpty ? .connectedHealthy : .connectedNeedsSetup(missingComponents: missing)
        }
        if let name = needsPairingServiceName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .needsPairing(serviceName: name)
        }
        if let first = discoveredServiceNames.first, !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .needsPairing(serviceName: first)
        }
        return .notDetectedOnLAN
    }
}
