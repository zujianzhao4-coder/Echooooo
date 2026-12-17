import Foundation
import Testing
@testable import EchoBeanCore

@Suite("PassportBLECodec Tests")
struct PassportBLECodecTests {
    @Test("GATT UUIDs and control commands match AI Passport v1.5.0 spec")
    func gattConstantsMatchContract() throws {
        #expect(PassportBLEConstants.advertisedName == "Echooooo-Passport")
        #expect(PassportBLEConstants.serviceUUIDString == "E0B00001-5E4C-4F54-9B7A-EC4000000001")
        #expect(PassportBLEConstants.audioStreamCharUUIDString == "E0B00002-5E4C-4F54-9B7A-EC4000000001")
        #expect(PassportBLEConstants.controlWriteCharUUIDString == "E0B00003-5E4C-4F54-9B7A-EC4000000001")
        #expect(PassportBLEConstants.telemetryNotifyCharUUIDString == "E0B00004-5E4C-4F54-9B7A-EC4000000001")

        #expect(String(data: PassportBLEConstants.ControlCommand.start.jsonData, encoding: .utf8) == "{\"cmd\":\"start\"}")
        #expect(String(data: PassportBLEConstants.ControlCommand.stop.jsonData, encoding: .utf8) == "{\"cmd\":\"stop\"}")
        #expect(String(data: PassportBLEConstants.ControlCommand.highlight.jsonData, encoding: .utf8) == "{\"cmd\":\"highlight\"}")
        #expect(String(data: PassportBLEConstants.ControlCommand.status.jsonData, encoding: .utf8) == "{\"cmd\":\"status\"}")
    }

    @Test("IMA-ADPCM encode/decode round-trip preserves 440Hz sine wave with low distortion")
    func imaADPCMSineRoundTrip() {
        let sampleRate = 16_000.0
        let frequency = 440.0
        let sampleCount = 640 // 40ms
        let inputSamples: [Int16] = (0..<sampleCount).map { idx in
            let angle = 2.0 * Double.pi * frequency * Double(idx) / sampleRate
            return Int16((sin(angle) * 14_000.0).rounded())
        }

        var encoder = IMAADPCMEncoder()
        let encoded = encoder.encode(inputSamples)
        #expect(encoded.count == sampleCount / 2)

        var decoder = IMAADPCMDecoder()
        let decoded = decoder.decode(encoded)
        #expect(decoded.count == sampleCount)

        // Compute SNR (IMA-ADPCM on a 440Hz sine at 16kHz typically achieves > 24 dB SNR).
        var signalPower = 0.0
        var noisePower = 0.0
        for i in 0..<sampleCount {
            let s = Double(inputSamples[i])
            let e = Double(inputSamples[i]) - Double(decoded[i])
            signalPower += s * s
            noisePower += e * e
        }
        let snrDB = 10.0 * log10(signalPower / max(noisePower, 1.0))
        #expect(snrDB > 20.0)
    }

    @Test("IMA-ADPCM nibble order is low nibble first then high nibble")
    func imaADPCMNibbleOrderLowThenHigh() {
        // Start with predictor=0, stepIndex=10 (step = 19).
        // Low nibble = 0x04 (+step + step>>3 = 19 + 2 = +21), stepIndex -> 10 + 2 = 12 (step = 23).
        // High nibble = 0x0C (-step - step>>3 = -(23 + 2) = -25 -> predictor = 21 - 25 = -4), stepIndex -> 12 + 2 = 14.
        let packedByte: UInt8 = 0x04 | (0x0C << 4)
        var decoder = IMAADPCMDecoder(predictor: 0, stepIndex: 10)
        let samples = decoder.decode(Data([packedByte]))

        #expect(samples.count == 2)
        #expect(samples[0] == 21)
        #expect(samples[1] == -4)
        #expect(decoder.stepIndex == 14)
    }

    @Test("Self-decoding audio frame packet (0x01) recovers after dropped packet")
    func selfDecodingAudioFrameRecoversAcrossDrops() throws {
        // Generate 3 consecutive frames; drop frame #1 and confirm frame #2 decodes accurately using its 4-byte state header.
        let frameSamples = 320
        var encoder = IMAADPCMEncoder()

        let makeSineFrame: (Int) -> [Int16] = { offset in
            (0..<frameSamples).map { i in
                let t = Double(offset + i) / 16_000.0
                return Int16((sin(2.0 * Double.pi * 600.0 * t) * 10_000.0).rounded())
            }
        }

        let frame0Block = encoder.encodeSelfDecodingBlock(makeSineFrame(0))
        _ = encoder.encodeSelfDecodingBlock(makeSineFrame(frameSamples)) // Dropped packet
        let frame2Input = makeSineFrame(frameSamples * 2)
        let frame2Block = encoder.encodeSelfDecodingBlock(frame2Input)

        let pkt0 = PassportBLEPacketParser.buildStreamPacket(
            type: .audioFrame,
            seq: 10,
            flags: [.imaADPCM16kMono],
            payload: frame0Block
        )
        let pkt2 = PassportBLEPacketParser.buildStreamPacket(
            type: .audioFrame,
            seq: 12,
            flags: [.imaADPCM16kMono, .highlightActive],
            payload: frame2Block
        )

        let parsed0 = try PassportBLEPacketParser.parseStreamPacket(pkt0)
        let parsed2 = try PassportBLEPacketParser.parseStreamPacket(pkt2)

        guard case .audioFrame(let f0) = parsed0 else {
            Issue.record("Expected audioFrame for pkt0")
            return
        }
        guard case .audioFrame(let f2) = parsed2 else {
            Issue.record("Expected audioFrame for pkt2")
            return
        }

        #expect(f0.seq == 10)
        #expect(!f0.isHighlightActive)
        #expect(f0.isIMAADPCM)
        #expect(f0.pcmSamples.count == frameSamples)

        #expect(f2.seq == 12)
        #expect(f2.isHighlightActive)
        #expect(f2.pcmSamples.count == frameSamples)

        // Verify frame2 decoded cleanly despite dropping frame1.
        let maxAbsDiff = zip(frame2Input, f2.pcmSamples).map { abs(Int($0) - Int($1)) }.max() ?? 99_999
        #expect(maxAbsDiff < 2_500)
    }

    @Test("Parse Session Start (0x02), Session End (0x03), and Highlight Mark (0x04) packets")
    func parseControlAndHighlightPackets() throws {
        let startJSON = Data("{\"session_id\":\"pass_100\",\"device_id\":\"fp-01\",\"sample_rate\":16000,\"codec\":\"adpcm\",\"bat\":91}".utf8)
        let startRaw = PassportBLEPacketParser.buildStreamPacket(
            type: .sessionStart,
            seq: 1,
            flags: [.imaADPCM16kMono],
            payload: startJSON
        )
        let parsedStart = try PassportBLEPacketParser.parseStreamPacket(startRaw)
        guard case .sessionStart(let startSeq, let startFlags, let startMeta) = parsedStart else {
            Issue.record("Expected sessionStart")
            return
        }
        #expect(startSeq == 1)
        #expect(startFlags.contains(.imaADPCM16kMono))
        #expect(startMeta.sessionId == "pass_100")
        #expect(startMeta.deviceId == "fp-01")
        #expect(startMeta.sampleRate == 16_000)
        #expect(startMeta.batteryPct == 91)

        let endJSON = Data("{\"session_id\":\"pass_100\",\"reason\":\"user_stop\"}".utf8)
        let endRaw = PassportBLEPacketParser.buildStreamPacket(
            type: .sessionEnd,
            seq: 42,
            flags: [],
            payload: endJSON
        )
        let parsedEnd = try PassportBLEPacketParser.parseStreamPacket(endRaw)
        guard case .sessionEnd(let endSeq, _, let endMeta) = parsedEnd else {
            Issue.record("Expected sessionEnd")
            return
        }
        #expect(endSeq == 42)
        #expect(endMeta.sessionId == "pass_100")
        #expect(endMeta.reason == "user_stop")

        let highlightRaw = PassportBLEPacketParser.buildStreamPacket(
            type: .highlightMark,
            seq: 43,
            flags: [.highlightActive],
            payload: Data("{\"note\":\"关键决定\"}".utf8)
        )
        let parsedHighlight = try PassportBLEPacketParser.parseStreamPacket(highlightRaw)
        guard case .highlightMark(let evt) = parsedHighlight else {
            Issue.record("Expected highlightMark")
            return
        }
        #expect(evt.seq == 43)
        #expect(evt.flags.contains(.highlightActive))
        #expect(evt.note == "关键决定")

        // Empty highlight payload also parses cleanly.
        let emptyHighlight = try PassportBLEPacketParser.parseStreamPacket(
            PassportBLEPacketParser.buildStreamPacket(type: .highlightMark, seq: 44, flags: [.highlightActive])
        )
        guard case .highlightMark(let emptyEvt) = emptyHighlight else {
            Issue.record("Expected empty highlightMark")
            return
        }
        #expect(emptyEvt.note.isEmpty)

        // Exact v1.5.0 firmware compact JSON payloads (sr/fw and hl/bytes/dur_ms)
        let fwStartRaw = PassportBLEPacketParser.buildStreamPacket(
            type: .sessionStart,
            seq: 2,
            flags: [.imaADPCM16kMono],
            payload: Data("{\"sr\":16000,\"codec\":\"adpcm\",\"fw\":\"1.5.0\"}".utf8)
        )
        let fwStart = try PassportBLEPacketParser.parseStreamPacket(fwStartRaw)
        guard case .sessionStart(_, _, let fwStartMeta) = fwStart else {
            Issue.record("Expected firmware sessionStart")
            return
        }
        #expect(fwStartMeta.sampleRate == 16_000)
        #expect(fwStartMeta.codec == "adpcm")
        #expect(fwStartMeta.firmwareVersion == "1.5.0")

        let fwEndRaw = PassportBLEPacketParser.buildStreamPacket(
            type: .sessionEnd,
            seq: 99,
            flags: [.highlightActive],
            payload: Data("{\"hl\":1,\"bytes\":16000,\"dur_ms\":2000}".utf8)
        )
        let fwEnd = try PassportBLEPacketParser.parseStreamPacket(fwEndRaw)
        guard case .sessionEnd(_, _, let fwEndMeta) = fwEnd else {
            Issue.record("Expected firmware sessionEnd")
            return
        }
        #expect(fwEndMeta.isHighlight == true)
        #expect(fwEndMeta.bytesSent == 16_000)
        #expect(fwEndMeta.durationMs == 2000)
        #expect(fwEndMeta.isAborted == false)

        let abortedRaw = PassportBLEPacketParser.buildStreamPacket(
            type: .sessionEnd,
            seq: 100,
            flags: [.imaADPCM16kMono],
            payload: Data("{\"hl\":0,\"bytes\":0,\"dur_ms\":0,\"reason\":\"aborted\"}".utf8)
        )
        let abortedEnd = try PassportBLEPacketParser.parseStreamPacket(abortedRaw)
        guard case .sessionEnd(_, _, let abortedMeta) = abortedEnd else {
            Issue.record("Expected aborted sessionEnd")
            return
        }
        #expect(abortedMeta.isAborted == true)
    }

    @Test("Parse Telemetry JSON and clamp out-of-range battery")
    func parseTelemetryJSON() throws {
        let json = Data("{\"bat\":88,\"rec\":true,\"offline\":3,\"fw\":\"1.5.0\"}".utf8)
        let telemetry = try PassportBLEPacketParser.parseTelemetry(json)
        #expect(telemetry.batteryPercent == 88)
        #expect(telemetry.isRecording == true)
        #expect(telemetry.offlinePendingCount == 3)
        #expect(telemetry.firmwareVersion == "1.5.0")

        let clamped = try PassportBLEPacketParser.parseTelemetry(Data("{\"bat\":120,\"rec\":false,\"offline\":-2}".utf8))
        #expect(clamped.batteryPercent == 100)
        #expect(clamped.offlinePendingCount == 0)
    }

    @Test("Reject malformed or truncated packets gracefully")
    func rejectMalformedPackets() {
        #expect(throws: PassportBLEPacketError.packetTooShort(actualBytes: 2)) {
            try PassportBLEPacketParser.parseStreamPacket(Data([0x01, 0x00]))
        }
        #expect(throws: PassportBLEPacketError.unknownPacketType(0x99)) {
            try PassportBLEPacketParser.parseStreamPacket(Data([0x99, 0x00, 0x00, 0x00]))
        }
        #expect(throws: PassportBLEPacketError.truncatedADPCMHeader(actualBytes: 2)) {
            try PassportBLEPacketParser.parseStreamPacket(Data([0x01, 0x01, 0x00, 0x02, 0xAA, 0xBB]))
        }
    }

    @Test("RIFF WAV 16kHz 16-bit mono header matches exact byte specification")
    func wavBuilderProducesValidRIFFHeader() {
        let samples: [Int16] = [0, 1000, -1000, 32_767, -32_768]
        let wav = PassportWAVBuilder.makeWAVData(samples: samples)

        #expect(wav.count == 44 + samples.count * 2)
        #expect(String(data: wav[0..<4], encoding: .ascii) == "RIFF")
        #expect(String(data: wav[8..<12], encoding: .ascii) == "WAVE")
        #expect(String(data: wav[12..<16], encoding: .ascii) == "fmt ")
        #expect(String(data: wav[36..<40], encoding: .ascii) == "data")

        func readUInt16LE(_ offset: Int) -> UInt16 {
            UInt16(wav[offset]) | (UInt16(wav[offset + 1]) << 8)
        }
        func readUInt32LE(_ offset: Int) -> UInt32 {
            UInt32(wav[offset])
                | (UInt32(wav[offset + 1]) << 8)
                | (UInt32(wav[offset + 2]) << 16)
                | (UInt32(wav[offset + 3]) << 24)
        }

        let expectedPCMBytes = UInt32(samples.count * 2)
        #expect(readUInt32LE(4) == 36 + expectedPCMBytes)
        #expect(readUInt32LE(16) == 16)       // PCM fmt chunk size
        #expect(readUInt16LE(20) == 1)        // PCM format
        #expect(readUInt16LE(22) == 1)        // Mono
        #expect(readUInt32LE(24) == 16_000)   // 16kHz
        #expect(readUInt32LE(28) == 32_000)   // ByteRate = 16000 * 1 * 2
        #expect(readUInt16LE(32) == 2)        // BlockAlign = 2
        #expect(readUInt16LE(34) == 16)       // BitsPerSample = 16
        #expect(readUInt32LE(40) == expectedPCMBytes)

        // Check sample[1] == 1000 little-endian at offset 46..47
        let sample1 = Int16(bitPattern: readUInt16LE(46))
        #expect(sample1 == 1000)
    }

    @Test("Normalized RMS audio level is 0 for silence and high for loud tone")
    func rmsLevelBehavior() {
        let silence = [Int16](repeating: 0, count: 160)
        #expect(IMAADPCMDecoder.normalizedRMSLevel(samples: silence) == 0)

        let loud = [Int16](repeating: 12_000, count: 160)
        #expect(IMAADPCMDecoder.normalizedRMSLevel(samples: loud) > 0.8)
    }

    @Test("Parse offline slot sessionStart metadata and encode extended wireless BLE commands")
    func offlineMetadataAndWirelessCommands() throws {
        let offlineRaw = PassportBLEPacketParser.buildStreamPacket(
            type: .sessionStart,
            seq: 0,
            flags: [.imaADPCM16kMono, .highlightActive],
            payload: Data(
                "{\"sr\":16000,\"codec\":\"adpcm\",\"fw\":\"1.6.0\",\"session_id\":\"offline_s42\",\"seq\":42,\"crc32\":\"0a1b2c3d\"}".utf8
            )
        )
        let parsed = try PassportBLEPacketParser.parseStreamPacket(offlineRaw)
        guard case .sessionStart(_, _, let meta) = parsed else {
            Issue.record("Expected offline sessionStart")
            return
        }
        #expect(meta.sessionId == "offline_s42")
        #expect(meta.seq == 42)
        #expect(meta.crc32 == "0a1b2c3d")
        #expect(meta.isOfflineTransfer == true)
        #expect(meta.firmwareVersion == "1.6.0")

        #expect(String(data: PassportBLEConstants.ControlCommand.wifiMode.jsonData, encoding: .utf8) == "{\"cmd\":\"wifi_mode\"}")
        #expect(String(data: PassportBLEConstants.ControlCommand.drain.jsonData, encoding: .utf8) == "{\"cmd\":\"drain\"}")

        let cfgData = try #require(
            PassportBLEConstants.setConfigJSONData(
                ssid: "LabWiFi",
                password: "pass",
                host: "10.128.100.27",
                port: 8766,
                rebootWiFi: true
            )
        )
        let obj = try #require(JSONSerialization.jsonObject(with: cfgData) as? [String: Any])
        #expect(obj["cmd"] as? String == "set_config")
        #expect(obj["ssid"] as? String == "LabWiFi")
        #expect(obj["pass"] as? String == "pass")
        #expect(obj["host"] as? String == "10.128.100.27")
        #expect(obj["port"] as? Int == 8766)
        #expect(obj["reboot_wifi"] as? Bool == true)
    }
}
