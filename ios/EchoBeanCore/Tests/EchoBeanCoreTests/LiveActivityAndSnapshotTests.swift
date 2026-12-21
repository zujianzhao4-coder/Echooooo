import Foundation
import Testing
@testable import EchoBeanCore

@Suite("LiveActivity, Widget Snapshot & Dispatcher Tests")
struct LiveActivityAndSnapshotTests {
    @Test("WidgetQuickSnapshot Codable round-trip, speech duration formatting, and same-day check")
    func widgetQuickSnapshotFormattingAndCodable() throws {
        let referenceDate = Date(timeIntervalSince1970: 1_765_000_000)
        let todayKey = SyncQueueStore.dateKey(for: referenceDate)
        let yesterdayDate = referenceDate.addingTimeInterval(-86_400)

        let snap = WidgetQuickSnapshot(
            dateKey: todayKey,
            todaySpeechSec: 185,
            todayChunksCount: 4,
            todayClipsCount: 2,
            todayHighlightsCount: 3,
            pendingSyncCount: 1,
            isRecording: true,
            lastSummaryTitle: "产品评审纪要",
            updatedAt: referenceDate
        )

        #expect(snap.formattedSpeechMinutes == "3m")
        #expect(snap.isSameDay(as: referenceDate))
        #expect(!snap.isSameDay(as: yesterdayDate))

        let shortSnap = WidgetQuickSnapshot(dateKey: todayKey, todaySpeechSec: 24)
        #expect(shortSnap.formattedSpeechMinutes == "24s")

        let zeroSnap = WidgetQuickSnapshot(dateKey: todayKey, todaySpeechSec: -5)
        #expect(zeroSnap.todaySpeechSec == 0)
        #expect(zeroSnap.formattedSpeechMinutes == "0m")

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snap)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WidgetQuickSnapshot.self, from: data)
        #expect(decoded.dateKey == snap.dateKey)
        #expect(decoded.todayChunksCount == 4)
        #expect(decoded.todayClipsCount == 2)
        #expect(decoded.todayHighlightsCount == 3)
        #expect(decoded.pendingSyncCount == 1)
        #expect(decoded.isRecording == true)
        #expect(decoded.lastSummaryTitle == "产品评审纪要")
    }

    #if os(iOS) && canImport(ActivityKit)
    @Test("EchoRecordingActivityAttributes.ContentState decodes legacy JSON missing sourceKind")
    func liveActivityContentStateBackwardCompatibility() throws {
        let anchor = Date(timeIntervalSince1970: 1_765_000_000)
        let legacyJSON = """
        {
          "phase": "recording",
          "timerAnchorDate": \(anchor.timeIntervalSinceReferenceDate),
          "frozenElapsedSeconds": 42,
          "highlightCount": 2,
          "levelBars": [0.2, 0.5, 0.8, 0.9, 0.7, 0.4, 0.2],
          "isSpeechActive": true,
          "engineBadge": "Mac 联动 · 本地 SenseVoice",
          "sourceLabel": "iPhone 录音",
          "detailLine": "正在拾音",
          "isMacConnected": true
        }
        """
        let data = try #require(legacyJSON.data(using: .utf8))
        let decoded = try JSONDecoder().decode(EchoRecordingActivityAttributes.ContentState.self, from: data)
        #expect(decoded.phase == .recording)
        #expect(decoded.frozenElapsedSeconds == 42)
        #expect(decoded.highlightCount == 2)
        #expect(decoded.sourceKind == "iphone")
        #expect(!decoded.isRemotePassport)
        #expect(!decoded.isTransient)

        let transient = EchoRecordingActivityAttributes.ContentState(
            phase: .completed,
            sourceKind: "transient"
        )
        let encodedTransient = try JSONEncoder().encode(transient)
        let decodedTransient = try JSONDecoder().decode(
            EchoRecordingActivityAttributes.ContentState.self,
            from: encodedTransient
        )
        #expect(decodedTransient.isTransient)
        #expect(!decodedTransient.isRemotePassport)
    }
    #endif

    @Test("EchoAppActionDispatcher preserves multiple queued cold-launch routes in FIFO order")
    @MainActor
    func dispatcherQueuesMultipleColdLaunchRoutesFIFO() async {
        let dispatcher = EchoAppActionDispatcher(cooldownSeconds: 1.5)
        var received: [EchoActionRoute] = []

        #expect(dispatcher.dispatch(.record(RecordURLPayload(source: "widget")), at: 10.0))
        #expect(dispatcher.dispatch(.highlight(HighlightURLPayload(note: "要点1")), at: 10.1))
        #expect(dispatcher.dispatch(.today, at: 10.2))
        #expect(dispatcher.pendingCount == 3)

        dispatcher.attachHandler { route in
            received.append(route)
        }
        #expect(dispatcher.pendingCount == 0)
        #expect(received == [
            .record(RecordURLPayload(source: "widget")),
            .highlight(HighlightURLPayload(note: "要点1")),
            .today
        ])
    }

    @Test("EchoAppActionDispatcher caps pending FIFO queue at maxPendingRoutes")
    @MainActor
    func dispatcherCapsPendingQueue() {
        let dispatcher = EchoAppActionDispatcher(cooldownSeconds: 0.0)
        for idx in 0..<20 {
            _ = dispatcher.dispatch(.highlight(HighlightURLPayload(note: "n\(idx)")), at: Double(idx))
        }
        #expect(dispatcher.pendingCount == EchoAppActionDispatcher.maxPendingRoutes)

        var received: [EchoActionRoute] = []
        dispatcher.attachHandler { route in
            received.append(route)
        }
        #expect(received.count == EchoAppActionDispatcher.maxPendingRoutes)
        #expect(received.first == .highlight(HighlightURLPayload(note: "n4")))
        #expect(received.last == .highlight(HighlightURLPayload(note: "n19")))
    }

    @Test("EchoAppActionDispatcher debounces rapid Lock Screen double-taps and awaits async handler")
    @MainActor
    func dispatcherImmediateDebounceAndAsyncAwait() async {
        let dispatcher = EchoAppActionDispatcher(cooldownSeconds: 1.5)
        var completed: [EchoActionRoute] = []

        dispatcher.attachAsyncHandler { route in
            try? await Task.sleep(nanoseconds: 10_000_000)
            completed.append(route)
        }

        // Pause double-tap within 300ms is debounced.
        let firstPause = await dispatcher.dispatchImmediateAndAwait(.togglePause, at: 50.00)
        let dupPause = await dispatcher.dispatchImmediateAndAwait(.togglePause, at: 50.15)
        let secondPause = await dispatcher.dispatchImmediateAndAwait(.togglePause, at: 50.35)

        #expect(firstPause == true)
        #expect(dupPause == false)
        #expect(secondPause == true)

        // Highlight uses 250ms debounce.
        let h1 = await dispatcher.dispatchImmediateAndAwait(.highlight(HighlightURLPayload(note: "")), at: 60.00)
        let hDup = await dispatcher.dispatchImmediateAndAwait(.highlight(HighlightURLPayload(note: "")), at: 60.12)
        let h2 = await dispatcher.dispatchImmediateAndAwait(.highlight(HighlightURLPayload(note: "")), at: 60.28)

        #expect(h1 == true)
        #expect(hDup == false)
        #expect(h2 == true)

        #expect(completed == [
            .togglePause,
            .togglePause,
            .highlight(HighlightURLPayload(note: "")),
            .highlight(HighlightURLPayload(note: ""))
        ])
    }

    @Test("URLSchemeParser.parse(.clip) preserves Douyin/Xiaohongshu/Bilibili Share Sheet title and author into note")
    func parseClipPreservesShareSheetCaptionAndAuthor() throws {
        let douyinShare = "7.12 复制打开抖音，看看【产品老王的作品】本地录音AI知识库实战 https://v.douyin.com/iRNB2X9/ 复制此链接，打开Dou音搜索，直接观看视频！"
        var comps = URLComponents(string: "echobean://clip")!
        comps.queryItems = [URLQueryItem(name: "url", value: douyinShare)]

        let route = try URLSchemeParser.parse(comps.url!)
        guard case .clip(let payload) = route else {
            Issue.record("Expected .clip route")
            return
        }
        #expect(payload.url == "https://v.douyin.com/iRNB2X9/")
        #expect(payload.sourceApp == "douyin")
        #expect(payload.note == "产品老王：本地录音AI知识库实战")

        // Explicit note query parameter still overrides extracted share-sheet caption.
        comps.queryItems = [
            URLQueryItem(name: "url", value: douyinShare),
            URLQueryItem(name: "note", value: "我的自定义备注")
        ]
        let explicitRoute = try URLSchemeParser.parse(comps.url!)
        guard case .clip(let explicitPayload) = explicitRoute else {
            Issue.record("Expected .clip route with explicit note")
            return
        }
        #expect(explicitPayload.note == "我的自定义备注")

        // Bilibili mixed share text preserves UP主 and title.
        let biliShare = "【超详细教程】https://b23.tv/xyz999 UP主：科技小张，快来看看！"
        comps.queryItems = [URLQueryItem(name: "url", value: biliShare)]
        let biliRoute = try URLSchemeParser.parse(comps.url!)
        guard case .clip(let biliPayload) = biliRoute else {
            Issue.record("Expected .clip route for Bilibili")
            return
        }
        #expect(biliPayload.url == "https://b23.tv/xyz999")
        #expect(biliPayload.sourceApp == "bilibili")
        #expect(biliPayload.note == "科技小张：超详细教程")
    }
}
