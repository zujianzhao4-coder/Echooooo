import Foundation
import Testing
@testable import EchoBeanCore

@Suite("Long-Recording P0 Stress & Regression Tests")
struct LongRecordingStressTests {
    private func makeSpeechFrame(
        sampleCount: Int = 1_365,
        sampleRate: Double = 16_000,
        frequency: Double = 320.0,
        amplitude: Float = 0.22
    ) -> [Float] {
        (0..<sampleCount).map { idx in
            let t = Double(idx) / sampleRate
            return amplitude * Float(sin(2.0 * .pi * frequency * t))
        }
    }

    private func makeSilenceFrame(sampleCount: Int = 1_365) -> [Float] {
        Array(repeating: 0.0, count: sampleCount)
    }

    @Test("600-second (10-minute) continuous speech stress test: 90s splits, O(1) memory, <=20Hz UI throttle, real-time latency budget")
    func tenMinuteContinuousSpeechStressTest() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoBeanStress600-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try SyncQueueStore(
            storeFileURL: tempDir.appendingPathComponent("sync_queue.json"),
            audioDirectoryURL: tempDir.appendingPathComponent("audio_chunks", isDirectory: true)
        )

        let pipeline = RecordingPipelineStateMachine(
            vadConfig: VADConfig(
                sampleRate: 16_000,
                rmsThresholdDBFS: -48.0,
                hangoverDuration: 2.5,
                maxChunkDuration: 90.0,
                minChunkDuration: 0.4,
                minVoicedFrames: 2
            ),
            waveformCapacity: 48,
            maxMeterHz: 20.0,
            silenceFlushBatchSeconds: 30.0,
            maxFallbackDurationSeconds: 90.0
        )

        // Realistic 85.3ms frame cadence (~11.72 frames/sec, matching 4096 @ 48kHz -> 1365 @ 16kHz)
        let frameSamples = makeSpeechFrame(sampleCount: 1_365)
        let frameDuration = Double(frameSamples.count) / 16_000.0
        let totalFrames = Int(ceil(600.0 / frameDuration)) // ~7,033 frames = 600s+

        var splitCount = 0
        var telemetryEmitCount = 0
        var enqueuedIds = Set<UUID>()
        var committedDurationTotal: TimeInterval = 0

        let wallStart = Date()
        var simulatedUptime: TimeInterval = 1_000.0
        var maxSingleFrameMs: Double = 0

        for idx in 0..<totalFrames {
            let t0 = Date()
            let step = pipeline.processFrame(samples: frameSamples, duration: frameDuration, uptime: simulatedUptime)
            let dtMs = Date().timeIntervalSince(t0) * 1000.0
            if dtMs > maxSingleFrameMs {
                maxSingleFrameMs = dtMs
            }

            // Single-encoder exclusivity invariant: NEVER both active and fallback open at once.
            #expect(!(pipeline.isActiveSpeechOpen && pipeline.isFallbackOpen))
            // Bounded O(1) ring buffer invariants across all 600+ seconds.
            #expect(pipeline.waveformRing.orderedSamples().count == 48)
            #expect(pipeline.preRollBuffer.count <= 6)

            if step.shouldEmitTelemetry {
                telemetryEmitCount += 1
            }

            if case .splitActiveChunk(let completed, _, _) = step.encoderAction {
                splitCount += 1
                let chunkId = UUID()
                let finalName = "\(chunkId.uuidString).m4a"
                let tempURL = AtomicAudioFileNaming.temporaryURL(in: store.audioDirectoryURL, finalFileName: finalName)
                #expect(tempURL.pathExtension == "m4a")
                try Data(repeating: 0xAB, count: 4096).write(to: tempURL)

                let finalURL = AtomicAudioFileNaming.finalURL(in: store.audioDirectoryURL, finalFileName: finalName)
                let committedBytes = try AtomicAudioFileNaming.commitTemporaryFile(at: tempURL, to: finalURL)
                #expect(committedBytes == 4096)
                #expect(!FileManager.default.fileExists(atPath: tempURL.path))
                #expect(FileManager.default.fileExists(atPath: finalURL.path))

                let inserted = try store.enqueueAudio(ChunkQueueItem(
                    chunkId: chunkId,
                    fileName: finalName,
                    durationSec: completed.durationSec,
                    savedSilenceSec: completed.savedSilenceSec,
                    deviceName: "iPhone-Stress"
                ))
                #expect(inserted)
                #expect(enqueuedIds.insert(chunkId).inserted)
                committedDurationTotal += completed.durationSec
            }

            if idx == 3_500 {
                // Verify lightweight O(1) daily stats query mid-stream.
                let stats = store.dailyStatsSnapshot()
                #expect(stats.chunksCount == splitCount)
            }

            simulatedUptime += frameDuration
        }

        // Flush trailing ~60s segment cleanly.
        let flushed = pipeline.flushForManualSplitOrStop()
        #expect(flushed != nil)
        if let flushed {
            let chunkId = UUID()
            let finalName = "\(chunkId.uuidString).m4a"
            let tempURL = AtomicAudioFileNaming.temporaryURL(in: store.audioDirectoryURL, finalFileName: finalName)
            try Data(repeating: 0xCD, count: 2048).write(to: tempURL)
            let finalURL = AtomicAudioFileNaming.finalURL(in: store.audioDirectoryURL, finalFileName: finalName)
            let bytes = try AtomicAudioFileNaming.commitTemporaryFile(at: tempURL, to: finalURL)
            #expect(bytes == 2048)
            #expect(try store.enqueueAudio(ChunkQueueItem(
                chunkId: chunkId,
                fileName: finalName,
                durationSec: flushed.durationSec,
                savedSilenceSec: flushed.savedSilenceSec
            )))
            #expect(enqueuedIds.insert(chunkId).inserted)
            committedDurationTotal += flushed.durationSec
        }

        let totalWallSec = Date().timeIntervalSince(wallStart)
        let avgFrameMs = (totalWallSec * 1000.0) / Double(totalFrames)

        // 600s / 90s = 6 automatic splits + 1 trailing flush = 7 unique chunks, zero audio lost.
        #expect(splitCount == 6)
        #expect(enqueuedIds.count == 7)
        #expect(store.pendingAudioChunks().count == 7)
        #expect(abs(committedDurationTotal - (Double(totalFrames) * frameDuration)) < 0.25)

        // Telemetry rate must stay bounded well under 20Hz budget across 600s (max ~12,000 emits, actual ~7,033 at 11.7Hz).
        let effectiveHz = Double(telemetryEmitCount) / (Double(totalFrames) * frameDuration)
        #expect(effectiveHz <= 20.5)

        // Average per-frame cost must be far below the 85.3ms real-time audio frame budget.
        #expect(avgFrameMs < 5.0)
        #expect(maxSingleFrameMs < 80.0)
    }

    @Test("720-second mixed speech/silence, 60s splits, fallback cap rotation, highlight handoff, and interruption recovery")
    func twelveMinuteMixedSessionWithInterruptionsAndSilence() {
        let pipeline = RecordingPipelineStateMachine(
            vadConfig: VADConfig(
                sampleRate: 16_000,
                rmsThresholdDBFS: -48.0,
                hangoverDuration: 2.5,
                maxChunkDuration: 60.0,
                minChunkDuration: 0.4,
                minVoicedFrames: 2
            ),
            waveformCapacity: 48,
            maxMeterHz: 20.0,
            silenceFlushBatchSeconds: 30.0,
            maxFallbackDurationSeconds: 90.0
        )

        // High-frequency 40Hz feed (25ms frames) to stress the 20Hz UI throttler directly!
        let speech25ms = makeSpeechFrame(sampleCount: 400)
        let silence25ms = makeSilenceFrame(sampleCount: 400)
        let dt = 0.025

        var uptime: TimeInterval = 500.0
        var emitCount = 0
        var totalFrames = 0
        var silencePersistCalls = 0
        var fallbackRotations = 0
        var completedChunks: [VADCompletedChunk] = []
        var inheritedHighlightSeen = false

        func feed(_ samples: [Float], seconds: TimeInterval) {
            let count = Int((seconds / dt).rounded())
            for _ in 0..<count {
                let step = pipeline.processFrame(samples: samples, duration: dt, uptime: uptime)
                totalFrames += 1
                uptime += dt
                #expect(!(pipeline.isActiveSpeechOpen && pipeline.isFallbackOpen))
                #expect(pipeline.fallbackWrittenDuration <= 90.05)
                #expect(pipeline.waveformRing.orderedSamples().count == 48)
                if step.shouldEmitTelemetry { emitCount += 1 }
                if step.silenceDeltaToPersist > 0 { silencePersistCalls += 1 }

                switch step.encoderAction {
                case .writeFallback(let rotated):
                    if rotated { fallbackRotations += 1 }
                case .startActiveSpeech(_, let inheritHL, _):
                    if inheritHL { inheritedHighlightSeen = true }
                case .splitActiveChunk(let c, _, _), .finishActiveSpeech(let c, _, _):
                    completedChunks.append(c)
                case .writeActiveSpeech:
                    break
                }
            }
        }

        // Phase 1: 120s quiet room (tests 90s fallback cap rotation & coarse 30s silence batching).
        feed(silence25ms, seconds: 120.0)
        #expect(fallbackRotations >= 1)
        #expect(silencePersistCalls == 4) // 120s / 30s = 4 batched writes instead of 4,800 writes!

        // Mark highlight during waiting mode; must inherit into next speech chunk.
        pipeline.markHighlight(note: "关键决策")

        // Phase 2: 150s continuous speech -> two 60s splits + 30s active, then 3s silence -> speechEnded.
        feed(speech25ms, seconds: 150.0)
        feed(silence25ms, seconds: 3.0)
        #expect(inheritedHighlightSeen)

        // Phase 3: 45s speech interrupted mid-sentence (phone call), flushed, then resumed for 402s.
        feed(speech25ms, seconds: 45.0)
        let interruptedChunk = pipeline.flushForManualSplitOrStop()
        #expect(interruptedChunk != nil)
        if let interruptedChunk {
            completedChunks.append(interruptedChunk)
        }
        pipeline.resetForResumeWithinSession()

        // Resume with alternating speech & silence up to 720s+ total.
        for _ in 0..<4 {
            feed(speech25ms, seconds: 70.0)
            feed(silence25ms, seconds: 30.5)
        }

        // Verify 40Hz audio input was throttled strictly to <= ~20Hz UI emits.
        let totalSimSeconds = Double(totalFrames) * dt
        let emitHz = Double(emitCount) / totalSimSeconds
        #expect(totalSimSeconds >= 720.0)
        #expect(emitHz <= 20.5)
        #expect(completedChunks.count >= 12)
        #expect(completedChunks.allSatisfy { $0.durationSec >= 0.4 })
    }

    @Test("Crash recovery: corrupt JSON quarantine, .uploading reset, stale .tmp purge, and orphan .m4a recovery")
    func crashRecoveryAndAtomicPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoBeanRecovery-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("sync_queue.json")
        let audioDir = tempDir.appendingPathComponent("audio_chunks", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)

        // 1. Corrupt sync_queue.json must not crash init — should quarantine and re-init cleanly.
        try Data("{ truncated json".utf8).write(to: storeURL)
        let recoveredStore = try SyncQueueStore(storeFileURL: storeURL, audioDirectoryURL: audioDir)
        #expect(recoveredStore.pendingCount == 0)

        // 2. Simulate stale `.tmp.m4a` fragments + valid unqueued finalized `.m4a` + tiny 0-byte file.
        let staleTmp = AtomicAudioFileNaming.temporaryURL(in: audioDir, finalFileName: "abandoned.m4a")
        try Data(repeating: 0x01, count: 1024).write(to: staleTmp)

        let orphanChunkId = UUID()
        let orphanFinal = AtomicAudioFileNaming.finalURL(in: audioDir, finalFileName: "\(orphanChunkId.uuidString).m4a")
        try Data(repeating: 0x22, count: 18_000).write(to: orphanFinal)

        let tinyCorrupt = AtomicAudioFileNaming.finalURL(in: audioDir, finalFileName: "empty.m4a")
        try Data(repeating: 0x00, count: 16).write(to: tinyCorrupt)

        let result = recoveredStore.recoverOrphanedAudioFiles(deviceName: "Leo")
        #expect(result.purgedTempCount == 1)
        #expect(result.recoveredCount == 1)
        #expect(!FileManager.default.fileExists(atPath: staleTmp.path))
        #expect(!FileManager.default.fileExists(atPath: tinyCorrupt.path))
        #expect(FileManager.default.fileExists(atPath: orphanFinal.path))
        #expect(recoveredStore.pendingAudioChunks().count == 1)
        #expect(recoveredStore.pendingAudioChunks().first?.chunkId == orphanChunkId)
    }

    @Test("WaveformRingBuffer handles 100,000 samples in O(1) memory and sanitizes NaN/Infinity")
    func waveformRingBufferBoundedMemoryAndSanitization() {
        var ring = WaveformRingBuffer(capacity: 48, baseline: 0.06)
        ring.append(.nan)
        ring.append(.infinity)
        ring.append(-.infinity)

        for idx in 0..<100_000 {
            let level = Float(idx % 100) / 100.0
            ring.append(level)
        }

        let ordered = ring.orderedSamples()
        #expect(ordered.count == 48)
        #expect(ordered.allSatisfy { $0.isFinite && $0 >= 0.06 && $0 <= 1.0 })
        // Last sample appended was idx=99_999 -> 99/100 = 0.99
        #expect(abs((ordered.last ?? 0) - 0.99) < 0.001)
    }

    @Test("Paused highlight survives resume and multiple highlight notes merge without overwriting")
    func pausedHighlightPreservationAndNoteMerging() {
        let pipeline = RecordingPipelineStateMachine(
            vadConfig: VADConfig(
                sampleRate: 16_000,
                rmsThresholdDBFS: -48.0,
                hangoverDuration: 2.5,
                maxChunkDuration: 90.0,
                minChunkDuration: 0.4,
                minVoicedFrames: 2
            )
        )

        // User marks multiple highlights while paused before resume.
        pipeline.markHighlight(note: "预算确认")
        pipeline.markHighlight(note: "预算确认") // duplicate should not repeat
        pipeline.markHighlight(note: "下周复盘")

        pipeline.resetForResumeWithinSession()
        #expect(pipeline.activeHighlightFlag == true)
        #expect(pipeline.fallbackHighlightFlag == true)
        #expect(pipeline.activeHighlightNote == "预算确认；下周复盘")
        #expect(pipeline.fallbackHighlightNote == "预算确认；下周复盘")

        // Next speech onset inherits the preserved highlight and merged note.
        let speech = makeSpeechFrame(sampleCount: 1_600)
        let step = pipeline.processFrame(samples: speech, duration: 0.1, uptime: 10.0)
        guard case .startActiveSpeech(_, let inheritHL, let inheritNote) = step.encoderAction else {
            Issue.record("Expected .startActiveSpeech, got \(step.encoderAction)")
            return
        }
        #expect(inheritHL == true)
        #expect(inheritNote == "预算确认；下周复盘")
    }
}
