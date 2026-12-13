import CoreBluetooth
import Foundation
import VibeRemoteCore

public protocol BluetoothATVVDelegate: AnyObject {
    func bluetoothShouldAuthorizeVoiceStart() -> VoiceSessionAuthorization?
    func bluetoothDidUpdateState(statusText: String, fingerprint: DeviceFingerprint, battery: Int?)
    func bluetoothDidReceiveCapabilities(_ caps: ATVVCapabilities, fingerprint: DeviceFingerprint)
    func bluetoothDidStartVoiceStream(session: VoiceSessionAuthorization)
    func bluetoothDidUpdateVoiceLevel(rms: Double, durationSeconds: Double)
    func bluetoothDidFinishVoiceStream(session: VoiceSessionAuthorization, pcm16Samples: [Int16], sampleRate: Int, stopReason: String, stats: VoiceProbeStats)
    func bluetoothDidFailVoiceStream(session: VoiceSessionAuthorization?, reason: String)
}

public final class BluetoothATVVManager: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    public weak var delegate: BluetoothATVVDelegate?
    /// Invoked synchronously on `bleQueue` whenever the active BLE link drops, powers off, or stops,
    /// so log-compatibility gates revoke immediately before main-thread state callbacks arrive.
    public var onBLELinkDownOnQueue: (() -> Void)?

    private let bleQueue = DispatchQueue(label: "com.viberemote.ble")
    private var _targetPeripheralUUID: String?
    private var _allowMicExtend: Bool = true
    private var _maxSessionSeconds: TimeInterval? = nil

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var atvvSessionLock: HIDObservationLock?
    private var lifecycleGeneration: UInt64 = 0

    private var txChar: CBCharacteristic?
    private var audioChar: CBCharacteristic?
    private var controlChar: CBCharacteristic?
    private var batteryChar: CBCharacteristic?

    private var capabilitiesRequested = false
    private var capabilitiesReceived = false
    private var atvvReady = false
    private var lastStatusText = "等待蓝牙连接"

    private var capabilities: ATVVCapabilities = .defaultV10
    private var activeCodec: UInt8 = 0x02
    private var activeSampleRate: Int = 16_000
    private var fingerprint = DeviceFingerprint()
    private var lastBattery: Int?
    private var assembler = ATVVFrameAssembler(frameSize: 20, mode: .v1Headerless)
    private var pcmSamples: [Int16] = []

    private let coordinator = ATVVVoiceCoordinator()
    private var streamStartedAt: CFAbsoluteTime = 0
    private var firstPacketLatencyMs: Double?
    private var rawPacketCount: Int = 0
    private var accumulatedDecodedFrames: Int = 0
    private var accumulatedDroppedFrames: Int = 0
    private var micOpenTimeoutTimer: DispatchSourceTimer?
    private var keepaliveTimer: DispatchSourceTimer?
    private var maxDurationTimer: DispatchSourceTimer?
    private var reconnectWorkItem: DispatchWorkItem?
    private var started = false

    private static let serviceUUID = CBUUID(string: ATVVProtocol.serviceUUIDString)
    private static let txUUID = CBUUID(string: ATVVProtocol.transmitUUIDString)
    private static let audioUUID = CBUUID(string: ATVVProtocol.audioUUIDString)
    private static let controlUUID = CBUUID(string: ATVVProtocol.controlUUIDString)
    private static let batteryServiceUUID = CBUUID(string: ATVVProtocol.batteryServiceUUIDString)
    private static let batteryLevelUUID = CBUUID(string: ATVVProtocol.batteryLevelUUIDString)
    private static let disServiceUUID = CBUUID(string: ATVVProtocol.deviceInfoServiceUUIDString)
    private static let fwUUID = CBUUID(string: ATVVProtocol.firmwareRevisionUUIDString)
    private static let hwUUID = CBUUID(string: ATVVProtocol.hardwareRevisionUUIDString)
    private static let modelUUID = CBUUID(string: ATVVProtocol.modelNumberUUIDString)
    private static let pnpUUID = CBUUID(string: ATVVProtocol.pnpIDUUIDString)
    private static let hidServiceUUID = CBUUID(string: "1812")

    public override init() {
        super.init()
    }

    public func configure(targetPeripheralUUID: String?, allowMicExtend: Bool = true, maxSessionSeconds: TimeInterval? = nil) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            let targetChanged = (self._targetPeripheralUUID != targetPeripheralUUID)
            self._targetPeripheralUUID = targetPeripheralUUID
            self._allowMicExtend = allowMicExtend
            self._maxSessionSeconds = maxSessionSeconds
            self.coordinator.autoExtendOnTimeout = allowMicExtend
            guard targetChanged, let currentPeripheral = self.peripheral else { return }
            if targetPeripheralUUID == nil || currentPeripheral.identifier.uuidString != targetPeripheralUUID {
                self.lifecycleGeneration &+= 1
                self.reconnectWorkItem?.cancel()
                self.reconnectWorkItem = nil
                self.abortOrFinishVoiceOnLifecycleEndLocked(reason: "target_changed")
                currentPeripheral.delegate = nil
                self.central?.cancelPeripheralConnection(currentPeripheral)
                self.peripheral = nil
                self.resetConnectionStateLocked(status: "等待蓝牙连接")
                self.central?.stopScan()
                self.onBLELinkDownOnQueue?()
                if self.started && self.central?.state == .poweredOn {
                    self.connectOrScanLocked()
                }
            }
        }
    }

    public func start(sessionLock: HIDObservationLock? = nil) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if let sessionLock {
                self.atvvSessionLock = sessionLock
            }
            self.started = true
            self.lifecycleGeneration &+= 1
            if self.central == nil {
                self.central = CBCentralManager(
                    delegate: self,
                    queue: self.bleQueue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false]
                )
            } else if self.central?.state == .poweredOn {
                self.connectOrScanLocked()
            }
        }
    }

    public func stop(releaseSessionLock: Bool = true) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.stopLocked(releaseSessionLock: releaseSessionLock)
        }
    }

    /// Synchronously stops CoreBluetooth teardown on `bleQueue` before releasing the cooperative ATVV flock.
    public func stopSyncAndReleaseSessionLock() {
        bleQueue.sync {
            self.stopLocked(releaseSessionLock: true)
        }
    }

    private func stopLocked(releaseSessionLock: Bool) {
        self.started = false
        self.lifecycleGeneration &+= 1
        self.reconnectWorkItem?.cancel()
        self.reconnectWorkItem = nil
        self.abortOrFinishVoiceOnLifecycleEndLocked(reason: "stopped")
        if let p = self.peripheral {
            p.delegate = nil
            self.central?.cancelPeripheralConnection(p)
        }
        self.peripheral = nil
        self.resetConnectionStateLocked(status: "等待蓝牙连接")
        self.central?.stopScan()
        self.onBLELinkDownOnQueue?()
        if releaseSessionLock {
            self.atvvSessionLock = nil
        }
    }

    public func resetVoiceChannel() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            let closeSID = self.coordinator.closeSessionIDForManualReset()
            if let tx = self.txChar, let p = self.peripheral {
                let cmd = ATVVProtocol.microphoneClose(version: self.capabilities.version, sessionID: closeSID)
                p.writeValue(cmd, for: tx, type: .withoutResponse)
            }
            self.abortOrFinishVoiceOnLifecycleEndLocked(reason: "manual_reset")
            self.notifyStateLocked("语音通道已手动重置")
        }
    }

    public func closeVoiceFromHost(cancel: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            let gen = self.lifecycleGeneration
            let effects = self.coordinator.closeVoiceFromHost(cancel: cancel, capabilitiesVersion: self.capabilities.version)
            self.applyCoordinatorEffectsLocked(effects, generation: gen)
        }
    }

    private func resetConnectionStateLocked(status: String) {
        txChar = nil
        audioChar = nil
        controlChar = nil
        batteryChar = nil
        coordinator.resetConnectionState()
        capabilitiesRequested = false
        capabilitiesReceived = false
        atvvReady = false
        lastStatusText = status
    }

    func connectedFingerprint() -> DeviceFingerprint? {
        bleQueue.sync {
            guard started, central?.state == .poweredOn, peripheral?.state == .connected else { return nil }
            return fingerprint
        }
    }

    func connectedFingerprintWithGeneration() -> (fingerprint: DeviceFingerprint, generation: UInt64)? {
        bleQueue.sync {
            guard started, central?.state == .poweredOn, peripheral?.state == .connected else { return nil }
            return (fingerprint, lifecycleGeneration)
        }
    }

    /// Runs `body` atomically on `bleQueue` only if the BLE link is still connected at `expectedGeneration`.
    func performIfConnected(expectedGeneration: UInt64, _ body: (DeviceFingerprint) -> Bool) -> Bool {
        bleQueue.sync {
            guard started, central?.state == .poweredOn, peripheral?.state == .connected,
                  lifecycleGeneration == expectedGeneration else {
                return false
            }
            return body(fingerprint)
        }
    }

    public func diagnosticSnapshot() -> [String: Any] {
        bleQueue.sync {
            let connected = (peripheral?.state == .connected)
            return [
                "ble_connected": connected,
                "atvv_ready": atvvReady,
                "capabilities_received": capabilitiesReceived,
                "capabilities_version": capabilities.versionString,
                "voice_state": coordinator.voiceState.diagnosticName
            ]
        }
    }

    private static func log(_ message: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        fputs("[\(ts)] [BLE] \(message)\n", stderr)
        fflush(stderr)
    }

    private func isGenerationCurrent(_ gen: UInt64) -> Bool {
        bleQueue.sync { self.lifecycleGeneration == gen && self.started }
    }

    private func notifyVoiceSessionFailedLocked(session: VoiceSessionAuthorization?, reason: String, generation: UInt64) {
        if let session {
            // Token-keyed cleanup must never be dropped by a subsequent disconnect/stop generation bump.
            DispatchQueue.main.async { [weak self] in
                self?.delegate?.bluetoothDidFailVoiceStream(session: session, reason: reason)
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isGenerationCurrent(generation) else { return }
                self.delegate?.bluetoothDidFailVoiceStream(session: nil, reason: reason)
            }
        }
    }

    // MARK: - CBCentralManagerDelegate (bleQueue)

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard started else { return }
        switch central.state {
        case .poweredOn:
            notifyStateLocked("蓝牙已就绪，检索已配对遥控器…")
            connectOrScanLocked()
        case .unauthorized:
            handleCentralUnavailableLocked(reason: "ble_unauthorized", status: "缺少蓝牙权限，请在系统设置授权")
        case .poweredOff:
            handleCentralUnavailableLocked(reason: "ble_powered_off", status: "蓝牙已关闭")
        case .resetting:
            handleCentralUnavailableLocked(reason: "ble_resetting", status: "蓝牙服务正在重置…")
        default:
            notifyStateLocked("蓝牙初始化中…")
        }
    }

    private func handleCentralUnavailableLocked(reason: String, status: String) {
        lifecycleGeneration &+= 1
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        onBLELinkDownOnQueue?()
        abortOrFinishVoiceOnLifecycleEndLocked(reason: reason)
        if let p = peripheral {
            p.delegate = nil
        }
        peripheral = nil
        fingerprint = DeviceFingerprint()
        lastBattery = nil
        resetConnectionStateLocked(status: status)
        notifyStateLocked(status)
    }

    private func connectOrScanLocked() {
        guard started, let central, central.state == .poweredOn else { return }

        if let uuidStr = _targetPeripheralUUID {
            if let uuid = UUID(uuidString: uuidStr),
               let p = central.retrievePeripherals(withIdentifiers: [uuid]).first {
                attachAndConnectLocked(p)
                return
            }
            let connected = central.retrieveConnectedPeripherals(withServices: [Self.hidServiceUUID, Self.serviceUUID])
            if let enrolledConnected = connected.first(where: { $0.identifier.uuidString == uuidStr }) {
                attachAndConnectLocked(enrolledConnected)
                return
            }
            central.scanForPeripherals(withServices: [Self.serviceUUID, Self.hidServiceUUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            return
        }

        let connected = central.retrieveConnectedPeripherals(withServices: [Self.hidServiceUUID, Self.serviceUUID])
        if let candidate = connected.first(where: { G9N9NProtocol.isCandidateName($0.name) }) {
            attachAndConnectLocked(candidate)
            return
        }

        central.scanForPeripherals(withServices: [Self.serviceUUID, Self.hidServiceUUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard started else { return }
        if let targetUUID = _targetPeripheralUUID {
            guard peripheral.identifier.uuidString == targetUUID else { return }
        } else {
            let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
            guard G9N9NProtocol.isCandidateName(localName) else { return }
        }
        central.stopScan()
        attachAndConnectLocked(peripheral)
    }

    private func attachAndConnectLocked(_ p: CBPeripheral) {
        if let old = peripheral, old.identifier != p.identifier {
            old.delegate = nil
        }
        peripheral = p
        p.delegate = self
        resetConnectionStateLocked(status: "正在连接 \(p.name ?? "G9N9N")…")
        fingerprint = DeviceFingerprint()
        fingerprint.peripheralUUID = p.identifier.uuidString
        fingerprint.name = p.name
        lastBattery = nil
        Self.log("connecting peripheral uuid=\(p.identifier.uuidString)")
        notifyStateLocked("正在连接 \(p.name ?? "G9N9N")…")
        central?.connect(p, options: nil)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard started, self.peripheral?.identifier == peripheral.identifier else { return }
        Self.log("connected peripheral uuid=\(peripheral.identifier.uuidString)")
        notifyStateLocked("已连接 \(peripheral.name ?? "G9N9N")，发现服务…")
        peripheral.discoverServices([Self.serviceUUID, Self.batteryServiceUUID, Self.disServiceUUID])
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        Self.log("disconnected peripheral uuid=\(peripheral.identifier.uuidString) error=\(error?.localizedDescription ?? "none")")
        lifecycleGeneration &+= 1
        onBLELinkDownOnQueue?()
        abortOrFinishVoiceOnLifecycleEndLocked(reason: "ble_disconnected")
        resetConnectionStateLocked(status: "遥控器已断开，等待重连…")
        notifyStateLocked("遥控器已断开，等待重连…")
        scheduleReconnectLocked()
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        notifyStateLocked("连接失败，准备重试…")
        scheduleReconnectLocked()
    }

    private func scheduleReconnectLocked() {
        guard started else { return }
        reconnectWorkItem?.cancel()
        let gen = lifecycleGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.started, self.lifecycleGeneration == gen else { return }
            self.connectOrScanLocked()
        }
        reconnectWorkItem = work
        bleQueue.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    // MARK: - CBPeripheralDelegate (bleQueue)

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard started, self.peripheral?.identifier == peripheral.identifier, error == nil, let services = peripheral.services else { return }
        for svc in services {
            peripheral.discoverCharacteristics([Self.txUUID, Self.audioUUID, Self.controlUUID, Self.batteryLevelUUID, Self.fwUUID, Self.hwUUID, Self.modelUUID, Self.pnpUUID], for: svc)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard started, self.peripheral?.identifier == peripheral.identifier, error == nil, let chars = service.characteristics else { return }
        for c in chars {
            switch c.uuid {
            case Self.txUUID:
                txChar = c
            case Self.audioUUID:
                audioChar = c
                peripheral.setNotifyValue(true, for: c)
            case Self.controlUUID:
                controlChar = c
                peripheral.setNotifyValue(true, for: c)
            case Self.batteryLevelUUID:
                batteryChar = c
                peripheral.readValue(for: c)
                peripheral.setNotifyValue(true, for: c)
            case Self.fwUUID, Self.hwUUID, Self.modelUUID, Self.pnpUUID:
                peripheral.readValue(for: c)
            default:
                break
            }
        }

        if service.uuid == Self.serviceUUID, let tx = txChar, controlChar != nil, !capabilitiesRequested {
            capabilitiesRequested = true
            atvvReady = true
            peripheral.writeValue(ATVVProtocol.getCapabilitiesV10, for: tx, type: .withoutResponse)
            Self.log("discovered ATVV chars; sent GET_CAPS")
            notifyStateLocked("ATVV 语音通道已就绪")
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard started, self.peripheral?.identifier == peripheral.identifier else { return }
        if let error {
            Self.log("notify state error char=\(characteristic.uuid.uuidString) error=\(error.localizedDescription)")
            return
        }
        if characteristic.uuid == Self.controlUUID && characteristic.isNotifying && !capabilitiesReceived,
           let tx = txChar {
            capabilitiesRequested = true
            atvvReady = true
            peripheral.writeValue(ATVVProtocol.getCapabilitiesV10, for: tx, type: .withoutResponse)
            Self.log("control CCCD enabled; sent GET_CAPS")
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard started, self.peripheral?.identifier == peripheral.identifier, error == nil, let data = characteristic.value else { return }

        switch characteristic.uuid {
        case Self.batteryLevelUUID:
            if let level = data.first {
                lastBattery = Int(level)
                notifyStateLocked(atvvReady ? lastStatusText : "已连接")
            }
        case Self.fwUUID:
            fingerprint.firmwareRevision = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
            notifyStateLocked(lastStatusText)
        case Self.hwUUID:
            fingerprint.hardwareRevision = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
        case Self.modelUUID:
            fingerprint.modelNumber = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
        case Self.pnpUUID:
            let bytes = [UInt8](data)
            if bytes.count >= 7 {
                fingerprint.vendorID = Int(bytes[1]) | (Int(bytes[2]) << 8)
                fingerprint.productID = Int(bytes[3]) | (Int(bytes[4]) << 8)
                fingerprint.hidVersion = Int(bytes[5]) | (Int(bytes[6]) << 8)
            }
        case Self.controlUUID:
            handleControlNotificationLocked(data)
        case Self.audioUUID:
            handleAudioNotificationLocked(data)
        default:
            break
        }
    }

    private func handleControlNotificationLocked(_ data: Data) {
        guard let event = ATVVControlEvent.parse(data) else { return }
        switch event {
        case .capabilities(let caps):
            capabilities = caps
            capabilitiesReceived = true
            atvvReady = true
            lastStatusText = "ATVV v\(caps.versionString) 就绪"
            activeCodec = caps.selectedCodec
            activeSampleRate = caps.sampleRate
            assembler = ATVVFrameAssembler(frameSize: caps.frameSize, mode: caps.streamMode)
            Self.log("ATVV capabilities version=\(caps.versionString) sampleRate=\(caps.sampleRate) mode=\(caps.streamMode)")
            let fpSnapshot = fingerprint
            let gen = lifecycleGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let ok = self.bleQueue.sync { self.lifecycleGeneration == gen }
                guard ok else { return }
                self.delegate?.bluetoothDidReceiveCapabilities(caps, fingerprint: fpSnapshot)
            }

        case .startSearch:
            Self.log("START_SEARCH state=\(coordinator.voiceState.diagnosticName)")
            let effects = coordinator.handleStartSearch(hasPeripheralAndTx: peripheral != nil && txChar != nil)
            applyCoordinatorEffectsLocked(effects, generation: lifecycleGeneration)

        case .audioStart(let reason, let codec, let sessionID):
            Self.log("AUDIO_START reason=\(reason) codec=\(codec) sessionID=\(sessionID) state=\(coordinator.voiceState.diagnosticName)")
            let effects = coordinator.handleAudioStart(
                reason: reason,
                codec: codec,
                sessionID: sessionID,
                capabilitiesVersion: capabilities.version
            )
            applyCoordinatorEffectsLocked(effects, generation: lifecycleGeneration)

        case .audioSync(_, let seq, let prev, let stepIdx):
            let effects = coordinator.handleAudioSync(sequenceNumber: seq, prevSample: prev, stepIndex: stepIdx)
            applyCoordinatorEffectsLocked(effects, generation: lifecycleGeneration)

        case .audioStop(let reason):
            Self.log("AUDIO_STOP reason=\(reason) state=\(coordinator.voiceState.diagnosticName) samples=\(pcmSamples.count)")
            let effects = coordinator.handleAudioStop(reason: reason)
            applyCoordinatorEffectsLocked(effects, generation: lifecycleGeneration)

        case .micOpenError(let code):
            Self.log("MIC_OPEN_ERROR code=\(code) state=\(coordinator.voiceState.diagnosticName)")
            let effects = coordinator.handleMicOpenError(code: code)
            applyCoordinatorEffectsLocked(effects, generation: lifecycleGeneration)

        case .unknown:
            break
        }
    }

    private func handleAudioNotificationLocked(_ data: Data) {
        let effects = coordinator.handleAudioChunk(data)
        applyCoordinatorEffectsLocked(effects, generation: lifecycleGeneration)
    }

    private func applyCoordinatorEffectsLocked(_ effects: [ATVVCoordinatorEffect], generation gen: UInt64) {
        for effect in effects {
            switch effect {
            case .cancelTimers:
                cancelTimersLocked()

            case .cancelMicOpenTimer:
                cancelMicOpenTimerLocked()

            case .scheduleMicOpenTimeout(let attemptID, let seconds):
                scheduleMicOpenTimeoutLocked(attemptID: attemptID, seconds: seconds)

            case .sendMicOpen(let codec):
                if let p = peripheral, let tx = txChar {
                    let cmd = ATVVProtocol.microphoneOpen(version: capabilities.version, codec: codec)
                    p.writeValue(cmd, for: tx, type: .withoutResponse)
                }

            case .sendMicClose(let sid):
                if let p = peripheral, let tx = txChar {
                    let cmd = ATVVProtocol.microphoneClose(version: capabilities.version, sessionID: sid)
                    p.writeValue(cmd, for: tx, type: .withoutResponse)
                }

            case .requestHostAuthorizationForSearch(let attemptID):
                dispatchHostAuthorizationLocked(generation: gen) { [weak self] auth in
                    guard let self else { return }
                    let effects = self.coordinator.resolveSearchAuthorization(
                        attemptID: attemptID,
                        session: auth,
                        selectedCodec: self.capabilities.selectedCodec,
                        hasPeripheralAndTx: self.peripheral != nil && self.txChar != nil
                    )
                    self.applyCoordinatorEffectsLocked(effects, generation: gen)
                }

            case .requestHostAuthorizationForRemoteStart(let attemptID):
                dispatchHostAuthorizationLocked(generation: gen) { [weak self] auth in
                    guard let self else { return }
                    if let auth {
                        Self.log("voice start authorized destination=\(auth.destination.rawValue) attemptID=\(attemptID)")
                    } else {
                        Self.log("voice start rejected by policy attemptID=\(attemptID)")
                    }
                    let effects = self.coordinator.resolveRemoteStartAuthorization(attemptID: attemptID, session: auth)
                    self.applyCoordinatorEffectsLocked(effects, generation: gen)
                }

            case .resetAssemblerAndSamples(let sr):
                assembler.reset()
                pcmSamples.removeAll(keepingCapacity: true)
                activeSampleRate = sr

            case .drainAssemblerRemainderIntoSamples:
                if let rem = assembler.drainRemainder() {
                    pcmSamples.append(contentsOf: rem.samples)
                }
                Self.log("hardware timeout reopen requested; preserved samples=\(pcmSamples.count)")

            case .beginActiveSession(_, let session, let codec, let sr, let resetAssembler):
                activeCodec = codec
                activeSampleRate = sr
                beginVoiceSessionLocked(session: session, resetAssembler: resetAssembler, generation: gen)

            case .continueActiveSession(_, _, let codec, let sr):
                activeCodec = codec
                activeSampleRate = sr
                continueVoiceSessionLocked(generation: gen)

            case .replayBufferedEvents(let events):
                for ev in events {
                    switch ev {
                    case .sync(let seq, let prev, let step):
                        assembler.applySync(sequenceNumber: seq, prevSample: prev, stepIndex: step)
                    case .audio(let chunk):
                        decodeAudioChunkLocked(chunk, generation: gen)
                    }
                }

            case .processSync(let seq, let prev, let step):
                assembler.applySync(sequenceNumber: seq, prevSample: prev, stepIndex: step)

            case .processAudio(let data):
                decodeAudioChunkLocked(data, generation: gen)

            case .finishActiveSession(let session, let reason, let cancelled):
                finishVoiceLocked(session: session, reason: reason, cancelled: cancelled, generation: gen)

            case .notifySessionFailed(let session, let reason):
                notifyVoiceSessionFailedLocked(session: session, reason: reason, generation: gen)

            case .notifyState(let message):
                notifyStateLocked(message)

            case .restoreConnectedStatus:
                notifyStateLocked(atvvReady ? lastStatusText : "已连接")
            }
        }
    }

    private func dispatchHostAuthorizationLocked(generation gen: UInt64, onBleQueue: @escaping (VoiceSessionAuthorization?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isGenerationCurrent(gen) else { return }
            let auth = self.delegate?.bluetoothShouldAuthorizeVoiceStart()
            self.bleQueue.async { [weak self] in
                guard let self else { return }
                guard self.started, self.lifecycleGeneration == gen else {
                    if let auth {
                        self.notifyVoiceSessionFailedLocked(session: auth, reason: "ble_lifecycle_changed", generation: gen)
                    }
                    return
                }
                onBleQueue(auth)
            }
        }
    }

    private func scheduleActiveSessionTimersLocked(generation gen: UInt64) {
        if _allowMicExtend && capabilities.version >= 0x0100 {
            let timer = DispatchSource.makeTimerSource(queue: bleQueue)
            timer.schedule(deadline: .now() + 10.0, repeating: 10.0)
            timer.setEventHandler { [weak self] in
                guard let self, self.lifecycleGeneration == gen, case .active = self.coordinator.voiceState, let p = self.peripheral, let tx = self.txChar else { return }
                let sid = self.coordinator.activeSessionID
                let ext = ATVVProtocol.microphoneExtend(version: self.capabilities.version, sessionID: sid)
                if !ext.isEmpty {
                    p.writeValue(ext, for: tx, type: .withoutResponse)
                    let dur = Double(self.pcmSamples.count) / Double(max(1, self.activeSampleRate))
                    Self.log("sent MIC_EXTEND sessionID=\(sid) duration=\(String(format: "%.1f", dur))s")
                }
            }
            timer.resume()
            keepaliveTimer = timer
        }

        if let maxSecs = _maxSessionSeconds, maxSecs > 0 {
            let elapsed = max(0.0, CFAbsoluteTimeGetCurrent() - streamStartedAt)
            let remaining = max(0.05, maxSecs - elapsed)
            let maxTimer = DispatchSource.makeTimerSource(queue: bleQueue)
            maxTimer.schedule(deadline: .now() + remaining)
            maxTimer.setEventHandler { [weak self] in
                guard let self, self.lifecycleGeneration == gen, case .active = self.coordinator.voiceState else { return }
                self.applyCoordinatorEffectsLocked(self.coordinator.handleMaxDurationTimeout(), generation: gen)
            }
            maxTimer.resume()
            maxDurationTimer = maxTimer
        }
    }

    private func beginVoiceSessionLocked(session: VoiceSessionAuthorization, resetAssembler: Bool = true, generation gen: UInt64) {
        if resetAssembler {
            assembler.reset()
            pcmSamples.removeAll(keepingCapacity: true)
        }
        streamStartedAt = CFAbsoluteTimeGetCurrent()
        firstPacketLatencyMs = nil
        rawPacketCount = 0
        accumulatedDecodedFrames = 0
        accumulatedDroppedFrames = 0

        scheduleActiveSessionTimersLocked(generation: gen)

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isGenerationCurrent(gen) else { return }
            self.delegate?.bluetoothDidStartVoiceStream(session: session)
        }
    }

    private func continueVoiceSessionLocked(generation gen: UInt64) {
        accumulatedDecodedFrames += assembler.decodedFrameCount
        accumulatedDroppedFrames += assembler.totalDroppedFrames
        assembler.reset()
        Self.log("seamless voice stream resumed sessionID=\(coordinator.activeSessionID) preservedSamples=\(pcmSamples.count)")
        scheduleActiveSessionTimersLocked(generation: gen)
    }

    private func decodeAudioChunkLocked(_ data: Data, generation gen: UInt64) {
        rawPacketCount += 1
        if firstPacketLatencyMs == nil {
            firstPacketLatencyMs = (CFAbsoluteTimeGetCurrent() - streamStartedAt) * 1000.0
        }
        let frames = assembler.appendChunk(data)
        guard !frames.isEmpty else { return }
        var latestRMS = 0.0
        for frame in frames {
            pcmSamples.append(contentsOf: frame.samples)
            latestRMS = frame.rms
        }
        let duration = Double(pcmSamples.count) / Double(max(1, activeSampleRate))
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isGenerationCurrent(gen) else { return }
            self.delegate?.bluetoothDidUpdateVoiceLevel(rms: latestRMS, durationSeconds: duration)
        }
    }

    private func finishVoiceLocked(session: VoiceSessionAuthorization, reason: String, cancelled: Bool, generation gen: UInt64) {
        if !cancelled, let rem = assembler.drainRemainder() {
            pcmSamples.append(contentsOf: rem.samples)
        }
        let captured = pcmSamples
        pcmSamples.removeAll(keepingCapacity: false)
        let sampleRate = activeSampleRate

        var stats = VoiceProbeStats()
        stats.packetCount = rawPacketCount
        stats.frameCount = accumulatedDecodedFrames + assembler.decodedFrameCount
        stats.droppedFrames = accumulatedDroppedFrames + assembler.totalDroppedFrames
        stats.firstPacketLatencyMs = firstPacketLatencyMs
        stats.measuredDurationSeconds = Double(captured.count) / Double(max(1, sampleRate))
        stats.stopReason = reason

        if cancelled {
            notifyVoiceSessionFailedLocked(session: session, reason: reason, generation: gen)
        } else {
            // Token-keyed completion must survive subsequent BLE disconnects so ASR can run cleanly.
            DispatchQueue.main.async { [weak self] in
                self?.delegate?.bluetoothDidFinishVoiceStream(session: session, pcm16Samples: captured, sampleRate: sampleRate, stopReason: reason, stats: stats)
            }
        }
    }

    private func abortOrFinishVoiceOnLifecycleEndLocked(reason: String) {
        let effects = coordinator.abortOrFinishOnLifecycleEnd(reason: reason)
        applyCoordinatorEffectsLocked(effects, generation: lifecycleGeneration)
    }

    private func scheduleMicOpenTimeoutLocked(attemptID: UInt64, seconds: TimeInterval) {
        cancelMicOpenTimerLocked()
        let gen = lifecycleGeneration
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.started, self.lifecycleGeneration == gen else { return }
            Self.log("mic/close timeout attemptID=\(attemptID) state=\(self.coordinator.voiceState.diagnosticName)")
            let effects = self.coordinator.handleMicOpenTimeout(attemptID: attemptID)
            self.applyCoordinatorEffectsLocked(effects, generation: gen)
        }
        timer.resume()
        micOpenTimeoutTimer = timer
    }

    private func cancelMicOpenTimerLocked() {
        micOpenTimeoutTimer?.cancel()
        micOpenTimeoutTimer = nil
    }

    private func cancelTimersLocked() {
        cancelMicOpenTimerLocked()
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        maxDurationTimer?.cancel()
        maxDurationTimer = nil
    }

    private func notifyStateLocked(_ statusText: String) {
        lastStatusText = statusText
        let fp = fingerprint
        let batt = lastBattery
        let gen = lifecycleGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isGenerationCurrent(gen) else { return }
            self.delegate?.bluetoothDidUpdateState(statusText: statusText, fingerprint: fp, battery: batt)
        }
    }
}
