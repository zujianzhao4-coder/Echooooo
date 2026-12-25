import AppKit
import Darwin
import Foundation

enum BackendRunState: Equatable {
    case stopped
    case starting
    case runningManaged
    case runningExternal
    case error(String)

    var label: String {
        switch self {
        case .stopped: return "服务已停止"
        case .starting: return "正在启动..."
        case .runningManaged: return "服务运行中"
        case .runningExternal: return "服务运行中"
        case .error: return "服务需要检查"
        }
    }

    var detailLabel: String {
        switch self {
        case .stopped: return "已停止"
        case .starting: return "启动中..."
        case .runningManaged: return "运行中（应用托管）"
        case .runningExternal: return "运行中（外部进程）"
        case .error(let msg): return "异常：\(msg)"
        }
    }

    var isRunning: Bool {
        switch self {
        case .runningManaged, .runningExternal:
            return true
        default:
            return false
        }
    }
}

struct LogEntry: Identifiable, Equatable {
    let id = UUID()
    let timestamp: String
    let stream: String
    let message: String
}

@MainActor
final class BackendProcessManager: ObservableObject {
    @Published var runState: BackendRunState = .stopped
    @Published var logs: [LogEntry] = []
    @Published var resolvedRepoPath: String?
    @Published private(set) var isBundledRuntimeAvailable: Bool = false
    @Published private(set) var isUserDeployedRuntimeAvailable: Bool = false
    @Published private(set) var resolvedPythonPath: String?
    @Published var customRepoPath: String {
        didSet {
            UserDefaults.standard.set(customRepoPath, forKey: Self.customRepoDefaultsKey)
            refreshResolvedRepoPath()
        }
    }

    @Published private(set) var port: Int
    var onPortChanged: ((Int) -> Void)?
    var onBackendReset: (() -> Void)?

    private static let customRepoDefaultsKey = "echobean.customRepoPath"
    private static let maxLogLines = 600

    private var childProcess: Process?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var intentionallyStopped = false
    private var isStarting = false
    private var autoRestartAttempts = 0
    private static let maxAutoRestartAttempts = 5
    private var livenessWatchdogTask: Task<Void, Never>?
    private var autoRestartTask: Task<Void, Never>?
    private var forceKillTasks: [pid_t: Task<Void, Never>] = [:]
    private var consecutiveWatchdogFailures = 0

    var hasRunningManagedProcess: Bool {
        childProcess?.isRunning == true
    }

    private let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init() {
        let envPort = Int(ProcessInfo.processInfo.environment["ECHOBEAN_PORT"] ?? "") ?? 8765
        self.port = envPort
        self.customRepoPath = UserDefaults.standard.string(forKey: Self.customRepoDefaultsKey) ?? ""
        refreshResolvedRepoPath()
    }

    // MARK: - Bundled Runtime, User-Deployed Runtime, Repo & Python Discovery

    static var userDeployedRuntimeDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: ("~/Library/Application Support" as NSString).expandingTildeInPath)
        return appSupport
            .appendingPathComponent("Echooooo", isDirectory: true)
            .appendingPathComponent("runtime", isDirectory: true)
            .appendingPathComponent("backend-runtime", isDirectory: true)
    }

    func findBundledRuntimeExecutable() -> URL? {
        if let execURL = findBundleEmbeddedRuntimeExecutable() {
            return execURL
        }
        return findUserDeployedRuntimeExecutable()
    }

    func findBundleEmbeddedRuntimeExecutable() -> URL? {
        guard let resourceURL = Bundle.main.resourceURL else { return nil }
        let execURL = resourceURL
            .appendingPathComponent("backend-runtime", isDirectory: true)
            .appendingPathComponent("echobean-backend", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: execURL.path) {
            return execURL
        }
        return nil
    }

    func findUserDeployedRuntimeExecutable() -> URL? {
        let execURL = Self.userDeployedRuntimeDirectory
            .appendingPathComponent("echobean-backend", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: execURL.path) {
            return execURL
        }
        return nil
    }

    func refreshResolvedRepoPath() {
        isBundledRuntimeAvailable = (findBundleEmbeddedRuntimeExecutable() != nil)
        isUserDeployedRuntimeAvailable = (findUserDeployedRuntimeExecutable() != nil)
        let repo = findRepoRoot()
        resolvedRepoPath = repo
        resolvedPythonPath = repo.flatMap { resolvePythonExecutable(repoRoot: $0) }
    }

    func findRepoRoot() -> String? {
        var candidates: [String] = []

        if let envRepo = ProcessInfo.processInfo.environment["ECHOBEAN_REPO_DIR"], !envRepo.isEmpty {
            candidates.append((envRepo as NSString).expandingTildeInPath)
        }
        if !customRepoPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates.append((customRepoPath as NSString).expandingTildeInPath)
        }
        if let plistRepo = Bundle.main.object(forInfoDictionaryKey: "EchoBeanRepoPath") as? String, !plistRepo.isEmpty {
            candidates.append((plistRepo as NSString).expandingTildeInPath)
        }

        // Walk up from bundle URL (handles dist/Echooooo.app inside repo)
        var url = Bundle.main.bundleURL.deletingLastPathComponent()
        for _ in 0..<5 {
            candidates.append(url.path)
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }

        // Current working directory (only when not inside TCC-protected Desktop/Documents/Downloads)
        let cwd = FileManager.default.currentDirectoryPath
        if !Self.isProtectedUserFolder(cwd) {
            candidates.append(cwd)
        }

        for dir in candidates {
            if isValidBackendRepo(dir) {
                return dir
            }
        }
        return nil
    }

    nonisolated static func isProtectedUserFolder(
        _ path: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> Bool {
        let normalizedPath = URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        let normalizedHome = URL(fileURLWithPath: homeDirectory)
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        for folderName in ["Desktop", "Documents", "Downloads"] {
            let protectedRoot = URL(fileURLWithPath: normalizedHome)
                .appendingPathComponent(folderName, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL.path
            if normalizedPath == protectedRoot || normalizedPath.hasPrefix(protectedRoot + "/") {
                return true
            }
        }
        return false
    }

    nonisolated static func safeWorkingDirectory(
        preferred: URL,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> URL {
        if !isProtectedUserFolder(preferred.path, homeDirectory: homeDirectory) {
            return preferred
        }
        let appSupport = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent("Library/Application Support/Echooooo", isDirectory: true)
        try? fileManager.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport
    }

    private func isValidBackendRepo(_ dir: String) -> Bool {
        let fm = FileManager.default
        let backendDir = (dir as NSString).appendingPathComponent("backend")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: backendDir, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let mainPy = (backendDir as NSString).appendingPathComponent("__main__.py")
        let initPy = (backendDir as NSString).appendingPathComponent("__init__.py")
        return fm.fileExists(atPath: mainPy) || fm.fileExists(atPath: initPy)
    }

    func resolvePythonExecutable(repoRoot: String) -> String? {
        let fm = FileManager.default
        if let envPython = ProcessInfo.processInfo.environment["ECHOBEAN_PYTHON"],
           !envPython.isEmpty {
            let expanded = (envPython as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }
        let venvPython = (repoRoot as NSString).appendingPathComponent(".venv/bin/python")
        if fm.isExecutableFile(atPath: venvPython) {
            return venvPython
        }
        let miniforgePython = ("~/miniforge3/bin/python" as NSString).expandingTildeInPath
        if fm.isExecutableFile(atPath: miniforgePython) {
            return miniforgePython
        }
        for candidate in ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"] {
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    func chooseRepoFolderViaPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择 Echooooo 后端仓库根目录"
        panel.message = "请选择包含 backend/ 目录的仓库文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let selected = panel.url {
            customRepoPath = selected.path
            appendLog(stream: "SYS", text: "已设置仓库目录：\(selected.path)")
        }
    }

    // MARK: - Health & Lifecycle

    private func probeEchoBeanHealth(at candidatePort: Int) async -> Bool {
        let probe = await probeBackendCompatibility(at: candidatePort)
        return probe.isEchoBean && !probe.shouldReplace
    }

    private func probeBackendCompatibility(at candidatePort: Int) async -> (isEchoBean: Bool, shouldReplace: Bool) {
        guard let url = URL(string: "http://127.0.0.1:\(candidatePort)/api/health") else {
            return (false, false)
        }
        var req = URLRequest(url: url, timeoutInterval: 3.0)
        req.httpMethod = "GET"
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["service"] as? String) == "echobean-backend" else {
                return (false, false)
            }
        } catch {
            return (false, false)
        }

        if childProcess?.isRunning == true {
            return (true, false)
        }

        // Verify /api/hardware/events exists (404 means an outdated Echooooo binary is squatting on the port)
        var missingRoutes = false
        if let hwURL = URL(string: "http://127.0.0.1:\(candidatePort)/api/hardware/events?limit=1") {
            var hwReq = URLRequest(url: hwURL, timeoutInterval: 1.2)
            hwReq.httpMethod = "GET"
            if let (_, hwResp) = try? await URLSession.shared.data(for: hwReq),
               let hwHTTP = hwResp as? HTTPURLResponse,
               hwHTTP.statusCode == 404 {
                missingRoutes = true
            }
        }

        let ownBundledPath = findBundledRuntimeExecutable()?.path
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let externalConflict = await Task.detached(priority: .utility) {
            let pids = Self.queryListeningPIDs(portSpec: "\(candidatePort)")
            for pid in pids where pid > 0 && pid != currentPID {
                let cmd = Self.queryProcessCommand(pid: pid)
                let isBundled = cmd.range(
                    of: #"(?:^|/|\s)echobean-backend(?:\s|$)"#,
                    options: [.regularExpression, .caseInsensitive]
                ) != nil
                if isBundled {
                    // Replace stale standalone `echobean-backend` binaries from other app bundles or when running repo source.
                    if let ownBundledPath, !ownBundledPath.isEmpty {
                        if !cmd.contains(ownBundledPath) {
                            return true
                        }
                    } else {
                        return true
                    }
                }
            }
            return false
        }.value

        return (true, missingRoutes || externalConflict)
    }

    func probeHealthOnce() async -> Bool {
        await probeEchoBeanHealth(at: port)
    }

    private var preferredPort: Int {
        if let envPort = Int(ProcessInfo.processInfo.environment["ECHOBEAN_PORT"] ?? ""), envPort > 0 {
            return envPort
        }
        return 8765
    }

    nonisolated private static func canBindPortSync(_ candidatePort: Int) -> Bool {
        if !queryListeningPIDs(portSpec: "\(candidatePort)").isEmpty {
            return false
        }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(candidatePort).bigEndian)
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }

    private func selectAvailablePort(preferred fixedPort: Int) async -> Int {
        await Task.detached(priority: .userInitiated) {
            if Self.canBindPortSync(fixedPort) {
                return fixedPort
            }
            let fallbackCandidates = Array(8766...8785).filter { $0 != fixedPort }
            if let freePort = fallbackCandidates.first(where: { Self.canBindPortSync($0) }) {
                return freePort
            }
            return fixedPort
        }.value
    }

    private func setActivePort(_ newPort: Int) {
        if port != newPort {
            port = newPort
            onPortChanged?(newPort)
        }
    }

    static func resolveDurableTempDirectory(
        from env: [String: String],
        fileManager: FileManager = .default
    ) -> String {
        let raw = (env["TMPDIR"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty {
            let normalized = raw.replacingOccurrences(of: "\\", with: "/")
            let isEphemeralRunnerDir = normalized.contains("/tmp/oacp-") || normalized.contains("/private/tmp/oacp-")
            var isDir: ObjCBool = false
            if !isEphemeralRunnerDir,
               fileManager.fileExists(atPath: raw, isDirectory: &isDir),
               isDir.boolValue,
               fileManager.isWritableFile(atPath: raw) {
                return raw
            }
        }

        if let cachesDir = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let durableDir = cachesDir
                .appendingPathComponent("com.echobean.mac", isDirectory: true)
                .appendingPathComponent("tmp", isDirectory: true)
            do {
                try fileManager.createDirectory(at: durableDir, withIntermediateDirectories: true)
                if fileManager.isWritableFile(atPath: durableDir.path) {
                    return durableDir.path
                }
            } catch {
                // Fall through to /tmp
            }
        }

        return "/tmp"
    }

    func ensureStartedOnLaunch() async {
        let fixedPort = preferredPort
        let probe = await probeBackendCompatibility(at: fixedPort)
        if probe.isEchoBean {
            if probe.shouldReplace {
                appendLog(stream: "SYS", text: "检测到旧版或外部独立的 Echooooo 后端占用端口 \(fixedPort)，正在自动替换为当前版本...")
            } else {
                setActivePort(fixedPort)
                if childProcess?.isRunning == true {
                    runState = .runningManaged
                } else {
                    runState = .runningExternal
                    appendLog(stream: "SYS", text: "检测到本地 127.0.0.1:\(fixedPort) 已有 Echooooo 后端运行，已自动连接。")
                }
                return
            }
        }
        await startBackend()
    }

    func startBackend() async {
        guard !isStarting else { return }
        if childProcess?.isRunning == true {
            runState = .runningManaged
            return
        }

        isStarting = true
        defer { isStarting = false }

        autoRestartTask?.cancel()
        autoRestartTask = nil
        intentionallyStopped = false

        let fixedPort = preferredPort
        let probe = await probeBackendCompatibility(at: fixedPort)
        guard !intentionallyStopped else { return }
        if probe.isEchoBean && !probe.shouldReplace {
            setActivePort(fixedPort)
            runState = .runningExternal
            appendLog(stream: "SYS", text: "端口 \(fixedPort) 已有 Echooooo 后端服务在运行，已自动连接。")
            return
        }

        refreshResolvedRepoPath()

        // Clean up any stale leftover `echobean-backend` or `python -m backend` processes on preferred port range
        let cleanupUpper = min(65_535, fixedPort + 10)
        await cleanupStaleEchoBeanProcesses(ports: fixedPort...cleanupUpper)
        guard !intentionallyStopped else { return }

        // Re-check fixed port off @MainActor; only fall back to 8766...8785 if held by an unrelated third-party app
        let targetPort = await selectAvailablePort(preferred: fixedPort)
        guard !intentionallyStopped else { return }
        if targetPort != fixedPort {
            appendLog(stream: "SYS", text: "端口 \(fixedPort) 已被其他第三方进程占用，自动切换至空闲端口 \(targetPort)。")
        }
        setActivePort(targetPort)
        onBackendReset?()

        let process = Process()
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["ECHOBEAN_PORT"] = String(port)
        env["LANG"] = "en_US.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8"
        env["TMPDIR"] = Self.resolveDurableTempDirectory(from: env)
        env.removeValue(forKey: "TEMP")
        env.removeValue(forKey: "TMP")

        let homeBin = ("~/miniforge3/bin" as NSString).expandingTildeInPath
        let localBin = ("~/.local/bin" as NSString).expandingTildeInPath
        var extraPaths: [String] = []

        if let bundledExec = findBundledRuntimeExecutable() {
            let bundledRuntimeDir = bundledExec.deletingLastPathComponent()
            let bundledBinDir = bundledRuntimeDir.appendingPathComponent("bin", isDirectory: true)
            process.executableURL = bundledExec
            process.arguments = []
            process.currentDirectoryURL = Self.safeWorkingDirectory(preferred: bundledRuntimeDir)

            env["ECHOBEAN_RUNTIME_MODE"] = "bundled"
            env["ECHOBEAN_BUNDLED_BIN_DIR"] = bundledBinDir.path
            extraPaths.append(bundledBinDir.path)

            intentionallyStopped = false
            runState = .starting
            appendLog(stream: "SYS", text: "正在启动内置后端运行时：\(bundledExec.path)")
        } else {
            guard let repoRoot = resolvedRepoPath else {
                let msg = "未找到后端程序目录，请在「设置」中选择仓库路径"
                runState = .error(msg)
                appendLog(stream: "ERR", text: msg)
                return
            }

            guard let pythonPath = resolvePythonExecutable(repoRoot: repoRoot) else {
                let msg = "未找到 Python 解释器（需要 .venv/bin/python 或 ~/miniforge3/bin/python）"
                runState = .error(msg)
                appendLog(stream: "ERR", text: msg)
                return
            }

            process.executableURL = URL(fileURLWithPath: pythonPath)
            process.arguments = ["-m", "backend"]
            process.currentDirectoryURL = Self.safeWorkingDirectory(preferred: URL(fileURLWithPath: repoRoot))

            let existingPythonPath = env["PYTHONPATH"] ?? ""
            env["PYTHONPATH"] = existingPythonPath.isEmpty ? repoRoot : "\(repoRoot):\(existingPythonPath)"
            env["ECHOBEAN_RUNTIME_MODE"] = "repo"
            extraPaths.append(homeBin)

            intentionallyStopped = false
            runState = .starting
            appendLog(stream: "SYS", text: "正在启动后端：\(pythonPath) -m backend (目录: \(repoRoot))")
        }

        // Finder-launched GUI apps lack bundled bin, Homebrew, ~/.local/bin, & miniforge paths; prepend cleanly
        extraPaths.append(contentsOf: [localBin, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"])
        let currentPath = env["PATH"] ?? ""
        let combinedPath = (extraPaths + currentPath.split(separator: ":").map(String.init))
            .reduce(into: [String]()) { acc, item in
                if !item.isEmpty && !acc.contains(item) { acc.append(item) }
            }
            .joined(separator: ":")
        env["PATH"] = combinedPath
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        self.outputPipe = outPipe
        self.errorPipe = errPipe

        attachPipeReader(outPipe, stream: "OUT")
        attachPipeReader(errPipe, stream: "ERR")

        process.terminationHandler = { [weak self] proc in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.childProcess === proc else { return }
                self.stopLivenessWatchdog()
                self.cleanupPipes()
                self.childProcess = nil
                self.onBackendReset?()
                if self.intentionallyStopped {
                    self.runState = .stopped
                    self.appendLog(stream: "SYS", text: "后端进程已停止 (exit \(proc.terminationStatus))")
                } else {
                    let msg = "后端进程意外退出 (code \(proc.terminationStatus))"
                    self.runState = .error(msg)
                    self.appendLog(stream: "ERR", text: msg)
                    if self.autoRestartAttempts < Self.maxAutoRestartAttempts {
                        self.autoRestartAttempts += 1
                        let attempt = self.autoRestartAttempts
                        let delaySec = min(15.0, 1.5 * pow(2.0, Double(attempt - 1)))
                        self.appendLog(stream: "SYS", text: String(format: "将在 %.1f 秒后尝试自动恢复后台服务（第 %d/%d 次）...", delaySec, attempt, Self.maxAutoRestartAttempts))
                        self.autoRestartTask?.cancel()
                        self.autoRestartTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
                            guard let self, !Task.isCancelled, !self.intentionallyStopped else { return }
                            self.autoRestartTask = nil
                            await self.startBackend()
                        }
                    }
                }
            }
        }

        do {
            try process.run()
            self.childProcess = process
            appendLog(stream: "SYS", text: "已拉起进程 PID \(process.processIdentifier)，等待 /api/health 就绪...")

            // Wait up to 20 seconds for health endpoint (PyInstaller cold start can take several seconds)
            for _ in 0..<40 {
                guard self.childProcess === process, !self.intentionallyStopped else { return }
                if process.isRunning == false { break }
                if await probeHealthOnce() {
                    guard self.childProcess === process, !self.intentionallyStopped else { return }
                    autoRestartAttempts = 0
                    consecutiveWatchdogFailures = 0
                    runState = .runningManaged
                    appendLog(stream: "SYS", text: "后端就绪：http://127.0.0.1:\(port)")
                    startLivenessWatchdog()
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }

            guard self.childProcess === process, !self.intentionallyStopped else { return }
            if process.isRunning {
                let msg = "后端进程仍在冷启动中（超过 20 秒），将继续后台监测就绪状态…"
                runState = .error(msg)
                appendLog(stream: "SYS", text: msg)
                startLivenessWatchdog()
            }
        } catch {
            cleanupPipes()
            let msg = "启动失败：\(error.localizedDescription)"
            runState = .error(msg)
            appendLog(stream: "ERR", text: msg)
        }
    }

    func markManagedHealthyFromProbe() {
        guard childProcess?.isRunning == true, !intentionallyStopped else { return }
        autoRestartAttempts = 0
        consecutiveWatchdogFailures = 0
        if runState != .runningManaged {
            runState = .runningManaged
            appendLog(stream: "SYS", text: "后端已恢复响应：http://127.0.0.1:\(port)")
        }
        if livenessWatchdogTask == nil {
            startLivenessWatchdog()
        }
    }

    func stopBackend() {
        intentionallyStopped = true
        autoRestartTask?.cancel()
        autoRestartTask = nil
        stopLivenessWatchdog()
        guard let proc = childProcess else {
            cancelAllForceKillTasks()
            if case .runningExternal = runState {
                appendLog(stream: "SYS", text: "当前连接的是外部启动的后端进程，应用退出或停止时不会强行终止外部进程。")
            } else {
                runState = .stopped
            }
            onBackendReset?()
            return
        }

        appendLog(stream: "SYS", text: "正在停止托管后端进程 PID \(proc.processIdentifier)...")
        if proc.isRunning {
            proc.terminate()
            // Wait briefly for graceful shutdown; escalate to SIGKILL if stuck
            let pid = proc.processIdentifier
            forceKillTasks[pid]?.cancel()
            forceKillTasks[pid] = Task { @MainActor [weak self] in
                defer { self?.forceKillTasks.removeValue(forKey: pid) }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                if proc.isRunning {
                    Darwin.kill(pid, SIGKILL)
                }
            }
        }
        cleanupPipes()
        childProcess = nil
        runState = .stopped
        onBackendReset?()
    }

    func stopBackendSyncOnQuit() {
        intentionallyStopped = true
        autoRestartTask?.cancel()
        autoRestartTask = nil
        cancelAllForceKillTasks()
        stopLivenessWatchdog()
        guard let proc = childProcess, proc.isRunning else {
            cleanupPipes()
            childProcess = nil
            return
        }
        proc.terminate()
        let deadline = Date().addingTimeInterval(1.5)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            let killDeadline = Date().addingTimeInterval(0.5)
            while proc.isRunning && Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        cleanupPipes()
        childProcess = nil
    }

    private func cancelAllForceKillTasks() {
        for task in forceKillTasks.values {
            task.cancel()
        }
        forceKillTasks.removeAll()
    }

    func restartBackend() async {
        autoRestartTask?.cancel()
        autoRestartTask = nil
        if childProcess != nil {
            stopBackend()
            try? await Task.sleep(nanoseconds: 600_000_000)
        } else if case .runningExternal = runState {
            let probe = await probeBackendCompatibility(at: port)
            if probe.isEchoBean && !probe.shouldReplace {
                appendLog(stream: "SYS", text: "外部后端运行中：已验证接口兼容。")
                runState = .runningExternal
                return
            }
            appendLog(stream: "SYS", text: "外部后端不可用或版本过期：将切换为当前托管后端。")
        }
        await startBackend()
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - Active Liveness Watchdog & Stale Process Cleanup

    private func startLivenessWatchdog() {
        stopLivenessWatchdog()
        livenessWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, !Task.isCancelled, !self.intentionallyStopped else { break }
                guard self.childProcess?.isRunning == true else { break }
                let healthy = await self.probeHealthOnce()
                if healthy {
                    self.consecutiveWatchdogFailures = 0
                    if self.runState != .runningManaged {
                        self.markManagedHealthyFromProbe()
                    }
                } else if case .runningManaged = self.runState {
                    self.consecutiveWatchdogFailures += 1
                    if self.consecutiveWatchdogFailures >= 5 {
                        self.consecutiveWatchdogFailures = 0
                        self.appendLog(stream: "SYS", text: "检测到后台服务连续 5 次健康探活无响应（约 2.5 分钟），正在自动重启恢复...")
                        await self.restartBackend()
                        break
                    }
                }
            }
        }
    }

    private func stopLivenessWatchdog() {
        livenessWatchdogTask?.cancel()
        livenessWatchdogTask = nil
        consecutiveWatchdogFailures = 0
    }

    private func cleanupStaleEchoBeanProcesses(ports: ClosedRange<Int>) async {
        let portSpec = "\(ports.lowerBound)-\(ports.upperBound)"
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let knownRepo = resolvedRepoPath?.lowercased()
        let knownBundledDir = findBundledRuntimeExecutable()?.deletingLastPathComponent().path.lowercased()

        let candidates: [(pid: pid_t, cmd: String, cwd: String)] = await Task.detached(priority: .utility) {
            let pids = Self.queryListeningPIDs(portSpec: portSpec)
            var matched: [(pid_t, String, String)] = []
            for pid in pids where pid > 0 && pid != currentPID {
                let cmd = Self.queryProcessCommand(pid: pid)
                let cwd = Self.queryProcessCwd(pid: pid)
                if Self.isStaleEchoBeanProcess(
                    command: cmd,
                    cwd: cwd,
                    knownRepoLowercased: knownRepo,
                    knownBundledDirLowercased: knownBundledDir
                ) {
                    matched.append((pid, cmd, cwd))
                }
            }
            return matched
        }.value

        guard !candidates.isEmpty else { return }

        for item in candidates {
            appendLog(stream: "SYS", text: "清理残留 Echooooo 后端进程 PID \(item.pid) (cwd: \(item.cwd.isEmpty ? "unknown" : item.cwd))")
            Darwin.kill(item.pid, SIGTERM)
        }

        // Wait briefly for clean SIGTERM exit and port release
        let pidsToWait = candidates.map(\.pid)
        for _ in 0..<20 {
            let anyAlive = pidsToWait.contains { Darwin.kill($0, 0) == 0 }
            if !anyAlive { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        let survivors = pidsToWait.filter { Darwin.kill($0, 0) == 0 }
        if !survivors.isEmpty {
            for pid in survivors {
                appendLog(stream: "SYS", text: "强制终止未响应的残留后端进程 PID \(pid)")
                Darwin.kill(pid, SIGKILL)
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        // Allow kernel socket teardown a short moment
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    nonisolated private static func resolveExecutable(_ candidates: [String]) -> String? {
        let fm = FileManager.default
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    nonisolated private static func runUtilityOutput(executable: String, arguments: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }

    nonisolated private static func queryListeningPIDs(portSpec: String) -> [pid_t] {
        guard let lsof = resolveExecutable(["/usr/sbin/lsof", "/usr/bin/lsof"]) else { return [] }
        let out = runUtilityOutput(
            executable: lsof,
            arguments: ["-nP", "-iTCP:\(portSpec)", "-sTCP:LISTEN", "-t"]
        )
        var seen = Set<pid_t>()
        var result: [pid_t] = []
        for line in out.split(whereSeparator: \.isNewline) {
            if let val = Int32(line.trimmingCharacters(in: .whitespaces)), val > 0, !seen.contains(val) {
                seen.insert(val)
                result.append(val)
            }
        }
        return result
    }

    nonisolated private static func queryProcessCommand(pid: pid_t) -> String {
        guard let ps = resolveExecutable(["/bin/ps", "/usr/bin/ps"]) else { return "" }
        return runUtilityOutput(
            executable: ps,
            arguments: ["-p", "\(pid)", "-ww", "-o", "command="]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func queryProcessCwd(pid: pid_t) -> String {
        guard let lsof = resolveExecutable(["/usr/sbin/lsof", "/usr/bin/lsof"]) else { return "" }
        let out = runUtilityOutput(
            executable: lsof,
            arguments: ["-a", "-p", "\(pid)", "-d", "cwd", "-Fn"]
        )
        for line in out.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("n") {
                return String(line.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return ""
    }

    nonisolated private static func isStaleEchoBeanProcess(
        command: String,
        cwd: String,
        knownRepoLowercased: String?,
        knownBundledDirLowercased: String?
    ) -> Bool {
        let trimmedCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCmd.isEmpty else { return false }

        let lowerCmd = trimmedCmd.lowercased()
        let lowerCwd = cwd.lowercased()

        // Match standalone bundled `echobean-backend` processes regardless of bundle location
        let isBundledBinary = trimmedCmd.range(
            of: #"(?:^|/|\s)echobean-backend(?:\s|$)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        if isBundledBinary {
            return true
        }
        if let bundledDir = knownBundledDirLowercased, !bundledDir.isEmpty,
           lowerCmd.contains(bundledDir) || lowerCwd == bundledDir {
            return true
        }

        // Require `-m backend` as a distinct module invocation for repo-based python runs
        let hasModuleBackend = trimmedCmd.range(
            of: #"(?:^|\s)-m\s+backend(?:\s|$)"#,
            options: .regularExpression
        ) != nil
        guard hasModuleBackend else { return false }

        let matchesEchoBeanPath = lowerCwd.contains("echo-bean") || lowerCmd.contains("echo-bean")
        let matchesKnownRepo = knownRepoLowercased.map { !$0.isEmpty && (lowerCwd == $0 || lowerCmd.contains($0)) } ?? false
        return matchesEchoBeanPath || matchesKnownRepo
    }

    // MARK: - Private Pipe Helpers

    private func attachPipeReader(_ pipe: Pipe, stream: String) {
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.appendLog(stream: stream, text: text)
            }
        }
    }

    private func cleanupPipes() {
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        errorPipe?.fileHandleForReading.readabilityHandler = nil
        outputPipe = nil
        errorPipe = nil
    }

    func appendLog(stream: String, text: String) {
        let now = logTimeFormatter.string(from: Date())
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
        for line in lines {
            logs.append(LogEntry(timestamp: now, stream: stream, message: String(line)))
        }
        if logs.count > Self.maxLogLines {
            logs.removeFirst(logs.count - Self.maxLogLines)
        }
    }
}
