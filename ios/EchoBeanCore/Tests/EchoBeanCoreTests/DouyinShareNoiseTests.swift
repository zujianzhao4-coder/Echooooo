import Foundation
import Testing
@testable import EchoBeanCore

@Suite("Douyin share noise cleaning")
struct DouyinShareNoiseTests {
    private let expectedTitle = "一只桌子：GPT-6.3 Astra 能代替视频模型吗？"
    private let codeB = "B" + "@" + "G.VL"
    private let codeT = "t" + "@" + "E.ho"

    @Test("Trailing machine tokens are removed from a bare caption")
    func cleansTrailingTokens() {
        let raw = "一只桌子：GPT-6.3 Astra 能代替视频模型吗？ #... :2pm \(codeB) 12/07 jpQ:/"
        #expect(URLSchemeParser.cleanDouyinShareCaption(raw) == expectedTitle)

        let second = "一只桌子：GPT-6.3 Astra 能代替视频模型吗？ \(codeT) 07/03 :8pm WZm:/"
        #expect(URLSchemeParser.cleanDouyinShareCaption(second) == expectedTitle)
    }

    @Test("Share payload caption is clean when noise sits before or after the link")
    func payloadCaptionIsClean() {
        let trailing = "一只桌子：GPT-6.3 Astra 能代替视频模型吗？ #... :2pm \(codeB) 12/07 jpQ:/ https://v.douyin.com/iRNB2X9/ 复制此链接，打开Dou音搜索，直接观看视频！"
        let a = URLSchemeParser.extractSharePayload(from: trailing)
        #expect(a?.url == "https://v.douyin.com/iRNB2X9/")
        #expect(a?.captionTitle == expectedTitle)

        let leading = "8.46 \(codeT) 07/03 :8pm WZm:/ 一只桌子：GPT-6.3 Astra 能代替视频模型吗？ https://v.douyin.com/iRNB2X9/ 复制此链接，打开Dou音搜索，直接观看视频！"
        let b = URLSchemeParser.extractSharePayload(from: leading)
        #expect(b?.captionTitle == expectedTitle)

        let longPress = "一只桌子：GPT-6.3 Astra 能代替视频模型吗？ https://v.douyin.com/iRNB2X9/ 长按复制此条消息，打开抖音搜索，查看TA的更多作品。"
        let c = URLSchemeParser.extractSharePayload(from: longPress)
        #expect(c?.captionTitle == expectedTitle)
    }

    @Test("Date-like words without machine tokens are kept")
    func keepsPlainCaption() {
        #expect(URLSchemeParser.stripDouyinShareNoise("活动安排 12/07 开始") == "活动安排 12/07 开始")
        let payload = URLSchemeParser.extractSharePayload(from: "7.12 复制打开抖音，看看【产品老王的作品】本地录音AI知识库实战 https://v.douyin.com/iRNB2X9/ 复制此链接，打开Dou音搜索，直接观看视频！")
        #expect(payload?.captionTitle == "本地录音AI知识库实战")
        #expect(payload?.author == "产品老王")
    }
}
