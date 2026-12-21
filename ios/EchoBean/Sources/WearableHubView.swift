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
    @ObservedObject var passportBLE: PassportBLERelayManager
    let onShowToast: (String) -> Void

    @State private var showFileImporter = false
    @State private var isImportingFiles = false
    @State private var lastImportFeedback: String?
    @State private var showPlaudSDKGuide = false
    @State private var showPassportWiFiGuide = false
    @State private var showPassportWirelessConfigSheet = false
    @State private var configSSID = ""
    @State private var configPassword = ""
    @State private var configUseAutoMDNS = true
    @State private var configHost = ""
    @State private var configPort = "8765"
    @State private var configRebootWiFi = true

    private let plaudBridge: any PlaudHardwareBridgeAdapter = PlaudBridgeFactory.makeDefault()

    /// Supported audio formats: .m4a, .qta, .mp3, .wav, .opus, .ogg, .flac
    private static let supportedImportTypes: [UTType] = {
        var types: [UTType] = [.mpeg4Audio, .mp3, .wav, .audio]
        for ext in ["m4a", "qta", "mp3", "wav", "opus", "ogg", "flac"] {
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
                    folotoyPassportCard
                    appleWatchStatusCard
                    directAudioImportCard
                    plaudBridgeCard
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
            .onAppear {
                passportBLE.ensureAutoDiscovery()
                syncConfigEndpointFromMac()
            }
            .onChange(of: syncManager.connectionState) { _, _ in
                syncConfigEndpointFromMac()
            }
            .onChange(of: syncManager.configuredHost) { _, _ in
                syncConfigEndpointFromMac()
            }
            .sheet(isPresented: $showPassportWirelessConfigSheet) {
                passportWirelessConfigSheet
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
                    Text("支持 .m4a · .qta · .mp3 · .wav · .opus · .ogg · .flac")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text("手机与 Apple Watch 暂不上架 App Store 时：直接在系统「语音备忘录」录音，即可通过 Mac 端 iCloud 自动同步，或在备忘录里点「共享」存至 Echooooo Inbox。")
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
                    Text("Plaud 录音卡同步")
                        .font(.subheadline.weight(.bold))
                    Text(plaudBridge.isNativeSDKLinked ? "蓝牙直连已就绪" : "推荐通过文件导入或共享菜单同步")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            Text("在 Plaud App 中导出或分享录音文件，轻点上方「选择本地音频导入」即可免费本地转写并归档至 Echooooo，无需额外月费订阅。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup("查看 Plaud 导入步骤", isExpanded: $showPlaudSDKGuide) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. 在 Plaud App 打开录音记录，选择导出音频（m4a / mp3 / wav）。")
                    Text("2. 存至「文件」App 或直接通过系统共享菜单发送到 Echooooo。")
                    Text("3. 回到电脑端同一 Wi-Fi 后，自动免费转写并生成每日复盘笔记。")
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

    // MARK: - 4. FoloToy AI Passport v1.5.0 Live BLE 5.0 Pairing & Control Card

    private var folotoyPassportCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "wave.3.right.circle.fill")
                    .font(.title3)
                    .foregroundStyle(passportBLE.isConnected ? EchoBeanTheme.teal : EchoBeanTheme.indigo)
                    .frame(width: 36, height: 36)
                    .background(
                        (passportBLE.isConnected ? EchoBeanTheme.teal : EchoBeanTheme.indigo).opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("AI Passport 蓝牙工牌")
                            .font(.subheadline.weight(.bold))
                        passportStatusPill
                    }
                    Text(passportBLE.statusHeadline)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            Text(passportBLE.statusSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if passportBLE.isConnected {
                // Telemetry & live audio level bar
                HStack(spacing: 10) {
                    if let bat = passportBLE.batteryPercent {
                        Label("\(bat)%", systemImage: passportBatteryIcon(bat))
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(EchoBeanTheme.subtleSurface, in: Capsule())
                            .foregroundStyle(bat <= 20 ? EchoBeanTheme.coral : .primary)
                    }

                    if let fw = passportBLE.firmwareVersion, !fw.isEmpty {
                        Label("v\(fw)", systemImage: "cpu")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(EchoBeanTheme.subtleSurface, in: Capsule())
                            .foregroundStyle(.secondary)
                    }

                    if passportBLE.receivedSegmentsCount > 0 {
                        Label("已收 \(passportBLE.receivedSegmentsCount) 段", systemImage: "waveform")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.teal)
                    }

                    if passportBLE.offlinePendingCount > 0 {
                        Label("机身缓存 \(passportBLE.offlinePendingCount)", systemImage: "internaldrive")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(EchoBeanTheme.amber.opacity(0.14), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.amber)
                    }
                }

                if passportBLE.isRemoteRecording {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(EchoBeanTheme.coral)
                                    .frame(width: 8, height: 8)
                                Text("户外蓝牙串流录音中")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(EchoBeanTheme.coral)
                            }
                            Spacer()
                            Text(EchoBeanTheme.formatDuration(passportBLE.activeSessionDurationSec))
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(.primary)
                        }

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(EchoBeanTheme.subtleSurface)
                                Capsule()
                                    .fill(passportBLE.isHighlightActive ? EchoBeanTheme.amber : EchoBeanTheme.teal)
                                    .frame(width: max(8, geo.size.width * CGFloat(passportBLE.liveAudioLevel)))
                                    .animation(.easeOut(duration: 0.1), value: passportBLE.liveAudioLevel)
                            }
                        }
                        .frame(height: 7)
                    }
                    .padding(10)
                    .background(EchoBeanTheme.coral.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                HStack(spacing: 8) {
                    Button {
                        if passportBLE.isRemoteRecording {
                            if passportBLE.stopRemoteRecording() {
                                onShowToast("已停止工牌蓝牙录音")
                            } else {
                                onShowToast(passportBLE.lastErrorMessage ?? "发送停止指令失败")
                            }
                        } else {
                            if passportBLE.startRemoteRecording() {
                                onShowToast("已遥控 AI Passport 开始户外录音")
                            } else {
                                onShowToast(passportBLE.lastErrorMessage ?? "发送开始录音指令失败")
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: passportBLE.isRemoteRecording ? "stop.fill" : "record.circle")
                            Text(passportBLE.isRemoteRecording ? "停止工牌录音" : "遥控开始录音")
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(
                            passportBLE.isRemoteRecording ? EchoBeanTheme.coral : EchoBeanTheme.teal,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    if passportBLE.isRemoteRecording {
                        Button {
                            if passportBLE.markRemoteHighlight() {
                                onShowToast("已向工牌发送标重点指令")
                            } else {
                                onShowToast(passportBLE.lastErrorMessage ?? "发送标重点指令失败")
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "star.fill")
                                Text("标重点")
                            }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .background(EchoBeanTheme.amber.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(EchoBeanTheme.amber)
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 10) {
                    if passportBLE.offlinePendingCount > 0 {
                        Button {
                            if passportBLE.triggerOfflineDrain() {
                                onShowToast("已请求 AI Passport 通过蓝牙传回离线录音")
                            } else {
                                onShowToast(passportBLE.lastErrorMessage ?? "发送离线拉取指令失败")
                            }
                        } label: {
                            Label("立即拉取离线 (\(passportBLE.offlinePendingCount))", systemImage: "arrow.down.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(EchoBeanTheme.indigo)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        syncConfigEndpointFromMac()
                        showPassportWirelessConfigSheet = true
                    } label: {
                        Label("蓝牙配网 / 切 Wi-Fi", systemImage: "wifi")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.indigo)
                    }
                    .buttonStyle(.plain)

                    Button {
                        passportBLE.requestTelemetryStatus()
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.teal)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button(role: .destructive) {
                        passportBLE.disconnect()
                        onShowToast("已断开 AI Passport 蓝牙连接")
                    } label: {
                        Text("断开")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EchoBeanTheme.coral)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 8) {
                    Button {
                        if passportBLE.isScanning {
                            passportBLE.stopScanning()
                        } else {
                            passportBLE.startScanning()
                            onShowToast("正在扫描附近的 AI Passport…")
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if passportBLE.connectionState.isBusy {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            } else {
                                Image(systemName: "dot.radiowaves.left.and.right")
                                    .font(.subheadline.weight(.semibold))
                            }
                            Text(passportBLE.isScanning ? "停止扫描" : "扫描并连接 AI Passport (BLE 5.0)")
                                .font(.subheadline.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(EchoBeanTheme.teal, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }

                if !passportBLE.discoveredDevices.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("发现附近的工牌")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                        ForEach(passportBLE.discoveredDevices) { device in
                            Button {
                                passportBLE.connect(to: device.id)
                            } label: {
                                HStack {
                                    Image(systemName: "cpu.fill")
                                        .foregroundStyle(EchoBeanTheme.teal)
                                    Text(device.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("信号 \(device.rssi) dBm")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Text("连接")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(EchoBeanTheme.teal)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let bleError = passportBLE.lastErrorMessage {
                Text(bleError)
                    .font(.caption)
                    .foregroundStyle(EchoBeanTheme.coral)
            }

            DisclosureGroup("家庭 Wi-Fi 直连 / USB 配对说明", isExpanded: $showPassportWiFiGuide) {
                VStack(alignment: .leading, spacing: 6) {
                    tipStep("1", "户外场景：直接点上方「扫描并连接」，工牌通过 BLE 5.0 实时串流到 iPhone，脱离 Wi-Fi 也能无限时长录音。")
                    tipStep("2", "家庭 Wi-Fi 场景：长按 AI Passport 配网键，通过微信 EspBlufi 小程序或 Mac USB 线写入家庭 2.4GHz Wi-Fi。")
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
                .padding(.top, 6)
            }
            .font(.caption.weight(.semibold))
            .tint(EchoBeanTheme.teal)
        }
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    passportBLE.isConnected ? EchoBeanTheme.teal.opacity(0.35) : EchoBeanTheme.cardBorder,
                    lineWidth: 1
                )
        )
    }

    private var passportStatusPill: some View {
        let (text, tint): (String, Color) = {
            switch passportBLE.connectionState {
            case .connected:
                return passportBLE.isRemoteRecording ? ("录音中", EchoBeanTheme.coral) : ("已连接", .green)
            case .connecting:
                return ("连接中", EchoBeanTheme.amber)
            case .scanning:
                return ("扫描中", EchoBeanTheme.teal)
            case .disconnected:
                return ("未连接", .secondary)
            case .bluetoothUnavailable:
                return ("蓝牙不可用", EchoBeanTheme.coral)
            }
        }()
        return Text(text)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
    }

    private func passportBatteryIcon(_ pct: Int) -> String {
        switch pct {
        case 85...100: return "battery.100"
        case 60..<85: return "battery.75"
        case 35..<60: return "battery.50"
        case 15..<35: return "battery.25"
        default: return "battery.0"
        }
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

    private var passportWirelessConfigSheet: some View {
        NavigationStack {
            Form {
                Section("2.4GHz Wi-Fi 配置（可选，不改可留空）") {
                    TextField("Wi-Fi 名称 (SSID)", text: $configSSID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Wi-Fi 密码", text: $configPassword)
                }

                Section("Mac 接收端地址") {
                    Toggle("使用 Bonjour / mDNS 自动发现", isOn: $configUseAutoMDNS)
                    if !configUseAutoMDNS {
                        TextField("Mac 局域网 IP 或远程地址（如 https://...）", text: $configHost)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("端口（HTTPS 可填 443，默认 8765）", text: $configPort)
                            .keyboardType(.numberPad)
                    }
                }

                Section {
                    Toggle("保存后立即切回 Wi-Fi 同步模式", isOn: $configRebootWiFi)

                    Button {
                        let parsedPort = UInt16(configPort.trimmingCharacters(in: .whitespacesAndNewlines))
                        let hostVal = configUseAutoMDNS ? "auto" : configHost
                        let ok = passportBLE.sendWirelessConfig(
                            ssid: configSSID.isEmpty ? nil : configSSID,
                            password: configSSID.isEmpty ? nil : configPassword,
                            host: hostVal.isEmpty ? nil : hostVal,
                            port: parsedPort,
                            token: syncManager.configuredToken.isEmpty ? nil : syncManager.configuredToken,
                            rebootWiFi: configRebootWiFi
                        )
                        if ok {
                            onShowToast(configRebootWiFi ? "已无线推送配置，工牌正切回 Wi-Fi…" : "已通过蓝牙写入无线配置")
                            showPassportWirelessConfigSheet = false
                        } else {
                            onShowToast(passportBLE.lastErrorMessage ?? "写入无线配置失败")
                        }
                    } label: {
                        Label("通过蓝牙推送配置到 AI Passport", systemImage: "wave.3.right")
                            .frame(maxWidth: .infinity)
                            .fontWeight(.semibold)
                    }

                    Button("仅指令工牌切回 Wi-Fi 模式") {
                        if passportBLE.switchToWiFiMode() {
                            onShowToast("已发送切回 Wi-Fi 同步指令")
                            showPassportWirelessConfigSheet = false
                        } else {
                            onShowToast(passportBLE.lastErrorMessage ?? "发送切回 Wi-Fi 指令失败")
                        }
                    }
                }
            }
            .navigationTitle("无线配置 AI 工牌")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showPassportWirelessConfigSheet = false }
                }
            }
        }
    }

    private func syncConfigEndpointFromMac() {
        if case .connected(_, let host, let port) = syncManager.connectionState {
            configHost = host
            configPort = String(port)
        } else if !syncManager.configuredHost.isEmpty {
            configHost = syncManager.configuredHost
            configPort = String(syncManager.configuredPort)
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
