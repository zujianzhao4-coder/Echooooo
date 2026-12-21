import Foundation
import Testing
@testable import EchoBeanCore

@Suite("AudioSessionRecoveryHelper Tests")
struct AudioSessionRecoveryHelperTests {
    @Test("Ignores harmless route change reasons such as categoryChange, override, and routeConfigurationChange")
    func ignoresHarmlessRouteChangeReasons() {
        // Real hardware switches must NOT be ignored.
        #expect(!AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: 1)) // .newDeviceAvailable
        #expect(!AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: 2)) // .oldDeviceUnavailable

        // Non-hardware events MUST be ignored.
        #expect(AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: 0))  // .unknown
        #expect(AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: 3))  // .categoryChange
        #expect(AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: 4))  // .override
        #expect(AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: 6))  // .wakeFromSleep
        #expect(AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: 7))  // .noSuitableRouteForCategory
        #expect(AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: 8))  // .routeConfigurationChange
        #expect(AudioSessionRecoveryHelper.isHarmlessRouteChange(reasonRawValue: 99)) // unknown future reason
    }

    @Test("Skips audio engine reconfiguration when running with matching input format")
    func skipsReconfigurationWhenRunningAndFormatUnchanged() {
        #expect(
            !AudioSessionRecoveryHelper.needsAudioEngineReconfiguration(
                isEngineRunning: true,
                isTapInstalled: true,
                currentSampleRate: 48_000,
                currentChannelCount: 1,
                converterSampleRate: 48_000,
                converterChannelCount: 1
            )
        )

        // Requires reconfiguration when sample rate, channel count, tap, or engine running state differs.
        #expect(
            AudioSessionRecoveryHelper.needsAudioEngineReconfiguration(
                isEngineRunning: true,
                isTapInstalled: true,
                currentSampleRate: 16_000,
                currentChannelCount: 1,
                converterSampleRate: 48_000,
                converterChannelCount: 1
            )
        )
        #expect(
            AudioSessionRecoveryHelper.needsAudioEngineReconfiguration(
                isEngineRunning: true,
                isTapInstalled: true,
                currentSampleRate: 48_000,
                currentChannelCount: 2,
                converterSampleRate: 48_000,
                converterChannelCount: 1
            )
        )
        #expect(
            AudioSessionRecoveryHelper.needsAudioEngineReconfiguration(
                isEngineRunning: false,
                isTapInstalled: true,
                currentSampleRate: 48_000,
                currentChannelCount: 1,
                converterSampleRate: 48_000,
                converterChannelCount: 1
            )
        )
        #expect(
            AudioSessionRecoveryHelper.needsAudioEngineReconfiguration(
                isEngineRunning: true,
                isTapInstalled: false,
                currentSampleRate: 48_000,
                currentChannelCount: 1,
                converterSampleRate: 48_000,
                converterChannelCount: 1
            )
        )
        #expect(
            AudioSessionRecoveryHelper.needsAudioEngineReconfiguration(
                isEngineRunning: true,
                isTapInstalled: true,
                currentSampleRate: 48_000,
                currentChannelCount: 1,
                converterSampleRate: nil,
                converterChannelCount: nil
            )
        )
        #expect(
            AudioSessionRecoveryHelper.needsAudioEngineReconfiguration(
                isEngineRunning: true,
                isTapInstalled: true,
                currentSampleRate: 0,
                currentChannelCount: 0,
                converterSampleRate: 48_000,
                converterChannelCount: 1
            )
        )
    }

    @Test("Classifies 560557684 (cannotInterruptOthers) and insufficientPriority including nested underlying errors")
    func classifiesAudioConflictsAndNestedUnderlyingErrors() {
        let directCannotInterrupt = NSError(
            domain: NSOSStatusErrorDomain,
            code: 560_557_684,
            userInfo: [NSLocalizedDescriptionKey: "未能完成操作。（OSStatus 错误 560557684。）"]
        )
        #expect(AudioSessionRecoveryHelper.classifyAudioSessionError(directCannotInterrupt) == .cannotInterruptOthers)
        #expect(AudioSessionRecoveryHelper.classifyAudioSessionError(directCannotInterrupt).isAudioConflict)

        let directInsufficientPriority = NSError(
            domain: NSOSStatusErrorDomain,
            code: 561_017_449,
            userInfo: [NSLocalizedDescriptionKey: "The operation couldn't be completed. (OSStatus error 561017449.)"]
        )
        #expect(AudioSessionRecoveryHelper.classifyAudioSessionError(directInsufficientPriority) == .insufficientPriority)
        #expect(AudioSessionRecoveryHelper.classifyAudioSessionError(directInsufficientPriority).isAudioConflict)

        // Nested inside AVFoundation / AVAudioEngine wrapper via NSUnderlyingErrorKey.
        let wrappedByEngine = NSError(
            domain: "AVFoundationErrorDomain",
            code: -11800,
            userInfo: [
                NSLocalizedDescriptionKey: "The operation could not be completed",
                NSUnderlyingErrorKey: directCannotInterrupt
            ]
        )
        #expect(AudioSessionRecoveryHelper.classifyAudioSessionError(wrappedByEngine) == .cannotInterruptOthers)
        #expect(AudioSessionRecoveryHelper.classifyAudioSessionError(wrappedByEngine).isAudioConflict)

        // Two-level nested inside NSMultipleUnderlyingErrorsKey.
        let deepWrapped = NSError(
            domain: "com.apple.coreaudio.avfaudio",
            code: -10868,
            userInfo: [
                NSMultipleUnderlyingErrorsKey: [
                    NSError(domain: NSOSStatusErrorDomain, code: -50),
                    directInsufficientPriority
                ]
            ]
        )
        #expect(AudioSessionRecoveryHelper.classifyAudioSessionError(deepWrapped) == .insufficientPriority)
        #expect(AudioSessionRecoveryHelper.classifyAudioSessionError(deepWrapped).isAudioConflict)
    }

    @Test("Classifies hardware, format, disk-full, and generic errors cleanly")
    func classifiesHardwareAndStorageErrors() {
        #expect(
            AudioSessionRecoveryHelper.classifyAudioSessionError(
                domain: NSOSStatusErrorDomain,
                code: AudioSessionRecoveryHelper.siriIsRecordingCode
            ) == .siriIsRecording
        )
        #expect(
            AudioSessionRecoveryHelper.classifyAudioSessionError(
                domain: NSOSStatusErrorDomain,
                code: AudioSessionRecoveryHelper.resourceNotAvailableCode
            ) == .resourceUnavailable
        )
        #expect(
            AudioSessionRecoveryHelper.classifyAudioSessionError(
                domain: NSOSStatusErrorDomain,
                code: AudioSessionRecoveryHelper.mediaServicesFailedCode
            ) == .mediaServicesFailed
        )
        #expect(
            AudioSessionRecoveryHelper.classifyAudioSessionError(
                domain: "EchoBean.Audio",
                code: -1
            ) == .invalidInputFormat
        )
        #expect(
            AudioSessionRecoveryHelper.classifyAudioSessionError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteOutOfSpaceError
            ) == .diskFull
        )
        #expect(
            AudioSessionRecoveryHelper.classifyAudioSessionError(
                domain: NSPOSIXErrorDomain,
                code: Int(POSIXErrorCode.ENOSPC.rawValue)
            ) == .diskFull
        )
        #expect(
            AudioSessionRecoveryHelper.classifyAudioSessionError(
                domain: "EchoBean.Unknown",
                code: 12345
            ) == .other
        )
    }

    @Test("Friendly Chinese error mapper never leaks raw OSStatus or numeric codes")
    func friendlyErrorMapperNeverLeaksOSStatusOrNumbers() {
        let rawErrors: [(Error, AudioFailureContext)] = [
            (
                NSError(
                    domain: NSOSStatusErrorDomain,
                    code: 560_557_684,
                    userInfo: [NSLocalizedDescriptionKey: "未能完成操作。（OSStatus 错误 560557684。）"]
                ),
                .routeChange
            ),
            (
                NSError(
                    domain: NSOSStatusErrorDomain,
                    code: 561_017_449,
                    userInfo: [NSLocalizedDescriptionKey: "OSStatus error 561017449"]
                ),
                .startRecording
            ),
            (
                NSError(
                    domain: NSOSStatusErrorDomain,
                    code: 561_145_203,
                    userInfo: [NSLocalizedDescriptionKey: "OSStatus error 561145203"]
                ),
                .routeChange
            ),
            (
                NSError(domain: "EchoBean.Audio", code: -1),
                .startRecording
            ),
            (
                NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError),
                .fileWrite
            ),
            (
                NSError(
                    domain: NSOSStatusErrorDomain,
                    code: -10851,
                    userInfo: [NSLocalizedDescriptionKey: "未能完成操作。（OSStatus 错误 -10851。）"]
                ),
                .filePreparation
            ),
            (
                NSError(domain: "Custom", code: 999, userInfo: [NSLocalizedDescriptionKey: "OSStatus 999"]),
                .queueSave
            )
        ]

        for (err, ctx) in rawErrors {
            let message = AudioSessionRecoveryHelper.friendlyAudioErrorMessage(for: err, context: ctx)
            #expect(!message.isEmpty)
            #expect(!message.localizedCaseInsensitiveContains("OSStatus"))
            #expect(!message.contains("560557684"))
            #expect(!message.contains("561017449"))
            #expect(!message.contains("561145203"))
            #expect(!message.contains("-10851"))
            #expect(!message.contains("999"))
        }

        let conflictErr = NSError(domain: NSOSStatusErrorDomain, code: 560_557_684)
        #expect(
            AudioSessionRecoveryHelper.friendlyAudioErrorMessage(for: conflictErr, context: .routeChange)
                == "其他应用正在使用声音，稍后自动续录"
        )
        #expect(
            AudioSessionRecoveryHelper.friendlyAudioErrorMessage(for: .permissionDenied, context: .permissionDenied)
                == "请在系统设置中允许 Echooooo 访问麦克风。"
        )
        #expect(AudioSessionRecoveryHelper.retryDelaysSeconds == [0.6, 1.8])
    }
}
