import Darwin
import Foundation

public enum PendingReceiptOutcome: Equatable, Sendable {
    case none
    case verifiedUpgrade(UpdateReceipt)
    case mismatchOrRollback(expected: UpdateReceipt, actualVersion: String, actualBuild: Int)
}

/// Zero-loss detached atomic bundle swapper & receipt store for Echooooo macOS OTA updates.
public final class EchoUpdateInstaller: @unchecked Sendable {
    public let updatesRootURL: URL
    public let logFileURL: URL

    public static var defaultUpdatesRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Echooooo/updates", isDirectory: true)
    }

    public static var defaultLogFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Echooooo/updater.log", isDirectory: false)
    }

    public init(
        updatesRootURL: URL = EchoUpdateInstaller.defaultUpdatesRootURL,
        logFileURL: URL = EchoUpdateInstaller.defaultLogFileURL
    ) {
        self.updatesRootURL = updatesRootURL
        self.logFileURL = logFileURL
    }

    public var pendingReceiptURL: URL {
        updatesRootURL.appendingPathComponent("pending_update_receipt.json", isDirectory: false)
    }

    // MARK: - Pending Update Receipt

    public func writePendingReceipt(_ receipt: UpdateReceipt) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: updatesRootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(receipt)
        let tmpURL = updatesRootURL.appendingPathComponent(".pending_update_receipt.\(UUID().uuidString).tmp")
        try data.write(to: tmpURL, options: .atomic)
        if fm.fileExists(atPath: pendingReceiptURL.path) {
            try fm.removeItem(at: pendingReceiptURL)
        }
        try fm.moveItem(at: tmpURL, to: pendingReceiptURL)
    }

    public func peekPendingReceipt() -> UpdateReceipt? {
        guard let data = try? Data(contentsOf: pendingReceiptURL) else { return nil }
        return try? JSONDecoder().decode(UpdateReceipt.self, from: data)
    }

    public func consumePendingReceipt() -> UpdateReceipt? {
        guard let receipt = peekPendingReceipt() else { return nil }
        try? FileManager.default.removeItem(at: pendingReceiptURL)
        return receipt
    }

    /// Consumes (and always deletes) `pending_update_receipt.json`, verifying that the running app
    /// actually matches `receipt.toVersion` and `receipt.toBuild` before claiming a successful upgrade.
    public func consumePendingReceipt(
        currentVersion: String,
        currentBuild: Int
    ) -> PendingReceiptOutcome {
        guard let receipt = consumePendingReceipt() else {
            return .none
        }
        let normCurrent = currentVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let normTarget = receipt.toVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if normCurrent == normTarget && currentBuild == receipt.toBuild {
            return .verifiedUpgrade(receipt)
        }
        return .mismatchOrRollback(
            expected: receipt,
            actualVersion: normCurrent,
            actualBuild: currentBuild
        )
    }

    public func clearPendingReceipt() {
        try? FileManager.default.removeItem(at: pendingReceiptURL)
    }

    // MARK: - Install Target Context

    public static func detectInstallContext(
        bundleURL: URL = Bundle.main.bundleURL,
        applicationsDestination: URL = URL(fileURLWithPath: "/Applications/Echooooo.app")
    ) -> InstallTargetContext {
        let standardized = bundleURL.standardizedFileURL
        guard standardized.pathExtension.lowercased() == "app" else {
            return .notAppBundle(standardized)
        }

        let isReadOnlyVolume: Bool = {
            if standardized.path.hasPrefix("/Volumes/") {
                if let values = try? standardized.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
                   values.volumeIsReadOnly == true {
                    return true
                }
                // App Translocation or mounted read-only DMG under /Volumes
                if !FileManager.default.isWritableFile(atPath: standardized.deletingLastPathComponent().path) {
                    return true
                }
            }
            if let values = try? standardized.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
               values.volumeIsReadOnly == true {
                return true
            }
            if standardized.path.contains("/AppTranslocation/") {
                return true
            }
            return false
        }()

        if isReadOnlyVolume {
            return .readOnlyVolume(currentBundleURL: standardized, recommendedDestination: applicationsDestination)
        }

        let parentPath = standardized.deletingLastPathComponent().path
        if FileManager.default.isWritableFile(atPath: parentPath) {
            return .writableTarget(standardized)
        }
        return .requiresAdminElevation(standardized)
    }

    // MARK: - Detached Atomic Swapper

    /// Validates all swapper paths strictly before spawning (never shell-interpolates untrusted values).
    public static func validateSwapperPath(_ url: URL, mustBeAppBundle: Bool = true) throws -> String {
        var path = url.standardizedFileURL.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        guard path.hasPrefix("/"),
              path != "/",
              !path.contains("\n"),
              !path.contains("\r"),
              !path.contains("\0") else {
            throw UpdateError.swapperLaunchFailed("目标安装路径无效")
        }
        if mustBeAppBundle && !path.lowercased().hasSuffix(".app") {
            throw UpdateError.swapperLaunchFailed("目标路径不是有效的 .app 应用包")
        }
        return path
    }

    /// Writes the standalone atomic swapper helper script (0700) into `stagingRootURL` and returns its URL.
    public func writeSwapperScript(in stagingRootURL: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(
            at: stagingRootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let scriptURL = stagingRootURL.appendingPathComponent("echooooo-atomic-swap.sh", isDirectory: false)
        try Self.swapperScriptSource.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    /// Spawns the detached atomic swapper in a brand-new session (`POSIX_SPAWN_SETSID` + `POSIX_SPAWN_CLOEXEC_DEFAULT`)
    /// with stdin redirected to `/dev/null` and stdout/stderr redirected strictly to `logFileURL` (never a pipe).
    /// When `waitForCompletion` is `true` (used in tests/E2E verification), awaits the swapper process exit code.
    @discardableResult
    public func launchDetachedSwapper(
        stagedAppURL: URL,
        targetAppURL: URL,
        cleanupRootURL: URL,
        waitPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        relaunch: Bool = true,
        waitForCompletion: Bool = false,
        extraEnvironment: [String: String] = [:]
    ) throws -> Int32 {
        let stagedPath = try Self.validateSwapperPath(stagedAppURL, mustBeAppBundle: true)
        let targetPath = try Self.validateSwapperPath(targetAppURL, mustBeAppBundle: true)
        let cleanupPath = try Self.validateSwapperPath(cleanupRootURL, mustBeAppBundle: false)

        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedPath) else {
            throw UpdateError.swapperLaunchFailed("待安装应用包不存在")
        }

        let logDir = logFileURL.deletingLastPathComponent()
        try fm.createDirectory(
            at: logDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: logDir.path)
        if !fm.fileExists(atPath: logFileURL.path) {
            fm.createFile(atPath: logFileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }

        let scriptURL = try writeSwapperScript(in: cleanupRootURL)

        let args = [
            "/bin/sh",
            scriptURL.path,
            String(waitPID),
            stagedPath,
            targetPath,
            cleanupPath,
            relaunch ? "1" : "0",
            pendingReceiptURL.path
        ]

        var env = ProcessInfo.processInfo.environment
        for (k, v) in extraEnvironment {
            env[k] = v
        }
        let envList = env.map { "\($0.key)=\($0.value)" }

        var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(p) } } }

        var cEnv: [UnsafeMutablePointer<CChar>?] = envList.map { strdup($0) }
        cEnv.append(nil)
        defer { cEnv.forEach { if let p = $0 { free(p) } } }

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw UpdateError.swapperLaunchFailed("初始化安装器文件句柄失败")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        // Strictly bind fd 0 -> /dev/null and fd 1/2 -> updater.log (zero pipes to dying parent)
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(
            &fileActions,
            STDOUT_FILENO,
            logFileURL.path,
            O_WRONLY | O_CREAT | O_APPEND,
            mode_t(0o600)
        )
        posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO)

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw UpdateError.swapperLaunchFailed("初始化安装器进程属性失败")
        }
        defer { posix_spawnattr_destroy(&attr) }

        // Detach into new session & process group + close all unrelated inherited FDs
        let spawnFlags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&attr, spawnFlags)

        var childPID: pid_t = 0
        let rc = posix_spawn(&childPID, "/bin/sh", &fileActions, &attr, &cArgs, &cEnv)
        guard rc == 0 else {
            throw UpdateError.swapperLaunchFailed("无法拉起后台更新进程（错误码 \(rc)）")
        }

        if waitForCompletion {
            var status: Int32 = 0
            while true {
                let waited = waitpid(childPID, &status, 0)
                if waited == childPID {
                    break
                }
                if waited == -1 && errno == EINTR {
                    continue
                }
                return -1
            }
            let sig = status & 0x7f
            if sig == 0 {
                return (status >> 8) & 0xff
            }
            return 128 + sig
        }
        return 0
    }

    /// Standalone POSIX shell swapper.
    /// Positional args (zero string interpolation):
    ///   $1: wait_pid (0 to skip wait)
    ///   $2: staged_app_path
    ///   $3: target_app_path
    ///   $4: cleanup_root_dir
    ///   $5: relaunch_flag ("1" or "0")
    ///   $6: pending_receipt_path
    public static let swapperScriptSource: String = #"""
#!/bin/sh
set -u
trap '' HUP

if [ "$#" -lt 6 ]; then
  echo "[EchoUpdater] Invalid argument count: $#"
  exit 64
fi

WAIT_PID="$1"
STAGED_APP="$2"
TARGET_APP="$3"
CLEANUP_ROOT="$4"
RELAUNCH="$5"
RECEIPT_PATH="$6"
TARGET_PARENT="$(/usr/bin/dirname "$TARGET_APP")"
BACKUP_APP="${TARGET_APP}.bak.$$"

log() {
  printf '[EchoUpdater %s] %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')" "$1"
}

relaunch_app() {
  if [ "$RELAUNCH" = "1" ] && [ -d "$TARGET_APP" ]; then
    log "Launching app: $TARGET_APP"
    /usr/bin/open -n "$TARGET_APP" || log "Warning: open returned non-zero"
  fi
}

log "Swapper started (wait_pid=$WAIT_PID, relaunch=$RELAUNCH)"

# 1. Wait for old app process to exit cleanly (up to 20s)
if [ "$WAIT_PID" -gt 0 ] 2>/dev/null; then
  i=0
  while /bin/kill -0 "$WAIT_PID" 2>/dev/null; do
    if [ "$i" -ge 200 ]; then
      log "Timed out waiting for PID $WAIT_PID after 20s; aborting swap safely."
      /bin/rm -f -- "$RECEIPT_PATH" 2>/dev/null || true
      exit 10
    fi
    /bin/sleep 0.1
    i=$((i + 1))
  done
  log "Previous app PID $WAIT_PID exited."
fi

# 2. Validate staged app exists
if [ ! -f "$STAGED_APP/Contents/Info.plist" ]; then
  log "Staged app missing Contents/Info.plist: $STAGED_APP"
  /bin/rm -f -- "$RECEIPT_PATH" 2>/dev/null || true
  relaunch_app
  exit 11
fi

# 3. Strip quarantine and stray top-level FinderInfo on cryptographically verified staged app
/usr/bin/xattr -dr com.apple.quarantine "$STAGED_APP" 2>/dev/null || true
/usr/bin/xattr -d com.apple.FinderInfo "$STAGED_APP" 2>/dev/null || true

# Ensure target parent exists when possible
if [ ! -d "$TARGET_PARENT" ]; then
  /bin/mkdir -p -- "$TARGET_PARENT" 2>/dev/null || true
fi

if [ -w "$TARGET_PARENT" ]; then
  log "Target parent is writable: $TARGET_PARENT"
  /bin/rm -rf -- "$BACKUP_APP" 2>/dev/null || true

  HAD_ORIGINAL=0
  IN_PLACE=0
  if [ -d "$TARGET_APP" ]; then
    HAD_ORIGINAL=1
    IN_PLACE=1
    if ! /usr/bin/ditto --norsrc "$TARGET_APP" "$BACKUP_APP"; then
      log "Failed to back up existing app in place: $BACKUP_APP"
      /bin/rm -rf -- "$BACKUP_APP" 2>/dev/null || true
      /bin/rm -f -- "$RECEIPT_PATH" 2>/dev/null || true
      relaunch_app
      exit 12
    fi
  elif [ -e "$TARGET_APP" ]; then
    HAD_ORIGINAL=1
    if ! /bin/mv -- "$TARGET_APP" "$BACKUP_APP"; then
      log "Failed to move existing app to backup: $BACKUP_APP"
      /bin/rm -f -- "$RECEIPT_PATH" 2>/dev/null || true
      relaunch_app
      exit 12
    fi
  fi

  rollback_target() {
    if [ "$IN_PLACE" = "1" ]; then
      if [ -d "$BACKUP_APP/Contents" ]; then
        /bin/mkdir -p -- "$TARGET_APP/Contents" 2>/dev/null || true
        /usr/bin/rsync -ac --delete "$BACKUP_APP/Contents/" "$TARGET_APP/Contents/" || log "CRITICAL: in-place rollback rsync failed"
        /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
        /usr/bin/xattr -d com.apple.FinderInfo "$TARGET_APP" 2>/dev/null || true
      fi
    else
      /bin/rm -rf -- "$TARGET_APP" 2>/dev/null || true
      if [ "$HAD_ORIGINAL" = "1" ] && [ -e "$BACKUP_APP" ]; then
        /bin/mv -- "$BACKUP_APP" "$TARGET_APP" || log "CRITICAL: rollback move failed"
      fi
    fi
    if [ -e "$BACKUP_APP" ]; then
      /bin/rm -rf -- "$BACKUP_APP" 2>/dev/null || true
    fi
  }

  # Optional deterministic rollback test hook (never set in production)
  if [ "${ECHO_UPDATER_TEST_FAIL_AFTER_BACKUP:-0}" = "1" ]; then
    log "Simulated swap failure triggered; rolling back to original app."
    if [ "$IN_PLACE" = "1" ]; then
      /bin/rm -rf -- "$BACKUP_APP" 2>/dev/null || true
    else
      rollback_target
    fi
    /bin/rm -f -- "$RECEIPT_PATH" 2>/dev/null || true
    relaunch_app
    exit 13
  fi

  if [ "$IN_PLACE" = "1" ]; then
    log "Syncing Contents/ in place to preserve bundle root inode: $TARGET_APP"
    /bin/rm -rf -- "$TARGET_APP/Contents/_CodeSignature"
    if ! /bin/mkdir -p -- "$TARGET_APP/Contents" \
      || ! /usr/bin/rsync -ac --delete "$STAGED_APP/Contents/" "$TARGET_APP/Contents/"; then
      log "Failed to sync staged Contents/ in place; rolling back original app!"
      rollback_target
      /bin/rm -f -- "$RECEIPT_PATH" 2>/dev/null || true
      relaunch_app
      exit 14
    fi
  else
    if ! /bin/mv -- "$STAGED_APP" "$TARGET_APP"; then
      log "Failed to move staged app into place; rolling back original app!"
      rollback_target
      /bin/rm -f -- "$RECEIPT_PATH" 2>/dev/null || true
      relaunch_app
      exit 14
    fi
  fi

  /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
  /usr/bin/xattr -d com.apple.FinderInfo "$TARGET_APP" 2>/dev/null || true

  if [ ! -f "$TARGET_APP/Contents/Info.plist" ] \
    || ! /usr/bin/codesign --verify --deep --strict "$TARGET_APP" >/dev/null 2>&1; then
    log "Post-swap verification (Info.plist / codesign --verify --deep --strict) failed; rolling back original app!"
    rollback_target
    /bin/rm -f -- "$RECEIPT_PATH" 2>/dev/null || true
    relaunch_app
    exit 15
  fi

  log "In-place swap succeeded: $TARGET_APP"
  relaunch_app

  # Clean backup & staging root strictly AFTER successful swap
  if [ "$HAD_ORIGINAL" = "1" ] && [ -e "$BACKUP_APP" ]; then
    /bin/rm -rf -- "$BACKUP_APP" 2>/dev/null || true
  fi
  if [ -n "$CLEANUP_ROOT" ] && [ -d "$CLEANUP_ROOT" ]; then
    /bin/rm -rf -- "$CLEANUP_ROOT" 2>/dev/null || true
  fi
  log "Swapper cleanup complete."
  exit 0
else
  log "Target parent requires administrator privileges: $TARGET_PARENT"
  HELPER_SCRIPT="$CLEANUP_ROOT/elevated-swap-helper.sh"
  (
    umask 077
    cat > "$HELPER_SCRIPT" <<'ELEVATED'
#!/bin/sh
set -u
STAGED="$1"
TARGET="$2"
TARGET_DIR="$(/usr/bin/dirname "$TARGET")"
BACKUP="${TARGET}.bak.$$"
HAD_ORIG=0
IN_PLACE=0
if [ ! -d "$TARGET_DIR" ]; then
  /bin/mkdir -p -- "$TARGET_DIR" || exit 23
fi
/bin/rm -rf -- "$BACKUP" 2>/dev/null || true
if [ -d "$TARGET" ]; then
  HAD_ORIG=1
  IN_PLACE=1
  if ! /usr/bin/ditto --norsrc "$TARGET" "$BACKUP"; then
    /bin/rm -rf -- "$BACKUP" 2>/dev/null || true
    exit 21
  fi
elif [ -e "$TARGET" ]; then
  HAD_ORIG=1
  /bin/mv -- "$TARGET" "$BACKUP" || exit 21
fi

rollback_elevated() {
  if [ "$IN_PLACE" = "1" ]; then
    if [ -d "$BACKUP/Contents" ]; then
      /bin/mkdir -p -- "$TARGET/Contents" 2>/dev/null || true
      /usr/bin/rsync -ac --delete "$BACKUP/Contents/" "$TARGET/Contents/" || true
      /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
      /usr/bin/xattr -d com.apple.FinderInfo "$TARGET" 2>/dev/null || true
    fi
  else
    /bin/rm -rf -- "$TARGET" 2>/dev/null || true
    if [ "$HAD_ORIG" = "1" ] && [ -e "$BACKUP" ]; then
      /bin/mv -- "$BACKUP" "$TARGET"
    fi
  fi
  if [ -e "$BACKUP" ]; then
    /bin/rm -rf -- "$BACKUP" 2>/dev/null || true
  fi
}

if [ "$IN_PLACE" = "1" ]; then
  /bin/rm -rf -- "$TARGET/Contents/_CodeSignature"
  if ! /bin/mkdir -p -- "$TARGET/Contents" \
    || ! /usr/bin/rsync -ac --delete "$STAGED/Contents/" "$TARGET/Contents/"; then
    rollback_elevated
    exit 22
  fi
else
  if ! /bin/mv -- "$STAGED" "$TARGET"; then
    rollback_elevated
    exit 22
  fi
fi

/usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
/usr/bin/xattr -d com.apple.FinderInfo "$TARGET" 2>/dev/null || true

if [ ! -f "$TARGET/Contents/Info.plist" ] \
  || ! /usr/bin/codesign --verify --deep --strict "$TARGET" >/dev/null 2>&1; then
  rollback_elevated
  exit 24
fi

if [ "$HAD_ORIG" = "1" ] && [ -e "$BACKUP" ]; then
  /bin/rm -rf -- "$BACKUP" 2>/dev/null || true
fi
exit 0
ELEVATED
  )
  /bin/chmod 0700 "$HELPER_SCRIPT"

  if /usr/bin/osascript - "$HELPER_SCRIPT" "$STAGED_APP" "$TARGET_APP" <<'APPLESCRIPT'
on run argv
  set helperPath to item 1 of argv
  set stagedPath to item 2 of argv
  set targetPath to item 3 of argv
  set cmd to "/bin/sh " & quoted form of helperPath & " " & quoted form of stagedPath & " " & quoted form of targetPath
  do shell script cmd with administrator privileges with prompt "Echooooo 需要管理员权限以更新「应用程序」目录中的版本。"
end run
APPLESCRIPT
  then
    log "Elevated atomic swap succeeded: $TARGET_APP"
    relaunch_app
    if [ -n "$CLEANUP_ROOT" ] && [ -d "$CLEANUP_ROOT" ]; then
      /bin/rm -rf -- "$CLEANUP_ROOT" 2>/dev/null || true
    fi
    exit 0
  else
    log "Administrator elevation cancelled or failed; keeping original app intact."
    /bin/rm -f -- "$RECEIPT_PATH" 2>/dev/null || true
    relaunch_app
    exit 20
  fi
fi
"""#
}
