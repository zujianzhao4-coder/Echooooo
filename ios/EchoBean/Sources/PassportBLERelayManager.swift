import CoreBluetooth
import EchoBeanCore
import Foundation
import os

/// Nearby AI Passport v1.5.0 peripheral discovered via BLE 5.0 GATT service `E0B00001-...`.
struct DiscoveredPassport: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let rssi: Int
}

/// Real CoreBluetooth BLE 5.0 relay manager for FoloToy AI Passport v1.5.0.
/// Streams self-decoding IMA-ADPCM 16kHz audio frames in foreground or background (`bluetooth-central`),
/// slices long outdoor sessions cleanly into ~60s `.wav` files in `SyncQueueStore`,
/// and provides 1-tap remote recording & highlight controls.
@MainActor
final class PassportBLERelayManager: ObservableObject {
    enum ConnectionState: Equatable, Sendable {
        case bluetoothUnavailable(String)
        case disconnected
        case scanning
        case connecting(String)
        case connected(String)

        var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }

        var isScanning: Bool {
            if case .scanning = self { return true }
            return false
        }

        var isBusy: Bool {
            switch self {
            case .scanning, .connecting:
                return true
            default:
                return false
            }
        }
    }

    @Published private(set) var connectionState: ConnectionState = .disconnected
    @Published private(set) var isBluetoothPoweredOn: Bool = false
    @Published private(set) var deviceName: String = "AI Passport"
    @Published private(set) var batteryPercent: Int?
    @Published private(set) var firmwareVersion: String?
    @Published private(set) var offlinePendingCount: Int = 0
    @Published private(set) var isRemoteRecording: Bool = false
    @Published private(set) var isReceivingOfflineSlot: Bool = false
    @Published private(set) var isHighlightActive: Bool = false
    @Published private(set) var remoteHighlightCount: Int = 0
    @Published private(set) var liveAudioLevel: Float = 0
    @Published private(set) var activeSessionDurationSec: TimeInterval = 0
    @Published private(set) var lastCompletedSessionDurationSec: TimeInterval = 0
    @Published private(set) var receivedSegmentsCount: Int = 0
    @Published private(set) var discoveredDevices: [DiscoveredPassport] = []
    @Published private(set) var lastEventSummary: String?
    @Published private(set) var lastReceivedAt: Date?
    @Published private(set) var lastErrorMessage: String?

    var isConnected: Bool { connectionState.isConnected }
    var isScanning: Bool { connectionState.isScanning }

    var statusHeadline: String {
        switch connectionState {
        case .connected(let name):
            if isReceivingOfflineSlot {
                return "\(name) 正在传回离线录音"
            }
            if isRemoteRecording {
                return "\(name) 正在蓝牙录音"
            }
            if let bat = batteryPercent {
                return "\(name) 已连接 · 电量 \(bat)%"
            }
            return "\(name) 蓝牙已连接"
        case .connecting(let name):
            return "正在连接 \(name)…"
        case .scanning:
            return "正在扫描附近的 AI Passport…"
        case .disconnected:
            return "AI Passport 蓝牙未连接"
        case .bluetoothUnavailable(let reason):
            return reason
        }
    }

    var statusSubtitle: String {
        switch connectionState {
        case .connected:
            if isReceivingOfflineSlot {
                return "正在通过 BLE 5.0 接收工牌闪存中的离线录音，完成后将自动传给 Mac 转写"
            }
            if isRemoteRecording {
                return "户外实时串流至 iPhone（每 60 秒自动切片落盘，支持锁屏后台录音）"
            }
            if let fw = firmwareVersion, !fw.isEmpty {
                return "固件 v\(fw) · 脱离 Wi-Fi 也可无限时长户外录音并自动同步"
            }
            return "脱离 Wi-Fi 也可无限时长户外录音，每段自动保存至手机并同步 Mac"
        case .connecting:
            return "正在建立 BLE 5.0 音频通道与遥测订阅…"
        case .scanning:
            return "请开启 AI Passport 电源并靠近手机（广播名 \(PassportBLEConstants.advertisedName)）"
        case .disconnected:
            return "打开工牌蓝牙模式即可自动发现并无感回传离线/实时录音"
        case .bluetoothUnavailable:
            return "请在系统「设置 → 蓝牙」中允许 Echooooo 使用蓝牙"
        }
    }

    private let worker: PassportBLEWorker
    private let onRelayUpdated: @MainActor (_ toastMessage: String?) -> Void

    init(
        queueStore: SyncQueueStore,
        onRelayUpdated: @escaping @MainActor (_ toastMessage: String?) -> Void
    ) {
        self.onRelayUpdated = onRelayUpdated
        self.worker = PassportBLEWorker(queueStore: queueStore)
        self.worker.onEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleWorkerEvent(event)
            }
        }
        self.worker.start()
    }

    // MARK: - User Actions

    func startScanning() {
        lastErrorMessage = nil
        worker.startScanning(autoConnectFirst: true)
    }

    func stopScanning() {
        worker.stopScanning()
    }

    func connect(to deviceId: UUID) {
        lastErrorMessage = nil
        worker.connect(to: deviceId)
    }

    func disconnect() {
        worker.disconnect(userInitiated: true)
    }

    @discardableResult
    func startRemoteRecording() -> Bool {
        lastErrorMessage = nil
        guard isConnected && worker.isControlReady else {
            lastErrorMessage = "AI Passport 尚未连接完成，请稍后重试"
            return false
        }
        worker.sendControlCommand(.start)
        return true
    }

    @discardableResult
    func stopRemoteRecording() -> Bool {
        lastErrorMessage = nil
        guard isConnected && worker.isControlReady else {
            lastErrorMessage = "AI Passport 尚未连接完成，请稍后重试"
            return false
        }
        worker.sendControlCommand(.stop)
        return true
    }

    @discardableResult
    func markRemoteHighlight() -> Bool {
        lastErrorMessage = nil
        guard isConnected && worker.isControlReady else {
            lastErrorMessage = "AI Passport 尚未连接完成，请稍后重试"
            return false
        }
        guard isRemoteRecording else {
            lastErrorMessage = "当前工牌未在录音中"
            return false
        }
        worker.sendControlCommand(.highlight)
        isHighlightActive = true
        remoteHighlightCount += 1
        return true
    }

    func requestTelemetryStatus() {
        guard isConnected && worker.isControlReady else { return }
        worker.sendControlCommand(.status)
    }

    @discardableResult
    func triggerOfflineDrain() -> Bool {
        lastErrorMessage = nil
        guard isConnected && worker.isControlReady else {
            lastErrorMessage = "AI Passport 尚未连接完成，请稍后重试"
            return false
        }
        worker.sendControlCommand(.drain)
        return true
    }

    @discardableResult
    func switchToWiFiMode() -> Bool {
        lastErrorMessage = nil
        guard isConnected && worker.isControlReady else {
            lastErrorMessage = "AI Passport 尚未连接完成，请稍后重试"
            return false
        }
        worker.sendControlCommand(.wifiMode)
        return true
    }

    @discardableResult
    func sendWirelessConfig(
        ssid: String?,
        password: String?,
        host: String?,
        port: UInt16?,
        token: String? = nil,
        rebootWiFi: Bool = false
    ) -> Bool {
        lastErrorMessage = nil
        guard isConnected && worker.isControlReady else {
            lastErrorMessage = "AI Passport 尚未连接完成，无法写入无线配置"
            return false
        }
        guard let payload = PassportBLEConstants.setConfigJSONData(
            ssid: ssid,
            password: password,
            host: host,
            port: port,
            token: token,
            rebootWiFi: rebootWiFi
        ) else {
            lastErrorMessage = "无线配置参数格式无效"
            return false
        }
        worker.writeControlPayload(payload, preferWithResponse: true)
        return true
    }

    func ensureAutoDiscovery() {
        worker.ensureAutoDiscovery()
    }

    // MARK: - Worker Event Reducer

    private func handleWorkerEvent(_ event: PassportBLEWorkerEvent) {
        switch event {
        case .bluetoothStateChanged(let poweredOn, let unavailableReason):
            isBluetoothPoweredOn = poweredOn
            if let unavailableReason {
                connectionState = .bluetoothUnavailable(unavailableReason)
                isRemoteRecording = false
                isReceivingOfflineSlot = false
                isHighlightActive = false
                liveAudioLevel = 0
                activeSessionDurationSec = 0
                remoteHighlightCount = 0
            } else if case .bluetoothUnavailable = connectionState {
                connectionState = .disconnected
            }

        case .connectionStateChanged(let state, let name):
            connectionState = state
            if let name, !name.isEmpty {
                deviceName = name
            }
            if !state.isConnected {
                if activeSessionDurationSec > 0 {
                    lastCompletedSessionDurationSec = activeSessionDurationSec
                }
                isRemoteRecording = false
                isReceivingOfflineSlot = false
                isHighlightActive = false
                liveAudioLevel = 0
                activeSessionDurationSec = 0
                remoteHighlightCount = 0
            }

        case .discoveredDevicesUpdated(let devices):
            discoveredDevices = devices

        case .telemetryReceived(let telemetry):
            if let bat = telemetry.batteryPercent {
                batteryPercent = bat
            }
            if let fw = telemetry.firmwareVersion, !fw.isEmpty {
                firmwareVersion = fw
            }
            offlinePendingCount = telemetry.offlinePendingCount
            isRemoteRecording = telemetry.isRecording
            if !telemetry.isRecording && !isReceivingOfflineSlot {
                liveAudioLevel = 0
                isHighlightActive = false
            }

        case .offlineTransferStateChanged(let receiving):
            isReceivingOfflineSlot = receiving
            if !receiving && !isRemoteRecording {
                liveAudioLevel = 0
            }

        case .recordingStateChanged(let recording, let highlightActive):
            if !recording && activeSessionDurationSec > 0 {
                lastCompletedSessionDurationSec = activeSessionDurationSec
            }
            if recording != isRemoteRecording {
                remoteHighlightCount = 0
            }
            isRemoteRecording = recording
            isHighlightActive = highlightActive
            if !recording {
                liveAudioLevel = 0
                activeSessionDurationSec = 0
                remoteHighlightCount = 0
            }

        case .audioMeterUpdated(let level, let durationSec, let highlightActive):
            liveAudioLevel = level
            activeSessionDurationSec = durationSec
            isHighlightActive = highlightActive

        case .segmentSaved(let durationSec, let highlighted):
            receivedSegmentsCount += 1
            lastReceivedAt = Date()
            let durationText = EchoBeanTheme.formatChineseDuration(durationSec)
            let summary = highlighted
                ? "已收 AI Passport 重点录音（\(durationText)）"
                : "已收 AI Passport 蓝牙录音（\(durationText)）"
            lastEventSummary = summary
            lastErrorMessage = nil
            onRelayUpdated(summary)

        case .highlightReceived(let note):
            isHighlightActive = true
            lastReceivedAt = Date()
            let summary = note.isEmpty ? "AI Passport 已标重点" : "AI Passport 重点：\(note)"
            lastEventSummary = summary
            onRelayUpdated(summary)

        case .errorOccurred(let message):
            lastErrorMessage = message
        }
    }
}

// MARK: - Background CoreBluetooth Worker (Strictly Serialized on bleQueue)

private enum PassportBLEWorkerEvent: Sendable {
    case bluetoothStateChanged(poweredOn: Bool, unavailableReason: String?)
    case connectionStateChanged(PassportBLERelayManager.ConnectionState, deviceName: String?)
    case discoveredDevicesUpdated([DiscoveredPassport])
    case telemetryReceived(PassportTelemetry)
    case offlineTransferStateChanged(Bool)
    case recordingStateChanged(recording: Bool, highlightActive: Bool)
    case audioMeterUpdated(level: Float, durationSec: TimeInterval, highlightActive: Bool)
    case segmentSaved(durationSec: TimeInterval, highlighted: Bool)
    case highlightReceived(note: String)
    case errorOccurred(String)
}

private final class PassportBLEWorker: NSObject, @unchecked Sendable {
    private static let lastPeripheralKey = "echobean.passport.ble.last_peripheral_uuid"
    private static let syncedOfflineKeysKey = "echobean.passport.ble.synced_offline_keys.v1"
    private static let serviceCBUUID = CBUUID(string: PassportBLEConstants.serviceUUIDString)
    private static let audioCharCBUUID = CBUUID(string: PassportBLEConstants.audioStreamCharUUIDString)
    private static let controlCharCBUUID = CBUUID(string: PassportBLEConstants.controlWriteCharUUIDString)
    private static let telemetryCharCBUUID = CBUUID(string: PassportBLEConstants.telemetryNotifyCharUUIDString)

    private static let maxSegmentSamples = PassportBLEConstants.defaultSampleRate * 60 // ~60s slice (~1.92 MB)
    private static let maxOfflineSegmentSamples = PassportBLEConstants.defaultSampleRate * 120 // safety cap if BLE sessionEnd drops
    private static let minSegmentSamples = PassportBLEConstants.defaultSampleRate * 3 / 10 // 0.3s minimum

    private let queueStore: SyncQueueStore
    private let bleQueue = DispatchQueue(
        label: "com.echobean.passport.ble.worker",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )

    var onEvent: ((PassportBLEWorkerEvent) -> Void)?

    private var centralManager: CBCentralManager?
    private var peripheralsById: [UUID: CBPeripheral] = [:]
    private var discoveredById: [UUID: DiscoveredPassport] = [:]
    private var activePeripheral: CBPeripheral?
    private var pendingBackgroundReconnectPeripheral: CBPeripheral?
    private var audioCharacteristic: CBCharacteristic?
    private var controlCharacteristic: CBCharacteristic?
    private var telemetryCharacteristic: CBCharacteristic?
    private let controlReadyLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    var isControlReady: Bool {
        controlReadyLock.withLock { $0 }
    }

    private func syncControlReadyLocked() {
        let ready = (activePeripheral?.state == .connected && controlCharacteristic != nil)
        controlReadyLock.withLock { $0 = ready }
    }

    private var shouldAutoConnectFirst = false
    private var userInitiatedDisconnect = false
    private var scanStopWorkItem: DispatchWorkItem?
    private var passiveDiscoveryWorkItem: DispatchWorkItem?
    private var connectTimeoutWorkItem: DispatchWorkItem?

    // Streaming audio session accumulator (bleQueue-confined)
    private var isSessionActive = false
    private var isOfflineTransferSession = false
    private var activeSessionMetadata: PassportSessionMetadata?
    private var lastTelemetryBatteryPct: Int?
    private var lastTelemetryOfflineCount: Int = 0
    private var lastTelemetryFirmwareVersion: String?
    private var lastAudioSeq: UInt16?
    private var syncedOfflineKeysOrder: [String]
    private var syncedOfflineKeys: Set<String>
    private var activeSessionId = ""
    private var segmentStartDate = Date()
    private var pcmBuffer = Data()
    private var segmentSampleCount = 0
    private var sessionTotalSampleCount = 0
    private var segmentHasHighlight = false
    private var segmentHighlightNotes: [String] = []
    private var lastMeterEmitUptime: TimeInterval = 0
    private var sessionStartedUptime: TimeInterval = 0

    init(queueStore: SyncQueueStore) {
        self.queueStore = queueStore
        let savedOffline = UserDefaults.standard.stringArray(forKey: Self.syncedOfflineKeysKey) ?? []
        self.syncedOfflineKeysOrder = savedOffline
        self.syncedOfflineKeys = Set(savedOffline)
        super.init()
    }

    deinit {
        scanStopWorkItem?.cancel()
        passiveDiscoveryWorkItem?.cancel()
        connectTimeoutWorkItem?.cancel()
    }

    func start() {
        bleQueue.async { [weak self] in
            guard let self, self.centralManager == nil else { return }
            self.centralManager = CBCentralManager(
                delegate: self,
                queue: self.bleQueue,
                options: [
                    CBCentralManagerOptionShowPowerAlertKey: false,
                    CBCentralManagerOptionRestoreIdentifierKey: "com.echobean.passport.ble.central",
                ]
            )
        }
    }

    func startScanning(autoConnectFirst: Bool) {
        bleQueue.async { [weak self] in
            self?.startScanningLocked(autoConnectFirst: autoConnectFirst, reportOffError: true)
        }
    }

    func ensureAutoDiscovery() {
        bleQueue.async { [weak self] in
            guard let self, !self.userInitiatedDisconnect, self.activePeripheral == nil,
                  let central = self.centralManager, central.state == .poweredOn, !central.isScanning else {
                return
            }
            self.attemptAutoReconnectOrDiscoverLocked()
        }
    }

    private func startScanningLocked(autoConnectFirst: Bool, reportOffError: Bool) {
        guard let central = centralManager else { return }
        guard central.state == .poweredOn else {
            if reportOffError {
                emit(.errorOccurred("请先开启手机蓝牙后再扫描 AI Passport"))
            }
            return
        }

        userInitiatedDisconnect = false
        shouldAutoConnectFirst = autoConnectFirst

        // Check OS-level already connected peripherals advertising our service first.
        let alreadyConnected = central.retrieveConnectedPeripherals(withServices: [Self.serviceCBUUID])
        if let existing = alreadyConnected.first {
            peripheralsById[existing.identifier] = existing
            connectLocked(to: existing)
            return
        }

        discoveredById.removeAll()
        emit(.discoveredDevicesUpdated([]))
        emit(.connectionStateChanged(.scanning, deviceName: nil))

        central.scanForPeripherals(
            withServices: [Self.serviceCBUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        scanStopWorkItem?.cancel()
        let stopWork = DispatchWorkItem { [weak self] in
            guard let self, let central = self.centralManager else { return }
            if central.isScanning {
                central.stopScan()
                if self.activePeripheral == nil {
                    self.emit(.connectionStateChanged(.disconnected, deviceName: nil))
                    self.reissueBackgroundPendingConnectIfSavedLocked()
                }
            }
        }
        scanStopWorkItem = stopWork
        bleQueue.asyncAfter(deadline: .now() + 18.0, execute: stopWork)
    }

    private func reissueBackgroundPendingConnectIfSavedLocked() {
        guard !userInitiatedDisconnect,
              activePeripheral == nil,
              let central = centralManager,
              central.state == .poweredOn,
              let savedString = UserDefaults.standard.string(forKey: Self.lastPeripheralKey),
              let savedUUID = UUID(uuidString: savedString),
              let peripheral = central.retrievePeripherals(withIdentifiers: [savedUUID]).first else {
            return
        }
        peripheralsById[savedUUID] = peripheral
        pendingBackgroundReconnectPeripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func stopScanning() {
        bleQueue.async { [weak self] in
            guard let self, let central = self.centralManager else { return }
            self.scanStopWorkItem?.cancel()
            self.scanStopWorkItem = nil
            if central.isScanning {
                central.stopScan()
            }
            if self.activePeripheral == nil {
                self.emit(.connectionStateChanged(.disconnected, deviceName: nil))
            }
        }
    }

    func connect(to deviceId: UUID) {
        bleQueue.async { [weak self] in
            guard let self, let central = self.centralManager else { return }
            self.userInitiatedDisconnect = false
            if let peripheral = self.peripheralsById[deviceId]
                ?? central.retrievePeripherals(withIdentifiers: [deviceId]).first {
                self.peripheralsById[deviceId] = peripheral
                self.connectLocked(to: peripheral)
            } else {
                self.emit(.errorOccurred("未找到该 AI Passport 设备，请重新扫描"))
            }
        }
    }

    func disconnect(userInitiated: Bool) {
        bleQueue.async { [weak self] in
            guard let self, let central = self.centralManager else { return }
            self.userInitiatedDisconnect = userInitiated
            self.shouldAutoConnectFirst = false
            self.scanStopWorkItem?.cancel()
            self.passiveDiscoveryWorkItem?.cancel()
            self.connectTimeoutWorkItem?.cancel()
            if central.isScanning {
                central.stopScan()
            }
            self.flushCurrentSegmentLocked(endSession: true)
            if let peripheral = self.activePeripheral {
                central.cancelPeripheralConnection(peripheral)
            }
            if let pendingBg = self.pendingBackgroundReconnectPeripheral {
                central.cancelPeripheralConnection(pendingBg)
                self.pendingBackgroundReconnectPeripheral = nil
            }
            self.activePeripheral = nil
            self.audioCharacteristic = nil
            self.controlCharacteristic = nil
            self.telemetryCharacteristic = nil
            self.syncControlReadyLocked()
            self.emit(.connectionStateChanged(.disconnected, deviceName: nil))
        }
    }

    func sendControlCommand(_ command: PassportBLEConstants.ControlCommand) {
        writeControlPayload(command.jsonData, highlightRequested: command == .highlight, preferWithResponse: false)
    }

    func writeControlPayload(_ payload: Data, highlightRequested: Bool = false, preferWithResponse: Bool = false) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard let peripheral = self.activePeripheral,
                  peripheral.state == .connected,
                  let controlChar = self.controlCharacteristic else {
                self.syncControlReadyLocked()
                self.emit(.errorOccurred("AI Passport 尚未连接完成，请稍后重试"))
                return
            }

            let writeType: CBCharacteristicWriteType
            if preferWithResponse && controlChar.properties.contains(.write) {
                writeType = .withResponse
            } else if controlChar.properties.contains(.write) {
                writeType = .withResponse
            } else if controlChar.properties.contains(.writeWithoutResponse) {
                writeType = .withoutResponse
            } else {
                self.emit(.errorOccurred("AI Passport 控制通道不支持写入"))
                return
            }

            let maxChunk = max(20, peripheral.maximumWriteValueLength(for: writeType))
            var offset = 0
            while offset < payload.count {
                let end = min(offset + maxChunk, payload.count)
                let slice = payload.subdata(in: offset..<end)
                peripheral.writeValue(slice, for: controlChar, type: writeType)
                offset = end
            }

            if highlightRequested && self.isSessionActive {
                self.segmentHasHighlight = true
            }
        }
    }

    // MARK: - Private BLE Helpers (bleQueue only)

    private func emit(_ event: PassportBLEWorkerEvent) {
        onEvent?(event)
    }

    private func connectLocked(to peripheral: CBPeripheral) {
        guard let central = centralManager else { return }
        scanStopWorkItem?.cancel()
        passiveDiscoveryWorkItem?.cancel()
        connectTimeoutWorkItem?.cancel()
        if central.isScanning {
            central.stopScan()
        }
        if let existing = activePeripheral, existing.identifier != peripheral.identifier {
            central.cancelPeripheralConnection(existing)
        }
        if let pendingBg = pendingBackgroundReconnectPeripheral, pendingBg.identifier != peripheral.identifier {
            central.cancelPeripheralConnection(pendingBg)
        }
        pendingBackgroundReconnectPeripheral = nil
        activePeripheral = peripheral
        audioCharacteristic = nil
        controlCharacteristic = nil
        telemetryCharacteristic = nil
        syncControlReadyLocked()
        peripheral.delegate = self
        let displayName = normalizedPeripheralName(peripheral.name)
        emit(.connectionStateChanged(.connecting(displayName), deviceName: displayName))
        central.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: false
        ])

        let targetId = peripheral.identifier
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self, let c = self.centralManager else { return }
            if let current = self.activePeripheral,
               current.identifier == targetId,
               current.state != .connected {
                c.cancelPeripheralConnection(current)
                self.activePeripheral = nil
                self.emit(.connectionStateChanged(.disconnected, deviceName: nil))
            }
        }
        connectTimeoutWorkItem = timeoutWork
        bleQueue.asyncAfter(deadline: .now() + 12.0, execute: timeoutWork)
    }

    private func attemptAutoReconnectSavedPeripheralLocked() {
        attemptAutoReconnectOrDiscoverLocked()
    }

    private func attemptAutoReconnectOrDiscoverLocked() {
        guard !userInitiatedDisconnect,
              activePeripheral == nil,
              let central = centralManager,
              central.state == .poweredOn else {
            return
        }

        if let savedString = UserDefaults.standard.string(forKey: Self.lastPeripheralKey),
           let savedUUID = UUID(uuidString: savedString),
           let peripheral = central.retrievePeripherals(withIdentifiers: [savedUUID]).first {
            peripheralsById[savedUUID] = peripheral
            activePeripheral = peripheral
            peripheral.delegate = self
            // Pending connection wakes automatically in foreground or background when Passport is in range.
            central.connect(peripheral, options: nil)

            // Also probe active broadcasters after 2.5s in case Passport rotated identity or wasn't cached.
            // Clear stale pending `activePeripheral` BEFORE scanning so `didDiscover` auto-connect & timeout work!
            passiveDiscoveryWorkItem?.cancel()
            let fallbackScan = DispatchWorkItem { [weak self] in
                guard let self, let c = self.centralManager, c.state == .poweredOn else { return }
                if self.activePeripheral?.state != .connected && !self.userInitiatedDisconnect {
                    if let pending = self.activePeripheral {
                        c.cancelPeripheralConnection(pending)
                        self.activePeripheral = nil
                    }
                    self.startScanningLocked(autoConnectFirst: true, reportOffError: false)
                }
            }
            passiveDiscoveryWorkItem = fallbackScan
            bleQueue.asyncAfter(deadline: .now() + 2.5, execute: fallbackScan)
            return
        }

        startScanningLocked(autoConnectFirst: true, reportOffError: false)
    }

    private func normalizedPeripheralName(_ rawName: String?) -> String {
        let trimmed = (rawName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == PassportBLEConstants.advertisedName {
            return "AI Passport"
        }
        return trimmed
    }

    // MARK: - Audio Stream Assembly & 60s Slicing (bleQueue only)

    private func handleAudioStreamNotificationLocked(_ data: Data) {
        do {
            let packet = try PassportBLEPacketParser.parseStreamPacket(data)
            switch packet {
            case .sessionStart(_, let flags, let meta):
                if isSessionActive {
                    flushCurrentSegmentLocked(endSession: true)
                }
                startSessionLocked(
                    metadata: meta,
                    initialHighlight: flags.contains(.highlightActive) || (meta.isHighlight == true)
                )
                if meta.batteryPct != nil || meta.firmwareVersion != nil {
                    emit(.telemetryReceived(PassportTelemetry(
                        batteryPercent: meta.batteryPct,
                        isRecording: !meta.isOfflineTransfer,
                        offlinePendingCount: lastTelemetryOfflineCount,
                        firmwareVersion: meta.firmwareVersion
                    )))
                }

            case .audioFrame(let frame):
                if !isSessionActive {
                    startSessionLocked(metadata: nil, initialHighlight: frame.isHighlightActive)
                }
                if let lastSeq = lastAudioSeq, frame.seq == lastSeq {
                    return
                }
                lastAudioSeq = frame.seq
                if frame.isHighlightActive {
                    segmentHasHighlight = true
                }
                guard !frame.pcmSamples.isEmpty else { return }

                let pcmBytes = IMAADPCMDecoder.pcmSamplesToLittleEndianData(frame.pcmSamples)
                pcmBuffer.append(pcmBytes)
                segmentSampleCount += frame.pcmSamples.count
                sessionTotalSampleCount += frame.pcmSamples.count

                let nowUptime = ProcessInfo.processInfo.systemUptime
                if nowUptime - lastMeterEmitUptime >= 0.08 {
                    lastMeterEmitUptime = nowUptime
                    let level = IMAADPCMDecoder.normalizedRMSLevel(samples: frame.pcmSamples)
                    let durationSec = Double(sessionTotalSampleCount) / Double(PassportBLEConstants.defaultSampleRate)
                    emit(.audioMeterUpdated(
                        level: level,
                        durationSec: durationSec,
                        highlightActive: segmentHasHighlight
                    ))
                }

                let segmentLimit = isOfflineTransferSession ? Self.maxOfflineSegmentSamples : Self.maxSegmentSamples
                if segmentSampleCount >= segmentLimit {
                    flushCurrentSegmentLocked(endSession: false)
                }

            case .highlightMark(let evt):
                let trimmedNote = evt.note.trimmingCharacters(in: .whitespacesAndNewlines)
                if isSessionActive {
                    segmentHasHighlight = true
                    if !trimmedNote.isEmpty {
                        segmentHighlightNotes.append(trimmedNote)
                    }
                } else {
                    let highlightItem = HighlightQueueItem(
                        timestamp: Date(),
                        note: trimmedNote.isEmpty ? "AI Passport 蓝牙重点" : trimmedNote
                    )
                    _ = try? queueStore.enqueueHighlight(highlightItem)
                }
                emit(.highlightReceived(note: trimmedNote))

            case .sessionEnd(_, let flags, let meta):
                if meta.isAborted {
                    discardCurrentSegmentLocked(endSession: true)
                    emit(.errorOccurred("AI Passport 离线录音传输中断，已自动保留等待重传"))
                    return
                }
                if flags.contains(.highlightActive) || meta.isHighlight == true {
                    segmentHasHighlight = true
                }
                if let note = meta.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    segmentHighlightNotes.append(note)
                }
                flushCurrentSegmentLocked(endSession: true)
            }
        } catch {
            emit(.errorOccurred(error.localizedDescription))
        }
    }

    private func handleTelemetryNotificationLocked(_ data: Data) {
        guard let telemetry = try? PassportBLEPacketParser.parseTelemetry(data) else { return }
        if let bat = telemetry.batteryPercent {
            lastTelemetryBatteryPct = bat
        }
        if let fw = telemetry.firmwareVersion, !fw.isEmpty {
            lastTelemetryFirmwareVersion = fw
        }
        lastTelemetryOfflineCount = telemetry.offlinePendingCount
        let sessionAge = ProcessInfo.processInfo.systemUptime - sessionStartedUptime
        if !telemetry.isRecording
            && isSessionActive
            && !isOfflineTransferSession
            && sessionAge >= 2.0
            && segmentSampleCount >= Self.minSegmentSamples {
            flushCurrentSegmentLocked(endSession: true)
        }
        emit(.telemetryReceived(telemetry))
    }

    private func startSessionLocked(metadata: PassportSessionMetadata?, initialHighlight: Bool) {
        isSessionActive = true
        sessionStartedUptime = ProcessInfo.processInfo.systemUptime
        activeSessionMetadata = metadata
        let cleaned = (metadata?.sessionId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        activeSessionId = cleaned.isEmpty ? "passport_ble_\(Int(Date().timeIntervalSince1970))" : cleaned
        isOfflineTransferSession = metadata?.isOfflineTransfer ?? cleaned.hasPrefix("offline")
        segmentStartDate = Date()
        pcmBuffer.removeAll(keepingCapacity: true)
        segmentSampleCount = 0
        sessionTotalSampleCount = 0
        segmentHasHighlight = initialHighlight
        segmentHighlightNotes.removeAll()
        if isOfflineTransferSession {
            emit(.offlineTransferStateChanged(true))
        } else {
            emit(.recordingStateChanged(recording: true, highlightActive: initialHighlight))
        }
    }

    private func resetCurrentSegmentBufferLocked(endSession: Bool) {
        pcmBuffer.removeAll(keepingCapacity: !endSession)
        segmentSampleCount = 0
        segmentStartDate = Date()
        segmentHasHighlight = false
        segmentHighlightNotes.removeAll()

        if endSession {
            let wasOffline = isOfflineTransferSession
            isSessionActive = false
            isOfflineTransferSession = false
            activeSessionMetadata = nil
            lastAudioSeq = nil
            sessionTotalSampleCount = 0
            if wasOffline {
                emit(.offlineTransferStateChanged(false))
            }
            emit(.recordingStateChanged(recording: false, highlightActive: false))
        }
    }

    private func discardCurrentSegmentLocked(endSession: Bool) {
        resetCurrentSegmentBufferLocked(endSession: endSession)
    }

    private func finishSessionOnLinkDropLocked() {
        if isOfflineTransferSession {
            discardCurrentSegmentLocked(endSession: true)
        } else {
            flushCurrentSegmentLocked(endSession: true)
        }
    }

    private func flushCurrentSegmentLocked(endSession: Bool) {
        let samplesToWrite = segmentSampleCount
        let pcmToWrite = pcmBuffer
        let recordedAt = segmentStartDate
        let highlighted = segmentHasHighlight
        let notes = segmentHighlightNotes
        let sessionId = activeSessionId
        let meta = activeSessionMetadata
        let wasOffline = isOfflineTransferSession
        let batPct = meta?.batteryPct ?? lastTelemetryBatteryPct
        let fwVer = meta?.firmwareVersion ?? lastTelemetryFirmwareVersion

        resetCurrentSegmentBufferLocked(endSession: endSession)

        let bgTask = OneShotBackgroundTask(name: "EchoBeanBLEFlush")
        defer { bgTask.end() }

        guard samplesToWrite >= Self.minSegmentSamples, !pcmToWrite.isEmpty else {
            return
        }

        let peripheralFallbackId: String = {
            if let uuidStr = activePeripheral?.identifier.uuidString, !uuidStr.isEmpty {
                return "passport-\(uuidStr.prefix(8).lowercased())"
            }
            return "folotoy-passport-01"
        }()
        let trimmedMetaDevId = meta?.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let devId = trimmedMetaDevId.isEmpty ? peripheralFallbackId : trimmedMetaDevId
        var offlineDedupKey: String? = nil
        var extChunkId: String? = nil
        if wasOffline, let seq = meta?.seq {
            let cleanCRC = meta?.crc32?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let dedup = cleanCRC.isEmpty ? "offline_\(devId)_s\(seq)" : "offline_\(devId)_s\(seq)_\(cleanCRC)"
            if syncedOfflineKeys.contains(dedup) {
                return
            }
            offlineDedupKey = dedup
            extChunkId = dedup
        }

        let durationSec = Double(samplesToWrite) / Double(PassportBLEConstants.defaultSampleRate)
        let chunkId = UUID()
        let fileName = "passport_ble_\(chunkId.uuidString.lowercased()).wav"
        let destinationURL = queueStore.audioDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
        let wavData = PassportWAVBuilder.makeWAVData(
            pcmLittleEndianData: pcmToWrite,
            sampleRate: PassportBLEConstants.defaultSampleRate,
            channels: PassportBLEConstants.defaultChannels,
            bitsPerSample: PassportBLEConstants.defaultBitsPerSample
        )

        do {
            try FileManager.default.createDirectory(
                at: queueStore.audioDirectoryURL,
                withIntermediateDirectories: true
            )
            try wavData.write(to: destinationURL, options: [.atomic])

            let resolvedNote = notes.joined(separator: "；")
            let item = ChunkQueueItem(
                chunkId: chunkId,
                fileName: fileName,
                recordedAt: recordedAt,
                durationSec: durationSec,
                savedSilenceSec: 0,
                isHighlight: highlighted,
                highlightNote: resolvedNote,
                deviceName: wasOffline ? "AI Passport · 蓝牙离线同步" : "AI Passport · 蓝牙",
                deviceType: PassportBLEConstants.deviceType,
                sessionId: sessionId.isEmpty ? nil : sessionId,
                sessionLabel: wasOffline ? "AI工牌离线同步 (手机蓝牙)" : "AI Passport · 蓝牙",
                forceTranscribe: true,
                deviceId: devId,
                transport: "ble_relay",
                externalChunkId: extChunkId,
                seq: meta?.seq,
                batteryPct: batPct,
                firmwareVersion: fwVer
            )
            try queueStore.enqueueAudio(item)
            if let offlineDedupKey {
                if syncedOfflineKeys.insert(offlineDedupKey).inserted {
                    syncedOfflineKeysOrder.append(offlineDedupKey)
                }
                if syncedOfflineKeysOrder.count > 500 {
                    let kept = Array(syncedOfflineKeysOrder.suffix(300))
                    syncedOfflineKeysOrder = kept
                    syncedOfflineKeys = Set(kept)
                }
                UserDefaults.standard.set(syncedOfflineKeysOrder, forKey: Self.syncedOfflineKeysKey)
            }
            emit(.segmentSaved(durationSec: durationSec, highlighted: highlighted))
        } catch {
            emit(.errorOccurred("保存 AI Passport 蓝牙录音失败：\(error.localizedDescription)"))
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension PassportBLEWorker: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] else {
            return
        }
        for peripheral in restoredPeripherals {
            peripheralsById[peripheral.identifier] = peripheral
            peripheral.delegate = self
            if activePeripheral == nil || peripheral.state == .connected {
                activePeripheral = peripheral
            }
        }
        if let active = activePeripheral, active.state == .connected {
            let displayName = normalizedPeripheralName(active.name)
            emit(.connectionStateChanged(.connected(displayName), deviceName: displayName))
            active.discoverServices([Self.serviceCBUUID])
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            emit(.bluetoothStateChanged(poweredOn: true, unavailableReason: nil))
            attemptAutoReconnectSavedPeripheralLocked()
        case .poweredOff:
            scanStopWorkItem?.cancel()
            passiveDiscoveryWorkItem?.cancel()
            connectTimeoutWorkItem?.cancel()
            finishSessionOnLinkDropLocked()
            activePeripheral = nil
            pendingBackgroundReconnectPeripheral = nil
            audioCharacteristic = nil
            controlCharacteristic = nil
            telemetryCharacteristic = nil
            syncControlReadyLocked()
            emit(.bluetoothStateChanged(poweredOn: false, unavailableReason: "蓝牙未开启"))
        case .unauthorized:
            scanStopWorkItem?.cancel()
            passiveDiscoveryWorkItem?.cancel()
            connectTimeoutWorkItem?.cancel()
            activePeripheral = nil
            pendingBackgroundReconnectPeripheral = nil
            audioCharacteristic = nil
            controlCharacteristic = nil
            telemetryCharacteristic = nil
            syncControlReadyLocked()
            emit(.bluetoothStateChanged(poweredOn: false, unavailableReason: "未授予蓝牙权限"))
        case .unsupported:
            emit(.bluetoothStateChanged(poweredOn: false, unavailableReason: "当前设备不支持 BLE"))
        case .resetting:
            scanStopWorkItem?.cancel()
            passiveDiscoveryWorkItem?.cancel()
            connectTimeoutWorkItem?.cancel()
            finishSessionOnLinkDropLocked()
            activePeripheral = nil
            pendingBackgroundReconnectPeripheral = nil
            audioCharacteristic = nil
            controlCharacteristic = nil
            telemetryCharacteristic = nil
            syncControlReadyLocked()
            emit(.bluetoothStateChanged(poweredOn: false, unavailableReason: "蓝牙正在重置…"))
        case .unknown:
            emit(.bluetoothStateChanged(poweredOn: false, unavailableReason: nil))
        @unknown default:
            emit(.bluetoothStateChanged(poweredOn: false, unavailableReason: "蓝牙状态暂不可用"))
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let matchesName = (localName == PassportBLEConstants.advertisedName)
            || ((localName ?? "").localizedCaseInsensitiveContains("Passport"))
            || ((localName ?? "").localizedCaseInsensitiveContains("Echooooo"))
        let matchesService = serviceUUIDs.contains(Self.serviceCBUUID)
        guard matchesName || matchesService else { return }

        peripheralsById[peripheral.identifier] = peripheral
        let entry = DiscoveredPassport(
            id: peripheral.identifier,
            name: normalizedPeripheralName(localName),
            rssi: RSSI.intValue
        )
        discoveredById[peripheral.identifier] = entry
        let sorted = discoveredById.values.sorted { $0.rssi > $1.rssi }
        emit(.discoveredDevicesUpdated(sorted))

        if shouldAutoConnectFirst && activePeripheral == nil {
            shouldAutoConnectFirst = false
            connectLocked(to: peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectTimeoutWorkItem?.cancel()
        passiveDiscoveryWorkItem?.cancel()
        scanStopWorkItem?.cancel()
        if central.isScanning {
            central.stopScan()
        }
        pendingBackgroundReconnectPeripheral = nil
        activePeripheral = peripheral
        peripheral.delegate = self
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.lastPeripheralKey)

        let displayName = normalizedPeripheralName(peripheral.name)
        emit(.connectionStateChanged(.connecting(displayName), deviceName: displayName))
        peripheral.discoverServices([Self.serviceCBUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        if pendingBackgroundReconnectPeripheral?.identifier == peripheral.identifier {
            pendingBackgroundReconnectPeripheral = nil
        }
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        connectTimeoutWorkItem?.cancel()
        activePeripheral = nil
        audioCharacteristic = nil
        controlCharacteristic = nil
        telemetryCharacteristic = nil
        syncControlReadyLocked()
        emit(.connectionStateChanged(.disconnected, deviceName: nil))
        if let error {
            emit(.errorOccurred("连接 AI Passport 失败：\(error.localizedDescription)"))
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        if pendingBackgroundReconnectPeripheral?.identifier == peripheral.identifier {
            pendingBackgroundReconnectPeripheral = nil
        }
        guard activePeripheral?.identifier == peripheral.identifier else {
            return
        }
        connectTimeoutWorkItem?.cancel()
        finishSessionOnLinkDropLocked()
        audioCharacteristic = nil
        controlCharacteristic = nil
        telemetryCharacteristic = nil
        activePeripheral = nil
        syncControlReadyLocked()
        emit(.connectionStateChanged(.disconnected, deviceName: nil))

        if !userInitiatedDisconnect && central.state == .poweredOn {
            // Delay reconnect briefly so `ensureAutoDiscovery` / manual scan is not deadlocked immediately.
            passiveDiscoveryWorkItem?.cancel()
            let reconnectWork = DispatchWorkItem { [weak self] in
                guard let self, !self.userInitiatedDisconnect, self.activePeripheral == nil else { return }
                self.attemptAutoReconnectOrDiscoverLocked()
            }
            passiveDiscoveryWorkItem = reconnectWork
            bleQueue.asyncAfter(deadline: .now() + 2.0, execute: reconnectWork)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension PassportBLEWorker: CBPeripheralDelegate {
    private func failServiceDiscoveryAndDisconnectLocked(peripheral: CBPeripheral, message: String) {
        emit(.errorOccurred(message))
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        connectTimeoutWorkItem?.cancel()
        audioCharacteristic = nil
        controlCharacteristic = nil
        telemetryCharacteristic = nil
        activePeripheral = nil
        syncControlReadyLocked()
        centralManager?.cancelPeripheralConnection(peripheral)
        emit(.connectionStateChanged(.disconnected, deviceName: nil))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        if let error {
            failServiceDiscoveryAndDisconnectLocked(
                peripheral: peripheral,
                message: "发现蓝牙服务失败：\(error.localizedDescription)"
            )
            return
        }
        guard let targetService = peripheral.services?.first(where: { $0.uuid == Self.serviceCBUUID }) else {
            failServiceDiscoveryAndDisconnectLocked(
                peripheral: peripheral,
                message: "未发现 AI Passport 音频服务，已断开连接"
            )
            return
        }
        peripheral.discoverCharacteristics(
            [Self.audioCharCBUUID, Self.controlCharCBUUID, Self.telemetryCharCBUUID],
            for: targetService
        )
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: (any Error)?
    ) {
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        if let error {
            failServiceDiscoveryAndDisconnectLocked(
                peripheral: peripheral,
                message: "发现蓝牙特征失败：\(error.localizedDescription)"
            )
            return
        }
        guard let characteristics = service.characteristics, !characteristics.isEmpty else {
            failServiceDiscoveryAndDisconnectLocked(
                peripheral: peripheral,
                message: "AI Passport 特征通道不可用，已断开连接"
            )
            return
        }
        for char in characteristics {
            switch char.uuid {
            case Self.audioCharCBUUID:
                audioCharacteristic = char
                peripheral.setNotifyValue(true, for: char)
            case Self.controlCharCBUUID:
                controlCharacteristic = char
            case Self.telemetryCharCBUUID:
                telemetryCharacteristic = char
                peripheral.setNotifyValue(true, for: char)
            default:
                break
            }
        }

        guard audioCharacteristic != nil && controlCharacteristic != nil else {
            failServiceDiscoveryAndDisconnectLocked(
                peripheral: peripheral,
                message: "AI Passport 缺少必需音频/控制特征，已断开连接"
            )
            return
        }

        syncControlReadyLocked()
        let displayName = normalizedPeripheralName(peripheral.name)
        emit(.connectionStateChanged(.connected(displayName), deviceName: displayName))

        // Request an initial telemetry snapshot (battery / fw / rec state) once control characteristic is ready.
        if let controlChar = controlCharacteristic {
            let writeType: CBCharacteristicWriteType = controlChar.properties.contains(.write)
                ? .withResponse
                : .withoutResponse
            peripheral.writeValue(PassportBLEConstants.ControlCommand.status.jsonData, for: controlChar, type: writeType)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        if let error {
            emit(.errorOccurred("发送蓝牙指令失败：\(error.localizedDescription)"))
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        if let error {
            emit(.errorOccurred("读取蓝牙数据异常：\(error.localizedDescription)"))
            return
        }
        guard let value = characteristic.value, !value.isEmpty else { return }
        switch characteristic.uuid {
        case Self.audioCharCBUUID:
            handleAudioStreamNotificationLocked(value)
        case Self.telemetryCharCBUUID:
            handleTelemetryNotificationLocked(value)
        default:
            break
        }
    }
}
