import Foundation
import Testing
@testable import EchoBeanCore

@Suite("RecordingSessionStateMachine & Pipeline Invariant Tests")
struct RecordingSessionStateMachineTests {
    @Test("Enforces valid transition table and rejects duplicate starts, stops, pauses, and invalid jumps")
    func enforcesValidAndInvalidTransitions() {
        var fsm = RecordingSessionStateMachine()
        #expect(fsm.phase == .idle)
        #expect(fsm.generation == 0)
        #expect(fsm.phase.canStart)
        #expect(!fsm.phase.canStop)

        // Illegal transitions from idle
        let illegalStart = fsm.transition(.engineStarted(now: 1)).accepted
        let illegalPause = fsm.transition(.pause(reason: .user, now: 1)).accepted
        let illegalResume = fsm.transition(.resume(now: 1)).accepted
        let illegalFin = fsm.transition(.beginFinalize(now: 1)).accepted
        let illegalDone = fsm.transition(.finalizeCompleted(now: 1)).accepted
        #expect(!illegalStart)
        #expect(!illegalPause)
        #expect(!illegalResume)
        #expect(!illegalFin)
        #expect(!illegalDone)
        #expect(fsm.phase == .idle)

        // Start preparing
        let prep = fsm.transition(.beginPrepare(sessionId: "sess-1", now: 10))
        #expect(prep.accepted)
        #expect(fsm.phase == .preparing)
        #expect(fsm.generation == 1)
        #expect(fsm.activeSessionId == "sess-1")

        // Duplicate start while preparing MUST be rejected (prevents permission prompt double-tap race)
        let dupPrep = fsm.transition(.beginPrepare(sessionId: "sess-2", now: 10.1))
        #expect(!dupPrep.accepted)
        #expect(fsm.generation == 1)
        #expect(fsm.activeSessionId == "sess-1")

        // Single tap ownership
        let firstTap = fsm.markTapInstalled()
        let duplicateTap = fsm.markTapInstalled()
        #expect(firstTap)
        #expect(!duplicateTap) // duplicate installTap blocked!

        // Engine started
        let started = fsm.transition(.engineStarted(now: 11))
        #expect(started.accepted)
        #expect(fsm.phase == .recording)
        let dupEngine = fsm.transition(.engineStarted(now: 12)).accepted
        let dupStartWhileRec = fsm.transition(.beginPrepare(now: 12)).accepted
        #expect(!dupEngine) // duplicate engineStarted rejected
        #expect(!dupStartWhileRec)  // duplicate start while recording rejected

        // Pause -> duplicate same pause rejected -> reason upgrade accepted -> resume
        let pausedUser = fsm.transition(.pause(reason: .user, now: 21)).accepted
        #expect(pausedUser)
        #expect(fsm.phase == .paused(.user))
        #expect(abs(fsm.elapsedSeconds(at: 99) - 10.0) < 0.001) // frozen during pause
        let dupPause = fsm.transition(.pause(reason: .user, now: 25)).accepted
        #expect(!dupPause)
        let upgradedPause = fsm.transition(.pause(reason: .interruption, now: 25)).accepted
        #expect(upgradedPause)
        #expect(fsm.phase == .paused(.interruption))

        let resumed = fsm.transition(.resume(now: 30)).accepted
        #expect(resumed)
        #expect(fsm.phase == .recording)
        #expect(abs(fsm.elapsedSeconds(at: 35) - 15.0) < 0.001)

        // Finalize -> duplicate finalize rejected -> complete
        let beganFin = fsm.transition(.beginFinalize(now: 40)).accepted
        #expect(beganFin)
        #expect(fsm.phase == .finalizing)
        let dupFin = fsm.transition(.beginFinalize(now: 41)).accepted
        let startDuringFin = fsm.transition(.beginPrepare(now: 41)).accepted
        #expect(!dupFin)
        #expect(!startDuringFin)
        #expect(abs(fsm.elapsedSeconds(at: 100) - 20.0) < 0.001)

        let finDone = fsm.transition(.finalizeCompleted(now: 42)).accepted
        #expect(finDone)
        #expect(fsm.phase == .idle)
        #expect(!fsm.isTapInstalled)
        #expect(fsm.activeSessionId == nil)
        #expect(fsm.generation == 1)

        // Next session increments generation so stale generation-1 callbacks are rejected
        let nextPrep = fsm.transition(.beginPrepare(sessionId: "sess-2", now: 50))
        #expect(nextPrep.accepted)
        #expect(fsm.generation == 2)
        #expect(!fsm.isCurrentGeneration(1))
        #expect(fsm.isCurrentGeneration(2))
    }

    @Test("Clamps clock jitter so elapsedSeconds is never negative and recovers cleanly from failure")
    func clampsNegativeClockJitterAndRecoversFromFailure() {
        var fsm = RecordingSessionStateMachine()
        let p1 = fsm.transition(.beginPrepare(now: 100)).accepted
        let s1 = fsm.transition(.engineStarted(now: 100)).accepted
        #expect(p1)
        #expect(s1)
        // Simulated backwards clock skew
        #expect(fsm.elapsedSeconds(at: 95) == 0)

        let failed = fsm.transition(.fail(message: "Audio device busy", now: 95)).accepted
        #expect(failed)
        #expect(fsm.phase == .failed("Audio device busy"))
        #expect(fsm.phase.canStart)
        #expect(!fsm.isTapInstalled)

        // Can start cleanly after failure
        let p2 = fsm.transition(.beginPrepare(now: 110)).accepted
        #expect(p2)
        #expect(fsm.phase == .preparing)
        #expect(fsm.generation == 2)

        // Can cancel while preparing via beginFinalize
        let cancelFin = fsm.transition(.beginFinalize(now: 111)).accepted
        let cancelDone = fsm.transition(.finalizeCompleted(now: 112)).accepted
        #expect(cancelFin)
        #expect(cancelDone)
        #expect(fsm.phase == .idle)
    }

    @Test("RecordingPipelineStateMachine preserves highlight metadata across auto-split and speechEnded, and never double-counts saved silence")
    func pipelinePreservesHighlightsAndDoesNotDoubleCountSilence() {
        let pipeline = RecordingPipelineStateMachine(
            vadConfig: VADConfig(
                sampleRate: 16_000,
                rmsThresholdDBFS: -48.0,
                hangoverDuration: 1.0,
                maxChunkDuration: 10.0,
                minChunkDuration: 0.4,
                minVoicedFrames: 2
            ),
            silenceFlushBatchSeconds: 10.0,
            maxFallbackDurationSeconds: 60.0
        )

        let speech = (0..<1_600).map { idx -> Float in
            0.25 * Float(sin(2.0 * .pi * 320.0 * Double(idx) / 16_000.0))
        }
        let silence = Array(repeating: Float(0), count: 1_600)
        let dt = 0.1
        var uptime: TimeInterval = 0

        var totalSilencePersistedViaBatch: TimeInterval = 0
        var totalSilenceFromChunks: TimeInterval = 0
        var splitHighlights: [(Bool, String)] = []
        var endHighlights: [(Bool, String)] = []

        func step(_ samples: [Float], count: Int) {
            for _ in 0..<count {
                let out = pipeline.processFrame(samples: samples, duration: dt, uptime: uptime)
                uptime += dt
                totalSilencePersistedViaBatch += out.silenceDeltaToPersist
                switch out.encoderAction {
                case .splitActiveChunk(let c, let isHL, let note):
                    totalSilenceFromChunks += c.savedSilenceSec
                    splitHighlights.append((isHL, note))
                case .finishActiveSpeech(let c, let isHL, let note):
                    totalSilenceFromChunks += c.savedSilenceSec
                    endHighlights.append((isHL, note))
                default:
                    break
                }
            }
        }

        // 1. 25 seconds of silence (2 x 10s batch flushes = 20s already persisted, 5s remaining)
        step(silence, count: 250)
        #expect(abs(totalSilencePersistedViaBatch - 20.0) < 0.2)

        // 2. Start speaking, mark highlight mid-chunk, continue past 10s maxChunkDuration -> auto-split!
        step(speech, count: 30)
        pipeline.markHighlight(note: "自动切分高光")
        step(speech, count: 80) // crosses 10s -> splitActiveChunk

        #expect(splitHighlights.count == 1)
        #expect(splitHighlights[0].0 == true)
        #expect(splitHighlights[0].1 == "自动切分高光")

        // 3. Mark highlight on second chunk, then go silent to trigger speechEnded!
        pipeline.markHighlight(note: "尾段高光")
        step(speech, count: 20)
        step(silence, count: 15) // > 1.0s hangover -> speechEnded

        #expect(endHighlights.count == 1)
        #expect(endHighlights[0].0 == true)
        #expect(endHighlights[0].1 == "尾段高光")

        // 4. Total silence saved across batch flushes + completed chunks MUST equal ~25s, NEVER ~45s!
        let combinedSilence = totalSilencePersistedViaBatch + totalSilenceFromChunks
        #expect(combinedSilence >= 24.0 && combinedSilence <= 26.5)
    }
}
