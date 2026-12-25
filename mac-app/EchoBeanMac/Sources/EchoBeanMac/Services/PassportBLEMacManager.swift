import Combine
import CoreBluetooth
import EchoBeanCore
import Foundation

/// Direct Mac CoreBluetooth manager for FoloToy AI Passport (`Echooooo-Passport`).
/// Discovers the Passport automatically, receives live BLE ADPCM audio and 5MB Flash offline slots,
/// decodes them via `EchoBeanCore`, and supports remote control + wireless Wi-Fi/Mac provisioning over BLE.
@MainActor
final class PassportBLEMacManager: ObservableObject {
    enum ConnectionState: Equatable {
        case idle
        case scanning
        case connecting(String)
        case connected(String)
        case poweredOff
        case unauthorized
        case unsupported

        var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }

        var displayTitle: String {
            switch self {
            case .idle: return "未连接"
            case .scanning: return "蓝牙自动发现中…"
            case .connecting(let name): return "正在连接 \(name)…"
            case .connected(let name): return "蓝牙已连 · \(name)"
            case .poweredOff: return "Mac 蓝牙未开启"
            case .unauthorized: return "请在系统设置授权蓝牙"
            case .unsupported: return "当前设备不支持蓝牙"
            }
        }
    }

    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var connectionState: ConnectionState = .idle
    @Published private(set) var isPassportConnected: Bool = false
    @Published private(set) var isSubscribedToAudio: Bool = false
    @Published private(set) var peripheralName: String = ""
    @Published private(set) var connectedPeripheralIdentifier: String = ""
    @Published private(set) var telemetry: PassportTelemetry?

    var resolvedDeviceId: String {
        let cleanId = connectedPeripheralIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanId.isEmpty {
            return "passport-\(cleanId.prefix(8).lowercased())"
        }
        return "folotoy-passport-01"
    }
    @Published private(set) var isDeviceRecording: Bool = false
    @Published private(set) var isReceivingOfflineSlot: Bool = false
    @Published private(set) var offlineSyncedCount: Int = 0
    @Published private(set) var syncedLiveCount: Int = 0
    @Published private(set) var statusMessage: String = "等待蓝牙发现 Echooooo-Passport…"
    struct NearbyPlaudBLEDevice: Identifiable, Equatable, Sendable {
        var id: String
        let name: String
        let rssi: Int
        let lastSeen: Date
    }

    @Published private(set) var liveAudioLevel: Float = 0
    @Published private(set) var lastError: String?
    @Published private(set) var lastConfigPushMessage: String?
    @Published private(set) var nearbyPlaudDevices: [NearbyPlaudBLEDevice] = []
    @Published private(set) var isScanningPlaudNearby: Bool = false

    var onCompletedWAVChunk: ((_ wavData: Data, _ durationSec: TimeInterval, _ isHighlight: Bool, _ highlightNote: String, _ deviceName: String, _ metadata: PassportSessionMetadata?) async -> Bool)?
    var onTelemetryUpdated: ((_ telemetry: PassportTelemetry, _ deviceName: String) async -> Void)?

    private static let syncedOfflineKeysDefaultsKey = "echobean.mac.ble.syncedOfflineKeys.v1"

    private let session: PassportBLEMacSession
    private var syncedOfflineKeys: Set<String>
    private var lastSyncedOfflineTotal: Int = 0

    init() {
        let savedKeys = UserDefaults.standard.stringArray(forKey: Self.syncedOfflineKeysDefaultsKey) ?? []
        self.syncedOfflineKeys = Set(savedKeys)

        let session = PassportBLEMacSession()
        self.session = session

        session.onStateEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleSessionEvent(event)
            }
        }
    }

    func start() {
        session.start()
    }

    /// Cold-start safe BLE activation: checks `CBManager.authorization` without instantiating
    /// `CBCentralManager` (which triggers a macOS Bluetooth TCC popup on `.notDetermined`).
    /// Starts automatically only when Bluetooth is already authorized or a Passport was previously paired.
    func startIfAuthorizedOrPaired() {
        let auth = CBManager.authorization
        let hasPairedPassport = !(UserDefaults.standard.string(forKey: PassportBLEMacSession.savedPeripheralKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        switch auth {
        case .allowedAlways:
            start()
        case .denied, .restricted:
            bluetoothState = .unauthorized
            connectionState = .unauthorized
            statusMessage = "请在“系统设置 -> 隐私与安全性 -> 蓝牙”允许 Echooooo"
        case .notDetermined:
            if hasPairedPassport {
                start()
            } else {
                connectionState = .idle
                statusMessage = "按需启用蓝牙：连接或扫描 AI 工牌时自动开启"
            }
        @unknown default:
            break
        }
    }

    func stop() {
        session.stop()
    }

    func rescanNow() {
        lastError = nil
        session.rescanNow()
    }

    func scanNearbyPlaudDevices(durationSec: TimeInterval = 6.0) {
        lastError = nil
        isScanningPlaudNearby = true
        session.scanNearbyPlaudDevices(durationSec: durationSec)
    }

    func disconnect() {
        session.disconnect()
    }

    func startRecording() {
        session.sendCommand(.start)
    }

    func stopRecording() {
        session.sendCommand(.stop)
    }

    func markHighlight() {
        session.sendCommand(.highlight)
    }

    func requestStatus() {
        session.sendCommand(.status)
    }

    func triggerOfflineDrain() {
        session.sendCommand(.drain)
        statusMessage = "已请求 AI 工牌通过蓝牙传回离线录音…"
    }

    func switchToWiFiMode() {
        session.sendCommand(.wifiMode)
        lastConfigPushMessage = "已指令 AI 工牌切换回 Wi-Fi 同步模式…"
    }

    func pushWirelessConfig(
        ssid: String?,
        password: String?,
        host: String?,
        port: UInt16?,
        token: String? = nil,
        rebootWiFi: Bool = false
    ) -> Bool {
        guard let data = PassportBLEConstants.setConfigJSONData(
            ssid: ssid,
            password: password,
            host: host,
            port: port,
            token: token,
            rebootWiFi: rebootWiFi
        ) else {
            lastError = "无法编码无线配置参数"
            return false
        }
        guard isPassportConnected else {
            lastError = "工牌蓝牙未就绪，无法推送配置"
            return false
        }
        session.writeControlDataAsync(data)
        lastError = nil
        lastConfigPushMessage = rebootWiFi
            ? "已通过蓝牙推送 Wi-Fi 与 Mac 地址，工牌正在切换 Wi-Fi 同步…"
            : "已通过蓝牙保存 Wi-Fi 与 Mac 地址到工牌"
        return true
    }

    func isOfflineSegmentAlreadySynced(metadata: PassportSessionMetadata?) -> Bool {
        guard let key = offlineDedupKey(for: metadata) else { return false }
        return syncedOfflineKeys.contains(key)
    }

    func markOfflineSegmentSynced(metadata: PassportSessionMetadata?) {
        guard let key = offlineDedupKey(for: metadata) else { return }
        syncedOfflineKeys.insert(key)
        if syncedOfflineKeys.count > 500 {
            let trimmed = Array(syncedOfflineKeys.suffix(300))
            syncedOfflineKeys = Set(trimmed)
        }
        UserDefaults.standard.set(Array(syncedOfflineKeys), forKey: Self.syncedOfflineKeysDefaultsKey)
    }

    private func offlineDedupKey(for metadata: PassportSessionMetadata?) -> String? {
        guard let metadata, metadata.isOfflineTransfer, let seq = metadata.seq else { return nil }
        let cleanCRC = metadata.crc32?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return cleanCRC.isEmpty ? "offline_s\(seq)" : "offline_s\(seq)_\(cleanCRC)"
    }

    private func handleSessionEvent(_ event: PassportBLEMacSession.Event) {
        switch event {
        case .bluetoothState(let state):
            bluetoothState = state
            switch state {
            case .poweredOff:
                connectionState = .poweredOff
                statusMessage = "Mac 蓝牙未开启"
                resetConnectedFlags()
            case .unauthorized:
                connectionState = .unauthorized
                statusMessage = "请在“系统设置 -> 隐私与安全性 -> 蓝牙”允许 Echooooo"
                resetConnectedFlags()
            case .unsupported:
                connectionState = .unsupported
                statusMessage = "当前 Mac 不支持低功耗蓝牙"
                resetConnectedFlags()
            case .poweredOn:
                if !isPassportConnected {
                    connectionState = .scanning
                    statusMessage = "正在蓝牙自动发现 Echooooo-Passport…"
                }
            default:
                break
            }

        case .scanning(let active):
            if active && !isPassportConnected && bluetoothState == .poweredOn {
                connectionState = .scanning
                statusMessage = "正在扫描附近的 Echooooo-Passport…"
            }

        case .connecting(let name):
            connectionState = .connecting(name)
            peripheralName = name
            statusMessage = "正在连接 \(name)…"

        case .connected(let name, let identifier, let subscribed):
            isPassportConnected = true
            isSubscribedToAudio = subscribed
            peripheralName = name
            connectedPeripheralIdentifier = identifier
            connectionState = .connected(name)
            lastError = nil
            statusMessage = subscribed
                ? "蓝牙已连 · 可直接同步离线闪存与实时录音"
                : "蓝牙已连接，正在订阅音频通道…"

        case .controlWriteFailed(let message):
            lastError = message

        case .disconnected(let message):
            resetConnectedFlags()
            lastError = message
            connectionState = bluetoothState == .poweredOn ? .scanning : connectionState
            statusMessage = message ?? "AI 工牌蓝牙已断开，继续自动监测…"

        case .telemetry(let t):
            telemetry = t
            isDeviceRecording = t.isRecording
            let devName = peripheralName.isEmpty ? PassportBLEConstants.advertisedName : peripheralName
            if t.offlinePendingCount > 0 && isSubscribedToAudio {
                statusMessage = "蓝牙同步中 · 工牌闪存待传 \(t.offlinePendingCount) 段"
            } else if isPassportConnected && isSubscribedToAudio {
                if let bat = t.batteryPercent {
                    statusMessage = "蓝牙直连就绪 · 电量 \(bat)%"
                } else {
                    statusMessage = "蓝牙直连就绪"
                }
            }
            Task { [weak self] in
                await self?.onTelemetryUpdated?(t, devName)
            }

        case .audioLevel(let level):
            liveAudioLevel = level

        case .discoveredPlaud(let uuid, let name, let rssi):
            let item = NearbyPlaudBLEDevice(id: uuid, name: name, rssi: rssi, lastSeen: Date())
            if let idx = nearbyPlaudDevices.firstIndex(where: { $0.id == uuid }) {
                nearbyPlaudDevices[idx] = item
            } else {
                nearbyPlaudDevices.append(item)
            }

        case .plaudScanFinished:
            isScanningPlaudNearby = false

        case .sessionStarted(let isOffline, let pendingOfflineCount):
            isReceivingOfflineSlot = isOffline
            if isOffline {
                statusMessage = "正在通过蓝牙接收离线闪存录音（待传 \(pendingOfflineCount) 段）…"
            } else {
                isDeviceRecording = true
                statusMessage = "AI 工牌正在通过蓝牙实时传输录音…"
            }

        case .sessionEnded(let isOffline):
            isReceivingOfflineSlot = false
            if !isOffline {
                isDeviceRecording = false
            }

        case .completedWAV(let wavData, let durationSec, let isHighlight, let highlightNote, let metadata):
            let devName = peripheralName.isEmpty ? PassportBLEConstants.advertisedName : peripheralName
            let isOffline = metadata?.isOfflineTransfer ?? false
            if isOffline && isOfflineSegmentAlreadySynced(metadata: metadata) {
                statusMessage = "跳过已同步的离线片段 s\(metadata?.seq ?? 0)"
                return
            }
            Task { [weak self] in
                guard let self else { return }
                let ok = await self.onCompletedWAVChunk?(
                    wavData,
                    durationSec,
                    isHighlight,
                    highlightNote,
                    devName,
                    metadata
                ) ?? false
                if ok {
                    if isOffline {
                        self.markOfflineSegmentSynced(metadata: metadata)
                        self.offlineSyncedCount += 1
                        self.lastSyncedOfflineTotal += 1
                        self.statusMessage = "已通过蓝牙同步 \(self.lastSyncedOfflineTotal) 段离线录音"
                    } else {
                        self.syncedLiveCount += 1
                        self.statusMessage = "蓝牙实时录音已送达并开始转写"
                    }
                } else {
                    self.lastError = "蓝牙音频送入本地引擎失败"
                }
            }
        }
    }

    private func resetConnectedFlags() {
        isPassportConnected = false
        isSubscribedToAudio = false
        connectedPeripheralIdentifier = ""
        isDeviceRecording = false
        isReceivingOfflineSlot = false
        liveAudioLevel = 0
    }
}

// MARK: - Isolated Background CoreBluetooth Session

private final class PassportBLEMacSession: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    enum Event: Sendable {
        case bluetoothState(CBManagerState)
        case scanning(Bool)
        case connecting(String)
        case connected(String, String, Bool)
        case disconnected(String?)
        case controlWriteFailed(String)
        case telemetry(PassportTelemetry)
        case audioLevel(Float)
        case discoveredPlaud(String, String, Int)
        case plaudScanFinished
        case sessionStarted(isOffline: Bool, pendingCount: Int)
        case sessionEnded(isOffline: Bool)
        case completedWAV(Data, TimeInterval, Bool, String, PassportSessionMetadata?)
    }

    static let savedPeripheralKey = "echobean.mac.ble.lastPeripheralUUID.v1"
    private static let serviceUUID = CBUUID(string: PassportBLEConstants.serviceUUIDString)
    private static let plaudServiceUUID1 = CBUUID(string: "504C")
    private static let plaudServiceUUID2 = CBUUID(string: "1910")
    private static let audioCharUUID = CBUUID(string: PassportBLEConstants.audioStreamCharUUIDString)
    private static let ctrlCharUUID = CBUUID(string: PassportBLEConstants.controlWriteCharUUIDString)
    private static let telemCharUUID = CBUUID(string: PassportBLEConstants.telemetryNotifyCharUUIDString)

    private static let sampleRate = Double(PassportBLEConstants.defaultSampleRate)
    private static let maxSegmentSamples = PassportBLEConstants.defaultSampleRate * 60
    private static let maxOfflineSegmentSamples = PassportBLEConstants.defaultSampleRate * 120

    var onStateEvent: ((Event) -> Void)?

    private let bleQueue = DispatchQueue(
        label: "com.echobean.mac.passport.ble.session",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    private var lastMeterEmitUptime: TimeInterval = 0
    private var centralManager: CBCentralManager?
    private var connectedPeripheral: CBPeripheral?
    private var audioChar: CBCharacteristic?
    private var ctrlChar: CBCharacteristic?
    private var telemChar: CBCharacteristic?

    private var activeStarted = false
    private var reconnectWorkItem: DispatchWorkItem?
    private var rescanTimer: DispatchSourceTimer?
    private var statusPollTimer: DispatchSourceTimer?

    private var activeSamples: [Int16] = []
    private var activeSessionMetadata: PassportSessionMetadata?
    private var activeIsHighlight = false
    private var activeHighlightNote = ""
    private var latestTelemetry: PassportTelemetry?
    private var expectedAudioSeq: UInt16?

    func start() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.activeStarted = true
            if self.centralManager == nil {
                self.centralManager = CBCentralManager(
                    delegate: self,
                    queue: self.bleQueue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false]
                )
            } else if self.centralManager?.state == .poweredOn {
                self.attemptAutoDiscoveryAndConnect()
            }
            self.startTimersLocked()
        }
    }

    func stop() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.activeStarted = false
            self.stopTimersLocked()
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.centralManager?.stopScan()
            if let peripheral = self.connectedPeripheral {
                self.centralManager?.cancelPeripheralConnection(peripheral)
            }
            self.cleanupConnectionState()
        }
    }

    func rescanNow() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if self.centralManager == nil {
                self.activeStarted = true
                self.centralManager = CBCentralManager(
                    delegate: self,
                    queue: self.bleQueue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false]
                )
                self.startTimersLocked()
                return
            }
            guard let central = self.centralManager, central.state == .poweredOn else { return }
            central.stopScan()
            self.scanForPassportsLocked(central)
        }
    }

    func scanNearbyPlaudDevices(durationSec: TimeInterval = 6.0) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if self.centralManager == nil {
                self.centralManager = CBCentralManager(
                    delegate: self,
                    queue: self.bleQueue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false]
                )
            }
            guard let central = self.centralManager, central.state == .poweredOn else {
                self.onStateEvent?(.plaudScanFinished)
                return
            }
            central.stopScan()
            central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
            self.bleQueue.asyncAfter(deadline: .now() + max(2.0, min(12.0, durationSec))) { [weak self] in
                guard let self, let central = self.centralManager else { return }
                self.onStateEvent?(.plaudScanFinished)
                if self.activeStarted && self.connectedPeripheral == nil {
                    central.stopScan()
                    self.scanForPassportsLocked(central)
                } else {
                    central.stopScan()
                }
            }
        }
    }

    func disconnect() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            if let p = self.connectedPeripheral {
                self.centralManager?.cancelPeripheralConnection(p)
            }
            self.cleanupConnectionState()
        }
    }

    func sendCommand(_ command: PassportBLEConstants.ControlCommand) {
        writeControlDataAsync(command.jsonData)
    }

    func writeControlDataAsync(_ data: Data) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard let peripheral = self.connectedPeripheral, let ctrlChar = self.ctrlChar else {
                self.onStateEvent?(.controlWriteFailed("工牌蓝牙控制通道尚未就绪，请稍候重试"))
                return
            }
            let writeType: CBCharacteristicWriteType = ctrlChar.properties.contains(.write)
                ? .withResponse
                : .withoutResponse
            peripheral.writeValue(data, for: ctrlChar, type: writeType)
        }
    }

    // MARK: - Timers & Discovery

    private func startTimersLocked() {
        if rescanTimer == nil {
            let t = DispatchSource.makeTimerSource(queue: bleQueue)
            t.schedule(deadline: .now() + .seconds(12), repeating: .seconds(12))
            t.setEventHandler { [weak self] in
                guard let self, self.activeStarted,
                      let central = self.centralManager,
                      central.state == .poweredOn,
                      self.connectedPeripheral == nil else { return }
                self.attemptAutoDiscoveryAndConnect()
            }
            t.resume()
            rescanTimer = t
        }
        if statusPollTimer == nil {
            let p = DispatchSource.makeTimerSource(queue: bleQueue)
            p.schedule(deadline: .now() + .seconds(20), repeating: .seconds(20))
            p.setEventHandler { [weak self] in
                guard let self, let peripheral = self.connectedPeripheral, let ctrlChar = self.ctrlChar else { return }
                let wt: CBCharacteristicWriteType = ctrlChar.properties.contains(.write) ? .withResponse : .withoutResponse
                peripheral.writeValue(PassportBLEConstants.ControlCommand.status.jsonData, for: ctrlChar, type: wt)
            }
            p.resume()
            statusPollTimer = p
        }
    }

    private func stopTimersLocked() {
        rescanTimer?.cancel()
        rescanTimer = nil
        statusPollTimer?.cancel()
        statusPollTimer = nil
    }

    private func attemptAutoDiscoveryAndConnect() {
        guard let central = centralManager, central.state == .poweredOn, connectedPeripheral == nil else { return }

        if let raw = UserDefaults.standard.string(forKey: Self.savedPeripheralKey),
           let uuid = UUID(uuidString: raw),
           let saved = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            connectPeripheralLocked(saved, central: central)
            return
        }

        let connected = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID])
        if let first = connected.first {
            connectPeripheralLocked(first, central: central)
            return
        }

        scanForPassportsLocked(central)
    }

    private func scanForPassportsLocked(_ central: CBCentralManager) {
        guard central.state == .poweredOn, connectedPeripheral == nil else { return }
        onStateEvent?(.scanning(true))
        central.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    private func connectPeripheralLocked(_ peripheral: CBPeripheral, central: CBCentralManager) {
        central.stopScan()
        let name = peripheral.name ?? PassportBLEConstants.advertisedName
        connectedPeripheral = peripheral
        peripheral.delegate = self
        onStateEvent?(.connecting(name))
        central.connect(peripheral, options: nil)
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onStateEvent?(.bluetoothState(central.state))
        if central.state == .poweredOn {
            if activeStarted {
                attemptAutoDiscoveryAndConnect()
            }
        } else {
            flushActiveAudioSegment(force: true)
            cleanupConnectionState()
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? ""
        let uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let isPlaud = uuids.contains(Self.plaudServiceUUID1)
            || uuids.contains(Self.plaudServiceUUID2)
            || localName.localizedCaseInsensitiveContains("PLAUD")
        if isPlaud {
            let label = localName.isEmpty ? "Plaud 录音卡" : localName
            onStateEvent?(.discoveredPlaud(peripheral.identifier.uuidString, label, RSSI.intValue))
        }
        guard connectedPeripheral == nil else { return }
        let matches = uuids.contains(Self.serviceUUID)
            || localName.localizedCaseInsensitiveContains("Passport")
            || localName.localizedCaseInsensitiveContains("Echooooo")
            || localName.localizedCaseInsensitiveContains("EchoBean")
        guard matches else { return }

        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.savedPeripheralKey)
        connectPeripheralLocked(peripheral, central: central)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let name = peripheral.name ?? PassportBLEConstants.advertisedName
        let idStr = peripheral.identifier.uuidString
        UserDefaults.standard.set(idStr, forKey: Self.savedPeripheralKey)
        onStateEvent?(.connected(name, idStr, false))
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let msg = error?.localizedDescription
        cleanupConnectionState()
        onStateEvent?(.disconnected(msg))
        scheduleReconnectLocked()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let wasOffline = activeSessionMetadata?.isOfflineTransfer ?? false
        if !wasOffline || !(activeSamples.isEmpty) {
            flushActiveAudioSegment(force: true)
        }
        onStateEvent?(.sessionEnded(isOffline: wasOffline))
        let msg = error?.localizedDescription
        cleanupConnectionState()
        onStateEvent?(.disconnected(msg))
        if activeStarted {
            scheduleReconnectLocked()
        }
    }

    private func scheduleReconnectLocked() {
        reconnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.activeStarted else { return }
            self.attemptAutoDiscoveryAndConnect()
        }
        reconnectWorkItem = item
        bleQueue.asyncAfter(deadline: .now() + .seconds(2), execute: item)
    }

    private func cleanupConnectionState() {
        connectedPeripheral?.delegate = nil
        connectedPeripheral = nil
        audioChar = nil
        ctrlChar = nil
        telemChar = nil
        activeSamples.removeAll(keepingCapacity: false)
        activeSessionMetadata = nil
        activeIsHighlight = false
        activeHighlightNote = ""
        expectedAudioSeq = nil
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else { return }
        for svc in services where svc.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics(
                [Self.audioCharUUID, Self.ctrlCharUUID, Self.telemCharUUID],
                for: svc
            )
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chars = service.characteristics else { return }
        for char in chars {
            switch char.uuid {
            case Self.audioCharUUID:
                audioChar = char
                peripheral.setNotifyValue(true, for: char)
            case Self.ctrlCharUUID:
                ctrlChar = char
            case Self.telemCharUUID:
                telemChar = char
                if char.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: char)
                }
                if char.properties.contains(.read) {
                    peripheral.readValue(for: char)
                }
            default:
                break
            }
        }
        if let ctrl = ctrlChar {
            let wt: CBCharacteristicWriteType = ctrl.properties.contains(.write) ? .withResponse : .withoutResponse
            peripheral.writeValue(PassportBLEConstants.ControlCommand.status.jsonData, for: ctrl, type: wt)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == Self.audioCharUUID {
            let name = peripheral.name ?? PassportBLEConstants.advertisedName
            onStateEvent?(.connected(name, peripheral.identifier.uuidString, error == nil && characteristic.isNotifying))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        switch characteristic.uuid {
        case Self.telemCharUUID:
            if let telem = try? PassportBLEPacketParser.parseTelemetry(data) {
                latestTelemetry = telem
                onStateEvent?(.telemetry(telem))
            }
        case Self.audioCharUUID:
            handleAudioNotification(data)
        default:
            break
        }
    }

    // MARK: - Audio Stream Parsing & Assembly

    private func handleAudioNotification(_ data: Data) {
        guard let packet = try? PassportBLEPacketParser.parseStreamPacket(data) else {
            return
        }

        switch packet {
        case .sessionStart(_, let flags, let metadata):
            if !activeSamples.isEmpty {
                flushActiveAudioSegment(force: true)
            }
            activeSessionMetadata = metadata
            activeIsHighlight = flags.contains(.highlightActive) || (metadata.isHighlight ?? false)
            activeHighlightNote = metadata.note ?? ""
            expectedAudioSeq = nil
            activeSamples.removeAll(keepingCapacity: true)
            let pendingCount = max(1, latestTelemetry?.offlinePendingCount ?? 1)
            onStateEvent?(.sessionStarted(isOffline: metadata.isOfflineTransfer, pendingCount: pendingCount))

        case .audioFrame(let frame):
            let decoded = frame.pcmSamples
            if frame.flags.contains(.highlightActive) {
                activeIsHighlight = true
            }
            expectedAudioSeq = frame.seq &+ 1

            let nowUptime = ProcessInfo.processInfo.systemUptime
            if nowUptime - lastMeterEmitUptime >= 0.08 {
                lastMeterEmitUptime = nowUptime
                let rms = IMAADPCMDecoder.normalizedRMSLevel(samples: decoded)
                onStateEvent?(.audioLevel(rms))
            }

            activeSamples.append(contentsOf: decoded)
            let isOffline = activeSessionMetadata?.isOfflineTransfer ?? false
            let segmentLimit = isOffline ? Self.maxOfflineSegmentSamples : Self.maxSegmentSamples
            if activeSamples.count >= segmentLimit {
                flushActiveAudioSegment(force: false)
            }

        case .highlightMark(let event):
            activeIsHighlight = true
            let trimmed = event.note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                activeHighlightNote = trimmed
            }

        case .sessionEnd(_, let flags, let metadata):
            let wasOffline = activeSessionMetadata?.isOfflineTransfer ?? false
            if metadata.isAborted {
                activeSamples.removeAll(keepingCapacity: false)
                activeSessionMetadata = nil
                activeIsHighlight = false
                activeHighlightNote = ""
                onStateEvent?(.audioLevel(0))
                onStateEvent?(.sessionEnded(isOffline: wasOffline))
                return
            }
            if flags.contains(.highlightActive) || (metadata.isHighlight ?? false) {
                activeIsHighlight = true
            }
            if let note = metadata.note, !note.isEmpty {
                activeHighlightNote = note
            }
            flushActiveAudioSegment(force: true)
            activeSessionMetadata = nil
            activeIsHighlight = false
            activeHighlightNote = ""
            onStateEvent?(.audioLevel(0))
            onStateEvent?(.sessionEnded(isOffline: wasOffline))
        }
    }

    private func flushActiveAudioSegment(force: Bool) {
        let minSamples = force ? 1600 : Self.maxSegmentSamples
        guard activeSamples.count >= minSamples else {
            if force {
                activeSamples.removeAll(keepingCapacity: false)
            }
            return
        }
        let samplesToExport = activeSamples
        activeSamples.removeAll(keepingCapacity: !force)

        let wavData = PassportWAVBuilder.makeWAVData(
            samples: samplesToExport,
            sampleRate: PassportBLEConstants.defaultSampleRate,
            channels: PassportBLEConstants.defaultChannels
        )
        let durationSec = Double(samplesToExport.count) / Self.sampleRate
        let isHL = activeIsHighlight
        let note = activeHighlightNote
        let meta = activeSessionMetadata
        if !force {
            activeIsHighlight = false
            activeHighlightNote = ""
        }
        onStateEvent?(.completedWAV(wavData, durationSec, isHL, note, meta))
    }
}
