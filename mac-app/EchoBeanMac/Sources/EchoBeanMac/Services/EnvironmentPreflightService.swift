import AppKit
import AVFoundation
import Foundation

struct HostToolingSnapshot: Equatable, Sendable {
    let arch: String
    let macOSVersion: String
    let brewPath: String?
    let uvPath: String?
    let python3Path: String?
    let freeDiskGB: Double
    let obsidianVaultDetected: Bool

    static let empty = HostToolingSnapshot(
        arch: "arm64",
        macOSVersion: "",
        brewPath: nil,
        uvPath: nil,
        python3Path: nil,
        freeDiskGB: 0,
        obsidianVaultDetected: false
    )
}

// MARK: - Download Progress Helper

private final class ReleaseDownloadSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private weak var activeTask: URLSessionDownloadTask?
    private let onProgress: @Sendable (Double, String) -> Void
    private var lastReportedPct: Int = -1

    init(onProgress: @escaping @Sendable (Double, String) -> Void) {
        self.onProgress = onProgress
    }

    private func takeContinuation() -> CheckedContinuation<URL, Error>? {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        return cont
    }

    func download(from url: URL) async throws -> URL {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                let task = session.downloadTask(with: url)
                lock.lock()
                self.continuation = cont
                self.activeTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            let task = self.activeTask
            let cont = self.continuation
            self.continuation = nil
            self.activeTask = nil
            lock.unlock()
            task?.cancel()
            cont?.resume(throwing: CancellationError())
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let ratio = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        let pct = Int((ratio * 100.0).rounded())
        if pct != lastReportedPct {
            lastReportedPct = pct
            let dlMB = Double(totalBytesWritten) / (1024.0 * 1024.0)
            let totMB = Double(totalBytesExpectedToWrite) / (1024.0 * 1024.0)
            onProgress(
                10.0 + ratio * 65.0,
                String(format: "正在下载运行时镜像：%.1f / %.1f MB (%d%%)", dlMB, totMB, pct)
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let tmpDest = FileManager.default.temporaryDirectory
            .appendingPathComponent("echobean-dl-\(UUID().uuidString)-\(downloadTask.originalRequest?.url?.lastPathComponent ?? "asset")")
        do {
            if FileManager.default.fileExists(atPath: tmpDest.path) {
                try FileManager.default.removeItem(at: tmpDest)
            }
            try FileManager.default.moveItem(at: location, to: tmpDest)
            if let cont = takeContinuation() {
                cont.resume(returning: tmpDest)
            } else {
                try? FileManager.default.removeItem(at: tmpDest)
            }
        } catch {
            takeContinuation()?.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            takeContinuation()?.resume(throwing: error)
        }
    }
}

// MARK: - Subprocess Runner

private enum NativeProcessError: LocalizedError {
    case nonZeroExit(Int32, String)

    var errorDescription: String? {
        switch self {
        case .nonZeroExit(let code, let detail):
            return detail.isEmpty ? "命令执行失败 (exit \(code))" : detail
        }
    }
}

private final class LockedDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func snapshotString() -> String {
        lock.lock()
        let copy = data
        lock.unlock()
        return String(data: copy, encoding: .utf8) ?? ""
    }
}

private enum NativeProcessRunner {
    private static func runSync(
        executable: String,
        arguments: [String],
        currentDirectory: String?,
        environment: [String: String]?,
        onLine: (@Sendable (String) -> Void)?
    ) throws -> (exitCode: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let currentDirectory {
            proc.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
        }
        var env = ProcessInfo.processInfo.environment
        if let environment {
            for (k, v) in environment { env[k] = v }
        }
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.standardInput = FileHandle.nullDevice

        let buffer = LockedDataBuffer()
        pipe.fileHandleForReading.readabilityHandler = { fh in
            let chunk = fh.availableData
            guard !chunk.isEmpty else { return }
            buffer.append(chunk)
            if let text = String(data: chunk, encoding: .utf8), let onLine {
                for line in text.split(whereSeparator: \.isNewline) {
                    onLine(String(line))
                }
            }
        }

        try proc.run()
        proc.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        let tail = pipe.fileHandleForReading.readDataToEndOfFile()
        if !tail.isEmpty {
            buffer.append(tail)
        }
        return (proc.terminationStatus, buffer.snapshotString())
    }

    static func run(
        executable: String,
        arguments: [String],
        currentDirectory: String? = nil,
        environment: [String: String]? = nil,
        onLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> (exitCode: Int32, output: String) {
        try await Task.detached(priority: .userInitiated) {
            try Self.runSync(
                executable: executable,
                arguments: arguments,
                currentDirectory: currentDirectory,
                environment: environment,
                onLine: onLine
            )
        }.value
    }

    static func runChecked(
        executable: String,
        arguments: [String],
        currentDirectory: String? = nil,
        environment: [String: String]? = nil,
        onLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        let res = try await run(
            executable: executable,
            arguments: arguments,
            currentDirectory: currentDirectory,
            environment: environment,
            onLine: onLine
        )
        if res.exitCode != 0 {
            let tail = res.output
                .split(whereSeparator: \.isNewline)
                .suffix(6)
                .joined(separator: " | ")
            throw NativeProcessError.nonZeroExit(res.exitCode, String(tail.prefix(400)))
        }
        return res.output
    }
}

// MARK: - Built-in Native Pre-Backend Providers

struct BackendRuntimeNativeProvider: EnvironmentDeploymentProviding {
    let id = "backend_runtime"
    let name = "Echooooo 本地后台运行引擎"
    let category = "core"
    let isRequired = true

    private static let requiredModules = [
        "fastapi",
        "uvicorn",
        "httpx",
        "sherpa_onnx",
        "onnxruntime",
        "yt_dlp",
        "pydantic",
        "websockets",
    ]

    func inspect(context: EnvironmentProbeContext) async -> EnvironmentComponentStatus {
        let fm = FileManager.default
        let bundleExec = context.appBundleURL
            .appendingPathComponent("Contents/Resources/backend-runtime/echobean-backend")
        let userExec = context.userRuntimeRoot.appendingPathComponent("echobean-backend")

        var methods: [EnvironmentDeployMethodSpec] = [
            EnvironmentDeployMethodSpec(
                method: "download_release_runtime",
                label: "一键下载并部署独立运行时",
                description: "从官方 GitHub Releases 自动拉取并部署独立 backend-runtime（内含 Python、SenseVoice 引擎与 FFmpeg）。",
                automated: true,
                actionType: "in_app_download",
                downloadURL: "https://github.com/zujianzhao4-coder/Echooooo/releases/latest",
                mirrorURLs: [
                    "https://github.com/zujianzhao4-coder/Echooooo/releases/latest/download/Echooooo-macOS-arm64.dmg"
                ],
                sizeMB: 105.0
            )
        ]

        if let repo = context.repoRootPath,
           fm.fileExists(atPath: (repo as NSString).appendingPathComponent("backend/requirements.txt")),
           (context.uvPath != nil || context.systemPython3Path != nil) {
            methods.append(
                EnvironmentDeployMethodSpec(
                    method: "setup_python_venv",
                    label: "从源码自动创建 .venv 并安装依赖",
                    description: "在源码仓库创建隔离虚拟环境并安装 backend/requirements.txt（支持国内镜像自动回退）。",
                    automated: true,
                    actionType: "auto_deploy",
                    command: "python3 -m venv .venv && ./.venv/bin/pip install -r backend/requirements.txt",
                    mirrorURLs: [
                        "https://pypi.tuna.tsinghua.edu.cn/simple",
                        "https://pypi.org/simple"
                    ]
                )
            )
        }

        methods.append(
            EnvironmentDeployMethodSpec(
                method: "open_releases_page",
                label: "前往 GitHub Releases 下载完整安装包",
                description: "下载完整版 Echooooo-macOS-arm64.dmg 拖入「应用程序」覆盖即可开箱使用。",
                automated: false,
                actionType: "open_external",
                downloadURL: "https://github.com/zujianzhao4-coder/Echooooo/releases/latest"
            )
        )

        if fm.isExecutableFile(atPath: bundleExec.path) {
            return EnvironmentComponentStatus(
                id: id,
                name: name,
                category: category,
                required: true,
                status: "ready",
                detail: "已内置自包含后端运行时（免 Python 环境开箱可用）。",
                path: bundleExec.path,
                version: "bundled",
                deployMethods: methods,
                recommendedMethod: "download_release_runtime",
                isNative: true
            )
        }

        if fm.isExecutableFile(atPath: userExec.path) {
            return EnvironmentComponentStatus(
                id: id,
                name: name,
                category: category,
                required: true,
                status: "ready",
                detail: "已使用本地部署的独立运行时（Application Support）。",
                path: userExec.path,
                version: "deployed",
                deployMethods: methods,
                recommendedMethod: "download_release_runtime",
                isNative: true
            )
        }

        if let repo = context.repoRootPath, let py = context.pythonExecutablePath {
            let missingPkgs = await checkMissingPythonPackages(pythonPath: py, repoRoot: repo)
            if missingPkgs.isEmpty {
                return EnvironmentComponentStatus(
                    id: id,
                    name: name,
                    category: category,
                    required: true,
                    status: "ready",
                    detail: "源码运行环境就绪（\(py)）。",
                    path: py,
                    version: "source",
                    deployMethods: methods,
                    recommendedMethod: "setup_python_venv",
                    isNative: true
                )
            }
            return EnvironmentComponentStatus(
                id: id,
                name: name,
                category: category,
                required: true,
                status: "missing",
                detail: "检测到 Python 解释器，但缺少运行依赖：\(missingPkgs.joined(separator: ", "))。",
                path: py,
                version: "incomplete",
                deployMethods: methods,
                recommendedMethod: "setup_python_venv",
                isNative: true
            )
        }

        let missingDetail: String
        let recMethod: String
        if let repo = context.repoRootPath {
            missingDetail = "检测到源码目录（\(repo)），但未找到可用的 .venv 或完整 Python 依赖环境。"
            recMethod = (context.uvPath != nil || context.systemPython3Path != nil)
                ? "setup_python_venv"
                : "download_release_runtime"
        } else {
            missingDetail = "当前应用未内置独立后端运行时，且本机未找到已部署的 Echooooo 后台环境。"
            recMethod = "download_release_runtime"
        }

        return EnvironmentComponentStatus(
            id: id,
            name: name,
            category: category,
            required: true,
            status: "missing",
            detail: missingDetail,
            path: nil,
            version: nil,
            deployMethods: methods,
            recommendedMethod: recMethod,
            isNative: true
        )
    }

    func deploy(
        method: String,
        context: EnvironmentProbeContext,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        let chosen: String
        if method == "auto" {
            if let repo = context.repoRootPath,
               FileManager.default.fileExists(atPath: (repo as NSString).appendingPathComponent("backend/requirements.txt")),
               (context.uvPath != nil || context.systemPython3Path != nil) {
                chosen = "setup_python_venv"
            } else {
                chosen = "download_release_runtime"
            }
        } else {
            chosen = method
        }

        switch chosen {
        case "download_release_runtime":
            return try await deployRuntimeFromRelease(context: context, onProgress: onProgress)
        case "setup_python_venv":
            return try await deploySourceVenv(context: context, onProgress: onProgress)
        default:
            throw NativeProcessError.nonZeroExit(1, "不支持的部署方式: \(method)")
        }
    }

    private func checkMissingPythonPackages(pythonPath: String, repoRoot: String) async -> [String] {
        let script = """
        import importlib.util, json
        mods = \(Self.requiredModules)
        missing = [m for m in mods if importlib.util.find_spec(m) is None]
        print(json.dumps(missing))
        """
        guard let res = try? await NativeProcessRunner.run(
            executable: pythonPath,
            arguments: ["-c", script],
            currentDirectory: repoRoot
        ), res.exitCode == 0 else {
            return Self.requiredModules
        }
        guard let data = res.output.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return []
        }
        return arr
    }

    private func deploySourceVenv(
        context: EnvironmentProbeContext,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        guard let repo = context.repoRootPath else {
            throw NativeProcessError.nonZeroExit(1, "未找到包含 backend/requirements.txt 的仓库目录")
        }
        let reqFile = (repo as NSString).appendingPathComponent("backend/requirements.txt")
        guard FileManager.default.fileExists(atPath: reqFile) else {
            throw NativeProcessError.nonZeroExit(1, "缺少 backend/requirements.txt")
        }

        let venvDir = (repo as NSString).appendingPathComponent(".venv")
        let venvPython = (venvDir as NSString).appendingPathComponent("bin/python")
        let basePy = context.systemPython3Path ?? context.pythonExecutablePath

        if !FileManager.default.isExecutableFile(atPath: venvPython) {
            onProgress(15.0, "正在创建 Python 隔离虚拟环境 (.venv)…")
            if let uv = context.uvPath {
                var args = ["venv", venvDir]
                if let basePy {
                    args = ["venv", "--python", basePy, venvDir]
                }
                _ = try await NativeProcessRunner.runChecked(executable: uv, arguments: args, currentDirectory: repo)
            } else if let py = basePy {
                _ = try await NativeProcessRunner.runChecked(executable: py, arguments: ["-m", "venv", venvDir], currentDirectory: repo)
            } else {
                throw NativeProcessError.nonZeroExit(1, "未检测到可用的 Python 3 解释器")
            }
        }

        onProgress(40.0, "正在安装 Echooooo 后端依赖 (pip)…")
        do {
            if let uv = context.uvPath {
                _ = try await NativeProcessRunner.runChecked(
                    executable: uv,
                    arguments: ["pip", "install", "--python", venvPython, "imageio-ffmpeg", "-r", reqFile],
                    currentDirectory: repo
                )
            } else {
                _ = try await NativeProcessRunner.runChecked(
                    executable: venvPython,
                    arguments: ["-m", "pip", "install", "--upgrade", "pip"],
                    currentDirectory: repo
                )
                _ = try await NativeProcessRunner.runChecked(
                    executable: venvPython,
                    arguments: ["-m", "pip", "install", "imageio-ffmpeg", "-r", reqFile],
                    currentDirectory: repo
                )
            }
        } catch {
            // Retry via Tsinghua PyPI mirror if default PyPI fails in restricted networks
            onProgress(60.0, "默认源较慢，正在切换国内镜像重试安装…")
            let mirror = "https://pypi.tuna.tsinghua.edu.cn/simple"
            if let uv = context.uvPath {
                _ = try await NativeProcessRunner.runChecked(
                    executable: uv,
                    arguments: ["pip", "install", "--python", venvPython, "-i", mirror, "imageio-ffmpeg", "-r", reqFile],
                    currentDirectory: repo
                )
            } else {
                _ = try await NativeProcessRunner.runChecked(
                    executable: venvPython,
                    arguments: ["-m", "pip", "install", "-i", mirror, "imageio-ffmpeg", "-r", reqFile],
                    currentDirectory: repo
                )
            }
        }

        onProgress(95.0, "正在校验虚拟环境依赖…")
        let missing = await checkMissingPythonPackages(pythonPath: venvPython, repoRoot: repo)
        if !missing.isEmpty {
            throw NativeProcessError.nonZeroExit(1, "安装完成但仍有缺失模块：\(missing.joined(separator: ", "))")
        }
        return venvPython
    }

    private func deployRuntimeFromRelease(
        context: EnvironmentProbeContext,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        onProgress(5.0, "正在查询最新官方发布包…")
        let assetURL = try await resolveRuntimeDownloadURL(customMirror: context.customMirrorURL)
        let downloader = ReleaseDownloadSession(onProgress: onProgress)
        let downloadedFile = try await downloader.download(from: assetURL)
        defer { try? FileManager.default.removeItem(at: downloadedFile) }

        let fm = FileManager.default
        let stagingParent = context.userRuntimeRoot
            .deletingLastPathComponent()
            .appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingParent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingParent) }

        let stagedRuntimeDir = stagingParent.appendingPathComponent("backend-runtime", isDirectory: true)
        let lowerName = assetURL.lastPathComponent.lowercased()

        if lowerName.hasSuffix(".dmg") {
            let mountPoint = FileManager.default.temporaryDirectory
                .appendingPathComponent("echobean-mnt-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: mountPoint) }

            onProgress(78.0, "正在挂载 DMG 并提取内置运行引擎…")
            _ = try await NativeProcessRunner.runChecked(
                executable: "/usr/bin/hdiutil",
                arguments: ["attach", downloadedFile.path, "-nobrowse", "-readonly", "-quiet", "-mountpoint", mountPoint.path]
            )
            defer {
                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", mountPoint.path, "-force", "-quiet"]
                try? detach.run()
                detach.waitUntilExit()
            }

            let srcRuntime = mountPoint
                .appendingPathComponent("Echooooo.app/Contents/Resources/backend-runtime", isDirectory: true)
            guard fm.fileExists(atPath: srcRuntime.appendingPathComponent("echobean-backend").path) else {
                throw NativeProcessError.nonZeroExit(1, "DMG 中未包含 backend-runtime")
            }
            _ = try await NativeProcessRunner.runChecked(
                executable: "/usr/bin/ditto",
                arguments: [srcRuntime.path, stagedRuntimeDir.path]
            )
        } else if lowerName.hasSuffix(".tar.gz") || lowerName.hasSuffix(".tgz") {
            onProgress(78.0, "正在解压独立运行时压缩包…")
            try fm.createDirectory(at: stagedRuntimeDir, withIntermediateDirectories: true)
            _ = try await NativeProcessRunner.runChecked(
                executable: "/usr/bin/tar",
                arguments: ["-xzf", downloadedFile.path, "-C", stagingParent.path]
            )
        } else if lowerName.hasSuffix(".zip") {
            onProgress(78.0, "正在解压独立运行时…")
            let unzipDir = stagingParent.appendingPathComponent("unzip", isDirectory: true)
            try fm.createDirectory(at: unzipDir, withIntermediateDirectories: true)
            _ = try await NativeProcessRunner.runChecked(
                executable: "/usr/bin/ditto",
                arguments: ["-x", "-k", downloadedFile.path, unzipDir.path]
            )
            let directRuntime = unzipDir.appendingPathComponent("backend-runtime", isDirectory: true)
            let appRuntime = unzipDir.appendingPathComponent("Echooooo.app/Contents/Resources/backend-runtime", isDirectory: true)
            if fm.fileExists(atPath: directRuntime.appendingPathComponent("echobean-backend").path) {
                try fm.moveItem(at: directRuntime, to: stagedRuntimeDir)
            } else if fm.fileExists(atPath: appRuntime.appendingPathComponent("echobean-backend").path) {
                try fm.moveItem(at: appRuntime, to: stagedRuntimeDir)
            } else {
                throw NativeProcessError.nonZeroExit(1, "压缩包中未找到 echobean-backend")
            }
        } else {
            throw NativeProcessError.nonZeroExit(1, "不支持的运行时包格式：\(assetURL.lastPathComponent)")
        }

        let stagedExec = stagedRuntimeDir.appendingPathComponent("echobean-backend")
        guard fm.fileExists(atPath: stagedExec.path) else {
            throw NativeProcessError.nonZeroExit(1, "提取运行时失败：缺少 echobean-backend")
        }

        onProgress(92.0, "正在配置可执行权限并完成本地部署…")
        _ = try? await NativeProcessRunner.run(
            executable: "/usr/bin/xattr",
            arguments: ["-dr", "com.apple.quarantine", stagedRuntimeDir.path]
        )
        _ = try await NativeProcessRunner.runChecked(
            executable: "/bin/chmod",
            arguments: ["+x", stagedExec.path]
        )
        let stagedFFmpeg = stagedRuntimeDir.appendingPathComponent("bin/ffmpeg")
        if fm.fileExists(atPath: stagedFFmpeg.path) {
            _ = try? await NativeProcessRunner.run(executable: "/bin/chmod", arguments: ["+x", stagedFFmpeg.path])
        }

        let runtimeParent = context.userRuntimeRoot.deletingLastPathComponent()
        try fm.createDirectory(at: runtimeParent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: context.userRuntimeRoot.path) {
            try fm.removeItem(at: context.userRuntimeRoot)
        }
        try fm.moveItem(at: stagedRuntimeDir, to: context.userRuntimeRoot)

        let finalExec = context.userRuntimeRoot.appendingPathComponent("echobean-backend").path
        onProgress(100.0, "独立运行时部署完成")
        return finalExec
    }

    private func resolveRuntimeDownloadURL(customMirror: String?) async throws -> URL {
        // 1. Optional custom mirror base URL if provided by user
        if let raw = customMirror?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let url = URL(string: raw),
           raw.hasSuffix(".dmg") || raw.hasSuffix(".tar.gz") || raw.hasSuffix(".zip") {
            return url
        }

        // 2. Query GitHub Releases API for lightweight runtime archive first, then canonical DMG
        let apiURL = URL(string: "https://api.github.com/repos/zujianzhao4-coder/Echooooo/releases?per_page=8")!
        var req = URLRequest(url: apiURL, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let (data, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse,
           (200...299).contains(http.statusCode),
           let releases = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for rel in releases {
                if (rel["draft"] as? Bool) == true { continue }
                guard let assets = rel["assets"] as? [[String: Any]] else { continue }
                for preferredName in [
                    "Echooooo-backend-runtime-macos-arm64.tar.gz",
                    "Echooooo-backend-runtime-macos-arm64.zip",
                    "Echooooo-macOS-arm64.dmg",
                    "Echooooo-macOS-arm64.zip",
                ] {
                    if let asset = assets.first(where: { ($0["name"] as? String) == preferredName }),
                       let dl = asset["browser_download_url"] as? String,
                       let url = URL(string: dl) {
                        return url
                    }
                }
            }
        }

        // 3. Deterministic fallback to GitHub Releases latest DMG URL
        return URL(string: "https://github.com/zujianzhao4-coder/Echooooo/releases/latest/download/Echooooo-macOS-arm64.dmg")!
    }
}

struct FFmpegNativeProvider: EnvironmentDeploymentProviding {
    let id = "ffmpeg"
    let name = "FFmpeg 音视频处理引擎"
    let category = "media"
    let isRequired = true

    func inspect(context: EnvironmentProbeContext) async -> EnvironmentComponentStatus {
        let fm = FileManager.default
        let homeBin = ("~/.local/bin/ffmpeg" as NSString).expandingTildeInPath
        let dataRuntimeBin = ("~/.local/share/echooooo/runtime/bin/ffmpeg" as NSString).expandingTildeInPath
        let candidates = [
            context.appBundleURL.appendingPathComponent("Contents/Resources/backend-runtime/bin/ffmpeg").path,
            context.userRuntimeRoot.appendingPathComponent("bin/ffmpeg").path,
            dataRuntimeBin,
            homeBin,
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
        ]
        var found = candidates.first { fm.isExecutableFile(atPath: $0) }
        if found == nil,
           let res = try? await NativeProcessRunner.run(executable: "/usr/bin/which", arguments: ["ffmpeg"]),
           res.exitCode == 0 {
            let trimmed = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { found = trimmed }
        }

        var methods: [EnvironmentDeployMethodSpec] = []
        if context.brewPath != nil {
            methods.append(
                EnvironmentDeployMethodSpec(
                    method: "homebrew",
                    label: "通过 Homebrew 安装 ffmpeg",
                    description: "自动执行 brew install ffmpeg。",
                    automated: true,
                    actionType: "auto_deploy",
                    command: "brew install ffmpeg"
                )
            )
        }
        methods.append(
            EnvironmentDeployMethodSpec(
                method: "manual",
                label: "或部署 Echooooo 独立运行时（已内置 FFmpeg）",
                description: "若无 Homebrew，部署上方「Echooooo 本地后台运行引擎」即可自动包含 FFmpeg。",
                automated: false,
                actionType: "open_external",
                command: "brew install ffmpeg"
            )
        )

        if let found {
            return EnvironmentComponentStatus(
                id: id,
                name: name,
                category: category,
                required: true,
                status: "ready",
                detail: "FFmpeg 已就绪（\(found)）。",
                path: found,
                deployMethods: methods,
                isNative: true
            )
        }

        return EnvironmentComponentStatus(
            id: id,
            name: name,
            category: category,
            required: true,
            status: "missing",
            detail: "未检测到 ffmpeg，录音转码与视频抽音将受限。",
            path: nil,
            deployMethods: methods,
            recommendedMethod: context.brewPath != nil ? "homebrew" : "manual",
            isNative: true
        )
    }

    func deploy(
        method: String,
        context: EnvironmentProbeContext,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        guard let brew = context.brewPath else {
            throw NativeProcessError.nonZeroExit(1, "未检测到 Homebrew，请先安装 Homebrew 或直接部署独立运行时。")
        }
        onProgress(20.0, "正在通过 Homebrew 安装 ffmpeg…")
        _ = try await NativeProcessRunner.runChecked(executable: brew, arguments: ["install", "ffmpeg"])
        let brewPrefix = (try? await NativeProcessRunner.runChecked(executable: brew, arguments: ["--prefix"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFFmpeg: String = {
            if let prefix = brewPrefix, !prefix.isEmpty {
                let candidate = "\(prefix)/bin/ffmpeg"
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
            for fallback in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"] {
                if FileManager.default.isExecutableFile(atPath: fallback) {
                    return fallback
                }
            }
            return "/opt/homebrew/bin/ffmpeg"
        }()
        onProgress(100.0, "FFmpeg 安装完成")
        return resolvedFFmpeg
    }
}

struct MicrophonePermissionNativeProvider: EnvironmentDeploymentProviding {
    let id = "microphone_permission"
    let name = "macOS 麦克风录制权限"
    let category = "permissions"
    let isRequired = true

    func inspect(context: EnvironmentProbeContext) async -> EnvironmentComponentStatus {
        _ = context
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return EnvironmentComponentStatus(
                id: id,
                name: name,
                category: category,
                required: true,
                status: "ready",
                detail: "麦克风访问已授权，可直接开始本地录音与 3 秒试录。",
                version: "已授权",
                deployMethods: [],
                isNative: true
            )
        case .notDetermined:
            return EnvironmentComponentStatus(
                id: id,
                name: name,
                category: category,
                required: true,
                status: "missing",
                detail: "尚未授予麦克风权限，点击授权后即可开始本地录音。",
                deployMethods: [
                    EnvironmentDeployMethodSpec(
                        method: "request_permission",
                        label: "授权麦克风",
                        description: "请求 macOS 系统麦克风访问权限。",
                        automated: true,
                        actionType: "auto_deploy"
                    )
                ],
                recommendedMethod: "request_permission",
                isNative: true
            )
        case .denied, .restricted:
            return EnvironmentComponentStatus(
                id: id,
                name: name,
                category: category,
                required: true,
                status: "error",
                detail: "麦克风权限已被系统拒绝，请在「系统设置 → 隐私与安全性 → 麦克风」中允许 Echooooo。",
                deployMethods: [
                    EnvironmentDeployMethodSpec(
                        method: "open_privacy_settings",
                        label: "前往授权",
                        description: "打开 macOS 隐私与安全性中的麦克风设置面板。",
                        automated: true,
                        actionType: "open_external"
                    )
                ],
                recommendedMethod: "open_privacy_settings",
                isNative: true
            )
        @unknown default:
            return EnvironmentComponentStatus(
                id: id,
                name: name,
                category: category,
                required: true,
                status: "missing",
                detail: "需要确认 macOS 麦克风访问权限。",
                deployMethods: [
                    EnvironmentDeployMethodSpec(
                        method: "request_permission",
                        label: "授权麦克风",
                        description: "请求 macOS 系统麦克风访问权限。",
                        automated: true,
                        actionType: "auto_deploy"
                    )
                ],
                recommendedMethod: "request_permission",
                isNative: true
            )
        }
    }

    func deploy(
        method: String,
        context: EnvironmentProbeContext,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        _ = context
        let current = AVCaptureDevice.authorizationStatus(for: .audio)
        if method == "open_privacy_settings" || current == .denied || current == .restricted {
            onProgress(50.0, "正在打开系统麦克风隐私设置…")
            await MainActor.run {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            }
            onProgress(100.0, "已打开系统设置，勾选 Echooooo 后点击重新检测")
            return "已打开系统设置"
        }
        if current == .authorized {
            onProgress(100.0, "麦克风权限已就绪")
            return "麦克风已授权"
        }
        onProgress(40.0, "正在请求系统麦克风访问权限…")
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        if granted {
            onProgress(100.0, "麦克风权限已授权")
            return "麦克风已授权"
        }
        throw NativeProcessError.nonZeroExit(1, "未获得麦克风权限，请前往「系统设置 → 隐私与安全性 → 麦克风」开启。")
    }
}

// MARK: - Unified Preflight & Deployment Service

@MainActor
final class EnvironmentPreflightService: ObservableObject {
    @Published private(set) var hostTooling: HostToolingSnapshot = .empty
    @Published private(set) var nativeItems: [EnvironmentComponentStatus] = []
    @Published private(set) var backendEnvironment: EnvironmentStatusResponse?
    @Published private(set) var isChecking: Bool = false
    @Published private(set) var isDeployingMissingBatch: Bool = false
    @Published private(set) var activeDeployTarget: String?
    @Published private(set) var deployLogs: [String] = []

    private var providers: [any EnvironmentDeploymentProviding] = []
    @Published private var nativeDeployStates: [String: EnvironmentDeployJobState] = [:]
    @Published private var sseDeployStates: [String: EnvironmentDeployJobState] = [:]
    private var pollingTask: Task<Void, Never>?

    init() {
        registerProvider(BackendRuntimeNativeProvider())
        registerProvider(MicrophonePermissionNativeProvider())
        registerProvider(FFmpegNativeProvider())
    }

    /// Extensible plugin registration point for additional native environment probes/deployers.
    func registerProvider(_ provider: any EnvironmentDeploymentProviding) {
        if let idx = providers.firstIndex(where: { $0.id == provider.id }) {
            providers[idx] = provider
        } else {
            providers.append(provider)
        }
    }

    var mergedItems: [EnvironmentComponentStatus] {
        var result: [EnvironmentComponentStatus] = []
        let backendItems = backendEnvironment?.items ?? []
        let backendMap = Dictionary(backendItems.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })

        let applySSEOverlay: (EnvironmentComponentStatus) -> EnvironmentComponentStatus = { item in
            guard let live = self.sseDeployStates[item.id] else { return item }
            if live.deploying {
                return EnvironmentComponentStatus(
                    id: item.id,
                    name: item.name,
                    category: item.category,
                    required: item.required,
                    status: "deploying",
                    detail: live.message.isEmpty ? item.detail : live.message,
                    path: item.path,
                    version: item.version,
                    deployMethods: item.deployMethods,
                    recommendedMethod: item.recommendedMethod,
                    deployState: live,
                    isNative: item.isNative
                )
            }
            if !live.error.isEmpty && item.statusKind != .ready {
                return EnvironmentComponentStatus(
                    id: item.id,
                    name: item.name,
                    category: item.category,
                    required: item.required,
                    status: "error",
                    detail: item.detail,
                    path: item.path,
                    version: item.version,
                    deployMethods: item.deployMethods,
                    recommendedMethod: item.recommendedMethod,
                    deployState: live,
                    isNative: item.isNative
                )
            }
            return item
        }

        for native in nativeItems {
            let liveState = nativeDeployStates[native.id]
            let adjustedNative: EnvironmentComponentStatus
            if let liveState, liveState.deploying || (!liveState.error.isEmpty && native.statusKind != .ready) || !liveState.message.isEmpty {
                adjustedNative = EnvironmentComponentStatus(
                    id: native.id,
                    name: native.name,
                    category: native.category,
                    required: native.required,
                    status: liveState.deploying ? "deploying" : (!liveState.error.isEmpty && native.statusKind != .ready ? "error" : native.status),
                    detail: liveState.deploying ? liveState.message : (!liveState.error.isEmpty && native.statusKind != .ready ? liveState.error : native.detail),
                    path: native.path,
                    version: native.version,
                    deployMethods: native.deployMethods,
                    recommendedMethod: native.recommendedMethod,
                    deployState: liveState,
                    isNative: true
                )
            } else {
                adjustedNative = native
            }

            if native.id == "backend_runtime" || native.id == "microphone_permission" {
                result.append(adjustedNative)
            } else if let backendItem = backendMap[native.id] {
                result.append(applySSEOverlay(backendItem))
            } else {
                result.append(adjustedNative)
            }
        }

        let nativeIDs = Set(nativeItems.map(\.id))
        for item in backendItems where !nativeIDs.contains(item.id) {
            result.append(applySSEOverlay(item))
        }
        return result
    }

    var isBackendRuntimeReady: Bool {
        guard let item = nativeItems.first(where: { $0.id == "backend_runtime" }) else { return true }
        return item.statusKind == .ready
    }

    var missingRequiredCount: Int {
        mergedItems.filter { $0.required && ($0.statusKind == .missing || $0.statusKind == .error) }.count
    }

    var hasMissingRequiredDependencies: Bool {
        missingRequiredCount > 0
    }

    var deployableMissingRequiredItems: [EnvironmentComponentStatus] {
        mergedItems.filter { item in
            guard item.required else { return false }
            let needsAction = item.statusKind == .missing || item.statusKind == .error
            guard needsAction else { return false }
            return item.deployMethods.contains { $0.automated }
        }
    }

    var hasAnyActiveDeploy: Bool {
        isDeployingMissingBatch
            || activeDeployTarget != nil
            || mergedItems.contains { $0.deployState.deploying || $0.statusKind == .deploying }
    }

    func buildProbeContext(processManager: BackendProcessManager, customMirrorURL: String? = nil) -> EnvironmentProbeContext {
        processManager.refreshResolvedRepoPath()
        return EnvironmentProbeContext(
            appBundleURL: Bundle.main.bundleURL,
            userRuntimeRoot: BackendProcessManager.userDeployedRuntimeDirectory,
            repoRootPath: processManager.resolvedRepoPath,
            pythonExecutablePath: processManager.resolvedPythonPath,
            customMirrorURL: customMirrorURL,
            brewPath: hostTooling.brewPath,
            uvPath: hostTooling.uvPath,
            systemPython3Path: hostTooling.python3Path
        )
    }

    func refreshAll(
        processManager: BackendProcessManager,
        apiClient: EchoBeanAPIClient,
        token: String,
        customMirrorURL: String? = nil
    ) async {
        await refreshNativePreflight(processManager: processManager, customMirrorURL: customMirrorURL)
        await refreshBackendEnvironment(apiClient: apiClient, token: token)
    }

    func refreshNativePreflight(
        processManager: BackendProcessManager,
        customMirrorURL: String? = nil
    ) async {
        isChecking = true
        defer { isChecking = false }

        let snapshot = await Self.probeHostTooling()
        hostTooling = snapshot

        let ctx = buildProbeContext(processManager: processManager, customMirrorURL: customMirrorURL)
        let currentProviders = providers
        var inspected: [EnvironmentComponentStatus] = []
        for provider in currentProviders {
            let item = await provider.inspect(context: ctx)
            inspected.append(item)
        }
        nativeItems = inspected
    }

    func refreshBackendEnvironment(apiClient: EchoBeanAPIClient, token: String) async {
        do {
            let status = try await apiClient.fetchEnvironmentStatus(token: token)
            backendEnvironment = status
            for item in status.items where !item.deployState.deploying {
                sseDeployStates.removeValue(forKey: item.id)
            }
        } catch {
            // Backend offline or outdated; native items remain visible
        }
    }

    func handleSSEEnvironmentEvent(
        eventName: String,
        target: String,
        method: String,
        progressPct: Int?,
        message: String?,
        error: String?
    ) {
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTarget.isEmpty else { return }
        switch eventName {
        case "environment.deploy.progress":
            let pct = Double(progressPct ?? 0)
            let msg = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            sseDeployStates[cleanTarget] = EnvironmentDeployJobState(
                deploying: true,
                progressPct: pct,
                method: method,
                message: msg.isEmpty ? "正在部署…" : msg,
                error: ""
            )
            if !msg.isEmpty {
                appendLog("[\(cleanTarget)] \(Int(pct.rounded()))% · \(msg)")
            }
            objectWillChange.send()
        case "environment.deploy.done":
            let msg = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            sseDeployStates.removeValue(forKey: cleanTarget)
            appendLog("[\(cleanTarget)] \(msg.isEmpty ? "部署完成" : msg)")
            objectWillChange.send()
        case "environment.deploy.error":
            let err = (error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            sseDeployStates[cleanTarget] = EnvironmentDeployJobState(
                deploying: false,
                progressPct: 0,
                method: method,
                message: "",
                error: err.isEmpty ? "部署失败" : err
            )
            appendLog("[\(cleanTarget)] 部署失败：\(err.isEmpty ? "未知错误" : err)")
            objectWillChange.send()
        default:
            break
        }
    }

    func deployAllMissing(
        includeOptional: Bool = false,
        processManager: BackendProcessManager,
        apiClient: EchoBeanAPIClient,
        token: String,
        customMirrorURL: String? = nil
    ) async {
        guard !isDeployingMissingBatch else { return }
        isDeployingMissingBatch = true
        defer { isDeployingMissingBatch = false }

        appendLog("开始一键补齐缺失运行环境…")
        await refreshNativePreflight(processManager: processManager, customMirrorURL: customMirrorURL)

        // 1. Ensure backend runtime is ready before invoking backend deployers
        if let runtimeItem = nativeItems.first(where: { $0.id == "backend_runtime" }),
           runtimeItem.statusKind == .missing || runtimeItem.statusKind == .error {
            let method = runtimeItem.recommendedMethod ?? "auto"
            await deploy(
                componentId: "backend_runtime",
                method: method,
                processManager: processManager,
                apiClient: apiClient,
                token: token,
                customMirrorURL: customMirrorURL
            )
        }

        // 2. Prompt macOS Microphone permission if still undetermined
        if let micItem = nativeItems.first(where: { $0.id == "microphone_permission" }),
           micItem.statusKind == .missing {
            await deploy(
                componentId: "microphone_permission",
                method: "request_permission",
                processManager: processManager,
                apiClient: apiClient,
                token: token,
                customMirrorURL: customMirrorURL
            )
        }

        await refreshBackendEnvironment(apiClient: apiClient, token: token)

        // 3. Batch-deploy remaining backend dependencies via /api/environment/deploy-missing
        if processManager.runState.isRunning || backendEnvironment != nil {
            do {
                let res = try await apiClient.deployMissingEnvironment(
                    includeOptional: includeOptional,
                    targets: nil,
                    force: false,
                    sync: false,
                    token: token
                )
                if let env = res.environment {
                    backendEnvironment = env
                }
                if !res.targets.isEmpty {
                    appendLog("已触发一键补齐：\(res.targets.joined(separator: ", "))")
                    startPollingBackendEnvironment(apiClient: apiClient, token: token)
                } else {
                    appendLog("后端核心依赖均已就绪或无需自动部署。")
                }
            } catch {
                appendLog("调用批量部署接口失败：\(error.localizedDescription)")
            }
        } else {
            // Backend offline fallback: deploy native FFmpeg if Homebrew is present
            if let ff = nativeItems.first(where: { $0.id == "ffmpeg" }),
               ff.statusKind == .missing,
               ff.deployMethods.contains(where: { $0.automated }) {
                await deploy(
                    componentId: "ffmpeg",
                    method: ff.recommendedMethod ?? "homebrew",
                    processManager: processManager,
                    apiClient: apiClient,
                    token: token,
                    customMirrorURL: customMirrorURL
                )
            }
        }
    }

    func deploy(
        componentId: String,
        method: String = "auto",
        processManager: BackendProcessManager,
        apiClient: EchoBeanAPIClient,
        token: String,
        customMirrorURL: String? = nil
    ) async {
        activeDeployTarget = componentId
        defer {
            if activeDeployTarget == componentId {
                activeDeployTarget = nil
            }
        }

        let isBackendOffline = !processManager.runState.isRunning && backendEnvironment == nil
        let shouldHandleNatively = (componentId == "backend_runtime")
            || (componentId == "microphone_permission")
            || (isBackendOffline && providers.contains { $0.id == componentId })
            || method == "download_release_runtime"
            || method == "setup_python_venv"
            || method == "request_permission"
            || method == "open_privacy_settings"

        if shouldHandleNatively, let provider = providers.first(where: { $0.id == componentId }) {
            appendLog("[\(componentId)] 开始原生部署（方式：\(method)）...")
            nativeDeployStates[componentId] = EnvironmentDeployJobState(
                deploying: true,
                progressPct: 5.0,
                method: method,
                message: "正在准备部署 \(provider.name)…",
                error: ""
            )
            let ctx = buildProbeContext(processManager: processManager, customMirrorURL: customMirrorURL)
            do {
                let outcome = try await provider.deploy(method: method, context: ctx) { [weak self] pct, msg in
                    Task { @MainActor [weak self] in
                        self?.nativeDeployStates[componentId] = EnvironmentDeployJobState(
                            deploying: true,
                            progressPct: pct,
                            method: method,
                            message: msg,
                            error: ""
                        )
                        self?.appendLog("[\(componentId)] \(Int(pct.rounded()))% · \(msg)")
                    }
                }
                nativeDeployStates[componentId] = EnvironmentDeployJobState(
                    deploying: false,
                    progressPct: 100.0,
                    method: method,
                    message: "部署完成：\(outcome)",
                    error: ""
                )
                appendLog("[\(componentId)] 部署完成：\(outcome)")
                await refreshNativePreflight(processManager: processManager, customMirrorURL: customMirrorURL)
                if componentId == "backend_runtime" {
                    appendLog("[backend_runtime] 正在拉起本地后台服务...")
                    await processManager.restartBackend()
                    await refreshBackendEnvironment(apiClient: apiClient, token: token)
                }
            } catch {
                let msg = error.localizedDescription
                nativeDeployStates[componentId] = EnvironmentDeployJobState(
                    deploying: false,
                    progressPct: 0.0,
                    method: method,
                    message: "",
                    error: msg
                )
                appendLog("[\(componentId)] 部署失败：\(msg)")
            }
            return
        }

        // Delegate to backend /api/environment/deploy
        appendLog("[\(componentId)] 请求后端部署（方式：\(method)）...")
        do {
            let res = try await apiClient.deployEnvironmentTarget(
                target: componentId,
                method: method,
                force: false,
                sync: false,
                token: token
            )
            if let env = res.environment {
                backendEnvironment = env
            }
            if let err = res.error, !err.isEmpty {
                appendLog("[\(componentId)] 部署失败：\(err)")
            } else {
                startPollingBackendEnvironment(apiClient: apiClient, token: token)
            }
        } catch {
            appendLog("[\(componentId)] 调用部署接口失败：\(error.localizedDescription)")
        }
    }

    func startPollingBackendEnvironment(apiClient: EchoBeanAPIClient, token: String) {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<180 {
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled else { break }
                await self.refreshBackendEnvironment(apiClient: apiClient, token: token)
                let stillDeploying = self.backendEnvironment?.items.contains { $0.deployState.deploying } ?? false
                if !stillDeploying {
                    break
                }
            }
        }
    }

    func appendLog(_ line: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        deployLogs.append("[\(f.string(from: Date()))] \(line)")
        if deployLogs.count > 200 {
            deployLogs.removeFirst(deployLogs.count - 200)
        }
    }

    private static func probeHostTooling() async -> HostToolingSnapshot {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            func firstExec(_ candidates: [String]) -> String? {
                candidates.first { fm.isExecutableFile(atPath: $0) }
            }

            let brew = firstExec(["/opt/homebrew/bin/brew", "/usr/local/bin/brew"])
            let uv = firstExec([
                ("~/.local/bin/uv" as NSString).expandingTildeInPath,
                "/opt/homebrew/bin/uv",
                "/usr/local/bin/uv",
            ])
            let py3 = firstExec([
                ("~/miniforge3/bin/python" as NSString).expandingTildeInPath,
                "/opt/homebrew/bin/python3",
                "/usr/local/bin/python3",
                "/usr/bin/python3",
            ])

            let obsidianRoot = ("~/Documents/Obsidian Vault" as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            let hasObsidian = fm.fileExists(atPath: obsidianRoot, isDirectory: &isDir) && isDir.boolValue

            var freeGB = 0.0
            let homeURL = fm.homeDirectoryForCurrentUser
            if let vals = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
               let bytes = vals.volumeAvailableCapacityForImportantUsage {
                freeGB = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
            }

            #if arch(arm64)
            let arch = "arm64"
            #else
            let arch = "x86_64"
            #endif
            let osVer = ProcessInfo.processInfo.operatingSystemVersion
            let osString = "macOS \(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"

            return HostToolingSnapshot(
                arch: arch,
                macOSVersion: osString,
                brewPath: brew,
                uvPath: uv,
                python3Path: py3,
                freeDiskGB: (freeGB * 10).rounded() / 10,
                obsidianVaultDetected: hasObsidian
            )
        }.value
    }
}
