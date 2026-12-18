#if os(iOS) && canImport(ActivityKit)
import ActivityKit
#endif
import Combine
import EchoBeanCore
import Foundation
import os

/// Coordinates iPhone Dynamic Island & Lock Screen Live Activity lifecycle for Echooooo.
/// Keeps timers ticking natively at 60fps via `timerInterval` while throttling acoustic meter pushes
/// so ActivityKit stays well within Apple's background update budget.
@MainActor
final class EchoLiveActivityManager: ObservableObject {
    @Published private(set) var isActivityActive: Bool = false
    @Published private(set) var areActivitiesEnabled: Bool = false
    @Published private(set) var currentPhase: EchoLiveActivityPhase?
    @Published private(set) var lastStatusNote: String = ""

    private let logger = Logger(subsystem: "com.echobean.ios", category: "LiveActivity")

    #if os(iOS) && canImport(ActivityKit)
    private var activeActivity: Activity<EchoRecordingActivityAttributes>?
    private var lastPushedState: EchoRecordingActivityAttributes.ContentState?
    private var lastMeterUpdateUptime: TimeInterval = 0
    private var transientDismissTask: Task<Void, Never>?
    private var hasSessionActivity: Bool = false
    private var meterCancellable: AnyCancellable?
    private var passportMeterCancellable: AnyCancellable?
    private var lastPassportMeterUptime: TimeInterval = 0
    #endif

    init() {
        refreshSystemAvailability()
        reconcileOrphanedActivitiesOnLaunch()
    }

    /// Subscribes once via Combine so `EchoBeanApp.body` never re-attaches `.onReceive`.
    func bindMeter(to recorder: AudioRecorderManager) {
        #if os(iOS) && canImport(ActivityKit)
        guard meterCancellable == nil else { return }
        meterCancellable = recorder.liveMeter.$waveformSamples
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self, weak recorder] samples in
                guard let self, let recorder, recorder.state == .recording else { return }
                self.pushMeterSampleIfActive(
                    waveformSamples: samples,
                    isSpeechActive: recorder.liveMeter.isSpeechActive,
                    elapsedSeconds: recorder.liveMeter.sessionElapsedSeconds
                )
            }
        #endif
    }

    /// Subscribes to FoloToy AI Passport BLE level & elapsed updates so Dynamic Island animates smoothly.
    func bindPassportMeter(
        to passportBLE: PassportBLERelayManager,
        isMacConnected: @escaping () -> Bool,
        asrEngineLabel: @escaping () -> String,
        isPhoneRecording: @escaping () -> Bool
    ) {
        #if os(iOS) && canImport(ActivityKit)
        guard passportMeterCancellable == nil else { return }
        passportMeterCancellable = passportBLE.$liveAudioLevel
            .combineLatest(passportBLE.$activeSessionDurationSec)
            .dropFirst()
            .sink { [weak self, weak passportBLE] level, duration in
                guard let self, let passportBLE, passportBLE.isRemoteRecording else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard (now - self.lastPassportMeterUptime) >= 0.95 else { return }
                self.lastPassportMeterUptime = now
                self.syncPassportRemoteRecording(
                    isRemoteRecording: true,
                    deviceName: passportBLE.deviceName,
                    durationSec: duration,
                    liveLevel: level,
                    isMacConnected: isMacConnected(),
                    asrEngineLabel: asrEngineLabel(),
                    iPhoneIsRecording: isPhoneRecording()
                )
            }
        #endif
    }

    func refreshSystemAvailability() {
        #if os(iOS) && canImport(ActivityKit)
        let enabled: Bool
        if #available(iOS 17.0, *) {
            enabled = ActivityAuthorizationInfo().areActivitiesEnabled
        } else {
            enabled = false
        }
        if areActivitiesEnabled != enabled {
            areActivitiesEnabled = enabled
        }
        #else
        if areActivitiesEnabled != false {
            areActivitiesEnabled = false
        }
        #endif
    }

    /// Cleans up stale Live Activities left over from an unexpected termination.
    func reconcileOrphanedActivitiesOnLaunch() {
        #if os(iOS) && canImport(ActivityKit)
        guard #available(iOS 17.0, *) else { return }
        let existing = Activity<EchoRecordingActivityAttributes>.activities
        guard !existing.isEmpty else { return }
        Task {
            for activity in existing {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        activeActivity = nil
        isActivityActive = false
        currentPhase = nil
        hasSessionActivity = false
        #endif
    }

    /// Synchronizes an active/paused/stopped recording session with Dynamic Island & Lock Screen.
    func syncRecordingSession(
        recorderState: AudioRecorderManager.RecordingState,
        hasActiveSession: Bool,
        sessionId: String,
        elapsedSeconds: TimeInterval,
        highlightCount: Int,
        highlightNote: String,
        waveformSamples: [Float],
        isSpeechActive: Bool,
        isMacConnected: Bool,
        asrEngineLabel: String
    ) {
        #if os(iOS) && canImport(ActivityKit)
        guard #available(iOS 17.0, *) else { return }
        refreshSystemAvailability()
        guard areActivitiesEnabled else { return }

        let engineBadge = isMacConnected
            ? "Mac 联动 · 本地 \(asrEngineLabel)"
            : "离线本地录制 · 静音跳过"
        let detailLine: String = {
            let trimmed = highlightNote.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return "重点：\(trimmed)" }
            if highlightCount > 0 { return "已标 \(highlightCount) 处重点" }
            return isSpeechActive ? "正在拾音" : "轻声待命"
        }()

        switch recorderState {
        case .recording:
            transientDismissTask?.cancel()
            hasSessionActivity = true
            let previousHighlightCount = lastPushedState?.highlightCount ?? 0
            let anchor = Date().addingTimeInterval(-max(0, elapsedSeconds))
            let state = EchoRecordingActivityAttributes.ContentState(
                phase: .recording,
                timerAnchorDate: anchor,
                frozenElapsedSeconds: max(0, Int(elapsedSeconds.rounded())),
                highlightCount: highlightCount,
                levelBars: Self.downsample7Bars(from: waveformSamples),
                isSpeechActive: isSpeechActive,
                engineBadge: engineBadge,
                sourceLabel: "iPhone 录音",
                detailLine: detailLine,
                isMacConnected: isMacConnected
            )
            let highlightAdded = highlightCount > previousHighlightCount && activeActivity != nil
            startOrUpdate(
                sessionId: sessionId,
                state: state,
                force: true,
                alertTitle: highlightAdded ? "Echooooo 已标重点" : nil,
                alertBody: highlightAdded ? detailLine : nil
            )

        case .pausedByUser, .pausedByInterruption:
            guard hasActiveSession else { return }
            transientDismissTask?.cancel()
            hasSessionActivity = true
            let frozenSec = max(0, Int(elapsedSeconds.rounded()))
            let state = EchoRecordingActivityAttributes.ContentState(
                phase: .paused,
                timerAnchorDate: Date().addingTimeInterval(-Double(frozenSec)),
                frozenElapsedSeconds: frozenSec,
                highlightCount: highlightCount,
                levelBars: [0.22, 0.28, 0.34, 0.38, 0.34, 0.28, 0.22],
                isSpeechActive: false,
                engineBadge: engineBadge,
                sourceLabel: "iPhone 录音",
                detailLine: recorderState == .pausedByInterruption ? "通话中断 · 轻点继续" : "已暂停 · 前段已保存",
                isMacConnected: isMacConnected
            )
            startOrUpdate(sessionId: sessionId, state: state, force: true)

        case .idle:
            guard hasSessionActivity, let current = activeActivity else { return }
            hasSessionActivity = false
            let previousElapsed = lastPushedState?.frozenElapsedSeconds ?? max(0, Int(elapsedSeconds.rounded()))
            let previousHighlights = max(highlightCount, lastPushedState?.highlightCount ?? 0)
            let finalState = EchoRecordingActivityAttributes.ContentState(
                phase: .completed,
                timerAnchorDate: Date(),
                frozenElapsedSeconds: previousElapsed,
                highlightCount: previousHighlights,
                levelBars: [0.30, 0.52, 0.76, 0.92, 0.76, 0.52, 0.30],
                isSpeechActive: false,
                engineBadge: isMacConnected ? "已送往 Mac · \(asrEngineLabel) 转写" : "已本地归档 · 连 Mac 自动转写",
                sourceLabel: "归档完成",
                detailLine: isMacConnected ? "本地 \(asrEngineLabel) 正在整理纪要" : "录音已安全保存在本地",
                isMacConnected: isMacConnected
            )
            finishAndDismiss(activity: current, finalState: finalState, lingerSeconds: 4.5)
        }
        #endif
    }

    /// Throttled (~0.9s) live waveform bar update during active recording so acoustic bars breathe
    /// without exceeding ActivityKit update frequency limits.
    func pushMeterSampleIfActive(
        waveformSamples: [Float],
        isSpeechActive: Bool,
        elapsedSeconds: TimeInterval
    ) {
        #if os(iOS) && canImport(ActivityKit)
        guard #available(iOS 17.0, *),
              hasSessionActivity,
              let activity = activeActivity,
              var state = lastPushedState,
              state.phase == .recording else {
            return
        }

        let newBars = Self.downsample7Bars(from: waveformSamples)
        let speechFlipped = (state.isSpeechActive != isSpeechActive)
        let barsChanged = (newBars != state.levelBars)
        guard speechFlipped || barsChanged else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard speechFlipped || (now - lastMeterUpdateUptime) >= 0.95 else { return }

        lastMeterUpdateUptime = now
        state.levelBars = newBars
        state.isSpeechActive = isSpeechActive
        state.frozenElapsedSeconds = max(0, Int(elapsedSeconds.rounded()))
        if state.detailLine == "正在拾音" || state.detailLine == "轻声待命" || state.detailLine.isEmpty {
            state.detailLine = isSpeechActive ? "正在拾音" : "轻声待命"
        }

        lastPushedState = state
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
        Task {
            await activity.update(content)
        }
        #endif
    }

    /// Reflects FoloToy AI Passport BLE remote recording on Dynamic Island when iPhone mic is idle.
    func syncPassportRemoteRecording(
        isRemoteRecording: Bool,
        deviceName: String,
        durationSec: TimeInterval,
        liveLevel: Float,
        isMacConnected: Bool,
        asrEngineLabel: String,
        iPhoneIsRecording: Bool
    ) {
        #if os(iOS) && canImport(ActivityKit)
        guard #available(iOS 17.0, *), !iPhoneIsRecording else { return }
        refreshSystemAvailability()
        guard areActivitiesEnabled else { return }

        if isRemoteRecording {
            transientDismissTask?.cancel()
            hasSessionActivity = true
            let clamped = max(0.18, min(1.0, Double(liveLevel)))
            let bars = [
                clamped * 0.45, clamped * 0.72, clamped * 0.92,
                clamped, clamped * 0.88, clamped * 0.68, clamped * 0.42
            ]
            let state = EchoRecordingActivityAttributes.ContentState(
                phase: .recording,
                timerAnchorDate: Date().addingTimeInterval(-max(0, durationSec)),
                frozenElapsedSeconds: max(0, Int(durationSec.rounded())),
                highlightCount: 0,
                levelBars: bars,
                isSpeechActive: liveLevel > 0.12,
                engineBadge: isMacConnected ? "AI Passport · \(asrEngineLabel)" : "AI Passport 蓝牙串流中",
                sourceLabel: deviceName,
                detailLine: "每 60 秒自动切片同步",
                isMacConnected: isMacConnected,
                sourceKind: "passport_ble"
            )
            startOrUpdate(sessionId: "passport_\(deviceName)", state: state, force: false)
        } else if hasSessionActivity, let current = activeActivity, lastPushedState?.isRemotePassport == true {
            hasSessionActivity = false
            let resolvedFinalSec = max(
                max(0, Int(durationSec.rounded())),
                lastPushedState?.frozenElapsedSeconds ?? 0
            )
            let finalState = EchoRecordingActivityAttributes.ContentState(
                phase: .completed,
                timerAnchorDate: Date(),
                frozenElapsedSeconds: resolvedFinalSec,
                highlightCount: 0,
                levelBars: [0.35, 0.60, 0.82, 0.90, 0.82, 0.60, 0.35],
                isSpeechActive: false,
                engineBadge: "AI Passport 录音已归档",
                sourceLabel: deviceName,
                detailLine: "正在后台同步至电脑整理",
                isMacConnected: isMacConnected,
                sourceKind: "passport_ble"
            )
            finishAndDismiss(activity: current, finalState: finalState, lingerSeconds: 4.0)
        }
        #endif
    }

    /// Shows a concise transient Live Activity pulse for link clipping or Watch/Mac sync when idle.
    func showTransientPulse(
        phase: EchoLiveActivityPhase,
        sourceLabel: String,
        engineBadge: String,
        detailLine: String,
        isMacConnected: Bool,
        autoDismissAfter: TimeInterval = 5.0
    ) {
        #if os(iOS) && canImport(ActivityKit)
        guard #available(iOS 17.0, *), !hasSessionActivity else { return }
        refreshSystemAvailability()
        guard areActivitiesEnabled else { return }

        transientDismissTask?.cancel()
        let state = EchoRecordingActivityAttributes.ContentState(
            phase: phase,
            timerAnchorDate: Date(),
            frozenElapsedSeconds: 0,
            highlightCount: 0,
            levelBars: [0.36, 0.64, 0.88, 0.72, 0.90, 0.58, 0.34],
            isSpeechActive: true,
            engineBadge: engineBadge,
            sourceLabel: sourceLabel,
            detailLine: detailLine,
            isMacConnected: isMacConnected,
            sourceKind: "transient"
        )
        startOrUpdate(sessionId: "transient_\(Int(Date().timeIntervalSince1970))", state: state, force: true)

        transientDismissTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(1.5, autoDismissAfter) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, !self.hasSessionActivity, let current = self.activeActivity else { return }
            let doneState = EchoRecordingActivityAttributes.ContentState(
                phase: .completed,
                timerAnchorDate: Date(),
                frozenElapsedSeconds: 0,
                highlightCount: 0,
                levelBars: [0.30, 0.54, 0.78, 0.88, 0.78, 0.54, 0.30],
                isSpeechActive: false,
                engineBadge: engineBadge,
                sourceLabel: sourceLabel,
                detailLine: "已加入今日记忆队列",
                isMacConnected: isMacConnected
            )
            self.finishAndDismiss(activity: current, finalState: doneState, lingerSeconds: 2.5)
        }
        #endif
    }

    /// Gently expands Dynamic Island via an ActivityKit alert update (used when highlighting from background
    /// or during `#if DEBUG` Simulator showcase verification).
    func triggerExpandedIslandAlert(title: String = "Echooooo 正在录音", body: String = "已标重点 · Mac 本地 SenseVoice 联动中") {
        #if os(iOS) && canImport(ActivityKit)
        guard #available(iOS 17.0, *),
              let existing = activeActivity,
              existing.activityState == .active,
              var state = lastPushedState else {
            return
        }
        state.highlightCount = max(state.highlightCount, 2)
        state.detailLine = "重点：关键结论已标记"
        state.levelBars = [0.34, 0.62, 0.88, 0.96, 0.82, 0.56, 0.30]
        lastPushedState = state
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
        let alert = AlertConfiguration(
            title: LocalizedStringResource(stringLiteral: title),
            body: LocalizedStringResource(stringLiteral: body),
            sound: .default
        )
        Task {
            await existing.update(content, alertConfiguration: alert)
        }
        #endif
    }

    // MARK: - Private ActivityKit Transport

    #if os(iOS) && canImport(ActivityKit)
    @available(iOS 17.0, *)
    private func startOrUpdate(
        sessionId: String,
        state: EchoRecordingActivityAttributes.ContentState,
        force: Bool,
        alertTitle: String? = nil,
        alertBody: String? = nil
    ) {
        if let existing = activeActivity, existing.activityState == .active {
            if !force && lastPushedState == state { return }
            lastPushedState = state
            if currentPhase != state.phase { currentPhase = state.phase }
            if !isActivityActive { isActivityActive = true }
            let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
            let alertConfig: AlertConfiguration? = {
                guard let alertTitle, let alertBody else { return nil }
                return AlertConfiguration(
                    title: LocalizedStringResource(stringLiteral: alertTitle),
                    body: LocalizedStringResource(stringLiteral: alertBody),
                    sound: .default
                )
            }()
            Task {
                await existing.update(content, alertConfiguration: alertConfig)
            }
            return
        }

        let attributes = EchoRecordingActivityAttributes(sessionId: sessionId, startedAt: Date())
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
        do {
            let activity = try Activity<EchoRecordingActivityAttributes>.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            activeActivity = activity
            lastPushedState = state
            if currentPhase != state.phase { currentPhase = state.phase }
            if !isActivityActive { isActivityActive = true }
            lastStatusNote = "灵动岛实时活动已开启"
            logger.info("Started EchoRecordingLiveActivity id=\(activity.id, privacy: .public)")
        } catch {
            if isActivityActive { isActivityActive = false }
            lastStatusNote = error.localizedDescription
            logger.error("Failed to start Live Activity: \(error.localizedDescription, privacy: .public)")
        }
    }

    @available(iOS 17.0, *)
    private func finishAndDismiss(
        activity: Activity<EchoRecordingActivityAttributes>,
        finalState: EchoRecordingActivityAttributes.ContentState,
        lingerSeconds: TimeInterval
    ) {
        activeActivity = nil
        lastPushedState = nil
        isActivityActive = false
        currentPhase = nil
        let finalContent = ActivityContent(state: finalState, staleDate: nil)
        let dismissDate = Date().addingTimeInterval(lingerSeconds)
        Task {
            await activity.end(finalContent, dismissalPolicy: .after(dismissDate))
        }
    }
    #endif

    private static func downsample7Bars(from samples: [Float]) -> [Double] {
        guard !samples.isEmpty else {
            return [0.24, 0.46, 0.74, 0.88, 0.70, 0.44, 0.24]
        }
        let targetCount = 7
        let bucketSize = max(1, samples.count / targetCount)
        var result: [Double] = []
        result.reserveCapacity(targetCount)
        for i in 0..<targetCount {
            let start = min(samples.count - 1, i * bucketSize)
            let end = min(samples.count, start + bucketSize)
            var peak: Float = 0.14
            for idx in start..<end {
                let v = samples[idx]
                if v.isFinite && v > peak {
                    peak = v
                }
            }
            result.append(max(0.16, min(1.0, Double(peak))))
        }
        return result
    }
}
