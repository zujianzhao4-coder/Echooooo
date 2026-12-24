import EchoBeanCore
import Foundation
import Testing
import WebKit
@testable import EchoBeanMac

@Suite("Web page extraction logic")
struct WebExtractorLogicTests {
    // MARK: Router data judgement

    private func router(_ json: String) -> JSONValue {
        JSONValue(jsonString: json)!
    }

    @Test("Router data with a non-empty item_list counts as extracted")
    func routerWithItemsIsReady() {
        let data = router(#"{"loaderData":{"video_(id)/page":{"videoInfoRes":{"item_list":[{"aweme_id":"7001"}],"filter_list":[]}}}}"#)
        let analysis = DouyinRouterAnalysis.analyze(data)
        #expect(analysis.hasItems)
        #expect(analysis.isReady)
        #expect(!analysis.itemNotExist)
    }

    @Test("SYSTEM_ITEM_NOT_EXIST in filter_list is a ready, not-found verdict")
    func routerWithMissingItem() {
        let data = router(#"{"loaderData":{"video_(id)/page":{"videoInfoRes":{"item_list":[],"filter_list":[{"aweme_id":"7001","filter_reason":"SYSTEM_ITEM_NOT_EXIST"}]}}}}"#)
        let analysis = DouyinRouterAnalysis.analyze(data)
        #expect(!analysis.hasItems)
        #expect(analysis.hasFilteredItems)
        #expect(analysis.isReady)
        #expect(analysis.itemNotExist)
    }

    @Test("Empty loaderData is not ready yet")
    func routerStillLoading() {
        let data = router(#"{"loaderData":{"video_(id)/page":null,"video_layout":{"x":1}},"errors":null}"#)
        #expect(!DouyinRouterAnalysis.analyze(data).isReady)

        let emptyLists = router(#"{"loaderData":{"p":{"videoInfoRes":{"item_list":[],"filter_list":[]}}}}"#)
        #expect(!DouyinRouterAnalysis.analyze(emptyLists).isReady)
    }

    @Test("Snapshot assessment returns the full router object once ready")
    func assessDouyinSnapshot() {
        var snapshot = WebPageSnapshot()
        snapshot.readyState = "complete"
        #expect(WebExtractionLogic.assess(kind: .douyin, snapshot: snapshot) == .waiting)

        snapshot.routerJSON = #"{"loaderData":{"p":{"videoInfoRes":{"item_list":[{"aweme_id":"7001"}]}}}}"#
        if case .douyinReady(let value) = WebExtractionLogic.assess(kind: .douyin, snapshot: snapshot) {
            #expect(value["loaderData"] != nil)
        } else {
            Issue.record("expected douyinReady")
        }
    }

    @Test("Xiaohongshu and generic pages become ready only with real content")
    func assessOtherPages() {
        var snapshot = WebPageSnapshot()
        snapshot.readyState = "loading"
        #expect(WebExtractionLogic.assess(kind: .xiaohongshu, snapshot: snapshot) == .waiting)
        snapshot.noteReady = true
        #expect(WebExtractionLogic.assess(kind: .xiaohongshu, snapshot: snapshot) == .pageReady)

        var generic = WebPageSnapshot()
        generic.readyState = "complete"
        generic.text = "短"
        #expect(WebExtractionLogic.assess(kind: .generic, snapshot: generic) == .waiting)
        generic.mediaUrls = ["https://example.com/v.mp4"]
        #expect(WebExtractionLogic.assess(kind: .generic, snapshot: generic) == .pageReady)
    }

    @Test("Platform resolves from hint first and host second")
    func pageKindResolution() {
        #expect(WebPageKind.resolve(platform: "douyin", url: "https://example.com") == .douyin)
        #expect(WebPageKind.resolve(platform: "web", url: "https://www.iesdouyin.com/share/video/1/") == .douyin)
        #expect(WebPageKind.resolve(platform: "", url: "https://www.xiaohongshu.com/explore/1") == .xiaohongshu)
        #expect(WebPageKind.resolve(platform: "web", url: "https://example.com") == .generic)
    }

    // MARK: Human verification

    @Test("Verification walls are recognised from address or text, never when data is present")
    func humanVerificationDetection() {
        #expect(HumanVerificationDetector.isChallengeVisible(href: "https://verify.example.com/captcha?x=1", text: "", hasTargetData: false))
        #expect(HumanVerificationDetector.isChallengeVisible(href: "https://www.xiaohongshu.com/explore", text: "请拖动滑块完成安全验证", hasTargetData: false))
        #expect(HumanVerificationDetector.isChallengeVisible(href: "https://www.xiaohongshu.com/explore", text: "扫码登录 查看更多", hasTargetData: false))
        #expect(HumanVerificationDetector.isChallengeVisible(href: "https://x.com/a", text: "请登录后继续", hasTargetData: false))
        #expect(!HumanVerificationDetector.isChallengeVisible(href: "https://x.com/a", text: "请登录后继续", hasTargetData: true))
        #expect(!HumanVerificationDetector.isChallengeVisible(href: "https://www.iesdouyin.com/share/video/1/", text: "一条普通视频", hasTargetData: false))
    }

    @Test("A challenge must stay on a loaded page before the user is asked")
    func humanVerificationNeedsStability() {
        var tracker = HumanVerificationTracker(stableSeconds: 3)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let steps: [(visible: Bool, loaded: Bool, at: Double, expected: Bool)] = [
            (true, true, 0, false),
            (true, true, 1.5, false),
            // A page still loading resets the clock.
            (true, false, 2, false),
            (true, true, 2.5, false),
            (true, true, 4, false),
            (true, true, 5.6, true),
            // The wall disappearing resets it.
            (false, true, 6, false),
            (true, true, 6.2, false)
        ]
        for step in steps {
            let result = tracker.observe(challengeVisible: step.visible, pageLoaded: step.loaded, now: t0.addingTimeInterval(step.at))
            #expect(result == step.expected, "at \(step.at)s")
        }
    }

    // MARK: Session store

    @Test("Session identifier is a valid UUID and invalid ones fall back without crashing")
    @MainActor
    func sessionStoreIdentifier() {
        #expect(UUID(uuidString: WebExtractor.sessionStoreIdentifier) != nil)
        #expect(WebExtractionLogic.mobileUserAgent.contains("iPhone"))
        #expect(WebExtractionLogic.userAgent(for: "mobile") == WebExtractionLogic.mobileUserAgent)
        #expect(WebExtractionLogic.userAgent(for: "desktop") == nil)
        let store = WebExtractor.makeDataStore(identifier: "not-a-uuid")
        #expect(store === WKWebsiteDataStore.default())
    }

    // MARK: Contract encoding

    @Test("Result payload keeps router_data intact and writes every contract key")
    func resultPayloadEncoding() throws {
        let source = #"{"loaderData":{"p":{"videoInfoRes":{"item_list":[{"aweme_id":"7001","n":1.5,"ok":true,"none":null}]}}}}"#
        let router = try #require(JSONValue(jsonString: source))
        let payload = WebViewExtractResultPayload(requestId: "r-1", status: .ok, routerData: router)
        let data = try JSONEncoder().encode(payload)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object["request_id"] as? String == "r-1")
        #expect(object["status"] as? String == "ok")
        #expect(object["html"] is NSNull)
        #expect(object["page_title"] is NSNull)
        #expect(object["page_text"] is NSNull)
        #expect(object["error_code"] is NSNull)
        #expect((object["media_urls"] as? [Any])?.isEmpty == true)

        let sent = try #require(object["router_data"] as? [String: Any])
        let original = try #require(JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any])
        #expect(NSDictionary(dictionary: sent).isEqual(to: original))

        let needsHuman = try JSONEncoder().encode(WebViewExtractResultPayload(requestId: "r-2", status: .needsHuman))
        let nh = try #require(JSONSerialization.jsonObject(with: needsHuman) as? [String: Any])
        #expect(nh["status"] as? String == "needs_human")
        #expect(nh["router_data"] is NSNull)
    }

    @Test("Request and ack payloads match the backend contract")
    func requestDecodingAndAck() throws {
        let json = #"""
        {"task_id":"clip_abc","request_id":"7f4a","url":"https://www.iesdouyin.com/share/video/1/",
         "platform":"douyin","mode":"silent","ua":"mobile","timeout_sec":20,"hint":"throttled"}
        """#
        let request = try JSONDecoder().decode(WebViewExtractRequest.self, from: Data(json.utf8))
        #expect(request.taskId == "clip_abc")
        #expect(request.requestId == "7f4a")
        #expect(request.isSilent)
        #expect(request.effectiveTimeout == 20)
        #expect(request.hint == "throttled")

        let sse = try JSONDecoder().decode(SSETaskPayload.self, from: Data(json.utf8))
        #expect(sse.webViewRequest == request)

        let ack = try JSONEncoder().encode(WebViewAckPayload(requestId: "7f4a"))
        #expect(String(data: ack, encoding: .utf8) == #"{"request_id":"7f4a"}"#)
    }

    // MARK: Task metadata

    @Test("Task exposes verification state and text quality from top-level or nested metadata")
    func taskClipMetadata() throws {
        let flat = #"""
        {"id":"clip_1","kind":"clip","status":"processing","title":"t","stage":"awaiting_user",
         "stage_label":"需要完成一次确认","clip_error_code":"needs_human","webview_request_id":"r1","webview_url":"https://x.com/a"}
        """#
        let a = try JSONDecoder().decode(TaskItem.self, from: Data(flat.utf8))
        #expect(a.isAwaitingUserVerification)
        #expect(a.clipErrorCode == "needs_human")
        #expect(a.webviewRequestId == "r1")
        #expect(a.webviewUrl == "https://x.com/a")

        let nested = #"""
        {"id":"clip_2","kind":"clip","status":"done","title":"t","transcript":"一段作者配文",
         "metadata":{"text_quality":"caption_only","track":"meta-only"}}
        """#
        let b = try JSONDecoder().decode(TaskItem.self, from: Data(nested.utf8))
        #expect(!b.isAwaitingUserVerification)
        #expect(b.textQuality == "caption_only")
        #expect(b.textSourceBadgeLabel == "作者配文")

        let note = #"{"id":"clip_3","kind":"clip","status":"done","title":"t","transcript":"图文正文","track":"douyin-note-text"}"#
        let c = try JSONDecoder().decode(TaskItem.self, from: Data(note.utf8))
        #expect(c.textSourceBadgeLabel == "图文文案")

        let plain = #"{"id":"clip_4","kind":"clip","status":"done","title":"t","transcript":"字幕","text_quality":"full"}"#
        let d = try JSONDecoder().decode(TaskItem.self, from: Data(plain.utf8))
        #expect(d.textSourceBadgeLabel == nil)

        let empty = #"{"id":"clip_5","kind":"clip","status":"done","title":"t","text_quality":"caption_only"}"#
        let e = try JSONDecoder().decode(TaskItem.self, from: Data(empty.utf8))
        #expect(e.textSourceBadgeLabel == nil)
    }

    // MARK: Share text

    @Test("Pasted Douyin text keeps the original and yields a clean note")
    func shareTextKeepsRawText() throws {
        let raw = "一只桌子：GPT-6.3 Astra 能代替视频模型吗？ #... :2pm B@G.VL 12/07 jpQ:/ https://v.douyin.com/iRNB2X9/ 复制此链接，打开Dou音搜索，直接观看视频！"
        let result = try #require(ShareTextExtractor.extract(from: raw))
        #expect(result.rawText == raw)
        #expect(result.url == "https://v.douyin.com/iRNB2X9/")
        #expect(result.suggestedNote == "一只桌子：GPT-6.3 Astra 能代替视频模型吗？")

        let request = ClipSubmitRequest(
            url: result.url,
            sourceApp: result.sourceApp,
            note: result.suggestedNote,
            clippedAt: "2026-12-24T18:12:00+08:00",
            sync: false,
            rawShareText: result.rawText
        )
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        #expect(object["raw_share_text"] as? String == raw)

        let without = ClipSubmitRequest(url: "https://a.b", sourceApp: "web", note: "", clippedAt: "x", sync: false)
        let plain = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(without)) as? [String: Any])
        #expect(plain["raw_share_text"] == nil)
    }

    // MARK: Copy hygiene

    @Test("User-facing sources never mention engineering terms")
    func noEngineeringTermsInSources() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        var root = testFile
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let roots = [
            root.appendingPathComponent("mac-app/EchoBeanMac/Sources"),
            root.appendingPathComponent("ios/EchoBeanCore/Sources")
        ]
        let forbidden = ["cookies.txt", "cookies", "playwright", "无头浏览器"]
        var scanned = 0
        var offenders: [String] = []
        for dir in roots {
            let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
            while let url = enumerator?.nextObject() as? URL {
                guard url.pathExtension == "swift",
                      let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                scanned += 1
                let lower = text.lowercased()
                for word in forbidden where lower.contains(word) {
                    offenders.append("\(url.lastPathComponent): \(word)")
                }
            }
        }
        #expect(scanned > 20)
        #expect(offenders.isEmpty, "\(offenders)")
    }
}
