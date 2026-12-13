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
    @Published var customRepoPath: String {
        didSet {
            UserDefaults.standard.set(customRepoPath, forKey: Self.customRepoDefaultsKey)
            refreshResolvedRepoPath()
        }
    }

    @Published private(set) var port: Int
    var onPortChanged: ((Int) -> Void)?

    private static let customRepoDefaultsKey = "echobean.customRepoPath"
    private static let maxLogLines = 600

    private var childProcess: Process?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var intentionallyStopped = false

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

    // MARK: - Repo & Python Discovery

    func refreshResolvedRepoPath() {
        resolvedRepoPath = findRepoRoot()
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

        // Walk up from bundle URL (handles dist/录音豆.app inside repo)
        var url = Bundle.main.bundleURL.deletingLastPathComponent()
        for _ in 0..<5 {
            candidates.append(url.path)
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }

        // Standard workspace path
        candidates.append((("~/Workspace/echo-bean") as NSString).expandingTildeInPath)

        for dir in candidates {
            if isValidBackendRepo(dir) {
                return dir
            }
        }
        return nil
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
        let venvPython = (repoRoot as NSString).appendingPathComponent(".venv/bin/python")
        if fm.isExecutableFile(atPath: venvPython) {
            return venvPython
        }
        let miniforgePython = ("~/miniforge3/bin/python" as NSString).expandingTildeInPath
        if fm.isExecutableFile(atPath: miniforgePython) {
            return miniforgePython
        }
        return nil
    }

    func chooseRepoFolderViaPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择 EchoBean (录音豆) 仓库根目录"
        panel.message = "请选择包含 backend/ 目录的 EchoBean 仓库文件夹"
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
        guard let url = URL(string: "http://127.0.0.1:\(candidatePort)/api/health") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 1.5)
        req.httpMethod = "GET"
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return false
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let svc = obj["service"] as? String {
                return svc == "echobean-backend"
            }
        } catch {}
        return false
    }

    func probeHealthOnce() async -> Bool {
        await probeEchoBeanHealth(at: port)
    }

    private func canBindPort(_ candidatePort: Int) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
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

    private func setActivePort(_ newPort: Int) {
        if port != newPort {
            port = newPort
            onPortChanged?(newPort)
        }
    }

    func ensureStartedOnLaunch() async {
        // Prefer configured/default port if EchoBean is already running there; otherwise scan 8765..8775
        let basePort = Int(ProcessInfo.processInfo.environment["ECHOBEAN_PORT"] ?? "") ?? 8765
        let scanOrder = Array(Set([port, basePort] + Array(8765...8775))).sorted()
        for candidate in scanOrder {
            if await probeEchoBeanHealth(at: candidate) {
                setActivePort(candidate)
                if childProcess?.isRunning == true {
                    runState = .runningManaged
                } else {
                    runState = .runningExternal
                    appendLog(stream: "SYS", text: "检测到本地 127.0.0.1:\(candidate) 已有 EchoBean 后端运行，已自动连接。")
                }
                return
            }
        }
        await startBackend()
    }

    func startBackend() async {
        if childProcess?.isRunning == true {
            runState = .runningManaged
            return
        }
        if await probeHealthOnce() {
            runState = .runningExternal
            appendLog(stream: "SYS", text: "端口 \(port) 已有 EchoBean 后端服务在运行。")
            return
        }

        // If configured port is occupied by another app (e.g., robotera-mujoco-console), pick next free port
        if !canBindPort(port) {
            let candidates = Array(8765...8785)
            if let freePort = candidates.first(where: { canBindPort($0) }) {
                appendLog(stream: "SYS", text: "端口 \(port) 已被其他进程占用，自动切换至空闲端口 \(freePort)。")
                setActivePort(freePort)
            }
        }

        refreshResolvedRepoPath()
        guard let repoRoot = resolvedRepoPath else {
            let msg = "未找到 EchoBean backend 目录，请在「设置」中选择仓库路径"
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

        intentionallyStopped = false
        runState = .starting
        appendLog(stream: "SYS", text: "正在启动后端：\(pythonPath) -m backend (目录: \(repoRoot))")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonPath)
        process.arguments = ["-m", "backend"]
        process.currentDirectoryURL = URL(fileURLWithPath: repoRoot)

        var env = ProcessInfo.processInfo.environment
        let existingPythonPath = env["PYTHONPATH"] ?? ""
        env["PYTHONPATH"] = existingPythonPath.isEmpty ? repoRoot : "\(repoRoot):\(existingPythonPath)"
        env["PYTHONUNBUFFERED"] = "1"
        env["ECHOBEAN_PORT"] = String(port)
        env["LANG"] = "en_US.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8"

        // Finder-launched GUI apps lack Homebrew, ~/.local/bin (dsh), & miniforge paths; inject them cleanly
        let homeBin = ("~/miniforge3/bin" as NSString).expandingTildeInPath
        let localBin = ("~/.local/bin" as NSString).expandingTildeInPath
        let extraPaths = [homeBin, localBin, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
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
                self.cleanupPipes()
                self.childProcess = nil
                if self.intentionallyStopped {
                    self.runState = .stopped
                    self.appendLog(stream: "SYS", text: "后端进程已停止 (exit \(proc.terminationStatus))")
                } else {
                    let msg = "后端进程意外退出 (code \(proc.terminationStatus))"
                    self.runState = .error(msg)
                    self.appendLog(stream: "ERR", text: msg)
                }
            }
        }

        do {
            try process.run()
            self.childProcess = process
            appendLog(stream: "SYS", text: "已拉起进程 PID \(process.processIdentifier)，等待 /api/health 就绪...")

            // Wait up to 8 seconds for health endpoint
            for _ in 0..<16 {
                if process.isRunning == false { break }
                if await probeHealthOnce() {
                    runState = .runningManaged
                    appendLog(stream: "SYS", text: "后端就绪：http://127.0.0.1:\(port)")
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }

            if process.isRunning {
                runState = .runningManaged
            }
        } catch {
            cleanupPipes()
            let msg = "启动失败：\(error.localizedDescription)"
            runState = .error(msg)
            appendLog(stream: "ERR", text: msg)
        }
    }

    func stopBackend() {
        guard let proc = childProcess else {
            if case .runningExternal = runState {
                appendLog(stream: "SYS", text: "当前连接的是外部启动的后端进程，应用退出或停止时不会强行终止外部进程。")
            } else {
                runState = .stopped
            }
            return
        }

        intentionallyStopped = true
        appendLog(stream: "SYS", text: "正在停止托管后端进程 PID \(proc.processIdentifier)...")
        if proc.isRunning {
            proc.terminate()
            // Wait briefly for graceful shutdown; escalate to SIGKILL if stuck
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
                if proc.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
        cleanupPipes()
        childProcess = nil
        runState = .stopped
    }

    func stopBackendSyncOnQuit() {
        guard let proc = childProcess, proc.isRunning else { return }
        intentionallyStopped = true
        proc.terminate()
        let deadline = Date().addingTimeInterval(1.5)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
        cleanupPipes()
        childProcess = nil
    }

    func restartBackend() async {
        if childProcess != nil {
            stopBackend()
            try? await Task.sleep(nanoseconds: 600_000_000)
        } else if case .runningExternal = runState {
            appendLog(stream: "SYS", text: "外部后端运行中：将重新探测端口健康状态。")
            let alive = await probeHealthOnce()
            runState = alive ? .runningExternal : .stopped
            if alive { return }
        }
        await startBackend()
    }

    func clearLogs() {
        logs.removeAll()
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
