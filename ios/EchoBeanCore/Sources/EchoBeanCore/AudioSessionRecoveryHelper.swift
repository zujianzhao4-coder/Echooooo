import Foundation

/// Coarse classification of audio session / engine errors used to separate transient
/// audio-focus conflicts from actionable hardware, permission, or storage failures.
public enum AudioSessionErrorKind: Equatable, Sendable {
    case cannotInterruptOthers
    case insufficientPriority
    case siriIsRecording
    case cannotStartRecording
    case resourceUnavailable
    case mediaServicesFailed
    case invalidInputFormat
    case diskFull
    case permissionDenied
    case other

    /// `true` when another app or system audio session temporarily holds focus and
    /// EchoBean should pause gently and retry / auto-resume rather than show a red error.
    public var isAudioConflict: Bool {
        switch self {
        case .cannotInterruptOthers, .insufficientPriority, .siriIsRecording:
            return true
        case .cannotStartRecording, .resourceUnavailable, .mediaServicesFailed,
             .invalidInputFormat, .diskFull, .permissionDenied, .other:
            return false
        }
    }
}

/// Operation stage where an audio recording failure occurred, used to select plain Chinese copy.
public enum AudioFailureContext: Equatable, Sendable {
    case startRecording
    case routeChange
    case filePreparation
    case fileWrite
    case queueSave
    case permissionDenied
}

/// Pure-Swift helpers for filtering harmless AVAudioSession route changes, deciding whether
/// an audio engine tap needs reconfiguration, classifying nested OSStatus errors, and
/// formatting jargon-free Chinese user messages.
public enum AudioSessionRecoveryHelper {
    /// FourCC `'!int'` (`0x21696E74`) — `AVAudioSessionErrorCodeCannotInterruptOthers`.
    public static let cannotInterruptOthersCode: Int = 560_557_684
    /// FourCC `'!pri'` (`0x21707269`) — `AVAudioSessionErrorCodeInsufficientPriority`.
    public static let insufficientPriorityCode: Int = 561_017_449
    /// FourCC `'siri'` (`0x73697269`) — `AVAudioSessionErrorCodeSiriIsRecording`.
    public static let siriIsRecordingCode: Int = 1_936_290_409
    /// FourCC `'!rec'` (`0x21726563`) — `AVAudioSessionErrorCodeCannotStartRecording`.
    public static let cannotStartRecordingCode: Int = 561_145_187
    /// FourCC `'!res'` (`0x21726573`) — `AVAudioSessionErrorCodeResourceNotAvailable`.
    public static let resourceNotAvailableCode: Int = 561_145_203
    /// FourCC `'msrv'` (`0x6D737276`) — `AVAudioSessionErrorCodeMediaServicesFailed`.
    public static let mediaServicesFailedCode: Int = 1_836_282_486

    // AVAudioSession.RouteChangeReason raw values (CoreAudio/AVFAudio).
    private static let routeReasonNewDeviceAvailable: UInt = 1
    private static let routeReasonOldDeviceUnavailable: UInt = 2

    /// Non-alarming status text shown while waiting for another app to release audio focus.
    public static let conflictStatusMessage = "其他应用正在使用声音，稍后自动续录"

    /// Exponential backoff retry delays (in seconds) for transient audio-focus conflicts.
    public static let retryDelaysSeconds: [TimeInterval] = [0.6, 1.8]

    /// Returns `true` for non-hardware route change events (`.categoryChange`, `.override`,
    /// `.routeConfigurationChange`, `.unknown`, `.wakeFromSleep`, `.noSuitableRouteForCategory`, etc.)
    /// that must not trigger `AVAudioSession` reactivation or engine restarts.
    /// Returns `false` only for real hardware connect/disconnect (`.newDeviceAvailable` = 1, `.oldDeviceUnavailable` = 2).
    public static func isHarmlessRouteChange(reasonRawValue: UInt) -> Bool {
        switch reasonRawValue {
        case routeReasonNewDeviceAvailable, routeReasonOldDeviceUnavailable:
            return false
        default:
            return true
        }
    }

    /// Returns `true` only when the engine is stopped, the tap is missing, or the live hardware
    /// input format (`sampleRate` / `channelCount`) differs from our current converter format.
    public static func needsAudioEngineReconfiguration(
        isEngineRunning: Bool,
        isTapInstalled: Bool,
        currentSampleRate: Double,
        currentChannelCount: UInt32,
        converterSampleRate: Double?,
        converterChannelCount: UInt32?
    ) -> Bool {
        guard isEngineRunning, isTapInstalled else {
            return true
        }
        guard currentSampleRate > 0, currentChannelCount > 0 else {
            return true
        }
        guard let converterSampleRate, let converterChannelCount,
              converterSampleRate > 0, converterChannelCount > 0 else {
            return true
        }
        if abs(currentSampleRate - converterSampleRate) > 0.5 || currentChannelCount != converterChannelCount {
            return true
        }
        return false
    }

    /// Classifies a single `(domain, code)` pair without importing `AVFoundation`.
    public static func classifyAudioSessionError(domain: String, code: Int) -> AudioSessionErrorKind {
        if domain == "EchoBean.Audio" && code == -1 {
            return .invalidInputFormat
        }
        if (domain == NSCocoaErrorDomain && code == NSFileWriteOutOfSpaceError)
            || (domain == NSPOSIXErrorDomain && code == Int(POSIXErrorCode.ENOSPC.rawValue)) {
            return .diskFull
        }

        let isAudioDomain = domain == NSOSStatusErrorDomain
            || domain == "AVFoundationErrorDomain"
            || domain == "com.apple.coreaudio.avfaudio"
            || domain == "AVAudioSessionErrorDomain"

        if isAudioDomain {
            switch code {
            case cannotInterruptOthersCode:
                return .cannotInterruptOthers
            case insufficientPriorityCode:
                return .insufficientPriority
            case siriIsRecordingCode:
                return .siriIsRecording
            case cannotStartRecordingCode:
                return .cannotStartRecording
            case resourceNotAvailableCode:
                return .resourceUnavailable
            case mediaServicesFailedCode:
                return .mediaServicesFailed
            default:
                return .other
            }
        }

        return .other
    }

    /// Classifies an arbitrary `Error`, unwrapping nested `NSUnderlyingErrorKey` and
    /// `NSMultipleUnderlyingErrorsKey` chains (e.g., when `AVAudioEngine` wraps an `OSStatus`).
    public static func classifyAudioSessionError(_ error: Error) -> AudioSessionErrorKind {
        var queue: [NSError] = [error as NSError]
        var visited = Set<ObjectIdentifier>()
        var firstSpecificKind: AudioSessionErrorKind?

        while !queue.isEmpty && visited.count < 16 {
            let current = queue.removeFirst()
            let id = ObjectIdentifier(current)
            guard visited.insert(id).inserted else { continue }

            let kind = classifyAudioSessionError(domain: current.domain, code: current.code)
            if kind.isAudioConflict {
                return kind
            }
            if kind != .other && firstSpecificKind == nil {
                firstSpecificKind = kind
            }

            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let multiple = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: multiple)
            }
        }

        return firstSpecificKind ?? .other
    }

    /// Maps an `Error` to calm, plain Chinese user copy containing zero `OSStatus` codes or jargon.
    public static func friendlyAudioErrorMessage(
        for error: Error,
        context: AudioFailureContext = .startRecording
    ) -> String {
        let kind = classifyAudioSessionError(error)
        return friendlyAudioErrorMessage(for: kind, context: context)
    }

    /// Maps an `AudioSessionErrorKind` to calm, plain Chinese user copy.
    public static func friendlyAudioErrorMessage(
        for kind: AudioSessionErrorKind,
        context: AudioFailureContext = .startRecording
    ) -> String {
        switch kind {
        case .cannotInterruptOthers, .insufficientPriority, .siriIsRecording:
            return conflictStatusMessage
        case .permissionDenied:
            return "请在系统设置中允许 Echooooo 访问麦克风。"
        case .resourceUnavailable, .invalidInputFormat:
            return "暂时无法连接麦克风，请检查耳机或蓝牙设备后重试。"
        case .mediaServicesFailed:
            return "系统声音服务暂时忙碌，请稍后再试。"
        case .cannotStartRecording:
            return "当前无法启动录音，请回到 Echooooo 后重试。"
        case .diskFull:
            return "手机存储空间不足，请清理空间后再试。"
        case .other:
            switch context {
            case .startRecording:
                return "暂时无法开始录音，请检查麦克风后重试。"
            case .routeChange:
                return "音频设备切换时连接中断，点击红钮即可继续录音。"
            case .filePreparation:
                return "准备录音文件失败，请检查手机存储空间后重试。"
            case .fileWrite:
                return "写入录音内容失败，请检查手机存储空间后重试。"
            case .queueSave:
                return "保存录音记录失败，请检查手机存储空间后重试。"
            case .permissionDenied:
                return "请在系统设置中允许 Echooooo 访问麦克风。"
            }
        }
    }
}
