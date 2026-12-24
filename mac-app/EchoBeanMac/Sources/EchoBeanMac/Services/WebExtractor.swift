import AppKit
import Foundation
import WebKit

// MARK: - Pure page-judgement logic (no WebKit, unit-testable)

enum WebPageKind: Equatable, Sendable {
    case douyin
    case xiaohongshu
    case generic

    static func resolve(platform: String, url: String) -> WebPageKind {
        switch platform.lowercased() {
        case "douyin": return .douyin
        case "xiaohongshu", "xhs": return .xiaohongshu
        default: break
        }
        let host = URL(string: url)?.host?.lowercased() ?? ""
        if host.contains("douyin.com") || host.contains("iesdouyin.com") { return .douyin }
        if host.contains("xiaohongshu.com") || host.contains("xhslink.com") { return .xiaohongshu }
        return .generic
    }
}

/// Reads `window._ROUTER_DATA` the same way the backend does: look for non-empty `item_list` / `filter_list`.
struct DouyinRouterAnalysis: Equatable, Sendable {
    var hasItems = false
    var hasFilteredItems = false
    var itemNotExist = false

    /// The page finished loading its data (either a real item or a server-side "gone" verdict).
    var isReady: Bool { hasItems || hasFilteredItems }

    static func analyze(_ routerData: JSONValue) -> DouyinRouterAnalysis {
        var result = DouyinRouterAnalysis()
        let root = routerData["loaderData"] ?? routerData
        walk(root, depth: 0, into: &result)
        result.itemNotExist = result.hasFilteredItems && !result.hasItems && result.mentionsMissingItem(in: root)
        return result
    }

    private static func walk(_ value: JSONValue, depth: Int, into result: inout DouyinRouterAnalysis) {
        guard depth < 9 else { return }
        switch value {
        case .object(let dict):
            for (key, child) in dict {
                if key == "item_list", let arr = child.arrayValue, !arr.isEmpty {
                    result.hasItems = true
                } else if key == "filter_list", let arr = child.arrayValue, !arr.isEmpty {
                    result.hasFilteredItems = true
                }
                walk(child, depth: depth + 1, into: &result)
            }
        case .array(let items):
            for child in items { walk(child, depth: depth + 1, into: &result) }
        default:
            break
        }
    }

    private func mentionsMissingItem(in value: JSONValue) -> Bool {
        switch value {
        case .string(let s): return s.contains("SYSTEM_ITEM_NOT_EXIST")
        case .object(let dict): return dict.values.contains { mentionsMissingItem(in: $0) }
        case .array(let items): return items.contains { mentionsMissingItem(in: $0) }
        default: return false
        }
    }
}

/// Compact description of the current page, produced by `WebExtractionLogic.snapshotScript`.
struct WebPageSnapshot: Equatable, Sendable {
    var href = ""
    var title = ""
    var readyState = ""
    var text = ""
    var hasVideo = false
    var mediaUrls: [String] = []
    var routerJSON: String?
    var hasInitialState = false
    var noteReady = false

    init() {}

    init?(jsonString: String) {
        guard let root = JSONValue(jsonString: jsonString)?.objectValue else { return nil }
        href = root["href"]?.stringValue ?? ""
        title = root["title"]?.stringValue ?? ""
        readyState = root["readyState"]?.stringValue ?? ""
        text = root["text"]?.stringValue ?? ""
        if case .bool(let b)? = root["hasVideo"] { hasVideo = b }
        if case .bool(let b)? = root["hasInitialState"] { hasInitialState = b }
        if case .bool(let b)? = root["noteReady"] { noteReady = b }
        mediaUrls = (root["mediaUrls"]?.arrayValue ?? []).compactMap(\.stringValue)
        routerJSON = root["routerJSON"]?.stringValue
    }

    var isLoaded: Bool { readyState == "complete" }
}

enum PageReadiness: Equatable, Sendable {
    case waiting
    case douyinReady(JSONValue)
    case pageReady
}

/// Detects pages that need a person (slider, QR login). It never tries to solve anything.
enum HumanVerificationDetector {
    static let urlMarkers = ["verify", "captcha", "login"]
    static let textMarkers = ["安全验证", "拖动滑块", "扫码登录", "请登录"]

    static func isChallengeVisible(href: String, text: String, hasTargetData: Bool) -> Bool {
        guard !hasTargetData else { return false }
        let lowerURL = href.lowercased()
        if urlMarkers.contains(where: { lowerURL.contains($0) }) { return true }
        return textMarkers.contains { text.contains($0) }
    }

    static func isChallengeVisible(snapshot: WebPageSnapshot, hasTargetData: Bool) -> Bool {
        isChallengeVisible(href: snapshot.href, text: snapshot.text, hasTargetData: hasTargetData)
    }
}

/// Requires the challenge to stay on a fully loaded page for a while before asking the user.
struct HumanVerificationTracker: Equatable, Sendable {
    var stableSeconds: TimeInterval = 3.0
    private(set) var firstSeen: Date?

    init(stableSeconds: TimeInterval = 3.0) {
        self.stableSeconds = stableSeconds
    }

    mutating func observe(challengeVisible: Bool, pageLoaded: Bool, now: Date = Date()) -> Bool {
        guard challengeVisible, pageLoaded else {
            firstSeen = nil
            return false
        }
        if firstSeen == nil { firstSeen = now }
        return now.timeIntervalSince(firstSeen ?? now) >= stableSeconds
    }
}

enum WebExtractionLogic {
    static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    static func userAgent(for ua: String) -> String? {
        ua.lowercased() == "mobile" ? mobileUserAgent : nil
    }

    static func assess(kind: WebPageKind, snapshot: WebPageSnapshot) -> PageReadiness {
        switch kind {
        case .douyin:
            if let raw = snapshot.routerJSON,
               let router = JSONValue(jsonString: raw),
               DouyinRouterAnalysis.analyze(router).isReady {
                return .douyinReady(router)
            }
            return .waiting
        case .xiaohongshu:
            if snapshot.noteReady { return .pageReady }
            if snapshot.isLoaded, !snapshot.mediaUrls.isEmpty { return .pageReady }
            return .waiting
        case .generic:
            guard snapshot.isLoaded else { return .waiting }
            if !snapshot.mediaUrls.isEmpty || snapshot.hasInitialState || snapshot.text.count >= 200 {
                return .pageReady
            }
            return .waiting
        }
    }

    // MARK: JavaScript

    static let snapshotScript = """
    (function () {
      var out = { href: location.href, title: document.title || "", readyState: document.readyState,
                  text: "", hasVideo: false, mediaUrls: [], routerJSON: null,
                  hasInitialState: false, noteReady: false };
      try { out.text = ((document.body && document.body.innerText) || "").slice(0, 4000); } catch (e) {}
      try {
        out.hasVideo = document.querySelector("video") !== null;
        var nodes = document.querySelectorAll("video, video source");
        for (var i = 0; i < nodes.length; i++) {
          var src = nodes[i].currentSrc || nodes[i].src;
          if (src && /^https?:/.test(src)) { out.mediaUrls.push(src); }
        }
        var og = document.querySelector('meta[property="og:video"], meta[name="og:video"]');
        if (og && og.content) { out.mediaUrls.push(og.content); }
      } catch (e) {}
      try {
        if (window._ROUTER_DATA && window._ROUTER_DATA.loaderData) {
          out.routerJSON = JSON.stringify(window._ROUTER_DATA);
        }
      } catch (e) {}
      try {
        var st = window.__INITIAL_STATE__;
        if (st) {
          out.hasInitialState = true;
          var map = st.note && st.note.noteDetailMap;
          if (map) {
            var keys = Object.keys(map);
            for (var k = 0; k < keys.length; k++) {
              var entry = map[keys[k]];
              if (entry && entry.note && Object.keys(entry.note).length > 0) { out.noteReady = true; }
            }
          }
        }
      } catch (e) {}
      return JSON.stringify(out);
    })()
    """

    static let captureScript = """
    (function () {
      var out = { html: "", title: document.title || "", text: "", mediaUrls: [] };
      try { out.html = document.documentElement ? document.documentElement.outerHTML.slice(0, 3000000) : ""; } catch (e) {}
      try { out.text = ((document.body && document.body.innerText) || "").slice(0, 30000); } catch (e) {}
      try {
        var nodes = document.querySelectorAll("video, video source");
        for (var i = 0; i < nodes.length; i++) {
          var src = nodes[i].currentSrc || nodes[i].src;
          if (src && /^https?:/.test(src)) { out.mediaUrls.push(src); }
        }
        var og = document.querySelector('meta[property="og:video"], meta[name="og:video"]');
        if (og && og.content) { out.mediaUrls.push(og.content); }
      } catch (e) {}
      return JSON.stringify(out);
    })()
    """
}

// MARK: - Result types

struct WebExtractPayload: Equatable, Sendable {
    var routerData: JSONValue?
    var html: String?
    var mediaUrls: [String] = []
    var pageTitle: String?
    var pageText: String?

    func resultPayload(requestId: String) -> WebViewExtractResultPayload {
        WebViewExtractResultPayload(
            requestId: requestId,
            status: .ok,
            routerData: routerData,
            html: html,
            mediaUrls: mediaUrls,
            pageTitle: pageTitle,
            pageText: pageText
        )
    }
}

enum WebExtractOutcome: Equatable, Sendable {
    case ok(WebExtractPayload)
    case needsHuman
    case failed(errorCode: String)
    /// 后端已结束或超时（404），静默丢弃，不启动页面抽取、不向用户报错。
    case discarded

    static func ok(routerData: JSONValue) -> WebExtractOutcome {
        .ok(WebExtractPayload(routerData: routerData))
    }
}

// MARK: - Web page probe (shared by the silent engine and the confirmation window)

@MainActor
final class WebPageProbe: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private(set) var lastFailureAt: Date?
    private(set) var processTerminated = false

    init(store: WKWebsiteDataStore, userAgent: String?, frame: NSRect) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        webView = WKWebView(frame: frame, configuration: config)
        webView.customUserAgent = userAgent
        super.init()
        webView.navigationDelegate = self
    }

    @discardableResult
    func load(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        webView.load(request)
        return true
    }

    func snapshot() async -> WebPageSnapshot? {
        guard let raw = try? await webView.evaluateJavaScript(WebExtractionLogic.snapshotScript) as? String else {
            return nil
        }
        return WebPageSnapshot(jsonString: raw)
    }

    func capture(kind: WebPageKind, readiness: PageReadiness, snapshot: WebPageSnapshot) async -> WebExtractPayload {
        if case .douyinReady(let router) = readiness {
            return WebExtractPayload(routerData: router, pageTitle: snapshot.title.isEmpty ? nil : snapshot.title)
        }
        var payload = WebExtractPayload(
            mediaUrls: Array(NSOrderedSet(array: snapshot.mediaUrls)) as? [String] ?? snapshot.mediaUrls,
            pageTitle: snapshot.title.isEmpty ? nil : snapshot.title,
            pageText: snapshot.text.isEmpty ? nil : snapshot.text
        )
        if let raw = try? await webView.evaluateJavaScript(WebExtractionLogic.captureScript) as? String,
           let root = JSONValue(jsonString: raw)?.objectValue {
            payload.html = root["html"]?.stringValue
            if let title = root["title"]?.stringValue, !title.isEmpty { payload.pageTitle = title }
            if let text = root["text"]?.stringValue, !text.isEmpty { payload.pageText = text }
            let media = (root["mediaUrls"]?.arrayValue ?? []).compactMap(\.stringValue)
            let merged = snapshot.mediaUrls + media
            payload.mediaUrls = Array(NSOrderedSet(array: merged)) as? [String] ?? merged
        }
        return payload
    }

    func teardown() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        // Keep app deep links (douyinxxx://, xhsdiscover://) from launching other apps.
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        decisionHandler(["http", "https", "about", "blob", "data"].contains(scheme) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        lastFailureAt = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        recordFailure(error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        recordFailure(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        processTerminated = true
    }

    private func recordFailure(_ error: Error) {
        let ns = error as NSError
        // Redirect hand-offs cancel the previous load; that is not a failure.
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }
        lastFailureAt = Date()
    }
}

// MARK: - Silent extraction engine

@MainActor
final class WebExtractor: NSObject {
    static let sessionStoreIdentifier = "6F0C3C7E-2D4B-4A55-9B7E-EC4000000001"

    /// Falls back to the default store instead of crashing when the identifier is not a valid UUID.
    static func makeDataStore(identifier: String) -> WKWebsiteDataStore {
        UUID(uuidString: identifier).map { WKWebsiteDataStore(forIdentifier: $0) } ?? .default()
    }

    /// One persistent store shared by silent extraction and the confirmation window.
    static let sharedDataStore: WKWebsiteDataStore = makeDataStore(identifier: sessionStoreIdentifier)

    static let shared = WebExtractor()

    private let pollInterval: Duration = .milliseconds(250)
    private var queueTail: Task<Void, Never>?

    var store: WKWebsiteDataStore { Self.sharedDataStore }

    /// Clears everything the built-in web session remembered.
    func resetSession() async {
        await store.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: Date(timeIntervalSince1970: 0)
        )
    }

    /// Runs requests one at a time so hidden pages never compete for the same session.
    /// `onStart` runs only after earlier jobs finish and right before the hidden WebView loads;
    /// returning false discards the request without starting extraction (e.g. stale 404 replay).
    func extractSilently(
        request: WebViewExtractRequest,
        onStart: (@MainActor () async -> Bool)? = nil
    ) async -> WebExtractOutcome {
        let previous = queueTail
        let job = Task { @MainActor [weak self] () -> WebExtractOutcome in
            _ = await previous?.value
            guard let self else { return .failed(errorCode: "cancelled") }
            if let onStart, !(await onStart()) {
                return .discarded
            }
            return await self.runSilentExtraction(request)
        }
        queueTail = Task { _ = await job.value }
        return await withTaskCancellationHandler {
            await job.value
        } onCancel: {
            job.cancel()
        }
    }

    private func runSilentExtraction(_ request: WebViewExtractRequest) async -> WebExtractOutcome {
        let frame = NSRect(x: 0, y: 0, width: 390, height: 844)
        let probe = WebPageProbe(
            store: store,
            userAgent: WebExtractionLogic.userAgent(for: request.ua),
            frame: frame
        )
        let window = Self.makeOffscreenWindow()
        window.contentView = probe.webView
        window.orderBack(nil)

        defer {
            probe.teardown()
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }

        guard probe.load(request.url) else { return .failed(errorCode: "bad_url") }

        let kind = WebPageKind.resolve(platform: request.platform, url: request.url)
        let deadline = Date().addingTimeInterval(request.effectiveTimeout)
        var tracker = HumanVerificationTracker()

        while Date() < deadline {
            if Task.isCancelled { return .failed(errorCode: "cancelled") }
            try? await Task.sleep(for: pollInterval)
            if Task.isCancelled { return .failed(errorCode: "cancelled") }

            if probe.processTerminated { return .failed(errorCode: "extract_failed") }
            if let failedAt = probe.lastFailureAt, Date().timeIntervalSince(failedAt) > 1.0 {
                return .failed(errorCode: "network")
            }
            guard let snapshot = await probe.snapshot() else { continue }

            let readiness = WebExtractionLogic.assess(kind: kind, snapshot: snapshot)
            if readiness != .waiting {
                let payload = await probe.capture(kind: kind, readiness: readiness, snapshot: snapshot)
                return .ok(payload)
            }

            let challenge = HumanVerificationDetector.isChallengeVisible(snapshot: snapshot, hasTargetData: false)
            if tracker.observe(challengeVisible: challenge, pageLoaded: snapshot.isLoaded) {
                return .needsHuman
            }
        }
        return .failed(errorCode: "timeout")
    }

    static func makeOffscreenWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -3000, y: -3000, width: 390, height: 844),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        return window
    }
}
