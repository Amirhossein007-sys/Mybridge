import AVFoundation
import CallKit
import CoreBluetooth
import CryptoKit
import Flutter
import Security
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let manager = ItellIosManager.shared

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = manager
    manager.restoreSavedConfig()
    if manager.linkEnabled {
      manager.startLink()
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let messenger = engineBridge.applicationRegistrar.messenger()
    ItellIosManager.shared.attachFlutterMessenger(messenger)
  }
}

/// iTell iOS companion: BLE central talking to the Android gateway's GATT
/// service (ECDH P-256 + HKDF-SHA256 + AES-GCM), CallKit for mirrored calls,
/// dual-mode voice relay (LAN WebSocket 16kHz PCM + BLE 8kHz IMA-ADPCM fallback),
/// and local notifications for mirrored SMS.
final class ItellIosManager: NSObject, CXProviderDelegate, CBCentralManagerDelegate, CBPeripheralDelegate, FlutterStreamHandler, UNUserNotificationCenterDelegate {
  static let shared = ItellIosManager()

  private enum ItellProtocolConfig {
    static let serviceUUID = CBUUID(string: "7e1a0001-5b8f-4c2a-9d3e-2f6a1b0c9d01")
    static let rxFromGatewayUUID = CBUUID(string: "7e1a0002-5b8f-4c2a-9d3e-2f6a1b0c9d01")
    static let txToGatewayUUID = CBUUID(string: "7e1a0003-5b8f-4c2a-9d3e-2f6a1b0c9d01")
    static let hkdfInfo = Data("itell-link-v1".utf8)
    static let pingInterval: TimeInterval = 15
  }

  private var methodChannel: FlutterMethodChannel?
  private var eventSink: FlutterEventSink?
  private var pendingEvents: [String] = []

  private var centralManager: CBCentralManager?
  private var peripheral: CBPeripheral?
  private var notifyCharacteristic: CBCharacteristic?
  private var writeCharacteristic: CBCharacteristic?
  private(set) var linkEnabled = false

  // Voice relay (LAN WebSocket PCM16 + automatic BLE ADPCM fallback)
  let lanAudio = ItellAudioRelay()

  // Session crypto
  private var psk: Data?
  private var pskB64: String = ""
  private var deviceId = ""
  private var privateKey: P256.KeyAgreement.PrivateKey?
  private var sessionEncKey: SymmetricKey?
  private var handshakeDone = false
  private var localNonce = Data()
  private var pendingPlainChunks: [UInt8: (total: Int, parts: [Int: Data])] = [:]
  private var pendingChunkTime: [UInt8: Date] = [:]
  private var outMsgCounter: UInt8 = 1
  private var bleTxQueue: [Data] = []
  private var reconnectAttempts = 0
  private var reconnectWorkItem: DispatchWorkItem?
  private var pingTimer: Timer?
  private var handshakeBackupWorkItem: DispatchWorkItem?
  private var scanTimeoutWorkItem: DispatchWorkItem?

  // CallKit
  private let callProvider: CXProvider
  private let callController = CXCallController()
  private var activeCalls: [String: UUID] = [:]
  private var uuidToCallId: [UUID: String] = [:]
  private var programEndedUuids: Set<UUID> = []
  private var locallyAnsweredCallIds: Set<String> = []
  private var outgoingCallIds: Set<String> = []
  private var gatewayAlias: [String: String] = [:] // gateway callId -> local CallKit callId
  private var pendingOutgoingCallId: String?
  private var pendingCallAudioStart = false
  private var audioObservers: [NSObjectProtocol] = []

  private override init() {
    let config = CXProviderConfiguration()
    config.supportsVideo = false
    config.maximumCallsPerCallGroup = 1
    config.maximumCallGroups = 1
    config.supportedHandleTypes = [.phoneNumber]
    self.callProvider = CXProvider(configuration: config)
    super.init()
    self.callProvider.setDelegate(self, queue: nil)

    lanAudio.onStatus = { [weak self] active, mode, message in
      self?.emitDict([
        "type": "audio_relay",
        "active": active,
        "mode": mode,
        "message": message
      ])
    }
    lanAudio.onBleModeSelected = { [weak self] in
      self?.sendPlain(["type": "audio_start", "mode": "ble"])
    }
    lanAudio.bleSendAdpcm = { [weak self] adpcm in
      self?.sendBleAudioAdpcm(adpcm)
    }
  }

  // MARK: - Persistence

  private static let prefDeviceId = "itell_device_id"
  private static let prefPsk = "itell_psk_b64" // legacy plaintext storage, migrated to Keychain
  private static let prefLinkEnabled = "itell_link_enabled"

  /// The pairing secret is kept in the Keychain, never in UserDefaults.
  private enum KeychainStore {
    static let service = "com.itellios.psk"

    static func save(_ value: String, account: String) {
      guard !account.isEmpty, let data = value.data(using: .utf8) else { return }
      let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account
      ]
      SecItemDelete(base as CFDictionary)
      var attrs = base
      attrs[kSecValueData as String] = data
      attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      SecItemAdd(attrs as CFDictionary, nil)
    }

    static func load(account: String) -> String? {
      guard !account.isEmpty else { return nil }
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne
      ]
      var item: CFTypeRef?
      guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
            let data = item as? Data else { return nil }
      return String(data: data, encoding: .utf8)
    }

    static func deleteAll() {
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service
      ]
      SecItemDelete(query as CFDictionary)
    }
  }

  private func applyPsk(_ b64: String) {
    pskB64 = b64
    if b64.isEmpty {
      psk = nil
    } else {
      psk = Data(base64Encoded: b64) ?? Data(SHA256.hash(data: Data(b64.utf8)))
    }
  }

  func restoreSavedConfig() {
    let ud = UserDefaults.standard
    deviceId = ud.string(forKey: Self.prefDeviceId) ?? ""
    linkEnabled = ud.bool(forKey: Self.prefLinkEnabled)
    // One-time migration away from the old plaintext UserDefaults entry.
    if let legacy = ud.string(forKey: Self.prefPsk), !legacy.isEmpty {
      if !deviceId.isEmpty { KeychainStore.save(legacy, account: deviceId) }
      ud.removeObject(forKey: Self.prefPsk)
    }
    applyPsk(KeychainStore.load(account: deviceId) ?? "")
  }

  // MARK: - Flutter channels

  func attachFlutterMessenger(_ messenger: FlutterBinaryMessenger) {
    let mc = FlutterMethodChannel(name: "com.itellios/bridge", binaryMessenger: messenger)
    mc.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
    methodChannel = mc
    let ec = FlutterEventChannel(name: "com.itellios/events", binaryMessenger: messenger)
    ec.setStreamHandler(self)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    eventSink = events
    for ev in pendingEvents { events(ev) }
    pendingEvents.removeAll()
    emitBleState()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }

  private func emitEvent(_ json: String) {
    DispatchQueue.main.async {
      if let sink = self.eventSink {
        sink(json)
      } else {
        if self.pendingEvents.count > 80 { self.pendingEvents.removeFirst() }
        self.pendingEvents.append(json)
      }
    }
  }

  private func emitDict(_ dict: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: dict),
       let text = String(data: data, encoding: .utf8) {
      emitEvent(text)
    }
  }

  /// True only when the BLE link is up, the session key exists and encrypted traffic can flow.
  private var isLinkReady: Bool {
    peripheral?.state == .connected &&
      writeCharacteristic != nil &&
      handshakeDone &&
      sessionEncKey != nil
  }

  private func emitBleState() {
    emitDict([
      "type": "ble_state",
      "connected": isLinkReady,
      "scanning": centralManager?.isScanning ?? false
    ])
  }

  // MARK: - Method channel

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "requestPermissions":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
        DispatchQueue.main.async { result(granted) }
      }

    case "configureLink":
      var ok = false
      if let args = call.arguments as? [String: Any] {
        let newDeviceId = args["deviceId"] as? String ?? ""
        let rawB64 = args["pskB64"] as? String ?? ""
        let enabled = args["enabled"] as? Bool ?? true

        if !enabled && newDeviceId.isEmpty {
          // Unpairing: forget the stored secret as well.
          KeychainStore.deleteAll()
          applyPsk("")
          deviceId = ""
          linkEnabled = false
          UserDefaults.standard.removeObject(forKey: Self.prefDeviceId)
          UserDefaults.standard.set(false, forKey: Self.prefLinkEnabled)
          stopLink()
          ok = true
        } else {
          deviceId = newDeviceId
          linkEnabled = enabled
          // An empty pskB64 means "reuse the secret that is already in the Keychain".
          let effective = rawB64.isEmpty
            ? (KeychainStore.load(account: newDeviceId) ?? "")
            : rawB64
          applyPsk(effective)
          if !effective.isEmpty && !newDeviceId.isEmpty {
            KeychainStore.save(effective, account: newDeviceId)
          }

          var ips: [String] = []
          if let arr = args["lanIps"] as? [String] { ips = arr }
          let port = (args["lanPort"] as? NSNumber)?.intValue ?? 8765
          lanAudio.configure(ips: ips, port: port, aesKeyB64: effective)

          let ud = UserDefaults.standard
          ud.set(deviceId, forKey: Self.prefDeviceId)
          ud.set(linkEnabled, forKey: Self.prefLinkEnabled)

          if linkEnabled, psk != nil {
            startLink()
            ok = true
          } else {
            stopLink()
            ok = !linkEnabled
          }
        }
      }
      result(ok)

    case "getLinkStatus":
      result([
        "connected": isLinkReady,
        "scanning": centralManager?.isScanning ?? false
      ])

    case "rescanBle":
      if linkEnabled { scanForGateway(force: true) }
      result(true)

    case "dial":
      guard isLinkReady,
            let args = call.arguments as? [String: Any],
            let number = args["number"] as? String,
            !number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        result(false)
        return
      }
      let talkOnIphone = args["talkOnIphone"] as? Bool ?? true
      let callId = (args["callId"] as? String) ?? UUID().uuidString
      let name = (args["contactName"] as? String) ?? ""
      var payload: [String: Any] = [
        "type": "dial",
        "callId": callId,
        "number": number,
        "autoAudio": talkOnIphone,
        "mode": "auto"
      ]
      if let simSlot = args["simSlot"] as? Int {
        payload["simSlot"] = simSlot
      }
      if talkOnIphone {
        startCallKitOutgoingCall(callId: callId, phoneNumber: number, callerName: name)
      }
      sendPlain(payload)
      result(true)

    case "answer":
      guard isLinkReady else { result(false); return }
      if let args = call.arguments as? [String: Any],
         let callId = args["callId"] as? String,
         let uuid = activeCalls[callId] {
        callController.request(CXTransaction(action: CXAnswerCallAction(call: uuid)), completionHandler: nil)
      } else {
        sendPlain(["type": "answer"])
        sendPlain(["type": "audio_start", "mode": "auto"])
      }
      result(true)

    case "hangup":
      let callId = (call.arguments as? [String: Any])?["callId"] as? String
      lanAudio.stop()
      if let cid = callId, !cid.isEmpty {
        if !endCall(callId: cid) { endAllCalls() }
      } else {
        endAllCalls()
      }
      if isLinkReady {
        sendPlain(["type": "hangup", "callId": callId ?? ""])
      }
      result(true)

    case "stopAudioRelay":
      pendingCallAudioStart = false
      lanAudio.stop()
      if isLinkReady { sendPlain(["type": "audio_stop"]) }
      result(true)

    case "sendSms":
      guard isLinkReady,
            let args = call.arguments as? [String: Any],
            let to = args["to"] as? String, !to.isEmpty,
            let body = args["body"] as? String, !body.isEmpty else {
        result(false)
        return
      }
      var payload: [String: Any] = ["type": "sms", "to": to, "body": body]
      if let msgId = args["messageId"] as? String { payload["messageId"] = msgId }
      if let simSlot = args["simSlot"] as? Int { payload["simSlot"] = simSlot }
      sendPlain(payload)
      result(true)

    case "setSimSlot":
      guard isLinkReady,
            let args = call.arguments as? [String: Any],
            let simSlot = args["simSlot"] as? Int else {
        result(false)
        return
      }
      sendPlain(["type": "set_sim_slot", "simSlot": simSlot])
      result(true)

    case "sendDtmf":
      guard isLinkReady,
            let args = call.arguments as? [String: Any],
            let digit = args["digit"] as? String else {
        result(false)
        return
      }
      sendPlain(["type": "dtmf", "digit": digit])
      result(true)

    case "requestSync":
      guard isLinkReady else { result(false); return }
      sendPlain(["type": "sync"])
      result(true)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Notifications

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if #available(iOS 14.0, *) {
      completionHandler([.banner, .sound, .list])
    } else {
      completionHandler([.alert, .sound])
    }
  }

  private func postSmsNotification(title: String, body: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    let req = UNNotificationRequest(identifier: "sms_\(UUID().uuidString)", content: content, trigger: nil)
    UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
  }

  // MARK: - Link lifecycle

  func startLink() {
    if centralManager == nil {
      centralManager = CBCentralManager(
        delegate: self,
        queue: nil,
        options: [CBCentralManagerOptionRestoreIdentifierKey: "com.itellios.ble.central"]
      )
    } else if centralManager?.state == .poweredOn {
      scanForGateway(force: false)
    }
  }

  func stopLink() {
    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    handshakeBackupWorkItem?.cancel()
    handshakeBackupWorkItem = nil
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    pingTimer?.invalidate()
    pingTimer = nil
    centralManager?.stopScan()
    if let p = peripheral {
      centralManager?.cancelPeripheralConnection(p)
    }
    peripheral = nil
    notifyCharacteristic = nil
    writeCharacteristic = nil
    sessionEncKey = nil
    handshakeDone = false
    privateKey = nil
    bleTxQueue.removeAll()
    pendingPlainChunks.removeAll()
    pendingChunkTime.removeAll()
    emitBleState()
  }

  private func scanForGateway(force: Bool) {
    guard let cm = centralManager, cm.state == .poweredOn else { return }
    if peripheral?.state == .connected && handshakeDone { return }

    if !force,
       let saved = UserDefaults.standard.string(forKey: "itell_peripheral_uuid"),
       let uuid = UUID(uuidString: saved),
       let known = cm.retrievePeripherals(withIdentifiers: [uuid]).first {
      peripheral = known
      known.delegate = self
      cm.connect(known, options: nil)
      emitBleState()
      return
    }

    scanTimeoutWorkItem?.cancel()
    cm.scanForPeripherals(
      withServices: [ItellProtocolConfig.serviceUUID],
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
    )
    emitBleState()
    let work = DispatchWorkItem { [weak self] in
      guard let self = self, self.centralManager?.isScanning == true else { return }
      self.centralManager?.stopScan()
      self.emitBleState()
    }
    scanTimeoutWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 25.0, execute: work)
  }

  // MARK: - CBCentralManagerDelegate

  func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
    restoreSavedConfig()
    if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
       let first = peripherals.first {
      peripheral = first
      first.delegate = self
    }
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    if central.state == .poweredOn && linkEnabled {
      if let p = peripheral {
        if p.state == .connected {
          p.discoverServices([ItellProtocolConfig.serviceUUID])
        } else {
          central.connect(p, options: nil)
        }
      } else {
        scanForGateway(force: false)
      }
    }
    emitBleState()
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    self.peripheral = peripheral
    peripheral.delegate = self
    UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "itell_peripheral_uuid")
    central.stopScan()
    central.connect(peripheral, options: nil)
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    peripheral.delegate = self
    handshakeDone = false
    sessionEncKey = nil
    reconnectAttempts = 0
    bleTxQueue.removeAll()
    peripheral.discoverServices([ItellProtocolConfig.serviceUUID])
    emitBleState()
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    if self.peripheral?.identifier == peripheral.identifier {
      notifyCharacteristic = nil
      writeCharacteristic = nil
      sessionEncKey = nil
      handshakeDone = false
      privateKey = nil
      bleTxQueue.removeAll()
      pendingPlainChunks.removeAll()
      pendingChunkTime.removeAll()
      handshakeBackupWorkItem?.cancel()
      handshakeBackupWorkItem = nil
      pingTimer?.invalidate()
      pingTimer = nil
      emitBleState()
      guard linkEnabled else { return }
      // Exponential backoff so a powered-off gateway cannot drain the battery,
      // and fall back to a fresh scan if the cached peripheral looks stale
      // (Android may rotate its BLE address).
      reconnectAttempts += 1
      let attempt = reconnectAttempts
      let delay = min(30.0, pow(2.0, Double(min(attempt, 5))))
      reconnectWorkItem?.cancel()
      let work = DispatchWorkItem { [weak self, weak peripheral] in
        guard let self = self, let peripheral = peripheral, self.linkEnabled else { return }
        if attempt >= 4 {
          self.reconnectAttempts = 0
          UserDefaults.standard.removeObject(forKey: "itell_peripheral_uuid")
          if self.peripheral?.identifier == peripheral.identifier { self.peripheral = nil }
          self.scanForGateway(force: true)
        } else {
          central.connect(peripheral, options: nil)
        }
      }
      reconnectWorkItem = work
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
  }

  // MARK: - CBPeripheralDelegate

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    for svc in peripheral.services ?? [] where svc.uuid == ItellProtocolConfig.serviceUUID {
      peripheral.discoverCharacteristics(
        [ItellProtocolConfig.rxFromGatewayUUID, ItellProtocolConfig.txToGatewayUUID],
        for: svc
      )
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    for c in service.characteristics ?? [] {
      if c.uuid == ItellProtocolConfig.rxFromGatewayUUID {
        notifyCharacteristic = c
        peripheral.setNotifyValue(true, for: c)
      } else if c.uuid == ItellProtocolConfig.txToGatewayUUID {
        writeCharacteristic = c
      }
    }
    emitBleState()
    if notifyCharacteristic != nil && writeCharacteristic != nil {
      handshakeBackupWorkItem?.cancel()
      let work = DispatchWorkItem { [weak self] in
        self?.beginHandshakeIfNeeded()
      }
      handshakeBackupWorkItem = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateNotificationStateFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard characteristic.uuid == ItellProtocolConfig.rxFromGatewayUUID,
          characteristic.isNotifying else { return }
    handshakeBackupWorkItem?.cancel()
    handshakeBackupWorkItem = nil
    beginHandshakeIfNeeded()
  }

  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    guard characteristic.uuid == ItellProtocolConfig.rxFromGatewayUUID,
          let data = characteristic.value, data.count >= 4 else { return }
    ingestChunk(data)
  }

  func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
    let v = RSSI.intValue
    let bars = v >= -55 ? 4 : v >= -70 ? 3 : v >= -82 ? 2 : v >= -92 ? 1 : 0
    emitDict(["type": "link_quality", "signal": bars, "rssi": v])
  }

  // MARK: - Chunked framing

  private func ingestChunk(_ data: Data) {
    let bytes = [UInt8](data)
    let msgId = bytes[0]
    let idx = Int(bytes[1])
    let total = Int(bytes[2])
    guard total > 0, idx < total, total <= 250 else { return }
    pruneStaleChunks()
    var entry = pendingPlainChunks[msgId] ?? (total: total, parts: [:])
    if entry.total != total {
      pendingPlainChunks.removeValue(forKey: msgId)
      pendingChunkTime.removeValue(forKey: msgId)
      return
    }
    if entry.parts[idx] == nil {
      entry.parts[idx] = data.subdata(in: 4..<data.count)
    }
    pendingPlainChunks[msgId] = entry
    pendingChunkTime[msgId] = Date()
    if entry.parts.count == total {
      pendingPlainChunks.removeValue(forKey: msgId)
      pendingChunkTime.removeValue(forKey: msgId)
      var full = Data()
      for i in 0..<total {
        if let part = entry.parts[i] { full.append(part) }
      }
      handleFullMessage(full)
    }
  }

  /// Drops half-assembled messages that never completed (bounded memory).
  private func pruneStaleChunks() {
    let cutoff = Date().addingTimeInterval(-10)
    for (key, ts) in pendingChunkTime where ts < cutoff {
      pendingPlainChunks.removeValue(forKey: key)
      pendingChunkTime.removeValue(forKey: key)
    }
  }

  private func sendFullMessage(_ payload: Data) {
    guard let p = peripheral,
          p.state == .connected,
          let rx = writeCharacteristic else { return }
    let writeType: CBCharacteristicWriteType =
      rx.properties.contains(.write) ? .withResponse : .withoutResponse
    let maxVal = max(20, p.maximumWriteValueLength(for: writeType))
    let maxChunk = max(16, min(480, maxVal - 4))
    let total = max(1, (payload.count + maxChunk - 1) / maxChunk)
    guard total <= 250 else { return }
    let msgId = outMsgCounter
    outMsgCounter = outMsgCounter &+ 1
    if outMsgCounter == 0 { outMsgCounter = 1 }
    for idx in 0..<total {
      let start = idx * maxChunk
      let end = min(start + maxChunk, payload.count)
      var packet = Data([msgId, UInt8(idx), UInt8(total), 0])
      packet.append(payload.subdata(in: start..<end))
      p.writeValue(packet, for: rx, type: writeType)
    }
  }

  /// Encrypts one ADPCM frame and queues it. Frames are drained respecting
  /// CoreBluetooth flow control instead of being dropped when the link is busy.
  private func sendBleAudioAdpcm(_ adpcm: Data) {
    guard handshakeDone, let encKey = sessionEncKey else { return }
    let nonce = AES.GCM.Nonce()
    guard let sealed = try? AES.GCM.seal(adpcm, using: encKey, nonce: nonce) else { return }
    var frame = Data([0x03])
    frame.append(Data(nonce))
    frame.append(sealed.ciphertext)
    frame.append(sealed.tag)
    bleTxQueue.append(frame)
    // Keep at most ~600 ms of audio queued; anything older is stale.
    if bleTxQueue.count > 20 { bleTxQueue.removeFirst(bleTxQueue.count - 20) }
    pumpBleAudio()
  }

  private func pumpBleAudio() {
    guard handshakeDone, let p = peripheral, p.state == .connected, let rx = writeCharacteristic else {
      bleTxQueue.removeAll()
      return
    }
    let maxVal = max(20, p.maximumWriteValueLength(for: .withoutResponse))
    let maxChunk = max(16, min(480, maxVal - 4))
    while p.canSendWriteWithoutResponse, !bleTxQueue.isEmpty {
      let frame = bleTxQueue.removeFirst()
      let total = max(1, (frame.count + maxChunk - 1) / maxChunk)
      guard total <= 250 else { continue }
      let msgId = outMsgCounter
      outMsgCounter = outMsgCounter &+ 1
      if outMsgCounter == 0 { outMsgCounter = 1 }
      for idx in 0..<total {
        let start = idx * maxChunk
        let end = min(start + maxChunk, frame.count)
        var packet = Data([msgId, UInt8(idx), UInt8(total), 0])
        packet.append(frame.subdata(in: start..<end))
        p.writeValue(packet, for: rx, type: .withoutResponse)
      }
    }
  }

  func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
    pumpBleAudio()
  }

  // MARK: - Session crypto (ECDH secp256r1 + HKDF-SHA256 + AES-GCM)

  private func beginHandshakeIfNeeded() {
    guard let psk = psk, !handshakeDone, writeCharacteristic != nil else { return }
    let key = P256.KeyAgreement.PrivateKey()
    privateKey = key
    var nonce = [UInt8](repeating: 0, count: 16)
    _ = SecRandomCopyBytes(kSecRandomDefault, 16, &nonce)
    localNonce = Data(nonce)

    let pub = key.publicKey.x963Representation
    var proofInput = Data(pub)
    proofInput.append(localNonce)
    let proof = HMAC<SHA256>.authenticationCode(
      for: proofInput,
      using: SymmetricKey(data: psk)
    )
    sendPlain([
      "type": "hello",
      "op": "hello",
      "eph": pub.base64EncodedString(),
      "nonce": localNonce.base64EncodedString(),
      "proof": Data(proof).base64EncodedString(),
      "device": deviceId
    ])
  }

  private func handleFullMessage(_ data: Data) {
    guard !data.isEmpty else { return }
    if handshakeDone, let encKey = sessionEncKey {
      let frameType = data[0]
      guard data.count > 1 + 12 + 16, frameType == 0x01 || frameType == 0x03 else { return }
      let nonce = data.subdata(in: 1..<13)
      let body = data.subdata(in: 13..<data.count)
      guard let nonceObj = try? AES.GCM.Nonce(data: nonce),
            let sealed = try? AES.GCM.SealedBox(
              nonce: nonceObj,
              ciphertext: body.prefix(body.count - 16),
              tag: body.suffix(16)
            ),
            let plain = try? AES.GCM.open(sealed, using: encKey) else {
        return
      }
      if frameType == 0x03 {
        lanAudio.feedIncomingBleAdpcm(plain)
      } else {
        handleJsonData(plain)
      }
    } else {
      handleJsonData(data)
    }
  }

  private func handleJsonData(_ data: Data) {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
    let type = (json["type"] ?? json["kind"] ?? json["op"]) as? String ?? ""

    switch type {
    case "hello":
      completeHandshake(json)

    case "ping":
      sendPlain(["type": "pong"])

    case "pong":
      // RSSI (not a hardcoded value) drives the signal indicator via readRSSI().
      break

    case "ring":
      if let ips = json["ips"] as? [String] {
        let port = (json["lanPort"] as? NSNumber)?.intValue ?? 8765
        lanAudio.configure(ips: ips, port: port, aesKeyB64: pskB64)
      }
      let callId = (json["callId"] as? String) ?? UUID().uuidString
      let number = (json["number"] as? String) ?? ""
      let name = (json["name"] ?? json["contactName"]) as? String ?? ""
      reportIncomingCall(callId: callId, callerName: name, phoneNumber: number)
      emitDict([
        "type": "ring",
        "callId": callId,
        "number": number,
        "name": name,
        "simSlot": (json["simSlot"] as? NSNumber)?.intValue ?? -1
      ])

    case "outgoing":
      // The gateway may assign its own callId; alias it onto the local CallKit call
      // so a later "end" closes the right call.
      let gatewayId = (json["callId"] as? String) ?? ""
      if let localId = pendingOutgoingCallId, let uuid = activeCalls[localId] {
        if !gatewayId.isEmpty, gatewayId != localId, activeCalls[gatewayId] == nil {
          activeCalls[gatewayId] = uuid
          gatewayAlias[gatewayId] = localId
        }
        callProvider.reportOutgoingCall(with: uuid, connectedAt: Date())
      }
      pendingOutgoingCallId = nil
      emitDict(json)

    case "end", "hangup", "call_state":
      let state = (json["state"] as? String) ?? "idle"
      let callId = (json["callId"] as? String) ?? ""
      if type == "call_state", state == "ringing" { break }
      let resolved = gatewayAlias[callId] ?? callId
      let isLocalActive = !callId.isEmpty &&
        (locallyAnsweredCallIds.contains(resolved) || outgoingCallIds.contains(resolved))
      if state == "offhook" {
        if !isLocalActive {
          if !callId.isEmpty {
            if !endCall(callId: callId) { endAllCalls() }
          } else {
            endAllCalls()
          }
        }
        emitDict(["type": "end", "state": state, "callId": callId])
      } else {
        if !callId.isEmpty {
          if !endCall(callId: callId) { endAllCalls() }
        } else {
          endAllCalls()
        }
        lanAudio.stop()
        emitDict(["type": "end", "state": "idle", "callId": callId])
      }

    case "sms_received":
      let from = (json["from"] ?? json["address"]) as? String ?? ""
      let name = (json["name"] ?? json["contactName"]) as? String ?? ""
      let body = (json["body"] ?? json["msg"]) as? String ?? ""
      postSmsNotification(
        title: name.isEmpty ? "پیامک از \(from)" : "پیامک از \(name)",
        body: body
      )
      emitDict([
        "type": "sms_received",
        "id": json["id"] ?? "",
        "from": from,
        "name": name,
        "body": body,
        "ts": (json["ts"] as? NSNumber)?.intValue ?? Int(Date().timeIntervalSince1970 * 1000)
      ])

    case "sms_sent":
      emitDict([
        "type": "sms_sent",
        "id": json["id"] ?? "",
        "to": (json["to"] ?? json["address"]) as? String ?? "",
        "body": (json["body"] ?? "") as? String ?? "",
        "ts": (json["ts"] as? NSNumber)?.intValue ?? Int(Date().timeIntervalSince1970 * 1000)
      ])

    case "battery":
      emitDict([
        "type": "gateway_info",
        "battery": (json["level"] ?? json["battery"]) as? Int ?? -1,
        "name": (json["name"] ?? json["device_name"]) as? String ?? ""
      ])

    case "gateway_info":
      if let ips = json["ips"] as? [String] {
        let port = (json["lanPort"] as? NSNumber)?.intValue ?? 8765
        lanAudio.configure(ips: ips, port: port, aesKeyB64: pskB64)
      }
      emitDict(json)

    case "link_quality", "audio_relay", "sms_status", "contacts":
      emitDict(json)

    case "call_log":
      emitDict([
        "type": "call_log",
        "number": (json["number"] ?? "") as? String ?? "",
        "name": (json["name"] ?? "") as? String ?? "",
        "kind": (json["kind"] ?? "incoming") as? String ?? "incoming",
        "ts": (json["ts"] as? NSNumber)?.intValue ?? 0
      ])

    case "sync":
      if let ips = json["ips"] as? [String] {
        let port = (json["lanPort"] as? NSNumber)?.intValue ?? 8765
        lanAudio.configure(ips: ips, port: port, aesKeyB64: pskB64)
      }
      emitDict(json)

    default:
      emitDict(["type": type.isEmpty ? "unknown" : type])
    }
  }

  private func completeHandshake(_ json: [String: Any]) {
    guard let priv = privateKey,
          let ephB64 = (json["eph"] ?? json["publicKey"]) as? String,
          let peerPubData = Data(base64Encoded: ephB64),
          let psk = psk,
          peerPubData.count == 65,
          let peerNonceB64 = json["nonce"] as? String,
          let peerNonce = Data(base64Encoded: peerNonceB64) else {
      emitDict(["type": "handshake_error", "message": "hello ناقص از اندروید"])
      return
    }
    // The proof is mandatory: a peer that omits it is not authenticated and must be rejected.
    guard let proofB64 = json["proof"] as? String,
          let proof = Data(base64Encoded: proofB64) else {
      emitDict(["type": "handshake_error", "message": "گیت‌وی اثبات کلید جفت‌سازی را نفرستاد"])
      return
    }
    var peerAuthInput = Data(peerPubData)
    peerAuthInput.append(peerNonce)
    let expected = Data(HMAC<SHA256>.authenticationCode(
      for: peerAuthInput,
      using: SymmetricKey(data: psk)
    ))
    guard expected == proof else {
      emitDict(["type": "handshake_error", "message": "اثبات کلید جفت‌سازی نادرست بود"])
      return
    }
    guard let peerPub = try? P256.KeyAgreement.PublicKey(x963Representation: peerPubData),
          let shared = try? priv.sharedSecretFromKeyAgreement(with: peerPub) else {
      emitDict(["type": "handshake_error", "message": "ECDH ناموفق"])
      return
    }
    var salt = localNonce
    salt.append(peerNonce)
    var info = ItellProtocolConfig.hkdfInfo
    info.append(psk)
    let okm = shared.hkdfDerivedSymmetricKey(
      using: SHA256.self,
      salt: salt,
      sharedInfo: info,
      outputByteCount: 32
    )
    sessionEncKey = okm
    handshakeDone = true
    privateKey = nil
    emitBleState()
    emitDict(["type": "handshake_ok"])

    startPingTimer()
    peripheral?.readRSSI()
    sendPlain(["type": "sync"])
  }

  private func startPingTimer() {
    pingTimer?.invalidate()
    let t = Timer(timeInterval: ItellProtocolConfig.pingInterval, repeats: true) { [weak self] _ in
      self?.sendPlain(["type": "ping"])
      self?.peripheral?.readRSSI()
    }
    RunLoop.main.add(t, forMode: .common)
    pingTimer = t
  }

  private func sendPlain(_ dict: [String: Any]) {
    var payload = dict
    if payload["id"] == nil {
      payload["id"] = UUID().uuidString
    }
    guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
    if handshakeDone, let encKey = sessionEncKey {
      let nonce = AES.GCM.Nonce()
      guard let sealed = try? AES.GCM.seal(data, using: encKey, nonce: nonce) else { return }
      var frame = Data([0x01])
      frame.append(Data(nonce))
      frame.append(sealed.ciphertext)
      frame.append(sealed.tag)
      sendFullMessage(frame)
    } else {
      sendFullMessage(data)
    }
  }

  // MARK: - CallKit

  func reportIncomingCall(callId: String, callerName: String, phoneNumber: String) {
    if activeCalls[callId] != nil { return }
    let uuid = UUID(uuidString: callId) ?? UUID()
    activeCalls[callId] = uuid
    uuidToCallId[uuid] = callId

    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .phoneNumber, value: phoneNumber)
    update.localizedCallerName = callerName.isEmpty ? phoneNumber : "\(callerName) (اندروید)"
    update.hasVideo = false
    update.supportsHolding = false
    update.supportsGrouping = false
    update.supportsUngrouping = false

    callProvider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
      if error != nil {
        self?.activeCalls.removeValue(forKey: callId)
        self?.uuidToCallId.removeValue(forKey: uuid)
      }
    }
  }

  func startCallKitOutgoingCall(callId: String, phoneNumber: String, callerName: String) {
    if activeCalls[callId] != nil { return }
    let uuid = UUID(uuidString: callId) ?? UUID()
    activeCalls[callId] = uuid
    uuidToCallId[uuid] = callId
    outgoingCallIds.insert(callId)
    pendingOutgoingCallId = callId

    let handle = CXHandle(type: .phoneNumber, value: phoneNumber)
    let action = CXStartCallAction(call: uuid, handle: handle)
    action.contactIdentifier = callerName.isEmpty ? phoneNumber : callerName
    callController.request(CXTransaction(action: action)) { [weak self] error in
      if error == nil {
        self?.callProvider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
      } else {
        self?.activeCalls.removeValue(forKey: callId)
        self?.uuidToCallId.removeValue(forKey: uuid)
        self?.outgoingCallIds.remove(callId)
        if self?.pendingOutgoingCallId == callId { self?.pendingOutgoingCallId = nil }
      }
    }
  }

  /// Ends the CallKit call matching `callId`. Returns false when no call matches,
  /// so callers can fall back to ending everything (e.g. gateway-side id mismatch).
  @discardableResult
  func endCall(callId: String) -> Bool {
    let localId = gatewayAlias[callId] ?? callId
    guard let uuid = activeCalls[localId] ?? activeCalls[callId] else { return false }
    locallyAnsweredCallIds.remove(localId)
    locallyAnsweredCallIds.remove(callId)
    outgoingCallIds.remove(localId)
    outgoingCallIds.remove(callId)
    if pendingOutgoingCallId == localId || pendingOutgoingCallId == callId {
      pendingOutgoingCallId = nil
    }
    for (gatewayId, mappedLocal) in Array(gatewayAlias) where mappedLocal == localId || mappedLocal == callId {
      gatewayAlias.removeValue(forKey: gatewayId)
    }
    gatewayAlias.removeValue(forKey: callId)
    activeCalls.removeValue(forKey: localId)
    activeCalls.removeValue(forKey: callId)
    programEndedUuids.insert(uuid)
    callController.request(CXTransaction(action: CXEndCallAction(call: uuid))) { [weak self] _ in
      self?.uuidToCallId.removeValue(forKey: uuid)
    }
    return true
  }

  func endAllCalls() {
    locallyAnsweredCallIds.removeAll()
    outgoingCallIds.removeAll()
    gatewayAlias.removeAll()
    pendingOutgoingCallId = nil
    for callId in Array(activeCalls.keys) { endCall(callId: callId) }
  }

  func providerDidReset(_ provider: CXProvider) {
    activeCalls.removeAll()
    uuidToCallId.removeAll()
    programEndedUuids.removeAll()
    locallyAnsweredCallIds.removeAll()
    outgoingCallIds.removeAll()
    gatewayAlias.removeAll()
    pendingOutgoingCallId = nil
    pendingCallAudioStart = false
    removeAudioSessionObservers()
    lanAudio.stop(silent: true)
  }

  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    let callId = uuidToCallId[action.callUUID] ?? ""
    if !callId.isEmpty {
      locallyAnsweredCallIds.insert(callId)
    }
    configureCallAudioSession()
    pendingCallAudioStart = true
    sendPlain(["type": "answer", "callId": callId])
    sendPlain(["type": "audio_start", "mode": "auto"])
    emitDict(["type": "call_answered_locally", "callId": callId])
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
    let callId = uuidToCallId[action.callUUID] ?? ""
    if !callId.isEmpty {
      outgoingCallIds.insert(callId)
    }
    configureCallAudioSession()
    pendingCallAudioStart = true
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    let uuid = action.callUUID
    let callId = uuidToCallId[uuid] ?? ""
    let wasProgrammatic = programEndedUuids.remove(uuid) != nil
    activeCalls.removeValue(forKey: callId)
    uuidToCallId.removeValue(forKey: uuid)
    locallyAnsweredCallIds.remove(callId)
    outgoingCallIds.remove(callId)
    if pendingOutgoingCallId == callId { pendingOutgoingCallId = nil }
    for (gatewayId, mappedLocal) in Array(gatewayAlias) where mappedLocal == callId {
      gatewayAlias.removeValue(forKey: gatewayId)
    }
    pendingCallAudioStart = false

    lanAudio.stop()
    if !wasProgrammatic {
      if isLinkReady { sendPlain(["type": "hangup", "callId": callId]) }
      emitDict(["type": "end", "state": "idle", "callId": callId])
    }
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
    lanAudio.setMuted(action.isMuted)
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXPlayDTMFAction) {
    let digits = action.digits
    if isLinkReady, !digits.isEmpty {
      sendPlain(["type": "dtmf", "digit": digits])
    }
    action.fulfill()
  }

  func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    // CallKit owns activation: configure the category here, not before the answer.
    configureCallAudioSession()
    installAudioSessionObservers()
    if pendingCallAudioStart {
      pendingCallAudioStart = false
      let bleReady = isLinkReady
      lanAudio.start(preferredMode: "auto", bleReady: bleReady)
    }
  }

  func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
    pendingCallAudioStart = false
    removeAudioSessionObservers()
    lanAudio.stop(silent: true)
  }

  private func configureCallAudioSession() {
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
    try? session.setPreferredSampleRate(ItellAudioRelay.sampleRate)
    try? session.setPreferredIOBufferDuration(0.02)
  }

  private func installAudioSessionObservers() {
    removeAudioSessionObservers()
    let center = NotificationCenter.default
    audioObservers.append(center.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let self = self,
            let info = note.userInfo,
            let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
      if type == .ended, !self.activeCalls.isEmpty, !self.lanAudio.isActive {
        let bleReady = self.isLinkReady
        self.lanAudio.start(preferredMode: "auto", bleReady: bleReady)
      }
    })
    audioObservers.append(center.addObserver(
      forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self = self, !self.activeCalls.isEmpty else { return }
      self.lanAudio.stop(silent: true)
      let bleReady = self.isLinkReady
      self.lanAudio.start(preferredMode: "auto", bleReady: bleReady)
    })
  }

  private func removeAudioSessionObservers() {
    for observer in audioObservers {
      NotificationCenter.default.removeObserver(observer)
    }
    audioObservers.removeAll()
  }
}

/// Standard 4-bit IMA-ADPCM + 16kHz <-> 8kHz resampler (bit-exact match with ImaAdpcm.kt).
enum ItellImaAdpcm {
  private static let stepTable: [Int] = [
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
    19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
    50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
    130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
    337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
    876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
    2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
    5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
  ]
  private static let indexTable: [Int] = [
    -1, -1, -1, -1, 2, 4, 6, 8,
    -1, -1, -1, -1, 2, 4, 6, 8
  ]

  static func downsample16kTo8k(_ pcm16k: Data) -> [Int16] {
    let inSamples = pcm16k.count / 2
    let outCount = inSamples / 2
    if outCount <= 0 { return [] }
    var out = [Int16](repeating: 0, count: outCount)
    pcm16k.withUnsafeBytes { raw in
      let bytes = raw.bindMemory(to: UInt8.self)
      for i in 0..<outCount {
        let p = i * 4
        let s0 = Int(Int16(bitPattern: UInt16(bytes[p]) | (UInt16(bytes[p + 1]) << 8)))
        let s1 = Int(Int16(bitPattern: UInt16(bytes[p + 2]) | (UInt16(bytes[p + 3]) << 8)))
        out[i] = Int16((s0 + s1) / 2)
      }
    }
    return out
  }

  static func upsample8kTo16k(_ samples8k: [Int16]) -> Data {
    if samples8k.isEmpty { return Data() }
    var out = Data(count: samples8k.count * 4)
    out.withUnsafeMutableBytes { raw in
      let bytes = raw.bindMemory(to: UInt8.self)
      for i in 0..<samples8k.count {
        let cur = Int(samples8k[i])
        let next = i + 1 < samples8k.count ? Int(samples8k[i + 1]) : cur
        let mid = (cur + next) / 2
        let p = i * 4
        let u0 = UInt16(bitPattern: Int16(cur))
        let u1 = UInt16(bitPattern: Int16(mid))
        bytes[p] = UInt8(u0 & 0xFF)
        bytes[p + 1] = UInt8((u0 >> 8) & 0xFF)
        bytes[p + 2] = UInt8(u1 & 0xFF)
        bytes[p + 3] = UInt8((u1 >> 8) & 0xFF)
      }
    }
    return out
  }

  static func encode(_ samples: [Int16]) -> Data {
    if samples.isEmpty { return Data() }
    var predictor = Int(samples[0])
    var stepIndex = 0
    let dataSamples = samples.count - 1
    var out = Data(count: 4 + (dataSamples + 1) / 2)
    let uPred = UInt16(bitPattern: Int16(predictor))
    out[0] = UInt8(uPred & 0xFF)
    out[1] = UInt8((uPred >> 8) & 0xFF)
    out[2] = UInt8(stepIndex)
    out[3] = UInt8(samples.count & 0xFF)

    var outPos = 4
    var lowNibble = 0
    var hasLow = false
    for i in 1..<samples.count {
      let sample = Int(samples[i])
      var step = stepTable[stepIndex]
      var diff = sample - predictor
      var nibble = 0
      if diff < 0 {
        nibble = 8
        diff = -diff
      }
      var delta = step >> 3
      if diff >= step {
        nibble |= 4
        diff -= step
        delta += step
      }
      step >>= 1
      if diff >= step {
        nibble |= 2
        diff -= step
        delta += step
      }
      step >>= 1
      if diff >= step {
        nibble |= 1
        delta += step
      }
      if (nibble & 8) != 0 {
        predictor -= delta
      } else {
        predictor += delta
      }
      predictor = max(-32768, min(32767, predictor))
      stepIndex = max(0, min(88, stepIndex + indexTable[nibble]))

      if !hasLow {
        lowNibble = nibble & 0x0F
        hasLow = true
      } else {
        out[outPos] = UInt8(((nibble & 0x0F) << 4) | lowNibble)
        outPos += 1
        hasLow = false
      }
    }
    if hasLow && outPos < out.count {
      out[outPos] = UInt8(lowNibble & 0x0F)
    }
    return out
  }

  static func decode(_ encoded: Data) -> [Int16] {
    if encoded.count < 4 { return [] }
    var predictor = Int(Int16(bitPattern: UInt16(encoded[0]) | (UInt16(encoded[1]) << 8)))
    var stepIndex = max(0, min(88, Int(encoded[2])))
    let countHint = Int(encoded[3])
    let maxSamples = 1 + (encoded.count - 4) * 2
    let targetSamples = (countHint >= 2 && countHint <= maxSamples) ? countHint : maxSamples
    var out = [Int16](repeating: 0, count: targetSamples)
    out[0] = Int16(predictor)

    var outIdx = 1
    for bIdx in 4..<encoded.count {
      let byteVal = Int(encoded[bIdx])
      for shift in [0, 4] {
        if outIdx >= targetSamples { break }
        let nibble = (byteVal >> shift) & 0x0F
        let step = stepTable[stepIndex]
        var delta = step >> 3
        if (nibble & 4) != 0 { delta += step }
        if (nibble & 2) != 0 { delta += step >> 1 }
        if (nibble & 1) != 0 { delta += step >> 2 }
        if (nibble & 8) != 0 {
          predictor -= delta
        } else {
          predictor += delta
        }
        predictor = max(-32768, min(32767, predictor))
        stepIndex = max(0, min(88, stepIndex + indexTable[nibble]))
        out[outIdx] = Int16(predictor)
        outIdx += 1
      }
    }
    return out
  }
}

/// Dual-mode voice relay: prefers the Android Wi-Fi/Hotspot WebSocket (16 kHz PCM16)
/// and falls back to BLE (8 kHz IMA-ADPCM) when no LAN path is reachable.
final class ItellAudioRelay: NSObject {
  static let sampleRate = 16000.0
  static let lanFrameBytes = 1280 // 40 ms of 16 kHz mono PCM16
  static let bleChunkBytes = 960 // 30 ms of 16 kHz mono PCM16

  enum RelayMode: String {
    case lan
    case ble
  }

  private var candidateIps: [String] = []
  private var lanPort: Int = 8765
  private var aesKey: Data?
  private(set) var isActive = false
  private(set) var activeMode: RelayMode = .lan
  private var isMuted = false

  var onStatus: ((Bool, String, String) -> Void)?
  var onBleModeSelected: (() -> Void)?
  var bleSendAdpcm: ((Data) -> Void)?

  // Audio I/O
  private var engine: AVAudioEngine?
  private var playerNode: AVAudioPlayerNode?
  private var converter: AVAudioConverter?
  private var pcmFormat: AVAudioFormat?

  // LAN transport
  private var wsTask: URLSessionWebSocketTask?
  private var urlSession: URLSession?
  private var lanAttemptIndex = 0
  private var lanProbeTimeout: DispatchWorkItem?
  private var lanConfirmedOpen = false
  private var lastGoodIp: String?
  private var preferredMode = "auto"
  private var bleReady = false

  // Playback jitter buffer
  private var playQueue: [Data] = []
  private var inFlight = 0
  private var playbackStarted = false
  private var playTimer: DispatchSourceTimer?
  private static let targetInFlight = 3 // ~120 ms prebuffer / target depth
  private static let maxQueued = 9 // hard cap on top of in-flight (~480 ms total)

  private var pendingOut = Data()
  private let audioQueue = DispatchQueue(label: "com.itellios.audio")

  // MARK: - Configuration

  func configure(ips: [String], port: Int, aesKeyB64: String) {
    audioQueue.async { [weak self] in
      guard let self = self else { return }
      if !ips.isEmpty {
        self.candidateIps = ips
        if let last = self.lastGoodIp, !ips.contains(last) { self.lastGoodIp = nil }
      }
      self.lanPort = port
      if let key = Data(base64Encoded: aesKeyB64), key.count == 32 {
        self.aesKey = key
      }
    }
  }

  func setMuted(_ muted: Bool) {
    audioQueue.async { [weak self] in
      self?.isMuted = muted
    }
  }

  func emitStatus(active: Bool, mode: String, message: String) {
    DispatchQueue.main.async { [weak self] in
      self?.onStatus?(active, mode, message)
    }
  }

  func start(preferredMode: String = "auto", bleReady: Bool) {
    audioQueue.async { [weak self] in
      guard let self = self, !self.isActive else { return }
      self.isMuted = false
      let app = AVAudioApplication.shared
      switch app.recordPermission {
      case .granted:
        self.beginStartOnAudioQueue(preferredMode: preferredMode, bleReady: bleReady)
      case .undetermined:
        AVAudioApplication.requestRecordPermission { [weak self] granted in
          self?.audioQueue.async {
            guard let self = self else { return }
            if granted {
              self.beginStartOnAudioQueue(preferredMode: preferredMode, bleReady: bleReady)
            } else {
              self.emitStatus(active: false, mode: "", message: "مجوز میکروفون داده نشده است")
            }
          }
        }
      case .denied:
        self.emitStatus(active: false, mode: "", message: "مجوز میکروفون در تنظیمات داده نشده است")
      @unknown default:
        self.emitStatus(active: false, mode: "", message: "وضعیت مجوز میکروفون نامشخص است")
      }
    }
  }

  func stop(silent: Bool = false) {
    audioQueue.async { [weak self] in
      guard let self = self else { return }
      let wasActive = self.isActive
      self.isActive = false
      self.teardownOnAudioQueue()
      if !silent && wasActive {
        self.emitStatus(active: false, mode: "", message: "انتقال صدا متوقف شد")
      }
    }
  }

  func feedIncomingBleAdpcm(_ adpcm: Data) {
    audioQueue.async { [weak self] in
      guard let self = self, self.isActive else { return }
      let samples8k = ItellImaAdpcm.decode(adpcm)
      if !samples8k.isEmpty {
        self.enqueuePlaybackOnAudioQueue(ItellImaAdpcm.upsample8kTo16k(samples8k))
      }
    }
  }

  // MARK: - Lifecycle (audioQueue)

  private func teardownOnAudioQueue() {
    closeWebSocket()
    playTimer?.cancel()
    playTimer = nil
    playQueue.removeAll()
    inFlight = 0
    playbackStarted = false
    if let engine = engine {
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
    }
    playerNode?.stop()
    engine = nil
    playerNode = nil
    converter = nil
    pcmFormat = nil
    pendingOut.removeAll()
    lanAttemptIndex = 0
  }

  private func beginStartOnAudioQueue(preferredMode: String, bleReady: Bool) {
    self.preferredMode = preferredMode
    self.bleReady = bleReady
    guard setupEngineOnAudioQueue() else {
      teardownOnAudioQueue()
      return
    }
    isActive = true
    let lanPossible = preferredMode != "ble" && aesKey != nil
    if lanPossible {
      emitStatus(active: true, mode: "", message: "در حال اتصال به مسیر صدای HD…")
      startLanAttempt(0)
    } else if preferredMode != "lan", bleReady {
      switchToBle()
    } else {
      isActive = false
      teardownOnAudioQueue()
      emitStatus(active: false, mode: "", message: "مسیر ارتباطی برای صدا برقرار نیست")
    }
  }

  private func switchToBle() {
    activeMode = .ble
    lanConfirmedOpen = false
    pendingOut.removeAll()
    DispatchQueue.main.async { [weak self] in self?.onBleModeSelected?() }
    emitStatus(active: true, mode: "ble", message: "مکالمه از طریق بلوتوث فعال شد")
  }

  // MARK: - LAN transport

  private func attemptOrder() -> [String] {
    var list: [String] = []
    if let last = lastGoodIp { list.append(last) }
    for ip in candidateIps where !list.contains(ip) { list.append(ip) }
    if list.isEmpty { list.append("192.168.43.1") }
    return list
  }

  private func startLanAttempt(_ index: Int) {
    let order = attemptOrder()
    guard index < order.count else {
      handleLanExhausted()
      return
    }
    lanAttemptIndex = index
    closeWebSocket()
    guard let url = URL(string: "ws://\(order[index]):\(lanPort)") else {
      startLanAttempt(index + 1)
      return
    }
    activeMode = .lan
    lanConfirmedOpen = false
    let cfg = URLSessionConfiguration.default
    cfg.timeoutIntervalForRequest = 5
    cfg.waitsForConnectivity = false
    let session = URLSession(configuration: cfg)
    urlSession = session
    let task = session.webSocketTask(with: url)
    wsTask = task
    task.resume()
    receiveLoop(task: task)
    sendAudioStartControl(attempt: 0, task: task)

    // If this IP does not confirm quickly, move on to the next candidate.
    lanProbeTimeout?.cancel()
    let probe = DispatchWorkItem { [weak self] in
      guard let self = self, self.isActive, self.activeMode == .lan, !self.lanConfirmedOpen,
            self.wsTask === task else { return }
      self.startLanAttempt(index + 1)
    }
    lanProbeTimeout = probe
    audioQueue.asyncAfter(deadline: .now() + 1.2, execute: probe)
  }

  private func closeWebSocket() {
    lanProbeTimeout?.cancel()
    lanProbeTimeout = nil
    wsTask?.cancel(with: .goingAway, timeout: 0.2)
    wsTask = nil
    urlSession?.invalidateAndCancel()
    urlSession = nil
    lanConfirmedOpen = false
  }

  private func handleLanExhausted() {
    lanProbeTimeout?.cancel()
    lanProbeTimeout = nil
    closeWebSocket()
    if bleReady, preferredMode != "lan" {
      switchToBle()
    } else {
      isActive = false
      teardownOnAudioQueue()
      emitStatus(active: false, mode: "", message: "مسیر ارتباطی برای صدا برقرار نیست")
    }
  }

  private func sendAudioStartControl(attempt: Int, task: URLSessionWebSocketTask) {
    let cmd: [String: Any] = ["id": UUID().uuidString, "type": "audio_start", "mode": "lan"]
    guard let data = try? JSONSerialization.data(withJSONObject: cmd),
          let text = String(data: data, encoding: .utf8) else {
      return
    }
    task.send(.string(text)) { [weak self] error in
      guard let self = self else { return }
      self.audioQueue.async {
        guard self.isActive, self.activeMode == .lan, self.wsTask === task else { return }
        if error == nil {
          self.confirmLan(task: task)
        } else if attempt < 2 {
          self.audioQueue.asyncAfter(deadline: .now() + 0.35) {
            self.sendAudioStartControl(attempt: attempt + 1, task: task)
          }
        }
      }
    }
  }

  private func confirmLan(task: URLSessionWebSocketTask) {
    guard !lanConfirmedOpen, isActive, activeMode == .lan, wsTask === task else { return }
    lanConfirmedOpen = true
    lanProbeTimeout?.cancel()
    lanProbeTimeout = nil
    if let host = task.originalRequest?.url?.host { lastGoodIp = host }
    emitStatus(active: true, mode: "lan", message: "مکالمه HD از طریق Wi-Fi/هات‌اسپات فعال شد")
  }

  private func receiveLoop(task: URLSessionWebSocketTask) {
    task.receive { [weak self] result in
      guard let self = self else { return }
      switch result {
      case .success(let message):
        self.audioQueue.async {
          guard self.isActive, self.activeMode == .lan, self.wsTask === task else { return }
          self.confirmLan(task: task)
          switch message {
          case .data(let data):
            if let plain = self.decrypt(data) {
              self.enqueuePlaybackOnAudioQueue(plain)
            }
          case .string(let text):
            // The gateway announces "audio_stop" when the call or relay ends.
            if let d = text.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               (obj["type"] as? String) == "audio_stop" {
              self.handleLanExhausted()
              return
            }
          @unknown default:
            break
          }
        }
        self.receiveLoop(task: task)
      case .failure:
        self.audioQueue.async {
          guard self.isActive, self.activeMode == .lan, self.wsTask === task else { return }
          self.startLanAttempt(self.lanAttemptIndex + 1)
        }
      }
    }
  }

  // MARK: - Audio engine

  private func setupEngineOnAudioQueue() -> Bool {
    do {
      let e = AVAudioEngine()
      let player = AVAudioPlayerNode()
      e.attach(player)
      guard let pcm16 = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: Self.sampleRate,
        channels: 1,
        interleaved: true
      ) else {
        return false
      }
      pcmFormat = pcm16
      e.connect(player, to: e.mainMixerNode, format: pcm16)

      let input = e.inputNode
      let inFormat = input.outputFormat(forBus: 0)
      guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
        emitStatus(active: false, mode: "", message: "ورودی میکروفون در دسترس نیست")
        return false
      }
      guard let conv = AVAudioConverter(from: inFormat, to: pcm16) else {
        return false
      }
      converter = conv

      let tapBuffer = AVAudioFrameCount(max(256, inFormat.sampleRate * 0.03))
      input.installTap(onBus: 0, bufferSize: tapBuffer, format: inFormat) { [weak self] buffer, _ in
        // The tap buffer is recycled once this block returns, so copy before hopping queues.
        guard let copy = buffer.copy() as? AVAudioPCMBuffer else { return }
        self?.audioQueue.async {
          self?.convertAndSendOnAudioQueue(copy)
        }
      }
      e.prepare()
      try e.start()
      player.play()
      engine = e
      playerNode = player
      startPlaybackTimer()
      return true
    } catch {
      emitStatus(active: false, mode: "", message: "خطا در راه‌اندازی صدا: \(error.localizedDescription)")
      return false
    }
  }

  private func startPlaybackTimer() {
    playTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: audioQueue)
    timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(5))
    timer.setEventHandler { [weak self] in self?.pumpPlayback() }
    timer.resume()
    playTimer = timer
  }

  /// Feeds the player at a steady rate while keeping a small, bounded buffer.
  private func pumpPlayback() {
    guard isActive, let player = playerNode else { return }
    if !playbackStarted {
      guard playQueue.count >= Self.targetInFlight else { return }
      playbackStarted = true
      player.play()
    }
    if inFlight == 0 && playQueue.isEmpty {
      // Underrun: rebuild the prebuffer before resuming so audio stays smooth.
      playbackStarted = false
      return
    }
    while inFlight < Self.targetInFlight, !playQueue.isEmpty {
      let pcm = playQueue.removeFirst()
      guard let buf = makeBuffer(pcm) else { continue }
      inFlight += 1
      player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
        self?.audioQueue.async {
          guard let self = self else { return }
          self.inFlight = max(0, self.inFlight - 1)
          self.pumpPlayback()
        }
      }
    }
  }

  private func makeBuffer(_ pcm: Data) -> AVAudioPCMBuffer? {
    guard pcm.count >= 2, let fmt = pcmFormat,
          let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(pcm.count / 2)),
          let channel = buf.mutableInt16ChannelData?[0] else {
      return nil
    }
    buf.frameLength = AVAudioFrameCount(pcm.count / 2)
    pcm.withUnsafeBytes { raw in
      if let base = raw.bindMemory(to: Int16.self).baseAddress {
        channel.update(from: base, count: pcm.count / 2)
      }
    }
    return buf
  }

  private func enqueuePlaybackOnAudioQueue(_ pcm: Data) {
    guard isActive, pcm.count >= 2 else { return }
    playQueue.append(pcm)
    if playQueue.count > Self.maxQueued {
      playQueue.removeFirst(playQueue.count - Self.maxQueued)
    }
    pumpPlayback()
  }

  private func convertAndSendOnAudioQueue(_ buffer: AVAudioPCMBuffer) {
    guard isActive, !isMuted, let conv = converter else { return }
    let ratio = Self.sampleRate / max(buffer.format.sampleRate, 1.0)
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
    guard capacity > 0,
          let outBuffer = AVAudioPCMBuffer(pcmFormat: conv.outputFormat, frameCapacity: capacity) else {
      return
    }
    var delivered = false
    var conversionError: NSError?
    let status = conv.convert(to: outBuffer, error: &conversionError) { _, outStatus in
      if delivered {
        outStatus.pointee = .noDataNow
        return nil
      }
      delivered = true
      outStatus.pointee = .haveData
      return buffer
    }
    guard status == .haveData, outBuffer.frameLength > 0,
          let channel = outBuffer.int16ChannelData else {
      return
    }
    let byteCount = Int(outBuffer.frameLength) * 2
    let pcm = channel.withMemoryRebound(to: UInt8.self, capacity: byteCount) { ptr in
      Data(bytes: ptr, count: byteCount)
    }
    pendingOut.append(pcm)

    if activeMode == .lan {
      while pendingOut.count >= Self.lanFrameBytes {
        let frame = pendingOut.prefix(Self.lanFrameBytes)
        pendingOut.removeFirst(Self.lanFrameBytes)
        if let encrypted = encrypt(Data(frame)) {
          wsTask?.send(.data(encrypted), completionHandler: nil)
        }
      }
    } else {
      while pendingOut.count >= Self.bleChunkBytes {
        let chunk = pendingOut.prefix(Self.bleChunkBytes)
        pendingOut.removeFirst(Self.bleChunkBytes)
        let adpcm = ItellImaAdpcm.encode(ItellImaAdpcm.downsample16kTo8k(Data(chunk)))
        if !adpcm.isEmpty {
          DispatchQueue.main.async { [weak self] in
            self?.bleSendAdpcm?(adpcm)
          }
        }
      }
    }
  }

  private func encrypt(_ plain: Data) -> Data? {
    guard let key = aesKey else { return nil }
    let nonce = AES.GCM.Nonce()
    guard let sealed = try? AES.GCM.seal(plain, using: SymmetricKey(data: key), nonce: nonce) else {
      return nil
    }
    var frame = Data([0x02, 0x00])
    frame.append(Data(nonce))
    frame.append(sealed.ciphertext)
    frame.append(sealed.tag)
    return frame
  }

  private func decrypt(_ frame: Data) -> Data? {
    guard let key = aesKey, frame.count > 16, frame[0] == 0x02 else { return nil }
    let nonceData = frame.subdata(in: 2..<14)
    let body = frame.subdata(in: 14..<frame.count)
    guard body.count > 16,
          let nonce = try? AES.GCM.Nonce(data: nonceData),
          let sealed = try? AES.GCM.SealedBox(
            nonce: nonce,
            ciphertext: body.prefix(body.count - 16),
            tag: body.suffix(16)
          ),
          let plain = try? AES.GCM.open(sealed, using: SymmetricKey(data: key)) else {
      return nil
    }
    return plain
  }
}
