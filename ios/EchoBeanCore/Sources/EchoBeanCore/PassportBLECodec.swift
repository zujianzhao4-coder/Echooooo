import Foundation

// MARK: - AI Passport v1.5.0 BLE Audio GATT Constants

/// Shared BLE 5.0 GATT contract matching FoloToy AI Passport v1.5.0 firmware byte-for-byte.
public enum PassportBLEConstants {
    public static let advertisedName = "Echooooo-Passport"
    public static let deviceType = "folotoy-ble"

    public static let serviceUUIDString = "E0B00001-5E4C-4F54-9B7A-EC4000000001"
    public static let audioStreamCharUUIDString = "E0B00002-5E4C-4F54-9B7A-EC4000000001"
    public static let controlWriteCharUUIDString = "E0B00003-5E4C-4F54-9B7A-EC4000000001"
    public static let telemetryNotifyCharUUIDString = "E0B00004-5E4C-4F54-9B7A-EC4000000001"

    public static let defaultSampleRate: Int = 16_000
    public static let defaultChannels: Int = 1
    public static let defaultBitsPerSample: Int = 16

    public enum PacketType: UInt8, Sendable, Equatable {
        case audioFrame = 0x01
        case sessionStart = 0x02
        case sessionEnd = 0x03
        case highlightMark = 0x04
    }

    public struct PacketFlags: OptionSet, Sendable, Equatable {
        public let rawValue: UInt8

        public init(rawValue: UInt8) {
            self.rawValue = rawValue
        }

        /// Bit 0: Highlight active during this frame/event.
        public static let highlightActive = PacketFlags(rawValue: 1 << 0)
        /// Bit 1: IMA-ADPCM 16kHz mono 4-bit encoding.
        public static let imaADPCM16kMono = PacketFlags(rawValue: 1 << 1)
    }

    public enum ControlCommand: String, Sendable, Equatable {
        case start
        case stop
        case highlight
        case status
        case wifiMode = "wifi_mode"
        case drain

        public var jsonData: Data {
            Data("{\"cmd\":\"\(rawValue)\"}".utf8)
        }
    }

    public static func setConfigJSONData(
        ssid: String? = nil,
        password: String? = nil,
        host: String? = nil,
        port: UInt16? = nil,
        token: String? = nil,
        deviceName: String? = nil,
        rebootWiFi: Bool = false
    ) -> Data? {
        var payload: [String: Any] = ["cmd": "set_config"]
        if let cleanSSID = ssid?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanSSID.isEmpty {
            payload["ssid"] = cleanSSID
            if let password {
                payload["pass"] = password
            }
        }
        if let cleanHost = host?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanHost.isEmpty {
            payload["host"] = cleanHost
        }
        if let port, port > 0 {
            payload["port"] = Int(port)
        }
        if let cleanToken = token?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanToken.isEmpty {
            payload["token"] = cleanToken
        }
        if let cleanName = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanName.isEmpty {
            payload["name"] = cleanName
        }
        if rebootWiFi {
            payload["reboot_wifi"] = true
        }
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }
}

// MARK: - IMA-ADPCM Codec (Matches firmware/folotoy-ai-passport/main/echobean_streamer.c)

/// Pure-Swift standard IMA-ADPCM 4-bit mono codec matching `echobean_streamer.c` bit-for-bit.
public struct IMAADPCMDecoder: Sendable, Equatable {
    public static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8
    ]

    public static let stepTable: [Int32] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
        724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
        3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]

    public private(set) var predictor: Int32
    public private(set) var stepIndex: Int

    public init(predictor: Int16 = 0, stepIndex: UInt8 = 0) {
        self.predictor = Int32(predictor)
        self.stepIndex = min(max(Int(stepIndex), 0), Self.stepTable.count - 1)
    }

    public mutating func reset(predictor: Int16 = 0, stepIndex: UInt8 = 0) {
        self.predictor = Int32(predictor)
        self.stepIndex = min(max(Int(stepIndex), 0), Self.stepTable.count - 1)
    }

    /// Decodes a single 4-bit IMA-ADPCM nibble into one 16-bit signed PCM sample.
    @inline(__always)
    public mutating func decodeNibble(_ nibble: UInt8) -> Int16 {
        let code = Int(nibble & 0x0F)
        let step = Self.stepTable[stepIndex]

        var delta = step >> 3
        if (code & 4) != 0 { delta += step }
        if (code & 2) != 0 { delta += step >> 1 }
        if (code & 1) != 0 { delta += step >> 2 }

        if (code & 8) != 0 {
            predictor -= delta
        } else {
            predictor += delta
        }

        if predictor > 32_767 {
            predictor = 32_767
        } else if predictor < -32_768 {
            predictor = -32_768
        }

        stepIndex += Self.indexTable[code]
        if stepIndex < 0 {
            stepIndex = 0
        } else if stepIndex >= Self.stepTable.count {
            stepIndex = Self.stepTable.count - 1
        }

        return Int16(predictor)
    }

    /// Decodes packed 4-bit IMA-ADPCM bytes (low nibble first, then high nibble) to Int16 PCM samples.
    public mutating func decode(_ adpcmBytes: Data) -> [Int16] {
        guard !adpcmBytes.isEmpty else { return [] }
        var output: [Int16] = []
        output.reserveCapacity(adpcmBytes.count * 2)
        for byte in adpcmBytes {
            output.append(decodeNibble(byte & 0x0F))
            output.append(decodeNibble((byte >> 4) & 0x0F))
        }
        return output
    }

    /// Decodes packed 4-bit IMA-ADPCM bytes directly into little-endian PCM16 Data.
    public mutating func decodeToLittleEndianPCMData(_ adpcmBytes: Data) -> Data {
        guard !adpcmBytes.isEmpty else { return Data() }
        var pcmData = Data(capacity: adpcmBytes.count * 4)
        for byte in adpcmBytes {
            var lo = decodeNibble(byte & 0x0F).littleEndian
            withUnsafeBytes(of: &lo) { pcmData.append(contentsOf: $0) }
            var hi = decodeNibble((byte >> 4) & 0x0F).littleEndian
            withUnsafeBytes(of: &hi) { pcmData.append(contentsOf: $0) }
        }
        return pcmData
    }

    /// Decodes a self-decoding ADPCM block beginning with the 4-byte state header:
    /// `[predictor_lo, predictor_hi, stepIndex, reserved]` followed by packed ADPCM nibbles.
    public static func decodeSelfDecodingBlock(_ block: Data) throws -> [Int16] {
        guard block.count >= 4 else {
            throw PassportBLEPacketError.truncatedADPCMHeader(actualBytes: block.count)
        }
        let base = block.startIndex
        let predLo = UInt16(block[base])
        let predHi = UInt16(block[base + 1]) << 8
        let predictor = Int16(bitPattern: predLo | predHi)
        let stepIndex = block[base + 2]
        // Byte 3 is reserved.
        var decoder = IMAADPCMDecoder(predictor: predictor, stepIndex: stepIndex)
        let adpcmSlice = block[(base + 4)...]
        return decoder.decode(Data(adpcmSlice))
    }

    /// Converts signed 16-bit PCM samples into little-endian bytes suitable for RIFF WAV data chunks.
    public static func pcmSamplesToLittleEndianData(_ samples: [Int16]) -> Data {
        guard !samples.isEmpty else { return Data() }
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Computes a normalized RMS audio level in `0.0...1.0` from PCM16 samples.
    public static func normalizedRMSLevel(samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSquares: Double = 0
        for sample in samples {
            let normalized = Double(sample) / 32_768.0
            sumSquares += normalized * normalized
        }
        let rms = sqrt(sumSquares / Double(samples.count))
        // Boost conversational speech (~0.02..0.25 RMS) into a responsive meter curve.
        let boosted = min(1.0, max(0.0, rms * 3.8))
        return Float(boosted)
    }
}

/// Companion IMA-ADPCM encoder matching `echobean_ima_adpcm_encode` in `echobean_streamer.c`.
/// Used for self-test verification and deterministic packet generation.
public struct IMAADPCMEncoder: Sendable, Equatable {
    public private(set) var predictor: Int32
    public private(set) var stepIndex: Int

    public init(predictor: Int16 = 0, stepIndex: UInt8 = 0) {
        self.predictor = Int32(predictor)
        self.stepIndex = min(max(Int(stepIndex), 0), IMAADPCMDecoder.stepTable.count - 1)
    }

    public mutating func encodeNibble(_ sample: Int16) -> UInt8 {
        let step = IMAADPCMDecoder.stepTable[stepIndex]
        var diff = Int32(sample) - predictor
        var nibble: UInt8 = 0
        if diff < 0 {
            nibble = 8
            diff = -diff
        }

        var tempStep = step
        if diff >= tempStep {
            nibble |= 4
            diff -= tempStep
        }
        tempStep >>= 1
        if diff >= tempStep {
            nibble |= 2
            diff -= tempStep
        }
        tempStep >>= 1
        if diff >= tempStep {
            nibble |= 1
        }

        var delta = step >> 3
        if (nibble & 4) != 0 { delta += step }
        if (nibble & 2) != 0 { delta += step >> 1 }
        if (nibble & 1) != 0 { delta += step >> 2 }

        if (nibble & 8) != 0 {
            predictor -= delta
        } else {
            predictor += delta
        }
        if predictor > 32_767 {
            predictor = 32_767
        } else if predictor < -32_768 {
            predictor = -32_768
        }

        stepIndex += IMAADPCMDecoder.indexTable[Int(nibble)]
        if stepIndex < 0 {
            stepIndex = 0
        } else if stepIndex >= IMAADPCMDecoder.stepTable.count {
            stepIndex = IMAADPCMDecoder.stepTable.count - 1
        }

        return nibble & 0x0F
    }

    /// Encodes an even number of PCM16 samples into packed IMA-ADPCM bytes (low nibble first, then high nibble).
    public mutating func encode(_ samples: [Int16]) -> Data {
        guard !samples.isEmpty else { return Data() }
        var output = Data(capacity: (samples.count + 1) / 2)
        var pending: UInt8?
        for sample in samples {
            let nibble = encodeNibble(sample)
            if let low = pending {
                output.append(low | (nibble << 4))
                pending = nil
            } else {
                pending = nibble
            }
        }
        if let trailing = pending {
            output.append(trailing)
        }
        return output
    }

    /// Builds a self-decoding ADPCM block (`[predictor_lo, predictor_hi, stepIndex, 0]` + ADPCM nibbles).
    public mutating func encodeSelfDecodingBlock(_ samples: [Int16]) -> Data {
        let initialPred = Int16(clamping: predictor)
        let initialIndex = UInt8(clamping: stepIndex)
        var block = Data(capacity: 4 + (samples.count + 1) / 2)
        var predLE = initialPred.littleEndian
        withUnsafeBytes(of: &predLE) { block.append(contentsOf: $0) }
        block.append(initialIndex)
        block.append(0x00)
        block.append(encode(samples))
        return block
    }
}

// MARK: - BLE Packet Parser

public enum PassportBLEPacketError: Error, Equatable, LocalizedError, Sendable {
    case packetTooShort(actualBytes: Int)
    case unknownPacketType(UInt8)
    case truncatedADPCMHeader(actualBytes: Int)
    case invalidJSONPayload

    public var errorDescription: String? {
        switch self {
        case .packetTooShort(let actualBytes):
            return "BLE 数据包过短（仅 \(actualBytes) 字节）"
        case .unknownPacketType(let raw):
            return String(format: "未知 BLE 数据包类型 0x%02X", raw)
        case .truncatedADPCMHeader(let actualBytes):
            return "ADPCM 帧头不完整（仅 \(actualBytes) 字节）"
        case .invalidJSONPayload:
            return "BLE 控制帧 JSON 解析失败"
        }
    }
}

public struct PassportAudioFrame: Equatable, Sendable {
    public let seq: UInt16
    public let flags: PassportBLEConstants.PacketFlags
    public let initialPredictor: Int16
    public let initialStepIndex: UInt8
    public let reserved: UInt8
    public let adpcmPayload: Data
    public let pcmSamples: [Int16]

    public var isHighlightActive: Bool {
        flags.contains(.highlightActive)
    }

    public var isIMAADPCM: Bool {
        flags.contains(.imaADPCM16kMono)
    }
}

public struct PassportSessionMetadata: Codable, Equatable, Sendable {
    public let sessionId: String?
    public let deviceId: String?
    public let deviceName: String?
    public let sampleRate: Int?
    public let channels: Int?
    public let codec: String?
    public let firmwareVersion: String?
    public let isHighlight: Bool?
    public let bytesSent: Int?
    public let durationMs: Int?
    public let reason: String?
    public let note: String?
    public let batteryPct: Int?
    public let seq: Int?
    public let crc32: String?

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case deviceId = "device_id"
        case deviceName = "device_name"
        case sampleRate = "sample_rate"
        case sr
        case channels
        case codec
        case firmwareVersion = "fw"
        case isHighlight = "hl"
        case bytesSent = "bytes"
        case durationMs = "dur_ms"
        case reason
        case note
        case batteryPct = "bat"
        case seq
        case crc32
    }

    public init(
        sessionId: String? = nil,
        deviceId: String? = nil,
        deviceName: String? = nil,
        sampleRate: Int? = nil,
        channels: Int? = nil,
        codec: String? = nil,
        firmwareVersion: String? = nil,
        isHighlight: Bool? = nil,
        bytesSent: Int? = nil,
        durationMs: Int? = nil,
        reason: String? = nil,
        note: String? = nil,
        batteryPct: Int? = nil,
        seq: Int? = nil,
        crc32: String? = nil
    ) {
        self.sessionId = sessionId
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.sampleRate = sampleRate
        self.channels = channels
        self.codec = codec
        self.firmwareVersion = firmwareVersion
        self.isHighlight = isHighlight
        self.bytesSent = bytesSent
        self.durationMs = durationMs
        self.reason = reason
        self.note = note
        self.batteryPct = batteryPct
        self.seq = seq
        self.crc32 = crc32
    }

    public var isAborted: Bool {
        reason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "aborted"
    }

    public var isOfflineTransfer: Bool {
        if let sessionId, sessionId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("offline") {
            return true
        }
        return seq != nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        self.deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        self.deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName)
        self.sampleRate = try c.decodeIfPresent(Int.self, forKey: .sampleRate)
            ?? (try c.decodeIfPresent(Int.self, forKey: .sr))
        self.channels = try c.decodeIfPresent(Int.self, forKey: .channels)
        self.codec = try c.decodeIfPresent(String.self, forKey: .codec)
        self.firmwareVersion = try c.decodeIfPresent(String.self, forKey: .firmwareVersion)
        if let hlBool = try? c.decodeIfPresent(Bool.self, forKey: .isHighlight) {
            self.isHighlight = hlBool
        } else if let hlInt = try? c.decodeIfPresent(Int.self, forKey: .isHighlight) {
            self.isHighlight = hlInt != 0
        } else {
            self.isHighlight = nil
        }
        self.bytesSent = try c.decodeIfPresent(Int.self, forKey: .bytesSent)
        self.durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        self.reason = try c.decodeIfPresent(String.self, forKey: .reason)
        self.note = try c.decodeIfPresent(String.self, forKey: .note)
        self.batteryPct = try c.decodeIfPresent(Int.self, forKey: .batteryPct)
        self.seq = try c.decodeIfPresent(Int.self, forKey: .seq)
        self.crc32 = try c.decodeIfPresent(String.self, forKey: .crc32)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(sessionId, forKey: .sessionId)
        try c.encodeIfPresent(deviceId, forKey: .deviceId)
        try c.encodeIfPresent(deviceName, forKey: .deviceName)
        try c.encodeIfPresent(sampleRate, forKey: .sampleRate)
        try c.encodeIfPresent(channels, forKey: .channels)
        try c.encodeIfPresent(codec, forKey: .codec)
        try c.encodeIfPresent(firmwareVersion, forKey: .firmwareVersion)
        try c.encodeIfPresent(isHighlight, forKey: .isHighlight)
        try c.encodeIfPresent(bytesSent, forKey: .bytesSent)
        try c.encodeIfPresent(durationMs, forKey: .durationMs)
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encodeIfPresent(note, forKey: .note)
        try c.encodeIfPresent(batteryPct, forKey: .batteryPct)
        try c.encodeIfPresent(seq, forKey: .seq)
        try c.encodeIfPresent(crc32, forKey: .crc32)
    }
}

public struct PassportHighlightEvent: Equatable, Sendable {
    public let seq: UInt16
    public let flags: PassportBLEConstants.PacketFlags
    public let note: String
}

public enum PassportBLEPacket: Equatable, Sendable {
    case audioFrame(PassportAudioFrame)
    case sessionStart(seq: UInt16, flags: PassportBLEConstants.PacketFlags, metadata: PassportSessionMetadata)
    case sessionEnd(seq: UInt16, flags: PassportBLEConstants.PacketFlags, metadata: PassportSessionMetadata)
    case highlightMark(PassportHighlightEvent)
}

/// Telemetry payload notified on `E0B00004-5E4C-4F54-9B7A-EC4000000001`.
/// Example: `{"bat":88,"rec":false,"offline":0,"fw":"1.5.0"}`
public struct PassportTelemetry: Codable, Equatable, Sendable {
    public let batteryPercent: Int?
    public let isRecording: Bool
    public let offlinePendingCount: Int
    public let firmwareVersion: String?

    enum CodingKeys: String, CodingKey {
        case batteryPercent = "bat"
        case isRecording = "rec"
        case offlinePendingCount = "offline"
        case firmwareVersion = "fw"
    }

    public init(
        batteryPercent: Int? = nil,
        isRecording: Bool = false,
        offlinePendingCount: Int = 0,
        firmwareVersion: String? = nil
    ) {
        self.batteryPercent = batteryPercent
        self.isRecording = isRecording
        self.offlinePendingCount = offlinePendingCount
        self.firmwareVersion = firmwareVersion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let rawBat = try container.decodeIfPresent(Int.self, forKey: .batteryPercent) {
            self.batteryPercent = min(max(rawBat, 0), 100)
        } else {
            self.batteryPercent = nil
        }
        self.isRecording = (try container.decodeIfPresent(Bool.self, forKey: .isRecording)) ?? false
        self.offlinePendingCount = max(0, (try container.decodeIfPresent(Int.self, forKey: .offlinePendingCount)) ?? 0)
        self.firmwareVersion = try container.decodeIfPresent(String.self, forKey: .firmwareVersion)
    }
}

/// Stateless parser for AI Passport v1.5.0 BLE Audio Stream (`E0B00002`) and Telemetry (`E0B00004`) notifications.
public enum PassportBLEPacketParser {
    public static func parseStreamPacket(_ data: Data) throws -> PassportBLEPacket {
        guard data.count >= 4 else {
            throw PassportBLEPacketError.packetTooShort(actualBytes: data.count)
        }

        let base = data.startIndex
        let rawType = data[base]
        guard let pktType = PassportBLEConstants.PacketType(rawValue: rawType) else {
            throw PassportBLEPacketError.unknownPacketType(rawType)
        }

        let seq = UInt16(data[base + 1]) | (UInt16(data[base + 2]) << 8)
        let flags = PassportBLEConstants.PacketFlags(rawValue: data[base + 3])
        let payload = data.count > 4 ? Data(data[(base + 4)...]) : Data()

        switch pktType {
        case .audioFrame:
            guard payload.count >= 4 else {
                throw PassportBLEPacketError.truncatedADPCMHeader(actualBytes: payload.count)
            }
            let pBase = payload.startIndex
            let predictor = Int16(bitPattern: UInt16(payload[pBase]) | (UInt16(payload[pBase + 1]) << 8))
            let stepIndex = payload[pBase + 2]
            let reserved = payload[pBase + 3]
            let adpcmPayload = payload.count > 4 ? Data(payload[(pBase + 4)...]) : Data()

            var decoder = IMAADPCMDecoder(predictor: predictor, stepIndex: stepIndex)
            let samples = decoder.decode(adpcmPayload)
            return .audioFrame(PassportAudioFrame(
                seq: seq,
                flags: flags,
                initialPredictor: predictor,
                initialStepIndex: stepIndex,
                reserved: reserved,
                adpcmPayload: adpcmPayload,
                pcmSamples: samples
            ))

        case .sessionStart:
            let meta = try decodeSessionMetadata(from: payload)
            return .sessionStart(seq: seq, flags: flags, metadata: meta)

        case .sessionEnd:
            let meta = try decodeSessionMetadata(from: payload)
            return .sessionEnd(seq: seq, flags: flags, metadata: meta)

        case .highlightMark:
            let note = decodeHighlightNote(from: payload)
            return .highlightMark(PassportHighlightEvent(seq: seq, flags: flags, note: note))
        }
    }

    public static func parseTelemetry(_ data: Data) throws -> PassportTelemetry {
        guard !data.isEmpty else {
            throw PassportBLEPacketError.invalidJSONPayload
        }
        do {
            return try JSONDecoder().decode(PassportTelemetry.self, from: data)
        } catch {
            throw PassportBLEPacketError.invalidJSONPayload
        }
    }

    /// Helper to assemble a framed stream packet (useful for unit tests and simulators).
    public static func buildStreamPacket(
        type: PassportBLEConstants.PacketType,
        seq: UInt16,
        flags: PassportBLEConstants.PacketFlags,
        payload: Data = Data()
    ) -> Data {
        var packet = Data(capacity: 4 + payload.count)
        packet.append(type.rawValue)
        packet.append(UInt8(seq & 0xFF))
        packet.append(UInt8((seq >> 8) & 0xFF))
        packet.append(flags.rawValue)
        packet.append(payload)
        return packet
    }

    private static func decodeSessionMetadata(from payload: Data) throws -> PassportSessionMetadata {
        let trimmed = trimNullsAndWhitespace(payload)
        if trimmed.isEmpty {
            return PassportSessionMetadata()
        }
        do {
            return try JSONDecoder().decode(PassportSessionMetadata.self, from: trimmed)
        } catch {
            throw PassportBLEPacketError.invalidJSONPayload
        }
    }

    private static func decodeHighlightNote(from payload: Data) -> String {
        let trimmed = trimNullsAndWhitespace(payload)
        guard !trimmed.isEmpty else { return "" }
        if let meta = try? JSONDecoder().decode(PassportSessionMetadata.self, from: trimmed),
           let note = meta.note?.trimmingCharacters(in: .whitespacesAndNewlines),
           !note.isEmpty {
            return note
        }
        if let rawText = String(data: trimmed, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawText.isEmpty,
           !rawText.hasPrefix("{") {
            return rawText
        }
        return ""
    }

    private static func trimNullsAndWhitespace(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        var slice = data
        while let last = slice.last, last == 0x00 {
            slice.removeLast()
        }
        guard let str = String(data: slice, encoding: .utf8) else {
            return slice
        }
        return Data(str.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    }
}

// MARK: - RIFF WAV Header & File Builder (16kHz 16-bit Mono PCM)

public enum PassportWAVBuilder {
    public static let headerByteCount = 44

    /// Builds a standard 44-byte RIFF/WAVE PCM header for linear PCM audio.
    public static func makeWAVHeader(
        pcmByteCount: Int,
        sampleRate: Int = PassportBLEConstants.defaultSampleRate,
        channels: Int = PassportBLEConstants.defaultChannels,
        bitsPerSample: Int = PassportBLEConstants.defaultBitsPerSample
    ) -> Data {
        let safePCMBytes = max(0, pcmByteCount)
        let safeSampleRate = max(1, sampleRate)
        let safeChannels = max(1, channels)
        let safeBitsPerSample = max(8, bitsPerSample)

        let blockAlign = UInt16(safeChannels * (safeBitsPerSample / 8))
        let byteRate = UInt32(safeSampleRate) * UInt32(blockAlign)
        let dataChunkSize = UInt32(clamping: safePCMBytes)
        let riffChunkSize = UInt32(36) &+ dataChunkSize

        var header = Data(capacity: headerByteCount)
        header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(riffChunkSize, to: &header)
        header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16), to: &header)                   // PCM fmt chunk size
        appendLE(UInt16(1), to: &header)                    // AudioFormat = 1 (PCM)
        appendLE(UInt16(safeChannels), to: &header)         // NumChannels
        appendLE(UInt32(safeSampleRate), to: &header)       // SampleRate
        appendLE(byteRate, to: &header)                     // ByteRate
        appendLE(blockAlign, to: &header)                   // BlockAlign
        appendLE(UInt16(safeBitsPerSample), to: &header)    // BitsPerSample
        header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(dataChunkSize, to: &header)
        return header
    }

    /// Wraps little-endian PCM16 bytes in a playable RIFF WAV container.
    public static func makeWAVData(
        pcmLittleEndianData: Data,
        sampleRate: Int = PassportBLEConstants.defaultSampleRate,
        channels: Int = PassportBLEConstants.defaultChannels,
        bitsPerSample: Int = PassportBLEConstants.defaultBitsPerSample
    ) -> Data {
        var wav = makeWAVHeader(
            pcmByteCount: pcmLittleEndianData.count,
            sampleRate: sampleRate,
            channels: channels,
            bitsPerSample: bitsPerSample
        )
        wav.append(pcmLittleEndianData)
        return wav
    }

    /// Wraps signed 16-bit PCM samples in a playable RIFF WAV container.
    public static func makeWAVData(
        samples: [Int16],
        sampleRate: Int = PassportBLEConstants.defaultSampleRate,
        channels: Int = PassportBLEConstants.defaultChannels
    ) -> Data {
        let pcmData = IMAADPCMDecoder.pcmSamplesToLittleEndianData(samples)
        return makeWAVData(
            pcmLittleEndianData: pcmData,
            sampleRate: sampleRate,
            channels: channels,
            bitsPerSample: 16
        )
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
