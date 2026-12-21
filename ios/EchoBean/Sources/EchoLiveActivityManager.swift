#if os(iOS) && canImport(ActivityKit)
import ActivityKit
#endif
import Combine
import EchoBeanCore
import Foundation
import os
#if os(iOS)
import UIKit
#endif

/// Coordinates iPhone Dynamic Island & Lock Screen Live Activity lifecycle for Echooooo.
/// Driven entirely by Combine subscriptions bound at app launch (`EchoBeanApp.init`) so
/// foreground AND headless background `LiveActivityIntent` actions stay in lockstep,
/// with serialized FIFO ActivityKit XPC transport and strict update-budget discipline.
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
    private var lastPassportMeterUptime: TimeInterval = 0
    private var passportTimerAnchorDate: Date?
    private var transientDismissTask: Task<Void, Never>?
    private var stateMonitorTask: Task<Void, Never>?
    private var pendingSpeechFlipTask: Task<Void, Never>?
    private var transportTailTask: Task<Void, Never>?
    private var hasSessionActivity: Bool = false
    private var hasBoundSessionSources: Bool = false

    private var cancellables: Set<AnyCancellable> = []
    private var meterCancellable: AnyCancellable?
    private var passportMeterCancellable: AnyCancellable?

    private weak var boundRecorder: AudioRecorderManager?
    private weak var boundSyncManager: BonjourSyncManager?
    private weak var boundPassportBLE: PassportBLERelayManager?
    private weak var boundWatchRelay: WatchRelayManager?
    #endif

    /// `true` when the currently displayed Live Activity belongs to an active AI Passport BLE session.
    var isShowingRemotePassport: Bool {
        #if os(iOS) && canImport(ActivityKit)
        return hasSessionActivity && activeActivity != nil && lastPushedState?.isRemotePassport == true
        #else
        return false
        #endif
    }

    init() {
        refreshSystemAvailability()
        reconcileOrphanedActivitiesOnLaunch()
        observeAppTermination()
    }

    /// Binds all recording, Mac sync, AI Passport BLE, and Watch relay publishers once synchronously
    /// from `EchoBeanApp.init()` so headless background intents never rely on SwiftUI `.onChange`.
    func bindSessionSources(
        recorder: AudioRecorderManager,
        syncManager: BonjourSyncManager,
        passportBLE: PassportBLERelayManager,
        watchRelay: WatchRelayManager
    ) {
        #if os(iOS) && canImport(ActivityKit)
        guard !hasBoundSessionSources else { return }
        hasBoundSessionSources = true
        boundRecorder = recorder
        boundSyncManager = syncManager
        boundPassportBLE = passportBLE
        boundWatchRelay = watchRelay

        recorder.$state
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] newState in
                self?.syncFromBoundRecorder(stateOverride: newState)
            }
            .store(in: &cancellables)

        recorder.$sessionHighlightCount
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] newCount in
                self?.syncFromBoundRecorder(highlightCountOverride: newCount)
            }
            .store(in: &cancellables)

        recorder.$currentHighlightNote
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] newNote in
                self?.syncFromBoundRecorder(highlightNoteOverride: newNote)
            }
            .store(in: &cancellables)

        syncManager.$connectionState
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self, weak recorder, weak passportBLE] newConnectionState in
                guard let self else { return }
                if let recorder, recorder.hasActiveSession || recorder.state != .idle {
                    self.syncFromBoundRecorder(isMacConnectedOverride: newConnectionState.isConnected)
                } else if let passportBLE, passportBLE.isRemoteRecording {
                    self.syncFromBoundPassport(
                        isMacConnectedOverride: newConnectionState.isConnected,
                        force: true
                    )
                }
            }
            .store(in: &cancellables)

        syncManager.$remoteAsrEngine
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self, weak recorder, weak passportBLE, weak syncManager] newEngine in
                guard let self else { return }
                let resolvedEngine = EchoBeanTheme.asrDisplayName(newEngine ?? syncManager?.serverHealth?.asrEngine)
                if let recorder, recorder.hasActiveSession || recorder.state != .idle {
                    self.syncFromBoundRecorder(asrEngineOverride: resolvedEngine)
                } else if let passportBLE, passportBLE.isRemoteRecording {
                    self.syncFromBoundPassport(
                        asrEngineOverride: resolvedEngine,
                        force: true
                    )
                }
            }
            .store(in: &cancellables)

        passportBLE.$isRemoteRecording
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] isRemote in
                self?.syncFromBoundPassport(isRemoteOverride: isRemote, force: true)
            }
            .store(in: &cancellables)

        passportBLE.$isHighlightActive
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self, weak passportBLE] highlightActive in
                guard let self, let passportBLE, passportBLE.isRemoteRecording else { return }
                self.syncFromBoundPassport(isHighlightActiveOverride: highlightActive, force: true)
            }
            .store(in: &cancellables)

        passportBLE.$remoteHighlightCount
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self, weak passportBLE] newCount in
                guard let self, let passportBLE, passportBLE.isRemoteRecording else { return }
                self.syncFromBoundPassport(highlightCountOverride: newCount, force: true)
            }
            .store(in: &cancellables)

        watchRelay.$lastReceivedAt
            .dropFirst()
            .sink { [weak self, weak watchRelay, weak recorder, weak passportBLE, weak syncManager] _ in
                guard let self,
                      let watchRelay,
                      let summary = watchRelay.lastReceivedSummary,
                      !(recorder?.hasActiveSession ?? false),
                      recorder?.state == .idle,
                      !(passportBLE?.isRemoteRecording ?? false) else {
                    return
                }
                let isConnected = syncManager?.connectionState.isConnected ?? false
                let engineName = syncManager?.activeASREngineDisplayName ?? "SenseVoice"
                self.showTransientPulse(
                    phase: .syncing,
                    sourceLabel: "Apple Watch 回传",
                    engineBadge: isConnected
                        ? "Mac 联动 · 本地 \(engineName)"
                        : "已接收至 iPhone 本地队列",
                    detailLine: summary,
                    isMacConnected: isConnected
                )
            }
            .store(in: &cancellables)

        bindMeter(to: recorder)
        bindPassportMeter(
            to: passportBLE,
            isMacConnected: { [weak syncManager] in syncManager?.connectionState.isConnected ?? false },
            asrEngineLabel: { [weak syncManager] in syncManager?.activeASREngineDisplayName ?? "SenseVoice" },
            isPhoneSessionActive: { [weak recorder] in
                guard let recorder else { return false }
                return recorder.hasActiveSession || recorder.state != .idle
            }
        )
        #endif
    }

    /// Re-syncs availability and starts a Live Activity if a recording or Passport session began
    /// while the app was backgrounded (where `Activity.request` is disallowed by iOS).
    func refreshOnForeground() {
        refreshSystemAvailability()
        #if os(iOS) && canImport(ActivityKit)
        guard #available(iOS 17.0, *), areActivitiesEnabled else { return }
        if let recorder = boundRecorder, recorder.hasActiveSession || recorder.state != .idle {
            syncFromBoundRecorder()
        } else if let passport = boundPassportBLE, passport.isRemoteRecording {
            syncFromBoundPassport(force: true)
        }
        #endif
    }

    /// Re-pushes the current bound recorder state immediately.
    /// Accepts optional overrides because `@Published` emits on `willSet` before storage updates.
    func syncFromBoundRecorder(
        stateOverride: AudioRecorderManager.RecordingState? = nil,
        highlightCountOverride: Int? = nil,
        highlightNoteOverride: String? = nil,
        isMacConnectedOverride: Bool? = nil,
        asrEngineOverride: String? = nil
    ) {
        #if os(iOS) && canImport(ActivityKit)
        guard let recorder = boundRecorder, let syncManager = boundSyncManager else { return }
        let resolvedState = stateOverride ?? recorder.state
        let resolvedHasActiveSession: Bool = {
            if resolvedState == .idle { return false }
            return recorder.hasActiveSession || resolvedState == .recording
        }()
        syncRecordingSession(
            recorderState: resolvedState,
            hasActiveSession: resolvedHasActiveSession,
            sessionId: recorder.currentSessionId,
            elapsedSeconds: recorder.liveMeter.sessionElapsedSeconds,
            highlightCount: highlightCountOverride ?? recorder.sessionHighlightCount,
            highlightNote: highlightNoteOverride ?? recorder.currentHighlightNote,
            waveformSamples: recorder.liveMeter.waveformSamples,
            isSpeechActive: recorder.liveMeter.isSpeechActive,
            isMacConnected: isMacConnectedOverride ?? syncManager.connectionState.isConnected,
            asrEngineLabel: asrEngineOverride ?? syncManager.activeASREngineDisplayName,
            completedDurationSeconds: recorder.lastCompletedSessionDuration
        )
        #endif
    }

    /// Re-pushes the current bound Passport BLE session state.
    /// Accepts optional overrides because `@Published` emits on `willSet` before storage updates.
    func syncFromBoundPassport(
        isRemoteOverride: Bool? = nil,
        highlightCountOverride: Int? = nil,
        isHighlightActiveOverride: Bool? = nil,
        isMacConnectedOverride: Bool? = nil,
        asrEngineOverride: String? = nil,
        force: Bool = false
    ) {
        #if os(iOS) && canImport(ActivityKit)
        guard let passport = boundPassportBLE, let syncManager = boundSyncManager else { return }
        let isRemote = isRemoteOverride ?? passport.isRemoteRecording
        let phoneActive = (boundRecorder?.hasActiveSession ?? false) || (boundRecorder?.state != .idle)
        syncPassportRemoteRecording(
            isRemoteRecording: isRemote,
            deviceName: passport.deviceName,
            durationSec: isRemote
                ? passport.activeSessionDurationSec
                : passport.lastCompletedSessionDurationSec,
            liveLevel: passport.liveAudioLevel,
            highlightCount: highlightCountOverride ?? passport.remoteHighlightCount,
            isHighlightActive: isHighlightActiveOverride ?? passport.isHighlightActive,
            isMacConnected: isMacConnectedOverride ?? syncManager.connectionState.isConnected,
            asrEngineLabel: asrEngineOverride ?? syncManager.activeASREngineDisplayName,
            iPhoneHasActiveSession: phoneActive,
            force: force
        )
        #endif
    }

    /// Awaits all serialized ActivityKit `update`/`end`/`reconcile` XPC operations currently in flight.
    /// Called by `LiveActivityIntent.perform()` before returning `.result()`.
    func waitForPendingUpdates() async {
        #if os(iOS) && canImport(ActivityKit)
        let tail = transportTailTask
        await tail?.value
        #endif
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
        isPhoneSessionActive: @escaping () -> Bool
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
                    highlightCount: passportBLE.remoteHighlightCount,
                    isHighlightActive: passportBLE.isHighlightActive,
                    isMacConnected: isMacConnected(),
                    asrEngineLabel: asrEngineLabel(),
                    iPhoneHasActiveSession: isPhoneSessionActive(),
                    force: false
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
    /// Captures orphaned activity handles synchronously BEFORE any new cold-launch activity is created
    /// and serializes cleanup through the transport queue so a fresh session can never be killed.
    func reconcileOrphanedActivitiesOnLaunch() {
        #if os(iOS) && canImport(ActivityKit)
        guard #available(iOS 17.0, *) else { return }
        let orphaned = Activity<EchoRecordingActivityAttributes>.activities
        guard !orphaned.isEmpty else { return }

        stateMonitorTask?.cancel()
        stateMonitorTask = nil
        activeActivity = nil
        lastPushedState = nil
        isActivityActive = false
        currentPhase = nil
        hasSessionActivity = false
        passportTimerAnchorDate = nil

        enqueueTransportOperation(name: "EchoLiveActivityReconcile") {
            for activity in orphaned {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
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
        asrEngineLabel: String,
        completedDurationSeconds: TimeInterval = 0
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
            pendingSpeechFlipTask?.cancel()
            pendingSpeechFlipTask = nil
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
                isMacConnected: isMacConnected,
                sourceKind: "iphone"
            )
            // Update silently (no AlertConfiguration sound that would pollute the live microphone).
            startOrUpdate(sessionId: sessionId, state: state, force: true)

        case .pausedByUser, .pausedByInterruption:
            guard hasActiveSession else { return }
            transientDismissTask?.cancel()
            pendingSpeechFlipTask?.cancel()
            pendingSpeechFlipTask = nil
            let frozenSec = max(
                max(0, Int(elapsedSeconds.rounded())),
                lastPushedState?.isRemotePassport == false ? (lastPushedState?.frozenElapsedSeconds ?? 0) : 0
            )
            let state = EchoRecordingActivityAttributes.ContentState(
                phase: .paused,
                timerAnchorDate: Date().addingTimeInterval(-Double(frozenSec)),
                frozenElapsedSeconds: frozenSec,
                highlightCount: highlightCount,
                levelBars: [0.20, 0.30, 0.35, 0.40, 0.35, 0.30, 0.20],
                isSpeechActive: false,
                engineBadge: engineBadge,
                sourceLabel: "iPhone 录音",
                detailLine: recorderState == .pausedByInterruption ? "通话中断 · 轻点继续" : "已暂停 · 前段已保存",
                isMacConnected: isMacConnected,
                sourceKind: "iphone"
            )
            startOrUpdate(sessionId: sessionId, state: state, force: true)

        case .idle:
            pendingSpeechFlipTask?.cancel()
            pendingSpeechFlipTask = nil
            guard hasSessionActivity,
                  let current = activeActivity,
                  lastPushedState?.isRemotePassport != true else {
                return
            }
            hasSessionActivity = false
            let resolvedElapsed = max(
                max(0, Int(completedDurationSeconds.rounded())),
                max(lastPushedState?.frozenElapsedSeconds ?? 0, max(0, Int(elapsedSeconds.rounded())))
            )
            let previousHighlights = max(highlightCount, lastPushedState?.highlightCount ?? 0)
            let finalState = EchoRecordingActivityAttributes.ContentState(
                phase: .completed,
                timerAnchorDate: Date(),
                frozenElapsedSeconds: resolvedElapsed,
                highlightCount: previousHighlights,
                levelBars: [0.30, 0.50, 0.75, 0.90, 0.75, 0.50, 0.30],
                isSpeechActive: false,
                engineBadge: isMacConnected ? "已送往 Mac · \(asrEngineLabel) 转写" : "已本地归档 · 连 Mac 自动转写",
                sourceLabel: "归档完成",
                detailLine: isMacConnected ? "本地 \(asrEngineLabel) 正在整理纪要" : "录音已安全保存在本地",
                isMacConnected: isMacConnected,
                sourceKind: "iphone"
            )
            finishAndDismiss(activity: current, finalState: finalState, lingerSeconds: 4.5)
        }
        #endif
    }

    /// Throttled (>=0.95s) quantized waveform bar update during active recording.
    /// Skips continuous silence frames completely (0 XPC calls while silent) and coalesces
    /// rapid VAD speech/silence flips so ActivityKit stays well within Apple's background budget.
    func pushMeterSampleIfActive(
        waveformSamples: [Float],
        isSpeechActive: Bool,
        elapsedSeconds: TimeInterval
    ) {
        #if os(iOS) && canImport(ActivityKit)
        guard #available(iOS 17.0, *),
              hasSessionActivity,
              let activity = activeActivity,
              activity.activityState == .active,
              var state = lastPushedState,
              state.phase == .recording,
              !state.isRemotePassport else {
            return
        }

        let speechFlipped = (state.isSpeechActive != isSpeechActive)
        // Skip identical silence frames completely (0 XPC calls during quiet stretches).
        if !isSpeechActive && !speechFlipped {
            return
        }

        let newBars = Self.downsample7Bars(from: waveformSamples)
        let barsChanged = (newBars != state.levelBars)
        guard speechFlipped || barsChanged else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let elapsedSinceLastPush = now - lastMeterUpdateUptime
        if elapsedSinceLastPush < 0.95 {
            if speechFlipped && pendingSpeechFlipTask == nil {
                let waitSeconds = max(0.50, 0.95 - elapsedSinceLastPush)
                pendingSpeechFlipTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
                    guard !Task.isCancelled, let self else { return }
                    self.pendingSpeechFlipTask = nil
                    guard let recorder = self.boundRecorder, recorder.state == .recording else { return }
                    self.pushMeterSampleIfActive(
                        waveformSamples: recorder.liveMeter.waveformSamples,
                        isSpeechActive: recorder.liveMeter.isSpeechActive,
                        elapsedSeconds: recorder.liveMeter.sessionElapsedSeconds
                    )
                }
            }
            return
        }

        pendingSpeechFlipTask?.cancel()
        pendingSpeechFlipTask = nil
        lastMeterUpdateUptime = now

        state.levelBars = isSpeechActive ? newBars : [0.20, 0.20, 0.20, 0.20, 0.20, 0.20, 0.20]
        state.isSpeechActive = isSpeechActive
        state.frozenElapsedSeconds = max(0, Int(elapsedSeconds.rounded()))
        if state.detailLine == "正在拾音" || state.detailLine == "轻声待命" || state.detailLine.isEmpty {
            state.detailLine = isSpeechActive ? "正在拾音" : "轻声待命"
        }

        lastPushedState = state
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
        enqueueTransportOperation(name: "EchoLiveActivityMeter") {
            await activity.update(content)
        }
        #endif
    }

    /// Reflects FoloToy AI Passport BLE remote recording on Dynamic Island when iPhone has no active session.
    func syncPassportRemoteRecording(
        isRemoteRecording: Bool,
        deviceName: String,
        durationSec: TimeInterval,
        liveLevel: Float,
        highlightCount: Int = 0,
        isHighlightActive: Bool = false,
        isMacConnected: Bool,
        asrEngineLabel: String,
        iPhoneHasActiveSession: Bool,
        force: Bool = false
    ) {
        #if os(iOS) && canImport(ActivityKit)
        guard #available(iOS 17.0, *), !iPhoneHasActiveSession else { return }
        refreshSystemAvailability()
        guard areActivitiesEnabled else { return }

        if isRemoteRecording {
            transientDismissTask?.cancel()
            let clamped = max(0.18, min(1.0, Double(liveLevel)))
            let rawBars = [
                clamped * 0.45, clamped * 0.72, clamped * 0.92,
                clamped, clamped * 0.88, clamped * 0.68, clamped * 0.42
            ]
            let bars = rawBars.map { Self.quantizeBar($0) }
            let isSpeechActive = liveLevel > 0.12
            let engineBadge = isMacConnected ? "AI Passport · \(asrEngineLabel)" : "AI Passport 蓝牙串流中"
            let detailLine: String = {
                if isHighlightActive {
                    return highlightCount > 0 ? "重点标记中 · \(highlightCount) 处" : "重点标记中"
                }
                if highlightCount > 0 {
                    return "已标 \(highlightCount) 处重点"
                }
                return "每 60 秒自动切片同步"
            }()

            // Keep timer anchor stable across BLE meter ticks unless drift exceeds 2.5s.
            let expectedAnchor = Date().addingTimeInterval(-max(0, durationSec))
            let anchor: Date
            if let existingAnchor = passportTimerAnchorDate,
               abs(expectedAnchor.timeIntervalSince(existingAnchor)) <= 2.5 {
                anchor = existingAnchor
            } else {
                passportTimerAnchorDate = expectedAnchor
                anchor = expectedAnchor
            }

            if !force,
               let prev = lastPushedState,
               activeActivity?.activityState == .active,
               prev.isRemotePassport,
               prev.phase == .recording,
               prev.levelBars == bars,
               prev.isSpeechActive == isSpeechActive,
               prev.highlightCount == highlightCount,
               prev.detailLine == detailLine,
               prev.isMacConnected == isMacConnected,
               prev.engineBadge == engineBadge {
                return
            }

            let state = EchoRecordingActivityAttributes.ContentState(
                phase: .recording,
                timerAnchorDate: anchor,
                frozenElapsedSeconds: max(0, Int(durationSec.rounded())),
                highlightCount: highlightCount,
                levelBars: bars,
                isSpeechActive: isSpeechActive,
                engineBadge: engineBadge,
                sourceLabel: deviceName,
                detailLine: detailLine,
                isMacConnected: isMacConnected,
                sourceKind: "passport_ble"
            )
            startOrUpdate(sessionId: "passport_\(deviceName)", state: state, force: force)
        } else if hasSessionActivity, let current = activeActivity, lastPushedState?.isRemotePassport == true {
            hasSessionActivity = false
            passportTimerAnchorDate = nil
            let resolvedFinalSec = max(
                max(0, Int(durationSec.rounded())),
                lastPushedState?.frozenElapsedSeconds ?? 0
            )
            let resolvedHighlights = max(highlightCount, lastPushedState?.highlightCount ?? 0)
            let finalState = EchoRecordingActivityAttributes.ContentState(
                phase: .completed,
                timerAnchorDate: Date(),
                frozenElapsedSeconds: resolvedFinalSec,
                highlightCount: resolvedHighlights,
                levelBars: [0.35, 0.60, 0.80, 0.90, 0.80, 0.60, 0.35],
                isSpeechActive: false,
                engineBadge: "AI Passport 录音已归档",
                sourceLabel: deviceName,
                detailLine: "正在后台同步至电脑整理",
                isMacConnected: isMacConnected,
                sourceKind: "passport_ble"
            )
            finishAndDismiss(activity: current, finalState: finalState, lingerSeconds: 4.0)
        } else {
            passportTimerAnchorDate = nil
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
        guard #available(iOS 17.0, *),
              !hasSessionActivity,
              !(boundRecorder?.hasActiveSession ?? false),
              !(boundPassportBLE?.isRemoteRecording ?? false) else {
            return
        }
        refreshSystemAvailability()
        guard areActivitiesEnabled else { return }

        transientDismissTask?.cancel()
        let state = EchoRecordingActivityAttributes.ContentState(
            phase: phase,
            timerAnchorDate: Date(),
            frozenElapsedSeconds: 0,
            highlightCount: 0,
            levelBars: [0.35, 0.65, 0.90, 0.70, 0.90, 0.60, 0.35],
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
            guard !Task.isCancelled,
                  let self,
                  !self.hasSessionActivity,
                  let current = self.activeActivity,
                  self.lastPushedState?.isTransient == true else {
                return
            }
            let doneState = EchoRecordingActivityAttributes.ContentState(
                phase: .completed,
                timerAnchorDate: Date(),
                frozenElapsedSeconds: 0,
                highlightCount: 0,
                levelBars: [0.30, 0.55, 0.80, 0.90, 0.80, 0.55, 0.30],
                isSpeechActive: false,
                engineBadge: engineBadge,
                sourceLabel: sourceLabel,
                detailLine: "已加入今日记忆队列",
                isMacConnected: isMacConnected,
                sourceKind: "transient"
            )
            self.finishAndDismiss(activity: current, finalState: doneState, lingerSeconds: 2.5)
        }
        #endif
    }

    #if DEBUG
    /// Gently expands Dynamic Island via an ActivityKit alert update during Simulator showcase verification.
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
        state.levelBars = [0.35, 0.60, 0.90, 0.95, 0.80, 0.55, 0.30]
        lastPushedState = state
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
        let alert = AlertConfiguration(
            title: LocalizedStringResource(stringLiteral: title),
            body: LocalizedStringResource(stringLiteral: body),
            sound: .default
        )
        enqueueTransportOperation(name: "EchoLiveActivityDebugAlert") {
            await existing.update(content, alertConfiguration: alert)
        }
        #endif
    }
    #endif

    // MARK: - Private ActivityKit Transport & Observers

    private func observeAppTermination() {
        #if os(iOS) && canImport(ActivityKit)
        NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.endAllActivitiesImmediatelyForTermination()
            }
            .store(in: &cancellables)
        #endif
    }

    #if os(iOS) && canImport(ActivityKit)
    private func endAllActivitiesImmediatelyForTermination() {
        guard #available(iOS 17.0, *) else { return }
        transientDismissTask?.cancel()
        pendingSpeechFlipTask?.cancel()
        stateMonitorTask?.cancel()
        let activitiesToEnd = Activity<EchoRecordingActivityAttributes>.activities
        activeActivity = nil
        lastPushedState = nil
        isActivityActive = false
        currentPhase = nil
        hasSessionActivity = false
        passportTimerAnchorDate = nil
        guard !activitiesToEnd.isEmpty else { return }
        enqueueTransportOperation(name: "EchoLiveActivityTerminate") {
            for activity in activitiesToEnd {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    private func enqueueTransportOperation(
        name: String,
        _ operation: @escaping @Sendable () async -> Void
    ) {
        let previous = transportTailTask
        let shouldProtectBackground = UIApplication.shared.applicationState != .active
        let bgTask = shouldProtectBackground ? OneShotBackgroundTask(name: name) : nil
        transportTailTask = Task {
            await previous?.value
            await operation()
            bgTask?.end()
        }
    }

    @available(iOS 17.0, *)
    private func observeActivityState(_ activity: Activity<EchoRecordingActivityAttributes>) {
        stateMonitorTask?.cancel()
        let targetId = activity.id
        stateMonitorTask = Task { @MainActor [weak self] in
            for await activityState in activity.activityStateUpdates {
                guard !Task.isCancelled, let self else { break }
                if activityState == .dismissed || activityState == .ended {
                    if self.activeActivity?.id == targetId {
                        self.activeActivity = nil
                        self.isActivityActive = false
                        self.currentPhase = nil
                        self.hasSessionActivity = false
                        self.lastPushedState = nil
                        self.passportTimerAnchorDate = nil
                        self.stateMonitorTask = nil
                    }
                    break
                }
            }
        }
    }

    @available(iOS 17.0, *)
    private func startOrUpdate(
        sessionId: String,
        state: EchoRecordingActivityAttributes.ContentState,
        force: Bool
    ) {
        let isForegroundActive = (UIApplication.shared.applicationState == .active)

        if let existing = activeActivity, existing.activityState == .active {
            // If upgrading a transient pulse into a real recording/Passport session while foregrounded,
            // replace the transient activity so `attributes.sessionId` matches the real session.
            if lastPushedState?.isTransient == true && !state.isTransient && isForegroundActive {
                stateMonitorTask?.cancel()
                stateMonitorTask = nil
                activeActivity = nil
                lastPushedState = nil
                enqueueTransportOperation(name: "EchoLiveActivityReplaceTransient") {
                    await existing.end(nil, dismissalPolicy: .immediate)
                }
            } else {
                if !force && lastPushedState == state { return }
                lastPushedState = state
                hasSessionActivity = !state.isTransient
                if currentPhase != state.phase { currentPhase = state.phase }
                if !isActivityActive { isActivityActive = true }
                let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
                enqueueTransportOperation(name: "EchoLiveActivityUpdate") {
                    await existing.update(content)
                }
                return
            }
        }

        // Apple ActivityKit forbids `Activity.request` while the app is not foreground active.
        // Avoid spamming failing requests in background; `refreshOnForeground()` will start it cleanly.
        guard isForegroundActive else {
            hasSessionActivity = false
            logger.debug("Deferred Live Activity request until foreground (sessionId=\(sessionId, privacy: .public))")
            return
        }

        // End any lingering `.completed` or stale activities before creating a fresh one (no dual islands).
        let lingering = Activity<EchoRecordingActivityAttributes>.activities
        if !lingering.isEmpty {
            enqueueTransportOperation(name: "EchoLiveActivityEndLingering") {
                for old in lingering {
                    await old.end(nil, dismissalPolicy: .immediate)
                }
            }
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
            hasSessionActivity = !state.isTransient
            if currentPhase != state.phase { currentPhase = state.phase }
            if !isActivityActive { isActivityActive = true }
            lastStatusNote = "灵动岛实时活动已开启"
            observeActivityState(activity)
            logger.info("Started EchoRecordingLiveActivity id=\(activity.id, privacy: .public)")
        } catch {
            activeActivity = nil
            lastPushedState = nil
            hasSessionActivity = false
            if isActivityActive { isActivityActive = false }
            currentPhase = nil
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
        stateMonitorTask?.cancel()
        stateMonitorTask = nil
        activeActivity = nil
        lastPushedState = nil
        isActivityActive = false
        currentPhase = nil
        hasSessionActivity = false
        let finalContent = ActivityContent(state: finalState, staleDate: nil)
        let dismissDate = Date().addingTimeInterval(lingerSeconds)
        enqueueTransportOperation(name: "EchoLiveActivityEnd") {
            await activity.end(finalContent, dismissalPolicy: .after(dismissDate))
        }
    }
    #endif

    private static func quantizeBar(_ value: Double) -> Double {
        let clamped = max(0.15, min(1.0, value))
        return (clamped * 20.0).rounded() / 20.0
    }

    private static func downsample7Bars(from samples: [Float]) -> [Double] {
        guard !samples.isEmpty else {
            return [0.25, 0.45, 0.75, 0.90, 0.70, 0.45, 0.25]
        }
        let targetCount = 7
        var result: [Double] = []
        result.reserveCapacity(targetCount)
        for i in 0..<targetCount {
            let start = (i * samples.count) / targetCount
            let end = min(samples.count, max(start + 1, ((i + 1) * samples.count) / targetCount))
            var peak: Float = 0.14
            for idx in start..<end {
                let v = samples[idx]
                if v.isFinite && v > peak {
                    peak = v
                }
            }
            result.append(quantizeBar(Double(peak)))
        }
        return result
    }
}
