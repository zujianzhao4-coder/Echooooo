import Foundation
import Testing
@testable import EchoBeanCore

@Suite("URLSchemeParser Tests")
struct URLSchemeParserTests {
    @Test("Parse clip URLs for Douyin, YouTube, Bilibili, and Xiaohongshu")
    func parseClipURLForSupportedPlatforms() throws {
        let cases: [(url: String, expectedSource: String, note: String)] = [
            ("https://v.douyin.com/iRNB2X9/", "douyin", "抖音科普"),
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ", "youtube", "English talk"),
            ("https://www.bilibili.com/video/BV1xx411c7mD", "bilibili", "B站课程"),
            ("https://xhslink.com/a/123456", "xiaohongshu", "小红书笔记")
        ]

        for item in cases {
            var comps = URLComponents(string: "echobean://clip")!
            comps.queryItems = [
                URLQueryItem(name: "url", value: item.url),
                URLQueryItem(name: "note", value: item.note)
            ]
            let route = try URLSchemeParser.parse(comps.url!)
            guard case .clip(let payload) = route else {
                Issue.record("Expected .clip route for \(item.url)")
                return
            }
            #expect(payload.url == item.url)
            #expect(payload.sourceApp == item.expectedSource)
            #expect(payload.note == item.note)
        }
    }

    @Test("Parse clip extracts URL from mixed Douyin share text")
    func parseClipExtractsURLFromDouyinMixedShareText() throws {
        let mixedText = "7.12 复制打开抖音，看看【某博主的作品】讲解AI架构 https://v.douyin.com/iABCD123/ 复制此链接"
        var comps = URLComponents(string: "echobean://clip")!
        comps.queryItems = [URLQueryItem(name: "url", value: mixedText)]

        let route = try URLSchemeParser.parse(comps.url!)
        guard case .clip(let payload) = route else {
            Issue.record("Expected .clip route")
            return
        }
        #expect(payload.url == "https://v.douyin.com/iABCD123/")
        #expect(payload.sourceApp == "douyin")
    }

    @Test("Parse QR pairing URL")
    func parsePairQRURL() throws {
        let urlString = "echobean://pair?host=192.168.1.42&port=8765&token=secret123&name=MacBook%20Pro"
        let route = try URLSchemeParser.parse(urlString)
        #expect(
            route == .pair(PairURLPayload(host: "192.168.1.42", port: 8765, token: "secret123", name: "MacBook Pro"))
        )
    }

    @Test("Parse QR pairing URL defaults port and name")
    func parsePairDefaultsPortAndName() throws {
        let route = try URLSchemeParser.parse("echobean://pair?host=100.64.0.9")
        #expect(
            route == .pair(PairURLPayload(host: "100.64.0.9", port: 8765, token: "", name: "100.64.0.9"))
        )
    }

    @Test("Parse highlight URL")
    func parseHighlightURL() throws {
        let route = try URLSchemeParser.parse("echobean://highlight?note=%E9%87%8D%E8%A6%81%E7%81%B5%E6%84%9F")
        #expect(route == .highlight(HighlightURLPayload(note: "重要灵感")))

        let emptyNoteRoute = try URLSchemeParser.parse("echobean://highlight")
        #expect(emptyNoteRoute == .highlight(HighlightURLPayload(note: "")))
    }

    @Test("Invalid URLs throw expected parse errors")
    func invalidURLsThrowExpectedErrors() {
        #expect(throws: URLParseError.unsupportedScheme("https")) {
            try URLSchemeParser.parse("https://example.com/clip")
        }
        #expect(throws: URLParseError.unsupportedAction("unknown")) {
            try URLSchemeParser.parse("echobean://unknown?x=1")
        }
        #expect(throws: URLParseError.missingParameter("host")) {
            try URLSchemeParser.parse("echobean://pair?port=8765")
        }
        #expect(throws: URLParseError.invalidParameter("port", "99999")) {
            try URLSchemeParser.parse("echobean://pair?host=192.168.1.1&port=99999")
        }
    }

    @Test("Extract video links from clipboard text")
    func extractVideoLinkFromClipboardText() {
        let bilibiliText = "【超详细教程】https://b23.tv/xyz999，快来看看！"
        let extracted = URLSchemeParser.extractVideoLink(from: bilibiliText)
        #expect(extracted == ExtractedClipLink(url: "https://b23.tv/xyz999", sourceApp: "bilibili"))

        let xhsText = "推荐笔记 http://xhslink.com/A/88k99 一定要看"
        let xhsExtracted = URLSchemeParser.extractVideoLink(from: xhsText)
        #expect(xhsExtracted == ExtractedClipLink(url: "http://xhslink.com/A/88k99", sourceApp: "xiaohongshu"))
    }

    @Test("Extract structured share payload from Douyin, Xiaohongshu, and Bilibili copy text")
    func extractSharePayloadPreservesTitleAndAuthor() {
        let douyinCopy = "7.12 复制打开抖音，看看【产品老王的作品】本地录音AI知识库实战 https://v.douyin.com/iRNB2X9/ 复制此链接，打开Dou音搜索，直接观看视频！"
        let douyin = URLSchemeParser.extractSharePayload(from: douyinCopy)
        #expect(douyin?.url == "https://v.douyin.com/iRNB2X9/")
        #expect(douyin?.sourceApp == "douyin")
        #expect(douyin?.author == "产品老王")
        #expect(douyin?.captionTitle == "本地录音AI知识库实战")
        #expect(douyin?.formattedNote == "产品老王：本地录音AI知识库实战")

        let xhsCopy = "32 小红书App，【效率工具推荐】 https://xhslink.com/a/123456 复制本条信息，打开【小红书】App查看精彩内容！"
        let xhs = URLSchemeParser.extractSharePayload(from: xhsCopy)
        #expect(xhs?.url == "https://xhslink.com/a/123456")
        #expect(xhs?.sourceApp == "xiaohongshu")
        #expect(xhs?.captionTitle == "效率工具推荐")

        let biliCopy = "【超详细教程】https://b23.tv/xyz999 UP主：科技小张，快来看看！"
        let bili = URLSchemeParser.extractSharePayload(from: biliCopy)
        #expect(bili?.url == "https://b23.tv/xyz999")
        #expect(bili?.sourceApp == "bilibili")
        #expect(bili?.author == "科技小张")
        #expect(bili?.captionTitle == "超详细教程")

        let plainURL = URLSchemeParser.extractSharePayload(from: "https://youtu.be/dQw4w9WgXcQ")
        #expect(plainURL == ShareTextPayload(url: "https://youtu.be/dQw4w9WgXcQ", sourceApp: "youtube", captionTitle: "", author: ""))
        #expect(URLSchemeParser.extractSharePayload(from: "没有链接的普通文本") == nil)
    }

    @Test("Detect podcasts, RSS feeds, and direct media URLs with friendly Chinese labels")
    func detectPodcastsAndDirectMediaURLs() throws {
        let xyz = URLSchemeParser.extractSharePayload(from: "推荐本期播客：https://www.xiaoyuzhoufm.com/episode/661234567890abcdef")
        #expect(xyz?.sourceApp == "xiaoyuzhou")
        #expect(xyz?.platformLabel == "小宇宙播客")
        #expect(xyz?.isRecognizedMediaSource == true)

        let applePod = URLSchemeParser.extractSharePayload(from: "https://podcasts.apple.com/cn/podcast/id1234567890?i=1000654321")
        #expect(applePod?.sourceApp == "podcast")
        #expect(applePod?.platformLabel == "播客")
        #expect(applePod?.isRecognizedMediaSource == true)

        let rssFeed = URLSchemeParser.extractSharePayload(from: "https://feeds.example.com/tech-talk/feed.xml")
        #expect(rssFeed?.sourceApp == "podcast")
        #expect(rssFeed?.platformLabel == "播客")
        #expect(rssFeed?.isRecognizedMediaSource == true)

        let mediaExtensions = ["mp3", "m4a", "wav", "mp4", "aac", "opus", "webm"]
        for ext in mediaExtensions {
            let url = "https://cdn.example.com/episodes/sample.\(ext)?token=abc"
            let parsed = URLSchemeParser.extractSharePayload(from: url)
            #expect(parsed?.sourceApp == "direct_media")
            #expect(parsed?.platformLabel == "音视频直链")
            #expect(parsed?.isRecognizedMediaSource == true)
        }

        let xLink = URLSchemeParser.extractSharePayload(from: "https://x.com/openai/status/1234567890")
        #expect(xLink?.sourceApp == "x")
        #expect(xLink?.platformLabel == "X")
        #expect(xLink?.isRecognizedMediaSource == true)

        let genericWeb = URLSchemeParser.extractSharePayload(from: "https://example.com/docs/intro")
        #expect(genericWeb?.sourceApp == "web")
        #expect(genericWeb?.platformLabel == "网页")
        #expect(genericWeb?.isRecognizedMediaSource == false)
    }

    @Test("Parse QR pairing URL with HTTPS, Tailscale, and embedded host:port")
    func parsePairHTTPSAndTailscaleURLs() throws {
        let httpsPair = try URLSchemeParser.parse("echobean://pair?host=https%3A%2F%2Fmac.tail1234.ts.net&token=tok1&name=Studio%20Mac")
        #expect(
            httpsPair == .pair(PairURLPayload(host: "https://mac.tail1234.ts.net", port: 443, token: "tok1", name: "Studio Mac"))
        )
        if case .pair(let payload) = httpsPair {
            #expect(payload.hasExplicitPort == false)
        }

        let httpsCustomPort = try URLSchemeParser.parse("echobean://pair?host=https://mac.tail1234.ts.net&port=8443&token=tok2")
        #expect(
            httpsCustomPort == .pair(PairURLPayload(host: "https://mac.tail1234.ts.net", port: 8443, token: "tok2", name: "mac.tail1234.ts.net"))
        )
        if case .pair(let payload) = httpsCustomPort {
            #expect(payload.hasExplicitPort == true)
        }

        let httpsExplicit8765 = try URLSchemeParser.parse("echobean://pair?host=https://mac.tail1234.ts.net&port=8765")
        if case .pair(let payload) = httpsExplicit8765 {
            #expect(payload.port == 8765)
            #expect(payload.hasExplicitPort == true)
        }

        let embeddedHostPort = try URLSchemeParser.parse("echobean://pair?host=192.168.1.42:9000&token=abc")
        #expect(
            embeddedHostPort == .pair(PairURLPayload(host: "192.168.1.42", port: 9000, token: "abc", name: "192.168.1.42"))
        )
    }

    @Test("EndpointURLResolver handles HTTPS, HTTP, host:port, Tailscale *.ts.net, and WSS")
    func endpointURLResolverEdgeCases() {
        // Never produce http://https://... and omit :8765 when port isn't explicitly set on https://
        let httpsOmitDefault = EndpointURLResolver.buildHTTPURL(
            host: "https://my-mac.tail1234.ts.net",
            port: 8765,
            explicitPort: false,
            path: "/api/health"
        )
        #expect(httpsOmitDefault?.absoluteString == "https://my-mac.tail1234.ts.net/api/health")

        let wssOmitDefault = EndpointURLResolver.buildWebSocketURL(
            host: "https://my-mac.tail1234.ts.net/",
            port: 8765,
            explicitPort: false,
            path: "/ws/ingest/stream"
        )
        #expect(wssOmitDefault?.absoluteString == "wss://my-mac.tail1234.ts.net/ws/ingest/stream")

        // Explicit port on https:// is preserved
        let httpsExplicitPort = EndpointURLResolver.buildHTTPURL(
            host: "https://my-mac.tail1234.ts.net",
            port: 8765,
            explicitPort: true,
            path: "/api/health"
        )
        #expect(httpsExplicitPort?.absoluteString == "https://my-mac.tail1234.ts.net:8765/api/health")

        let httpsEmbeddedPort = EndpointURLResolver.buildWebSocketURL(
            host: "https://my-mac.tail1234.ts.net:8443/subpath",
            port: 8765,
            explicitPort: false,
            path: "/ws/ingest/stream"
        )
        #expect(httpsEmbeddedPort?.absoluteString == "wss://my-mac.tail1234.ts.net:8443/subpath/ws/ingest/stream")

        // http:// never becomes http://http://
        let httpPrefixed = EndpointURLResolver.buildHTTPURL(
            host: "http://192.168.1.42",
            port: 8765,
            explicitPort: false,
            path: "/api/daily?date=2026-12-17"
        )
        #expect(httpPrefixed?.absoluteString == "http://192.168.1.42:8765/api/daily?date=2026-12-17")

        let wsFromHttp = EndpointURLResolver.buildWebSocketURL(
            host: "http://192.168.1.42:8765",
            port: 9999,
            explicitPort: false,
            path: "/ws/ingest/stream"
        )
        #expect(wsFromHttp?.absoluteString == "ws://192.168.1.42:8765/ws/ingest/stream")

        // host:port in host string does not append :8765 again
        let hostWithPort = EndpointURLResolver.buildHTTPURL(
            host: "100.64.0.9:9100",
            port: 8765,
            explicitPort: false,
            path: "/api/health"
        )
        #expect(hostWithPort?.absoluteString == "http://100.64.0.9:9100/api/health")

        // Bare *.ts.net defaults to HTTPS when no port is given, or HTTP:8765 / HTTPS:443 cleanly
        let bareTailscaleHTTPS = EndpointURLResolver.buildHTTPURL(
            host: "my-mac.tail1234.ts.net",
            port: nil,
            path: "/api/health"
        )
        #expect(bareTailscaleHTTPS?.absoluteString == "https://my-mac.tail1234.ts.net/api/health")

        let bareTailscaleWSS = EndpointURLResolver.buildWebSocketURL(
            host: "my-mac.tail1234.ts.net",
            port: 443,
            path: "/ws/ingest/stream"
        )
        #expect(bareTailscaleWSS?.absoluteString == "wss://my-mac.tail1234.ts.net/ws/ingest/stream")

        let bareTailscaleHTTP = EndpointURLResolver.buildHTTPURL(
            host: "my-mac.tail1234.ts.net",
            port: 8765,
            explicitPort: false,
            path: "/api/health"
        )
        #expect(bareTailscaleHTTP?.absoluteString == "http://my-mac.tail1234.ts.net:8765/api/health")

        // IPv6 literal handling
        let ipv6 = EndpointURLResolver.buildHTTPURL(
            host: "fd7a:115c:a1e0::1",
            port: 8765,
            path: "/api/health"
        )
        #expect(ipv6?.absoluteString == "http://[fd7a:115c:a1e0::1]:8765/api/health")

        // Display label omits standard ports cleanly
        #expect(EndpointURLResolver.displayLabel(host: "https://my-mac.tail1234.ts.net", port: 8765, explicitPort: false) == "https://my-mac.tail1234.ts.net")
        #expect(EndpointURLResolver.displayLabel(host: "192.168.1.42", port: 8765, explicitPort: true) == "192.168.1.42:8765")
    }

    @Test("EchoDeepLink builders and parsers round-trip all widget/shortcut/mac action routes")
    func echoDeepLinkBuildersAndParsersRoundTrip() throws {
        #expect(try EchoDeepLink.parse(EchoDeepLink.recordURL) == .record(RecordURLPayload(source: "")))
        #expect(try EchoDeepLink.parse(EchoDeepLink.recordURL(source: "widget")) == .record(RecordURLPayload(source: "widget")))
        #expect(try EchoDeepLink.parse("echobean://start?source=siri") == .record(RecordURLPayload(source: "siri")))
        #expect(try EchoDeepLink.parse(EchoDeepLink.stopURL) == .stop)
        #expect(try EchoDeepLink.parse(EchoDeepLink.highlightURL(note: "架构重点")) == .highlight(HighlightURLPayload(note: "架构重点")))
        #expect(try EchoDeepLink.parse(EchoDeepLink.clipURL()) == .openClipComposer)
        #expect(try EchoDeepLink.parse("echobean://clip") == .openClipComposer)
        #expect(
            try EchoDeepLink.parse(EchoDeepLink.clipURL(url: "https://youtu.be/abc123", note: "演讲"))
                == .clip(ClipURLPayload(url: "https://youtu.be/abc123", note: "演讲", sourceApp: "youtube"))
        )
        #expect(try EchoDeepLink.parse(EchoDeepLink.askURL()) == .ask(AskURLPayload(query: "")))
        #expect(try EchoDeepLink.parse(EchoDeepLink.askURL(query: "昨天讨论的决策")) == .ask(AskURLPayload(query: "昨天讨论的决策")))
        #expect(try EchoDeepLink.parse(EchoDeepLink.todayURL) == .today)
        #expect(try EchoDeepLink.parse("echobean://summary") == .today)
        #expect(throws: URLParseError.invalidParameter("url", "not-a-url")) {
            try EchoDeepLink.parse("echobean://clip?url=not-a-url")
        }
    }

    @Test("IdempotentRouteGate blocks duplicate rapid-fire routes while allowing distinct actions or post-cooldown retries")
    func idempotentRouteGatePreventsRapidDuplicates() {
        var gate = IdempotentRouteGate(cooldownSeconds: 1.5)
        let r1 = gate.shouldAccept(.record(RecordURLPayload(source: "widget")), at: 10.0)
        let r2 = gate.shouldAccept(.record(RecordURLPayload(source: "widget")), at: 10.5)
        let r3 = gate.shouldAccept(.stop, at: 10.6)
        let r4 = gate.shouldAccept(.record(RecordURLPayload(source: "widget")), at: 10.7)
        let r5 = gate.shouldAccept(.record(RecordURLPayload(source: "widget")), at: 11.9)
        let r6 = gate.shouldAccept(.record(RecordURLPayload(source: "widget")), at: 12.3)
        #expect(r1)
        #expect(!r2)
        #expect(r3) // distinct action allowed immediately
        #expect(r4) // different from last (.stop)
        #expect(!r5)
        #expect(r6) // after cooldown
    }

    @Test("EchoAppActionDispatcher preserves cold-launch intent across attachHandler without tripping 1.5s cooldown")
    @MainActor
    func actionDispatcherPreservesColdLaunchIntentAndDeduplicatesRapidRepeats() {
        let dispatcher = EchoAppActionDispatcher(cooldownSeconds: 1.5)
        var received: [EchoActionRoute] = []

        // 1. Cold launch: intent fires BEFORE ContentView attaches its handler.
        let coldRoute: EchoActionRoute = .record(RecordURLPayload(source: "control_center"))
        let acceptedFirst = dispatcher.dispatch(coldRoute, at: 100.00)
        // Duplicate OS redelivery 20ms later during cold launch is blocked.
        let rejectedDupCold = dispatcher.dispatch(coldRoute, at: 100.02)
        #expect(acceptedFirst)
        #expect(!rejectedDupCold)
        #expect(received.isEmpty)

        // 2. Root view mounts 50ms later (well inside 1.5s cooldown): queued route MUST execute!
        dispatcher.attachHandler { route in
            received.append(route)
        }
        #expect(received == [coldRoute])

        // 3. Another duplicate redelivery 100ms after attach is still blocked by the gate.
        let rejectedPostAttach = dispatcher.dispatch(coldRoute, at: 100.15)
        #expect(!rejectedPostAttach)
        #expect(received.count == 1)

        // 4. Distinct route (.openClipComposer) is delivered immediately.
        let clipAccepted = dispatcher.dispatch(.openClipComposer, at: 100.20)
        #expect(clipAccepted)
        #expect(received == [coldRoute, .openClipComposer])
    }

    @Test("Plaud, Feishu/Lark, and Apple Voice Memos identifiers and URLs resolve cleanly")
    func ecosystemsSourceAppAndLabels() {
        #expect(URLSchemeParser.inferSourceApp(for: "https://web.plaud.ai/s/abc123") == "plaud")
        #expect(URLSchemeParser.inferSourceApp(for: "https://acme.feishu.cn/minutes/obcn123456") == "feishu")
        #expect(URLSchemeParser.inferSourceApp(for: "https://acme.feishu.cn/docx/doxcn123456") == "feishu")
        #expect(URLSchemeParser.inferSourceApp(for: "https://acme.larksuite.com/wiki/wikcn123456") == "feishu")
        #expect(URLSchemeParser.inferSourceApp(for: "https://cdn.example.com/memo.qta") == "direct_media")

        #expect(URLSchemeParser.platformDisplayName(for: "plaud") == "Plaud")
        #expect(URLSchemeParser.platformDisplayName(for: "feishu") == "飞书")
        #expect(URLSchemeParser.platformDisplayName(for: "apple_voicememos") == "语音备忘录")

        #expect(URLSchemeParser.isSupportedMediaPlatform("plaud"))
        #expect(URLSchemeParser.isSupportedMediaPlatform("feishu"))
    }
}
