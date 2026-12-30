import Foundation
import Testing
@testable import EchoBeanMac

@Suite("Pending Mac recordings")
struct PendingRecordingUploadTests {
    @Test("A failed quarantine move must not discard the only local audio")
    @MainActor
    func failedQuarantinePreservesOriginal() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let bytes = Data([0x01, 0x02, 0x03])
        let recording = root.appendingPathComponent("recording.m4a")
        try bytes.write(to: recording)
        let unavailable = root.appendingPathComponent("not-a-directory")
        try Data().write(to: unavailable)
        #expect(!MacAudioRecorder.quarantinePendingUploadFile(recording, in: unavailable))
        #expect(fm.contents(atPath: recording.path) == bytes)
    }

    @Test("Only a durable storage receipt removes a pending mic file", arguments: [
        "accepted", "deferred", "asr-failed-but-saved", "duplicate-with-veto", "missing-receipt",
        "legacy-saved", "legacy-veto", "lost-reply", "service-unavailable", "bad-json"
    ])
    func microphoneUpload(scenario: String) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let name = scenario == "deferred" ? "echobean_mic_1700000000_AB123456.wav" : "recording.wav"
        let recording = root.appendingPathComponent(name)
        let bytes = Data(repeating: 0x10, count: 512)
        try bytes.write(to: recording)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: recording.path)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingReceiptStub.self]
        let client = EchoBeanAPIClient(configuration: config)
        let shouldThrow = ["lost-reply", "service-unavailable", "bad-json"].contains(scenario)
        do {
            _ = try await client.ingestPendingMicRecording(recording, sync: true, token: scenario)
            #expect(!shouldThrow)
        } catch {
            #expect(shouldThrow, "Unexpected failure: \(error)")
        }
        if ["accepted", "deferred", "asr-failed-but-saved", "legacy-saved"].contains(scenario) {
            #expect(!fm.fileExists(atPath: recording.path))
        } else {
            #expect(fm.contents(atPath: recording.path) == bytes)
        }
    }

    @Test("Service failures never count as bad audio")
    func retryClassification() {
        for code in [401, 403, 404, 408, 429, 500, 503] {
            #expect(!APIError.httpError(statusCode: code, message: "").rejectsAudioFile)
        }
        for code in [400, 413, 415, 422] {
            #expect(APIError.httpError(statusCode: code, message: "").rejectsAudioFile)
        }
        #expect(!APIError.networkError(URLError(.timedOut)).rejectsAudioFile)
        #expect(!APIError.decodingError(URLError(.cannotParseResponse)).rejectsAudioFile)
    }

    @Test("A successful quarantine move preserves both recordings on a name collision")
    @MainActor
    func quarantineKeepsBothFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let quarantine = root.appendingPathComponent("quarantine", isDirectory: true)
        try fm.createDirectory(at: quarantine, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("recording.wav")
        try Data([1]).write(to: source)
        try Data([2]).write(to: quarantine.appendingPathComponent("recording.wav"))
        #expect(MacAudioRecorder.quarantinePendingUploadFile(source, in: quarantine))
        #expect(!fm.fileExists(atPath: source.path))
        #expect(MacAudioRecorder.quarantinedRecordingCount(in: quarantine) == 2)
        let files = try fm.contentsOfDirectory(at: quarantine, includingPropertiesForKeys: nil)
        let payloads = try files.map { try Data(contentsOf: $0) }
        #expect(payloads.count == 2 && payloads.contains(Data([1])) && payloads.contains(Data([2])))
    }
}

/// Intercepts the actual multipart requests. All files are synthetic; no live microphone, server or credentials.
private final class RecordingReceiptStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private static func multipartBody(_ request: URLRequest) -> String {
        if let body = request.httpBody { return String(decoding: body, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        return String(decoding: data, as: UTF8.self)
    }

    override func startLoading() {
        guard let url = request.url,
              let scenario = request.value(forHTTPHeaderField: "X-EchoBean-Token") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if scenario == "lost-reply" {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        var code = 200
        let body: String
        switch (url.path, scenario) {
        case ("/api/ingest/file", "deferred"):
            let field = Self.multipartBody(request).components(separatedBy: "name=\"recorded_at\"\r\n\r\n")
            guard field.count == 2, let value = field[1].components(separatedBy: "\r\n").first,
                  ISO8601DateFormatter().date(from: value)?.timeIntervalSince1970 == 1_700_000_000 else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
                return
            }
            body = #"{"ok":true,"safe_to_delete":true}"#
        case ("/api/ingest/file", "accepted"):
            body = #"{"ok":true,"safe_to_delete":true}"#
        case ("/api/ingest/file", "asr-failed-but-saved"):
            body = #"{"ok":false,"safe_to_delete":true,"status":"error"}"#
        case ("/api/ingest/file", "duplicate-with-veto"):
            body = #"{"ok":true,"duplicate":true,"safe_to_delete":false,"audio_saved":true}"#
        case ("/api/ingest/file", "missing-receipt"):
            body = #"{"ok":true,"duplicate":true}"#
        case ("/api/ingest/file", "legacy-saved"), ("/api/ingest/file", "legacy-veto"):
            code = 404; body = "{}"
        case ("/api/ingest/audio", "legacy-saved"):
            let expected = "name=\"chunk_id\"\r\n\r\nhw_mac_mic_mac-mic_mac_mic_recording_1700000000_512\r\n"
            guard Self.multipartBody(request).contains(expected) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
                return
            }
            body = #"{"ok":true,"audio_saved":true}"#
        case ("/api/ingest/audio", "legacy-veto"):
            body = #"{"ok":true,"duplicate":true,"audio_saved":false}"#
        case ("/api/ingest/file", "service-unavailable"):
            code = 503; body = "{}"
        case ("/api/ingest/file", "bad-json"):
            body = "not JSON"
        default:
            code = 500; body = "{}"
        }
        guard let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
