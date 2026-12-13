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
}
