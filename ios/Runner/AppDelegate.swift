import CallKit
import CoreBluetooth
import CryptoKit
import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var bridgeManager: IosBridgeManager?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    let mgr = IosBridgeManager.shared
    UNUserNotificationCenter.current().delegate = mgr
    mgr.restoreSavedConfig()
    if mgr.bleEnabled {
      mgr.startBle()
    }
    self.bridgeManager = mgr
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let messenger = engineBridge.applicationRegistrar.messenger()
    IosBridgeManager.shared.attachFlutterMessenger(messenger)
  }
}

final class IosBridgeManager: NSObject, CXProviderDelegate, CBCentralManagerDelegate, CBPeripheralDelegate, FlutterStreamHandler, UNUserNotificationCenterDelegate {
  static let shared = IosBridgeManager()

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

  private static let serviceUUID = CBUUID(string: "a7b30001-4c2d-4f1a-9e8b-1c2d3e4f5a6b")
  private static let txCharUUID = CBUUID(string: "a7b30002-4c2d-4f1a-9e8b-1c2d3e4f5a6b")
  private static let rxCharUUID = CBUUID(string: "a7b30003-4c2d-4f1a-9e8b-1c2d3e4f5a6b")

  private static let prefKeyAes = "pb_ios_aes_key"
  private static let prefKeyBridgeId = "pb_ios_bridge_id"
  private static let prefKeyBleEnabled = "pb_ios_ble_enabled"
  private static let prefKeyPeripheralUuid = "pb_ios_peripheral_uuid"

  private var methodChannel: FlutterMethodChannel?
  private var eventChannel: FlutterEventChannel?
  private var eventSink: FlutterEventSink?
  private var pendingEvents: [String] = []

  // CallKit
  private let callProvider: CXProvider
  private let callController = CXCallController()
  private var activeCalls: [String: UUID] = [:]
  private var uuidToCallId: [UUID: String] = [:]
  private var programEndedUuids: Set<UUID> = []

  // CoreBluetooth Central
  private var centralManager: CBCentralManager?
  private var connectedPeripheral: CBPeripheral?
  private var rxCharacteristic: CBCharacteristic?
  private var txMessageCounter: UInt8 = 1
  private var rxAssembly: [UInt8: (total: Int, chunks: [Int: Data])] = [:]
  private var scanTimeoutWorkItem: DispatchWorkItem?

  // Saved Crypto Config
  var aesKeyB64: String = ""
  var bridgeId: String = ""
  var bleEnabled: Bool = false

  private override init() {
    let config = CXProviderConfiguration()
    config.supportsVideo = false
    config.maximumCallsPerCallGroup = 1
    config.maximumCallGroups = 1
    config.supportedHandleTypes = [.phoneNumber]
    self.callProvider = CXProvider(configuration: config)
    super.init()
    self.callProvider.setDelegate(self, queue: nil)
  }

  func restoreSavedConfig() {
    let ud = UserDefaults.standard
    aesKeyB64 = ud.string(forKey: Self.prefKeyAes) ?? ""
    bridgeId = ud.string(forKey: Self.prefKeyBridgeId) ?? ""
    bleEnabled = ud.bool(forKey: Self.prefKeyBleEnabled)
  }

  func attachFlutterMessenger(_ messenger: FlutterBinaryMessenger) {
    let mc = FlutterMethodChannel(name: "com.phonebridge/ios_bridge", binaryMessenger: messenger)
    mc.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
    self.methodChannel = mc

    let ec = FlutterEventChannel(name: "com.phonebridge/ios_events", binaryMessenger: messenger)
    ec.setStreamHandler(self)
    self.eventChannel = ec
  }

  // MARK: - FlutterStreamHandler

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    self.eventSink = events
    for ev in pendingEvents {
      events(ev)
    }
    pendingEvents.removeAll()
    emitBleState()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    self.eventSink = nil
    return nil
  }

  private func emitEvent(_ jsonString: String) {
    DispatchQueue.main.async {
      if let sink = self.eventSink {
        sink(jsonString)
      } else {
        if self.pendingEvents.count > 100 {
          self.pendingEvents.removeFirst()
        }
        self.pendingEvents.append(jsonString)
      }
    }
  }

  private func emitBleState() {
    let isConnected = connectedPeripheral?.state == .connected && rxCharacteristic != nil
    let stateDict: [String: Any] = [
      "type": "ble_state",
      "connected": isConnected,
      "scanning": centralManager?.isScanning ?? false
    ]
    if let data = try? JSONSerialization.data(withJSONObject: stateDict),
       let text = String(data: data, encoding: .utf8) {
      emitEvent(text)
    }
  }

  // MARK: - MethodChannel Handler

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "requestPermissions":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
        DispatchQueue.main.async {
          result(granted)
        }
      }

    case "configureBle":
      if let args = call.arguments as? [String: Any] {
        bridgeId = args["bridgeId"] as? String ?? ""
        aesKeyB64 = args["aesKeyB64"] as? String ?? ""
        bleEnabled = args["enabled"] as? Bool ?? true

        let ud = UserDefaults.standard
        ud.set(bridgeId, forKey: Self.prefKeyBridgeId)
        ud.set(aesKeyB64, forKey: Self.prefKeyAes)
        ud.set(bleEnabled, forKey: Self.prefKeyBleEnabled)

        if bleEnabled && !aesKeyB64.isEmpty {
          startBle()
        } else {
          stopBle()
        }
      }
      result(true)

    case "getBleStatus":
      let isConnected = connectedPeripheral?.state == .connected && rxCharacteristic != nil
      result([
        "connected": isConnected,
        "scanning": centralManager?.isScanning ?? false
      ])

    case "sendBleMessage":
      if let args = call.arguments as? [String: Any],
         let envelope = args["envelope"] as? String {
        let ok = sendBleEnvelope(envelope)
        result(ok)
      } else {
        result(false)
      }

    case "rescanBle":
      if bleEnabled {
        scanForGateway(forceScan: true)
      }
      result(true)

    case "showIncomingCall":
      if let args = call.arguments as? [String: Any] {
        let callId = args["callId"] as? String ?? UUID().uuidString
        let number = args["number"] as? String ?? "ناشناس"
        let callerName = args["contactName"] as? String ?? ""
        reportIncomingCall(callId: callId, callerName: callerName, phoneNumber: number)
      }
      result(true)

    case "endIncomingCall":
      if let args = call.arguments as? [String: Any],
         let callId = args["callId"] as? String {
        endCall(callId: callId)
      } else {
        endAllCalls()
      }
      result(true)

    case "showSmsNotification":
      if let args = call.arguments as? [String: Any] {
        let title = args["title"] as? String ?? "پیامک جدید"
        let body = args["body"] as? String ?? ""
        let address = args["address"] as? String ?? ""
        postSmsNotification(title: title, body: body, address: address)
      }
      result(true)

    default:
      result(FlutterMethodNotImplemented)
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
    let display = callerName.isEmpty ? phoneNumber : "\(callerName) (اندروید)"
    update.localizedCallerName = display
    update.hasVideo = false
    update.supportsHolding = false
    update.supportsGrouping = false
    update.supportsUngrouping = false
    update.supportsDTMF = false

    callProvider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
      if error != nil {
        self?.activeCalls.removeValue(forKey: callId)
        self?.uuidToCallId.removeValue(forKey: uuid)
      }
    }
  }

  func endCall(callId: String) {
    guard let uuid = activeCalls[callId] else { return }
    programEndedUuids.insert(uuid)
    let action = CXEndCallAction(call: uuid)
    let tx = CXTransaction(action: action)
    callController.request(tx) { [weak self] _ in
      self?.activeCalls.removeValue(forKey: callId)
      self?.uuidToCallId.removeValue(forKey: uuid)
    }
  }

  func endAllCalls() {
    for callId in Array(activeCalls.keys) {
      endCall(callId: callId)
    }
  }

  func providerDidReset(_ provider: CXProvider) {
    activeCalls.removeAll()
    uuidToCallId.removeAll()
    programEndedUuids.removeAll()
  }

  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    let callId = uuidToCallId[action.callUUID] ?? ""
    sendCallActionToDartAndBle(actionName: "answer", callId: callId)
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    let uuid = action.callUUID
    let callId = uuidToCallId[uuid] ?? ""
    let wasProgrammatic = programEndedUuids.remove(uuid) != nil
    activeCalls.removeValue(forKey: callId)
    uuidToCallId.removeValue(forKey: uuid)

    if !wasProgrammatic {
      sendCallActionToDartAndBle(actionName: "reject", callId: callId)
    }
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
    action.fulfill()
  }

  private func sendCallActionToDartAndBle(actionName: String, callId: String) {
    let uiPayload: [String: Any] = [
      "type": "ios_callkit_action",
      "action": actionName,
      "callId": callId
    ]
    if let data = try? JSONSerialization.data(withJSONObject: uiPayload),
       let text = String(data: data, encoding: .utf8) {
      emitEvent(text)
    }

    // Also attempt direct BLE dispatch in case Flutter UI is suspended in background
    let cmd: [String: Any] = [
      "id": UUID().uuidString,
      "type": "call_action",
      "action": actionName,
      "callId": callId
    ]
    if let cmdData = try? JSONSerialization.data(withJSONObject: cmd),
       let cmdJson = String(data: cmdData, encoding: .utf8),
       let envelope = encryptEnvelope(plainJson: cmdJson, keyBase64: aesKeyB64) {
      _ = sendBleEnvelope(envelope)
    }
  }

  // MARK: - Local Notifications

  func postSmsNotification(title: String, body: String, address: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    content.userInfo = ["address": address]

    let req = UNNotificationRequest(
      identifier: "sms_\(UUID().uuidString)",
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
  }

  // MARK: - CoreBluetooth Central (Battery-Optimized)

  func startBle() {
    if centralManager == nil {
      centralManager = CBCentralManager(
        delegate: self,
        queue: nil,
        options: [CBCentralManagerOptionRestoreIdentifierKey: "com.phonebridge.ble.central"]
      )
    } else if centralManager?.state == .poweredOn {
      scanForGateway(forceScan: false)
    }
  }

  func stopBle() {
    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    centralManager?.stopScan()
    if let p = connectedPeripheral {
      centralManager?.cancelPeripheralConnection(p)
    }
    connectedPeripheral = nil
    rxCharacteristic = nil
    emitBleState()
  }

  private func scanForGateway(forceScan: Bool) {
    guard let cm = centralManager, cm.state == .poweredOn else { return }
    if connectedPeripheral?.state == .connected { return }

    // Prefer OS-managed passive reconnection using saved peripheral UUID (minimal battery impact)
    if !forceScan,
       let savedStr = UserDefaults.standard.string(forKey: Self.prefKeyPeripheralUuid),
       let savedUuid = UUID(uuidString: savedStr),
       let known = cm.retrievePeripherals(withIdentifiers: [savedUuid]).first {
      connectedPeripheral = known
      known.delegate = self
      cm.connect(known, options: nil)
      emitBleState()
      return
    }

    scanTimeoutWorkItem?.cancel()
    cm.scanForPeripherals(
      withServices: [Self.serviceUUID],
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
    )
    emitBleState()

    // Stop active BLE radio scan after 25s if gateway is out of range to preserve iPhone battery
    let work = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      if self.centralManager?.isScanning == true {
        self.centralManager?.stopScan()
        self.emitBleState()
      }
    }
    scanTimeoutWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 25.0, execute: work)
  }

  func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
    restoreSavedConfig()
    if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
       let first = peripherals.first {
      connectedPeripheral = first
      first.delegate = self
    }
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    if central.state == .poweredOn && bleEnabled {
      if let p = connectedPeripheral {
        if p.state == .connected {
          p.discoverServices([Self.serviceUUID])
        } else {
          central.connect(p, options: nil)
        }
      } else {
        scanForGateway(forceScan: false)
      }
    } else {
      emitBleState()
    }
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    connectedPeripheral = peripheral
    peripheral.delegate = self
    UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.prefKeyPeripheralUuid)
    central.stopScan()
    central.connect(peripheral, options: nil)
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    peripheral.delegate = self
    peripheral.discoverServices([Self.serviceUUID])
    emitBleState()
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    if connectedPeripheral?.identifier == peripheral.identifier {
      rxCharacteristic = nil
      emitBleState()
      if bleEnabled {
        central.connect(peripheral, options: nil)
      }
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard let services = peripheral.services else { return }
    for svc in services where svc.uuid == Self.serviceUUID {
      peripheral.discoverCharacteristics([Self.txCharUUID, Self.rxCharUUID], for: svc)
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didDiscoverCharacteristicsFor service: CBService,
    error: Error?
  ) {
    guard let chars = service.characteristics else { return }
    for c in chars {
      if c.uuid == Self.txCharUUID {
        peripheral.setNotifyValue(true, for: c)
      } else if c.uuid == Self.rxCharUUID {
        rxCharacteristic = c
      }
    }
    emitBleState()
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard characteristic.uuid == Self.txCharUUID,
          let data = characteristic.value,
          data.count >= 4 else { return }

    let msgId = data[0]
    let idx = Int(data[1])
    let total = Int(data[2])
    if total <= 0 || idx >= total || total > 250 { return }

    var entry = rxAssembly[msgId] ?? (total: total, chunks: [:])
    if entry.total != total {
      rxAssembly.removeValue(forKey: msgId)
      return
    }
    if entry.chunks[idx] == nil {
      entry.chunks[idx] = data.subdata(in: 4..<data.count)
    }
    rxAssembly[msgId] = entry

    if entry.chunks.count == total {
      rxAssembly.removeValue(forKey: msgId)
      var full = Data()
      for i in 0..<total {
        if let part = entry.chunks[i] {
          full.append(part)
        }
      }
      if let envelope = String(data: full, encoding: .utf8) {
        handleDecryptedBleEnvelope(envelope)
      }
    }
  }

  private func handleDecryptedBleEnvelope(_ envelope: String) {
    guard !aesKeyB64.isEmpty,
          let plain = decryptEnvelope(envelopeJson: envelope, keyBase64: aesKeyB64),
          let data = plain.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return
    }

    let type = json["type"] as? String ?? ""
    if type == "call_ringing" {
      let callId = json["callId"] as? String ?? UUID().uuidString
      let num = json["number"] as? String ?? "ناشناس"
      let name = json["contactName"] as? String ?? ""
      reportIncomingCall(callId: callId, callerName: name, phoneNumber: num)
    } else if type == "call_idle" || type == "call_offhook" {
      let callId = json["callId"] as? String ?? ""
      if !callId.isEmpty {
        endCall(callId: callId)
      } else {
        endAllCalls()
      }
    } else if type == "sms_received" {
      let address = json["address"] as? String ?? ""
      let contactName = json["contactName"] as? String ?? ""
      let body = json["body"] as? String ?? ""
      let sender = contactName.isEmpty ? address : "\(contactName) (\(address))"
      postSmsNotification(title: "پیامک از \(sender)", body: body, address: address)
    }

    var enriched = json
    enriched["_via"] = "ble"
    if let enrichedData = try? JSONSerialization.data(withJSONObject: enriched),
       let enrichedText = String(data: enrichedData, encoding: .utf8) {
      emitEvent(enrichedText)
    } else {
      emitEvent(plain)
    }
  }

  func sendBleEnvelope(_ envelope: String) -> Bool {
    guard let p = connectedPeripheral,
          p.state == .connected,
          let rx = rxCharacteristic,
          let payload = envelope.data(using: .utf8) else {
      return false
    }
    let writeType: CBCharacteristicWriteType = rx.properties.contains(.write) ? .withResponse : .withoutResponse
    let maxVal = max(20, p.maximumWriteValueLength(for: writeType))
    let chunkSize = max(16, min(480, maxVal - 4))
    let total = max(1, (payload.count + chunkSize - 1) / chunkSize)
    if total > 250 { return false }

    let msgId = txMessageCounter
    txMessageCounter = txMessageCounter &+ 1
    if txMessageCounter == 0 { txMessageCounter = 1 }

    for idx in 0..<total {
      let start = idx * chunkSize
      let end = min(start + chunkSize, payload.count)
      var packet = Data([msgId, UInt8(idx), UInt8(total), 0])
      packet.append(payload.subdata(in: start..<end))
      p.writeValue(packet, for: rx, type: writeType)
    }
    return true
  }

  // MARK: - AES-256-GCM Interop with Android/Dart

  private func encryptEnvelope(plainJson: String, keyBase64: String) -> String? {
    guard let keyData = Data(base64Encoded: keyBase64),
          keyData.count == 32,
          let plainData = plainJson.data(using: .utf8) else { return nil }
    let key = SymmetricKey(data: keyData)
    let nonce = AES.GCM.Nonce()
    guard let sealed = try? AES.GCM.seal(plainData, using: key, nonce: nonce) else { return nil }
    let dict: [String: Any] = [
      "v": 1,
      "iv": Data(nonce).base64EncodedString(),
      "ct": sealed.ciphertext.base64EncodedString(),
      "tag": sealed.tag.base64EncodedString()
    ]
    guard let out = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
    return String(data: out, encoding: .utf8)
  }

  private func decryptEnvelope(envelopeJson: String, keyBase64: String) -> String? {
    guard let keyData = Data(base64Encoded: keyBase64),
          keyData.count == 32,
          let envData = envelopeJson.data(using: .utf8),
          let dict = try? JSONSerialization.jsonObject(with: envData) as? [String: Any],
          (dict["v"] as? Int) == 1,
          let ivStr = dict["iv"] as? String,
          let ctStr = dict["ct"] as? String,
          let tagStr = dict["tag"] as? String,
          let ivData = Data(base64Encoded: ivStr),
          let ctData = Data(base64Encoded: ctStr),
          let tagData = Data(base64Encoded: tagStr),
          let nonce = try? AES.GCM.Nonce(data: ivData),
          let sealed = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ctData, tag: tagData) else {
      return nil
    }
    let key = SymmetricKey(data: keyData)
    guard let plain = try? AES.GCM.open(sealed, using: key) else { return nil }
    return String(data: plain, encoding: .utf8)
  }
}
