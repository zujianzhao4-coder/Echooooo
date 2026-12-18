import Foundation

// MARK: - Extensible Environment Detection & Deployment Contract

enum EnvironmentItemStatus: String, Codable, Equatable, Sendable {
    case ready
    case missing
    case degraded
    case deploying
    case error

    init(rawOrUnknown raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ready", "ok":
            self = .ready
        case "missing":
            self = .missing
        case "degraded", "warning", "warn":
            self = .degraded
        case "deploying", "downloading":
            self = .deploying
        default:
            self = .error
        }
    }
}

struct EnvironmentDeployMethodSpec: Codable, Identifiable, Equatable, Sendable {
    let method: String
    let label: String
    let description: String
    let automated: Bool
    let actionType: String
    let command: String
    let downloadURL: String
    let mirrorURLs: [String]
    let sizeMB: Double?

    var id: String { method }

    enum CodingKeys: String, CodingKey {
        case method, label, description, automated, command
        case actionType = "action_type"
        case downloadURL = "download_url"
        case mirrorURLs = "mirror_urls"
        case sizeMB = "size_mb"
    }

    init(
        method: String,
        label: String,
        description: String,
        automated: Bool = true,
        actionType: String = "auto_deploy",
        command: String = "",
        downloadURL: String = "",
        mirrorURLs: [String] = [],
        sizeMB: Double? = nil
    ) {
        self.method = method
        self.label = label
        self.description = description
        self.automated = automated
        self.actionType = actionType
        self.command = command
        self.downloadURL = downloadURL
        self.mirrorURLs = mirrorURLs
        self.sizeMB = sizeMB
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        method = try c.decodeIfPresent(String.self, forKey: .method) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        automated = try c.decodeIfPresent(Bool.self, forKey: .automated) ?? false
        actionType = try c.decodeIfPresent(String.self, forKey: .actionType) ?? (automated ? "auto_deploy" : "open_external")
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        downloadURL = try c.decodeIfPresent(String.self, forKey: .downloadURL) ?? ""
        mirrorURLs = try c.decodeIfPresent([String].self, forKey: .mirrorURLs) ?? []
        sizeMB = try c.decodeIfPresent(Double.self, forKey: .sizeMB)
    }
}

struct EnvironmentDeployJobState: Codable, Equatable, Sendable {
    let deploying: Bool
    let progressPct: Double
    let method: String
    let message: String
    let error: String

    enum CodingKeys: String, CodingKey {
        case deploying, method, message, error
        case progressPct = "progress_pct"
    }

    static let idle = EnvironmentDeployJobState(
        deploying: false,
        progressPct: 0,
        method: "",
        message: "",
        error: ""
    )

    init(
        deploying: Bool,
        progressPct: Double,
        method: String,
        message: String,
        error: String
    ) {
        self.deploying = deploying
        self.progressPct = progressPct
        self.method = method
        self.message = message
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deploying = try c.decodeIfPresent(Bool.self, forKey: .deploying) ?? false
        progressPct = try c.decodeIfPresent(Double.self, forKey: .progressPct) ?? 0
        method = try c.decodeIfPresent(String.self, forKey: .method) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}

struct EnvironmentComponentStatus: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let category: String
    let required: Bool
    let status: String
    let detail: String
    let path: String?
    let version: String?
    let deployMethods: [EnvironmentDeployMethodSpec]
    let recommendedMethod: String?
    let deployState: EnvironmentDeployJobState
    let isNative: Bool

    var statusKind: EnvironmentItemStatus {
        EnvironmentItemStatus(rawOrUnknown: status)
    }

    enum CodingKeys: String, CodingKey {
        case id, name, category, required, status, detail, path, version
        case deployMethods = "deploy_methods"
        case recommendedMethod = "recommended_method"
        case deployState = "deploy_state"
    }

    init(
        id: String,
        name: String,
        category: String,
        required: Bool,
        status: String,
        detail: String,
        path: String? = nil,
        version: String? = nil,
        deployMethods: [EnvironmentDeployMethodSpec] = [],
        recommendedMethod: String? = nil,
        deployState: EnvironmentDeployJobState = .idle,
        isNative: Bool = false
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.required = required
        self.status = status
        self.detail = detail
        self.path = path
        self.version = version
        self.deployMethods = deployMethods
        self.recommendedMethod = recommendedMethod
        self.deployState = deployState
        self.isNative = isNative
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        category = try c.decodeIfPresent(String.self, forKey: .category) ?? "core"
        required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? false
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "missing"
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .path)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        deployMethods = try c.decodeIfPresent([EnvironmentDeployMethodSpec].self, forKey: .deployMethods) ?? []
        recommendedMethod = try c.decodeIfPresent(String.self, forKey: .recommendedMethod)
        deployState = try c.decodeIfPresent(EnvironmentDeployJobState.self, forKey: .deployState) ?? .idle
        isNative = false
    }
}

struct PackageManagerProbe: Codable, Equatable, Sendable {
    let brew: Bool
    let brewPath: String
    let uv: Bool
    let uvPath: String
    let pip: Bool
    let pythonExecutable: String
    let runtimeMode: String
    let platform: String

    enum CodingKeys: String, CodingKey {
        case brew, uv, pip, platform
        case brewPath = "brew_path"
        case uvPath = "uv_path"
        case pythonExecutable = "python_executable"
        case runtimeMode = "runtime_mode"
    }

    init(
        brew: Bool = false,
        brewPath: String = "",
        uv: Bool = false,
        uvPath: String = "",
        pip: Bool = false,
        pythonExecutable: String = "",
        runtimeMode: String = "unknown",
        platform: String = "darwin-arm64"
    ) {
        self.brew = brew
        self.brewPath = brewPath
        self.uv = uv
        self.uvPath = uvPath
        self.pip = pip
        self.pythonExecutable = pythonExecutable
        self.runtimeMode = runtimeMode
        self.platform = platform
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        brew = try c.decodeIfPresent(Bool.self, forKey: .brew) ?? false
        brewPath = try c.decodeIfPresent(String.self, forKey: .brewPath) ?? ""
        uv = try c.decodeIfPresent(Bool.self, forKey: .uv) ?? false
        uvPath = try c.decodeIfPresent(String.self, forKey: .uvPath) ?? ""
        pip = try c.decodeIfPresent(Bool.self, forKey: .pip) ?? false
        pythonExecutable = try c.decodeIfPresent(String.self, forKey: .pythonExecutable) ?? ""
        runtimeMode = try c.decodeIfPresent(String.self, forKey: .runtimeMode) ?? "unknown"
        platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? ""
    }
}

struct EnvironmentStatusResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let version: String
    let runtimeMode: String
    let platform: String
    let overallStatus: String
    let missingRequiredCount: Int
    let packageManagers: PackageManagerProbe
    let items: [EnvironmentComponentStatus]
    let checkedAt: String

    enum CodingKeys: String, CodingKey {
        case ok, version, platform, items
        case runtimeMode = "runtime_mode"
        case overallStatus = "overall_status"
        case missingRequiredCount = "missing_required_count"
        case packageManagers = "package_managers"
        case checkedAt = "checked_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        runtimeMode = try c.decodeIfPresent(String.self, forKey: .runtimeMode) ?? "unknown"
        platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? ""
        overallStatus = try c.decodeIfPresent(String.self, forKey: .overallStatus) ?? "ready"
        missingRequiredCount = try c.decodeIfPresent(Int.self, forKey: .missingRequiredCount) ?? 0
        packageManagers = try c.decodeIfPresent(PackageManagerProbe.self, forKey: .packageManagers) ?? PackageManagerProbe()
        items = try c.decodeIfPresent([EnvironmentComponentStatus].self, forKey: .items) ?? []
        checkedAt = try c.decodeIfPresent(String.self, forKey: .checkedAt) ?? ""
    }
}

struct EnvironmentDeployRequest: Encodable, Sendable {
    let target: String
    let method: String
    let force: Bool
    let sync: Bool
}

struct EnvironmentDeployResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let target: String
    let method: String
    let started: Bool
    let error: String?
    let environment: EnvironmentStatusResponse?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        method = try c.decodeIfPresent(String.self, forKey: .method) ?? ""
        started = try c.decodeIfPresent(Bool.self, forKey: .started) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error)
        environment = try c.decodeIfPresent(EnvironmentStatusResponse.self, forKey: .environment)
    }
}

struct EnvironmentDeployMissingRequest: Encodable, Sendable {
    let includeOptional: Bool
    let targets: [String]?
    let force: Bool
    let sync: Bool

    enum CodingKeys: String, CodingKey {
        case targets, force, sync
        case includeOptional = "include_optional"
    }
}

struct EnvironmentDeploySkippedItem: Codable, Equatable, Sendable {
    let id: String
    let reason: String
}

struct EnvironmentDeployMissingResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let started: Bool
    let targets: [String]
    let skipped: [EnvironmentDeploySkippedItem]
    let error: String?
    let environment: EnvironmentStatusResponse?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        started = try c.decodeIfPresent(Bool.self, forKey: .started) ?? false
        targets = try c.decodeIfPresent([String].self, forKey: .targets) ?? []
        skipped = try c.decodeIfPresent([EnvironmentDeploySkippedItem].self, forKey: .skipped) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
        environment = try c.decodeIfPresent(EnvironmentStatusResponse.self, forKey: .environment)
    }
}

// MARK: - Pluggable Native Pre-Backend Provider Protocol

struct EnvironmentProbeContext: Sendable {
    let appBundleURL: URL
    let userRuntimeRoot: URL
    let repoRootPath: String?
    let pythonExecutablePath: String?
    let customMirrorURL: String?
    let brewPath: String?
    let uvPath: String?
    let systemPython3Path: String?
}

protocol EnvironmentDeploymentProviding: Sendable {
    var id: String { get }
    var name: String { get }
    var category: String { get }
    var isRequired: Bool { get }

    func inspect(context: EnvironmentProbeContext) async -> EnvironmentComponentStatus
    func deploy(
        method: String,
        context: EnvironmentProbeContext,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String
}
