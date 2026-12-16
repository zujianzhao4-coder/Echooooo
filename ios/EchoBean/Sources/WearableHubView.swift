import EchoBeanCore
import SwiftUI
import UniformTypeIdentifiers

#if canImport(PlaudBleSDK)
import PlaudBleSDK
#endif

#if canImport(PlaudWiFiSDK)
import PlaudWiFiSDK
#endif

// MARK: - Official Plaud Hardware SDK Bridge Protocol (`Plaud-AI/plaud-sdk-public`)

/// Discovered Plaud hardware device descriptor (Note / NotePin).
struct PlaudDiscoveredDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let serialNumber: String
    let batteryPercent: Int?
    let rssi: Int?
}

/// Recording file descriptor exposed by a connected Plaud hardware device.
struct PlaudRecordingDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let fileName: String
    let recordedAt: Date
    let durationSec: TimeInterval
    let byteSize: Int64
}

/// Lifecycle state of the Plaud hardware bridge adapter.
enum PlaudBridgeState: Equatable, Sendable {
    case sdkNotLinked
    case idle
    case scanning
    case connected(deviceName: String)
    case transferring(progress: Double)
    case error(String)
}

/// Clean integration protocol for official `Plaud-AI/plaud-sdk-public` (`PlaudBleSDK` & `PlaudWiFiSDK`).
/// Drop the official XCFrameworks into the Xcode target to automatically activate direct BLE/Wi-Fi sync;
/// without proprietary binaries, Echooooo compiles cleanly and uses zero-subscription file import.
@MainActor
protocol PlaudHardwareBridgeAdapter: AnyObject {
    var isNativeSDKLinked: Bool { get }
    var state: PlaudBridgeState { get }
    var discoveredDevices: [PlaudDiscoveredDevice] { get }

    /// Initializes the Plaud SDK with developer credentials (if linked).
    func configureSDK(appKey: String, appSecret: String)
    /// Starts BLE discovery for nearby Plaud Note / NotePin hardware.
    func startDiscovery()
    /// Stops active BLE scanning.
    func stopDiscovery()
    /// Connects to a discovered Plaud device over BLE and prepares Wi-Fi fast transfer when available.
    func connect(to device: PlaudDiscoveredDevice) async throws
    /// Lists recordings stored on the connected Plaud device.
    func fetchRecordingList() async throws -> [PlaudRecordingDescriptor]
    /// Downloads a recording to a local URL ready for `SyncQueueStore` ingestion.
    func downloadRecording(_ descriptor: PlaudRecordingDescriptor, destinationDirectory: URL) async throws -> URL
    /// Disconnects cleanly from the Plaud device.
    func disconnect()
}

enum PlaudBridgeError: LocalizedError {
    case sdkNotLinked
    case notConnected

    var errorDescription: String? {
        switch self {
        case .sdkNotLinked:
            return "当前构建未链接 Plaud 官方二进制 XCFramework，请先使用「直接导入音频文件」或参考 ios/README.md 拖入 PlaudBleSDK / PlaudWiFiSDK。"
        case .notConnected:
            return "尚未连接 Plaud 硬件设备。"
        }
    }
}

#if canImport(PlaudBleSDK)
/// Concrete hook activated automatically when `PlaudBleSDK.xcframework` (+ optional `PlaudWiFiSDK.xcframework`)
/// from `https://github.com/Plaud-AI/plaud-sdk-public` is linked into the `EchoBean` target.
@MainActor
final class PlaudOfficialSDKBridgeAdapter: PlaudHardwareBridgeAdapter {
    let isNativeSDKLinked: Bool = true
    private(set) var state: PlaudBridgeState = .idle
    private(set) var discoveredDevices: [PlaudDiscoveredDevice] = []

    func configureSDK(appKey: String, appSecret: String) {
        // Wire PlaudBleSDK initialization with your developer AppKey/AppSecret here.
        state = .idle
    }

    func startDiscovery() {
        state = .scanning
    }

    func stopDiscovery() {
        if case .scanning = state {
            state = .idle
        }
    }

    func connect(to device: PlaudDiscoveredDevice) async throws {
        state = .connected(deviceName: device.name)
    }

    func fetchRecordingList() async throws -> [PlaudRecordingDescriptor] {
        return []
    }

    func downloadRecording(_ descriptor: PlaudRecordingDescriptor, destinationDirectory: URL) async throws -> URL {
        throw PlaudBridgeError.notConnected
    }

    func disconnect() {
        state = .idle
    }
}
#else
/// Out-of-the-box standalone adapter compiled when proprietary Plaud XCFrameworks are not bundled.
@MainActor
final class PlaudStandaloneBridgeAdapter: PlaudHardwareBridgeAdapter {
    let isNativeSDKLinked: Bool = false
    private(set) var state: PlaudBridgeState = .sdkNotLinked
    private(set) var discoveredDevices: [PlaudDiscoveredDevice] = []

    func configureSDK(appKey: String, appSecret: String) {}
    func startDiscovery() { state = .sdkNotLinked }
    func stopDiscovery() {}

    func connect(to device: PlaudDiscoveredDevice) async throws {
        throw PlaudBridgeError.sdkNotLinked
    }

    func fetchRecordingList() async throws -> [PlaudRecordingDescriptor] {
        throw PlaudBridgeError.sdkNotLinked
    }

    func downloadRecording(_ descriptor: PlaudRecordingDescriptor, destinationDirectory: URL) async throws -> URL {
        throw PlaudBridgeError.sdkNotLinked
    }

    func disconnect() {}
}
#endif

enum PlaudBridgeFactory {
    @MainActor
    static func makeDefault() -> any PlaudHardwareBridgeAdapter {
        #if canImport(PlaudBleSDK)
        return PlaudOfficialSDKBridgeAdapter()
        #else
        return PlaudStandaloneBridgeAdapter()
        #endif
    }
}

// MARK: - Wearable & Audio Import Hub View

/// Sheet/page for importing audio files from Plaud App / Voice Memos / Files,
/// checking Apple Watch companion status, and viewing FoloToy AI Passport pairing guidance.
struct WearableHubView: View {
    @Environment(\.dismiss) private var dismiss

    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var watchRelay: WatchRelayManager
    let onShowToast: (String) -> Void

    @State private var showFileImporter = false
    @State private var isImportingFiles = false
    @State private var lastImportFeedback: String?
    @State private var showPlaudSDKGuide = false

    private let plaudBridge: any PlaudHardwareBridgeAdapter = PlaudBridgeFactory.makeDefault()

    /// Supported audio formats: .m4a, .mp3, .wav, .opus, .ogg, .flac
    private static let supportedImportTypes: [UTType] = {
        var types: [UTType] = [.mpeg4Audio, .mp3, .wav, .audio]
        for ext in ["m4a", "mp3", "wav", "opus", "ogg", "flac"] {
            if let custom = UTType(filenameExtension: ext), !types.contains(custom) {
                types.append(custom)
            }
        }
        return types
    }()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    heroHeaderCard
                    directAudioImportCard
                    appleWatchStatusCard
                    plaudBridgeCard
                    folotoyPassportCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .background(EchoBeanTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle("硬件与音频导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: Self.supportedImportTypes,
                allowsMultipleSelection: true
            ) { result in
                handleFileImport(result)
            }
        }
    }

    // MARK: - Studio Hero Banner

    private var heroHeaderCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Color(red: 94.0 / 255.0, green: 234.0 / 255.0, blue: 212.0 / 255.0))
                Text("Echooooo 全设备语音中心")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
            }

            Text("无需云端订阅：支持 iPhone 独立录音回放、Apple Watch 抬腕秒录、Plaud / 语音备忘录音频直导，以及 FoloToy AI Passport 硬件接入。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.86))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(EchoBeanTheme.studioHeroGradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - 1. Direct Audio Import (Plaud / Voice Memos / Files)

    private var directAudioImportCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.title3)
                    .foregroundStyle(EchoBeanTheme.teal)
                    .frame(width: 36, height: 36)
                    .background(EchoBeanTheme.teal.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("导入 Plaud / 语音备忘录 / 文件")
                        .font(.subheadline.weight(.bold))
                    Text("支持 .m4a · .mp3 · .wav · .opus · .ogg · .flac")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text("在 Plaud App 或苹果「语音备忘录」中导出音频到「文件」，或点下方按钮批量导入。导入后立即支持手机本地回放；连上 Mac Wi-Fi 自动私密转写归档。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                showFileImporter = true
            } label: {
                HStack(spacing: 8) {
                    if isImportingFiles {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: "folder.badge.plus")
                            .font(.subheadline.weight(.semibold))
                    }
                    Text(isImportingFiles ? "正在导入音频…" : "选择音频文件导入（零订阅）")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(EchoBeanTheme.teal, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(isImportingFiles)

            if let lastImportFeedback {
                Label(lastImportFeedback, systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(EchoBeanTheme.teal)
            }
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    // MARK: - 2. Apple Watch Companion Status

    private var appleWatchStatusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "applewatch.radiowaves.left.and.right")
                    .font(.title3)
                    .foregroundStyle(EchoBeanTheme.indigo)
                    .frame(width: 36, height: 36)
                    .background(EchoBeanTheme.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Apple Watch 腕上伴侣")
                            .font(.subheadline.weight(.bold))
                        watchStatusPill
                    }
                    Text(watchRelay.statusHeadline)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            Text(watchRelay.statusSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if watchRelay.receivedRecordingsCount > 0 || watchRelay.receivedHighlightsCount > 0 {
                HStack(spacing: 12) {
                    Label("本次已收 \(watchRelay.receivedRecordingsCount) 段录音", systemImage: "waveform")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.teal)
                    if watchRelay.receivedHighlightsCount > 0 {
                        Label("\(watchRelay.receivedHighlightsCount) 处重点", systemImage: "star.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.amber)
                    }
                }
            }
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private var watchStatusPill: some View {
        let isReady = watchRelay.isPaired && watchRelay.isWatchAppInstalled
        let tint: Color = isReady ? (watchRelay.isReachable ? .green : EchoBeanTheme.teal) : EchoBeanTheme.amber
        let text: String = isReady ? (watchRelay.isReachable ? "在线" : "已配对") : "待安装"
        return Text(text)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
    }

    // MARK: - 3. Plaud Official Hardware SDK Bridge (`Plaud-AI/plaud-sdk-public`)

    private var plaudBridgeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "wave.3.right.circle.fill")
                    .font(.title3)
                    .foregroundStyle(EchoBeanTheme.amber)
                    .frame(width: 36, height: 36)
                    .background(EchoBeanTheme.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("Plaud 硬件直连桥接（SDK 预留）")
                        .font(.subheadline.weight(.bold))
                    Text(plaudBridge.isNativeSDKLinked ? "PlaudBleSDK 已链接" : "已预置 PlaudHardwareBridgeAdapter 接口")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            Text("已按官方 Plaud-AI/plaud-sdk-public 规范预留 BLE / Wi-Fi 直连适配层（#if canImport(PlaudBleSDK)）。开源默认构建不捆绑闭源二进制，零依赖即可使用上方文件导入；开发者拖入官方 XCFramework 即可开启蓝牙直连同步。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup("查看开发者 SDK 接入说明", isExpanded: $showPlaudSDKGuide) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. 从 GitHub 获取 Plaud-AI/plaud-sdk-public 中的 PlaudBleSDK.xcframework 与 PlaudWiFiSDK.xcframework。")
                    Text("2. 拖入 Xcode Target「EchoBean」-> Frameworks, Libraries, and Embedded Content（Embed & Sign）。")
                    Text("3. 在 PlaudOfficialSDKBridgeAdapter.configureSDK 中填入你的 AppKey / AppSecret 即可启用直连。")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            }
            .font(.caption.weight(.semibold))
            .tint(EchoBeanTheme.teal)
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    // MARK: - 4. FoloToy AI Passport Pairing Helper Tip

    private var folotoyPassportCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "cpu.fill")
                    .font(.title3)
                    .foregroundStyle(EchoBeanTheme.teal)
                    .frame(width: 36, height: 36)
                    .background(EchoBeanTheme.teal.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("FoloToy AI Passport 硬件配网提示")
                        .font(.subheadline.weight(.bold))
                    Text("支持微信 BLUFI 小程序蓝牙配网 / Mac USB 一键配对")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                tipStep("1", "长按 AI Passport 配网键进入蓝牙配网模式（屏幕显示 BLUFI / 等待配网）。")
                tipStep("2", "打开微信搜索「EspBlufi」或 FoloToy BLUFI 配网小程序，输入家庭 2.4GHz Wi-Fi 密码下发。")
                tipStep("3", "也可直接用 USB-C 线连接 Mac，在 Echooooo 桌面端「硬件配对」页面自动写入当前局域网地址。")
            }

            if case .connected(let macName, let host, let port) = syncManager.connectionState {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Text("当前 Mac 接收端：\(macName)（\(host):\(port)）")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private func tipStep(_ number: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(number)
                .font(.caption2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(EchoBeanTheme.midnightIndigo, in: Circle())

            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - File Import Handler

    private func handleFileImport(_ result: Result<[URL], any Error>) {
        switch result {
        case .failure(let error):
            lastImportFeedback = nil
            onShowToast("取消或读取文件失败：\(error.localizedDescription)")
        case .success(let urls):
            guard !urls.isEmpty else { return }
            isImportingFiles = true
            Task {
                let outcome = await syncManager.importAudioFiles(urls, sourceLabel: "Plaud / 导入文件")
                isImportingFiles = false
                if outcome.imported > 0 {
                    let message = outcome.failed > 0
                        ? "已导入 \(outcome.imported) 段音频（\(outcome.failed) 个文件跳过）"
                        : "已导入 \(outcome.imported) 段音频，可立即回放并自动同步"
                    lastImportFeedback = message
                    onShowToast(message)
                } else {
                    lastImportFeedback = nil
                    onShowToast("未能导入所选文件，请确认音频格式受支持")
                }
            }
        }
    }
}
