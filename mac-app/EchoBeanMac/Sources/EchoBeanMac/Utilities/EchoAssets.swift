import AppKit
import SwiftUI

/// Safe studio asset loader supporting both bundled `.app/Contents/Resources/Assets` and SwiftPM `Bundle.module`.
enum EchoAsset: String, CaseIterable {
    case plaudNote = "device_plaud_note"
    case aiPassport = "device_ai_passport"
    case appleVoiceMemos = "device_apple_voice_memos"
    case appleWatchPhone = "device_apple_watch_iphone"
    case usbRecorder = "device_usb_recorder"
    case feishu = "ecosystem_feishu"
    case obsidian = "ecosystem_obsidian"
    case notebookLM = "ecosystem_notebooklm"
    case googleDrive = "ecosystem_gdrive"
    case studioEmptyWave = "studio_empty_wave"

    static let devicePlaudNote: EchoAsset = .plaudNote
    static let deviceAiPassport: EchoAsset = .aiPassport
    static let deviceAppleVoiceMemos: EchoAsset = .appleVoiceMemos
    static let deviceAppleWatchIphone: EchoAsset = .appleWatchPhone
    static let deviceUsbRecorder: EchoAsset = .usbRecorder
    static let ecosystemFeishu: EchoAsset = .feishu
    static let ecosystemObsidian: EchoAsset = .obsidian
    static let ecosystemNotebooklm: EchoAsset = .notebookLM
    static let ecosystemGdrive: EchoAsset = .googleDrive

    var defaultFallbackSystemImage: String {
        switch self {
        case .plaudNote: return "creditcard.fill"
        case .aiPassport: return "waveform.and.mic"
        case .appleVoiceMemos: return "waveform"
        case .appleWatchPhone: return "iphone.gen3"
        case .usbRecorder: return "cable.connector"
        case .feishu: return "doc.text.fill"
        case .obsidian: return "books.vertical.fill"
        case .notebookLM: return "doc.zipper"
        case .googleDrive: return "externaldrive.badge.icloud"
        case .studioEmptyWave: return "waveform"
        }
    }

    private static let resourceBundle: Bundle? = {
        let candidateURLs: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("EchoBeanMac_EchoBeanMac.bundle"),
            Bundle.main.bundleURL.appendingPathComponent("EchoBeanMac_EchoBeanMac.bundle"),
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("EchoBeanMac_EchoBeanMac.bundle"),
        ]
        for urlOpt in candidateURLs {
            if let url = urlOpt, FileManager.default.fileExists(atPath: url.path), let b = Bundle(url: url) {
                return b
            }
        }
        #if SWIFT_PACKAGE
        // Only touch Bundle.module when running from SwiftPM build dir where the bundle exists next to binary.
        let execSibling = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("EchoBeanMac_EchoBeanMac.bundle")
        if let execSibling, FileManager.default.fileExists(atPath: execSibling.path) {
            return Bundle(url: execSibling)
        }
        #endif
        return nil
    }()

    func nsImage() -> NSImage? {
        if let url = Bundle.main.url(forResource: rawValue, withExtension: "png", subdirectory: "Assets"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        if let bundle = Self.resourceBundle,
           let url = bundle.url(forResource: rawValue, withExtension: "png", subdirectory: "Assets"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        if let url = Bundle.main.url(forResource: rawValue, withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        return nil
    }
}

struct EchoAssetImage: View {
    let asset: EchoAsset
    let fallbackSystemImage: String
    var fallbackTint: Color = DesignTokens.Colors.accent
    var size: CGFloat = 40
    var cornerRadius: CGFloat = 0

    init(
        asset: EchoAsset,
        fallbackSystemImage: String,
        fallbackTint: Color = DesignTokens.Colors.accent,
        size: CGFloat = 40,
        cornerRadius: CGFloat = 0
    ) {
        self.asset = asset
        self.fallbackSystemImage = fallbackSystemImage
        self.fallbackTint = fallbackTint
        self.size = size
        self.cornerRadius = cornerRadius
    }

    init(
        _ asset: EchoAsset,
        size: CGFloat = 40,
        cornerRadius: CGFloat = 10,
        fallbackSystemImage: String? = nil,
        fallbackTint: Color = DesignTokens.Colors.accent
    ) {
        self.asset = asset
        self.fallbackSystemImage = fallbackSystemImage ?? asset.defaultFallbackSystemImage
        self.fallbackTint = fallbackTint
        self.size = size
        self.cornerRadius = cornerRadius
    }

    var body: some View {
        if let img = asset.nsImage() {
            Image(nsImage: img)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius > 0 ? cornerRadius : size * 0.27, style: .continuous)
                    .fill(fallbackTint.opacity(0.13))
                    .frame(width: size, height: size)
                Image(systemName: fallbackSystemImage)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(fallbackTint)
            }
        }
    }
}
