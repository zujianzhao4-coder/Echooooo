import Foundation
import Testing
@testable import EchoBeanCore

@Suite("VADDetector Tests")
struct VADDetectorTests {
    private func makeSineBuffer(
        frequency: Double,
        amplitude: Float,
        duration: TimeInterval,
        sampleRate: Double = 16_000
    ) -> [Float] {
        let count = Int(duration * sampleRate)
        return (0..<count).map { i in
            let t = Double(i) / sampleRate
            return amplitude * Float(sin(2.0 * .pi * frequency * t))
        }
    }

    private func makeSilenceBuffer(duration: TimeInterval, sampleRate: Double = 16_000) -> [Float] {
        Array(repeating: 0, count: Int(duration * sampleRate))
    }

    @Test("Silence increments saved silence without triggering speech")
    func silenceIncrementsSavedSilenceWithoutTriggeringSpeech() {
        let vad = VADDetector(config: VADConfig(sampleRate: 16_000, rmsThresholdDBFS: -40, hangoverDuration: 2.5))
        let silence = makeSilenceBuffer(duration: 1.0)

        for _ in 0..<5 {
            let res = vad.process(samples: silence, duration: 1.0)
            #expect(!res.isSpeechFrame)
            #expect(!res.isRecordingActive)
            #expect(res.event == .none)
        }

        #expect(abs(vad.totalSavedSilenceSeconds - 5.0) < 0.001)
        #expect(abs(vad.totalRecordedSeconds - 0.0) < 0.001)
    }

    @Test("Speech starts and ends after hangover timeout")
    func speechStartsAndEndsAfterHangoverTimeout() {
        let vad = VADDetector(config: VADConfig(
            sampleRate: 16_000,
            rmsThresholdDBFS: -40,
            minZCR: 0.01,
            maxZCR: 0.50,
            hangoverDuration: 2.5,
            maxChunkDuration: 300,
            minChunkDuration: 0.25
        ))

        let silence1s = makeSilenceBuffer(duration: 1.0)
        let speech1s = makeSineBuffer(frequency: 300, amplitude: 0.2, duration: 1.0)

        for _ in 0..<4 {
            vad.process(samples: silence1s, duration: 1.0)
        }

        let startRes = vad.process(samples: speech1s, duration: 1.0)
        #expect(startRes.isSpeechFrame)
        #expect(startRes.isRecordingActive)
        #expect(startRes.event == .speechStarted)

        vad.process(samples: speech1s, duration: 1.0)
        vad.process(samples: speech1s, duration: 1.0)

        let pause1 = vad.process(samples: silence1s, duration: 1.0)
        #expect(pause1.isRecordingActive)
        #expect(pause1.event == .none)

        let pause2 = vad.process(samples: silence1s, duration: 1.0)
        #expect(pause2.isRecordingActive)
        #expect(pause2.event == .none)

        let pause3 = vad.process(samples: silence1s, duration: 1.0)
        #expect(!pause3.isRecordingActive)
        guard case .speechEnded(let chunk) = pause3.event else {
            Issue.record("Expected .speechEnded event, got \(pause3.event)")
            return
        }
        #expect(chunk.reason == .hangoverTimeout)
        #expect(abs(chunk.pureSpeechSec - 3.0) < 0.001)
        #expect(abs(chunk.durationSec - 6.0) < 0.001)
        #expect(abs(chunk.savedSilenceSec - 4.0) < 0.001)
        #expect(chunk.meetsMinimumDuration)
    }

    @Test("Five-minute max chunk duration splits seamlessly")
    func fiveMinuteMaxChunkDurationSplitsSeamlessly() {
        let vad = VADDetector(config: VADConfig(
            sampleRate: 16_000,
            rmsThresholdDBFS: -40,
            hangoverDuration: 2.5,
            maxChunkDuration: 300.0
        ))

        let speech1s = makeSineBuffer(frequency: 350, amplitude: 0.25, duration: 1.0)
        var splits: [VADCompletedChunk] = []

        for _ in 0..<305 {
            let res = vad.process(samples: speech1s, duration: 1.0)
            if case .chunkSplit(let chunk) = res.event {
                splits.append(chunk)
            }
        }

        #expect(splits.count == 1)
        #expect(splits[0].reason == .maxDurationReached)
        #expect(abs(splits[0].durationSec - 300.0) < 0.001)
        #expect(vad.isSpeechActive)

        let flushed = vad.flush()
        #expect(flushed != nil)
        #expect(flushed?.reason == .manualFlush)
        #expect(abs((flushed?.durationSec ?? 0) - 5.0) < 0.001)
        #expect(!vad.isSpeechActive)
    }

    @Test("ZCR rejects DC offset and ultrahigh-frequency hiss")
    func zcrRejectsDCAndUltrahighFrequencyHiss() {
        let vad = VADDetector(config: VADConfig(
            sampleRate: 16_000,
            rmsThresholdDBFS: -40,
            minZCR: 0.01,
            maxZCR: 0.50
        ))

        let dcBuffer = Array(repeating: Float(0.5), count: 16_000)
        let dcResult = vad.process(samples: dcBuffer, duration: 1.0)
        #expect(dcResult.rmsDBFS > -20)
        #expect(abs(dcResult.zeroCrossingRate - 0) < 0.0001)
        #expect(!dcResult.isSpeechFrame)

        let nyquist = (0..<16_000).map { $0.isMultiple(of: 2) ? Float(0.5) : Float(-0.5) }
        let hissResult = vad.process(samples: nyquist, duration: 1.0)
        #expect(abs(hissResult.zeroCrossingRate - 1.0) < 0.0001)
        #expect(!hissResult.isSpeechFrame)
    }

    @Test("Stage 9 defaults tune noise floor to -48 dBFS, 0.4s minimum speech, and 2 voiced frames")
    func stage9DefaultsSupportHandheldSpeechAndRejectNoise() {
        let vad = VADDetector()
        #expect(vad.config.rmsThresholdDBFS == -48.0)
        #expect(vad.config.minChunkDuration == 0.4)
        #expect(vad.config.minVoicedFrames == 2)
        #expect(vad.config.minZCR == 0.015)

        // -52 dBFS quiet hum (below -48 dBFS threshold) must not trigger speech.
        let lowHum = makeSineBuffer(frequency: 250, amplitude: 0.0035, duration: 0.5)
        let humRes = vad.process(samples: lowHum, duration: 0.5)
        #expect(humRes.rmsDBFS < -48.0)
        #expect(!humRes.isSpeechFrame)

        // -44 dBFS handheld speech (above -48 dBFS threshold) should trigger speech.
        let softSpeech = makeSineBuffer(frequency: 300, amplitude: 0.009, duration: 0.25)
        let softRes1 = vad.process(samples: softSpeech, duration: 0.25)
        #expect(softRes1.rmsDBFS > -48.0)
        #expect(softRes1.isSpeechFrame)
        #expect(softRes1.event == .speechStarted)
        let softRes2 = vad.process(samples: softSpeech, duration: 0.25)
        #expect(softRes2.isSpeechFrame)
        let softFlushed = vad.flush()
        #expect(softFlushed != nil)
        #expect(softFlushed?.meetsMinimumDuration == true)

        // 60 Hz electrical hum above threshold must be rejected by minZCR (0.015).
        vad.reset()
        let acHum = makeSineBuffer(frequency: 60, amplitude: 0.15, duration: 0.5)
        let acRes = vad.process(samples: acHum, duration: 0.5)
        #expect(!acRes.isSpeechFrame)

        // Brief 0.25s click/speech burst (< 0.4s minChunkDuration & < 2 frames) should fail meetsMinimumDuration.
        let shortBurst = makeSineBuffer(frequency: 300, amplitude: 0.2, duration: 0.25)
        let start = vad.process(samples: shortBurst, duration: 0.25)
        #expect(start.event == .speechStarted)
        let flushed = vad.flush()
        #expect(flushed != nil)
        #expect(flushed?.meetsMinimumDuration == false)
    }

    @Test("PreRollRingBuffer retains recent 0.4s frames in order and drains cleanly")
    func preRollRingBufferRetainsRecentFrames() {
        let ring = PreRollRingBuffer(maxDuration: 0.40, maxBuffers: 5)
        for idx in 1...8 {
            let samples = Array(repeating: Float(idx), count: 1_600)
            ring.append(samples: samples, duration: 0.10)
        }

        #expect(ring.count == 4)
        #expect(abs(ring.bufferedDuration - 0.40) < 0.001)

        let drained = ring.drain()
        #expect(drained.count == 4)
        #expect(drained.map { Int($0.samples[0]) } == [5, 6, 7, 8])
        #expect(ring.count == 0)
        #expect(ring.bufferedDuration == 0)
    }

    @Test("minVoicedFrames blocks brief transient chunks even if single frame exceeds threshold")
    func minVoicedFramesRequiresRealVoicedFrames() {
        let vad = VADDetector(config: VADConfig(
            sampleRate: 16_000,
            rmsThresholdDBFS: -38.0,
            hangoverDuration: 0.2,
            minChunkDuration: 0.6,
            minVoicedFrames: 5
        ))

        // Only 3 voiced frames of 0.25s = 0.75s (>= 0.6s), but < 5 frames.
        let frame = makeSineBuffer(frequency: 300, amplitude: 0.2, duration: 0.25)
        vad.process(samples: frame, duration: 0.25)
        vad.process(samples: frame, duration: 0.25)
        vad.process(samples: frame, duration: 0.25)
        let endRes = vad.process(samples: makeSilenceBuffer(duration: 0.25), duration: 0.25)
        guard case .speechEnded(let chunk) = endRes.event else {
            Issue.record("Expected .speechEnded event")
            return
        }
        #expect(!chunk.meetsMinimumDuration)
    }

    @Test("Chunk split during hangover resets silenceSinceLastSpeech so next frame does not emit empty speechEnded")
    func chunkSplitDuringHangoverResetsSilenceCounter() {
        let vad = VADDetector(config: VADConfig(
            sampleRate: 16_000,
            rmsThresholdDBFS: -40.0,
            hangoverDuration: 2.5,
            maxChunkDuration: 5.0,
            minChunkDuration: 0.4,
            minVoicedFrames: 2
        ))

        let speech1s = makeSineBuffer(frequency: 300, amplitude: 0.25, duration: 1.0)
        let silence1s = makeSilenceBuffer(duration: 1.0)

        // 3s speech + 2s silence hits maxChunkDuration=5.0 during hangover (silenceSinceLastSpeech=2.0).
        vad.process(samples: speech1s, duration: 1.0)
        vad.process(samples: speech1s, duration: 1.0)
        vad.process(samples: speech1s, duration: 1.0)
        vad.process(samples: silence1s, duration: 1.0)
        let splitRes = vad.process(samples: silence1s, duration: 1.0)
        guard case .chunkSplit(let splitChunk) = splitRes.event else {
            Issue.record("Expected .chunkSplit at 5.0s, got \(splitRes.event)")
            return
        }
        #expect(splitChunk.reason == .maxDurationReached)
        #expect(vad.isSpeechActive)

        // Next 1s of silence should NOT immediately emit .speechEnded (hangover is 2.5s, counter was reset to 0).
        let afterSplit1 = vad.process(samples: silence1s, duration: 1.0)
        #expect(afterSplit1.event == .none)
        #expect(afterSplit1.isRecordingActive)
    }
}
