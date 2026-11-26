import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import '../models/call_record.dart';
import '../models/pairing_config.dart';
import '../models/sms_message.dart';
import '../utils/phone_utils.dart';
import 'android_bridge_service.dart';
import 'database_service.dart';
import 'ios_bridge_service.dart';
import 'remote_transport_service.dart';

class BridgeLogEntry {
  final int timestamp;
  final String text;
  final String via;

  BridgeLogEntry({
    required this.timestamp,
    required this.text,
    this.via = '',
  });
}

class AppController extends ChangeNotifier {
  static const _prefRole = 'pb_device_role';
  static const _prefPairingJson = 'pb_pairing_json';
  static const _prefForwardingActive = 'pb_forwarding_active';
  static const _uuid = Uuid();

  final DatabaseService db;
  final AndroidBridgeService androidBridge = AndroidBridgeService();
  final IosBridgeService iosBridge = IosBridgeService();
  late final RemoteTransportService remoteTransport;

  DeviceRole role = DeviceRole.unset;
  PairingConfig? pairingConfig;

  // Android Gateway status
  bool androidServiceRunning = false;
  int androidLanClients = 0;
  int androidBleClients = 0;
  bool androidMqttConnected = false;
  List<String> androidIps = [];
  bool batteryOptIgnored = false;

  // iPhone Remote status
  RemoteTransportState remoteState = const RemoteTransportState();
  bool forwardingActive = false;
  ActiveCallState? activeCall;
  String? statusFeedback;

  // Data
  List<SmsThreadSummary> threads = [];
  List<CallRecord> callLogs = [];
  final List<BridgeLogEntry> logs = [];

  bool initialized = false;
  bool syncing = false;
  StreamSubscription? _androidEventSub;

  AppController({DatabaseService? db}) : db = db ?? DatabaseService() {
    remoteTransport = RemoteTransportService(
      iosBridge: iosBridge,
      onEvent: _handleRemoteInboundEvent,
      onStateChanged: (st) {
        remoteState = st;
        notifyListeners();
      },
    );
  }

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    role = DeviceRole.fromStorage(prefs.getString(_prefRole));
    forwardingActive = prefs.getBool(_prefForwardingActive) ?? false;

    final rawPair = prefs.getString(_prefPairingJson);
    if (rawPair != null && rawPair.isNotEmpty) {
      try {
        pairingConfig = PairingConfig.fromJson(
          Map<String, dynamic>.from(jsonDecode(rawPair) as Map),
        );
      } catch (_) {}
    }

    if (role != DeviceRole.unset) {
      await refreshLocalData();
    }

    if (role == DeviceRole.androidGateway && Platform.isAndroid) {
      await _initAndroidGatewayMode();
    } else if (role == DeviceRole.iosRemote) {
      await _initIosRemoteMode();
    }

    initialized = true;
    notifyListeners();
  }

  /// Exposes inbound event ingestion for automated unit/widget testing.
  @visibleForTesting
  Future<void> simulateInboundEvent(Map<String, dynamic> event, {String via = 'test'}) {
    return _handleRemoteInboundEvent(event, via);
  }

  Future<void> setRole(DeviceRole newRole) async {
    if (role == newRole) return;
    await _teardownCurrentMode();
    role = newRole;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefRole, newRole.storageKey);

    if (newRole == DeviceRole.androidGateway && Platform.isAndroid) {
      await _initAndroidGatewayMode();
    } else if (newRole == DeviceRole.iosRemote) {
      await _initIosRemoteMode();
    }
    notifyListeners();
  }

  Future<void> _teardownCurrentMode() async {
    await _androidEventSub?.cancel();
    _androidEventSub = null;
    await remoteTransport.stop();
    activeCall = null;
  }

  Future<void> _initAndroidGatewayMode() async {
    if (!Platform.isAndroid) return;
    pairingConfig = await androidBridge.getPairingConfig();
    await refreshAndroidStatus();

    _androidEventSub?.cancel();
    _androidEventSub = androidBridge.eventStream.listen(_handleAndroidNativeEvent);

    // Load initial SMS/Calls from Android system if user already granted permissions
    await syncAndroidSystemHistory();
  }

  Future<void> _initIosRemoteMode() async {
    if (Platform.isIOS) {
      await iosBridge.requestPermissions();
    }
    final cfg = pairingConfig;
    if (cfg != null && cfg.isValid) {
      await remoteTransport.start(cfg);
      await requestRemoteSync();
    }
  }

  Future<void> refreshAndroidStatus() async {
    if (!Platform.isAndroid) return;
    final status = await androidBridge.getServiceStatus();
    androidServiceRunning = status['running'] == true;
    androidLanClients = (status['lanClients'] as num?)?.toInt() ?? 0;
    androidBleClients = (status['bleClients'] as num?)?.toInt() ?? 0;
    androidMqttConnected = status['mqttConnected'] == true;
    final rawIps = status['ips'];
    if (rawIps is List) {
      androidIps = rawIps.map((e) => e.toString()).toList();
    }
    forwardingActive = status['forwardingActive'] == true;
    batteryOptIgnored = await androidBridge.isBatteryOptimizationIgnored();
    pairingConfig = await androidBridge.getPairingConfig();
    notifyListeners();
  }

  Future<void> startAndroidGateway() async {
    if (!Platform.isAndroid) return;
    await androidBridge.startService();
    _addLog('سرویس پل تماس اندروید فعال شد', via: 'system');
    await Future.delayed(const Duration(milliseconds: 400));
    await refreshAndroidStatus();
    await syncAndroidSystemHistory();
  }

  Future<void> stopAndroidGateway() async {
    if (!Platform.isAndroid) return;
    await androidBridge.stopService();
    _addLog('سرویس متوقف شد', via: 'system');
    await Future.delayed(const Duration(milliseconds: 300));
    await refreshAndroidStatus();
  }

  Future<void> regeneratePairingKey() async {
    if (!Platform.isAndroid) return;
    pairingConfig = await androidBridge.regeneratePairingConfig();
    _addLog('کلید جفت‌سازی جدید تولید شد', via: 'security');
    notifyListeners();
  }

  Future<void> updateGatewaySettings({
    int? lanPort,
    String? mqttHost,
    int? mqttPort,
    bool? mqttUseTls,
    String? iphoneNumber,
  }) async {
    if (role == DeviceRole.androidGateway && Platform.isAndroid) {
      await androidBridge.updateConfig(
        lanPort: lanPort,
        mqttHost: mqttHost,
        mqttPort: mqttPort,
        mqttUseTls: mqttUseTls,
        iphoneNumber: iphoneNumber,
      );
      pairingConfig = await androidBridge.getPairingConfig();
      await refreshAndroidStatus();
    } else if (pairingConfig != null) {
      final updated = pairingConfig!.copyWith(
        lanPort: lanPort,
        mqttHost: mqttHost,
        mqttPort: mqttPort,
        mqttUseTls: mqttUseTls,
        iphoneNumber: iphoneNumber,
      );
      await saveRemotePairingConfig(updated);
    }
  }

  Future<void> saveRemotePairingConfig(PairingConfig config) async {
    pairingConfig = config;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefPairingJson, jsonEncode(config.toJson()));
    _addLog('تنظیمات اتصال با اندروید ذخیره شد', via: 'pairing');
    notifyListeners();

    if (role == DeviceRole.iosRemote) {
      await remoteTransport.start(config);
      await requestRemoteSync();
    }
  }

  Future<void> syncAndroidSystemHistory() async {
    if (!Platform.isAndroid) return;
    syncing = true;
    notifyListeners();
    try {
      final data = await androidBridge.getSystemSyncData();
      if (data != null) {
        await _ingestSyncPayload(data);
      }
    } finally {
      syncing = false;
      notifyListeners();
    }
  }

  Future<void> requestRemoteSync() async {
    if (!remoteState.anyConnected) {
      remoteTransport.reconnectNow();
    }
    syncing = true;
    notifyListeners();
    await remoteTransport.sendCommand({
      'id': _uuid.v4(),
      'type': 'sync_request',
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    });
    Future.delayed(const Duration(seconds: 3), () {
      if (syncing) {
        syncing = false;
        notifyListeners();
      }
    });
  }

  Future<void> sendSms(String to, String body) async {
    final cleanTo = PhoneUtils.toEnglishDigits(to).trim();
    final cleanBody = body.trim();
    if (cleanTo.isEmpty || cleanBody.isEmpty) return;

    final msgId = _uuid.v4();
    final norm = PhoneUtils.normalizePhone(cleanTo);
    final record = SmsRecord(
      id: msgId,
      address: cleanTo,
      normalizedAddress: norm.isNotEmpty ? norm : cleanTo,
      contactName: '',
      body: cleanBody,
      timestamp: DateTime.now().millisecondsSinceEpoch,
      isIncoming: false,
      status: 'sending',
      isRead: true,
    );
    await db.upsertSms(record);
    await refreshLocalData();

    if (role == DeviceRole.androidGateway && Platform.isAndroid) {
      final res = await androidBridge.sendLocalSms(
        messageId: msgId,
        to: cleanTo,
        body: cleanBody,
      );
      if (res['ok'] != true) {
        await db.updateSmsStatus(
          msgId,
          'failed',
          (res['error'] ?? 'خطا در ارسال').toString(),
        );
        await refreshLocalData();
      }
    } else {
      final sentToBridge = await remoteTransport.sendCommand({
        'id': _uuid.v4(),
        'type': 'send_sms',
        'messageId': msgId,
        'to': cleanTo,
        'body': cleanBody,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      });
      if (!sentToBridge) {
        await db.updateSmsStatus(msgId, 'failed', 'اتصال به اندروید برقرار نیست');
        await refreshLocalData();
      }
    }
  }

  Future<void> rejectIncomingCall() async {
    final call = activeCall;
    if (Platform.isIOS && call != null) {
      await iosBridge.endIncomingCall(call.callId);
    }
    if (role == DeviceRole.androidGateway && Platform.isAndroid) {
      await androidBridge.executeCallAction(action: 'reject');
    } else {
      await remoteTransport.sendCommand({
        'id': _uuid.v4(),
        'type': 'call_action',
        'action': 'reject',
        'callId': call?.callId ?? '',
      });
    }
    activeCall = null;
    notifyListeners();
  }

  Future<void> answerIncomingCallOnAndroid() async {
    final call = activeCall;
    if (role == DeviceRole.androidGateway && Platform.isAndroid) {
      await androidBridge.executeCallAction(action: 'answer');
    } else {
      await remoteTransport.sendCommand({
        'id': _uuid.v4(),
        'type': 'call_action',
        'action': 'answer',
        'callId': call?.callId ?? '',
      });
    }
  }

  Future<void> autoReplyAndReject(String smsText) async {
    final call = activeCall;
    if (Platform.isIOS && call != null) {
      await iosBridge.endIncomingCall(call.callId);
    }
    await remoteTransport.sendCommand({
      'id': _uuid.v4(),
      'type': 'call_action',
      'action': 'auto_reply_sms',
      'number': call?.number ?? '',
      'smsBody': smsText,
    });
    activeCall = null;
    _addLog('رد تماس و ارسال پیامک خودکار انجام شد', via: 'call');
    notifyListeners();
  }

  Future<void> dialOnAndroid(String number) async {
    final clean = PhoneUtils.toEnglishDigits(number).trim();
    if (clean.isEmpty) return;
    if (role == DeviceRole.androidGateway && Platform.isAndroid) {
      await androidBridge.executeCallAction(action: 'dial', number: clean);
    } else {
      await remoteTransport.sendCommand({
        'id': _uuid.v4(),
        'type': 'call_action',
        'action': 'dial',
        'number': clean,
      });
    }
    _addLog('فرمان شماره‌گیری $clean به اندروید ارسال شد', via: 'dial');
  }

  Future<void> dialOnCurrentDeviceSim(String number) async {
    final clean = PhoneUtils.toEnglishDigits(number).trim();
    if (clean.isEmpty) return;
    final uri = Uri(scheme: 'tel', path: clean);
    await launchUrl(uri);
  }

  Future<void> toggleSmartForwarding(bool enable, {String? customIphoneNumber}) async {
    final numToUse = PhoneUtils.toEnglishDigits(
      (customIphoneNumber ?? pairingConfig?.iphoneNumber ?? '').trim(),
    );

    if (enable && numToUse.isEmpty) {
      statusFeedback = 'لطفاً ابتدا شماره سیم‌کارت آیفون را در تنظیمات وارد کنید.';
      notifyListeners();
      return;
    }

    if (numToUse.isNotEmpty && numToUse != pairingConfig?.iphoneNumber) {
      await updateGatewaySettings(iphoneNumber: numToUse);
    }

    if (role == DeviceRole.androidGateway && Platform.isAndroid) {
      final res = await androidBridge.executeCallAction(
        action: enable ? 'ussd_forward_on' : 'ussd_forward_off',
        number: numToUse,
      );
      if (res['ok'] == true) {
        forwardingActive = enable;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_prefForwardingActive, enable);
      }
      statusFeedback = (res['message'] ?? '').toString();
      notifyListeners();
      return;
    }

    statusFeedback = enable
        ? 'در حال ارسال درخواست دایورت به گوشی اندروید...'
        : 'در حال ارسال درخواست لغو دایورت...';
    notifyListeners();

    final ok = await remoteTransport.sendCommand({
      'id': _uuid.v4(),
      'type': 'call_action',
      'action': enable ? 'ussd_forward_on' : 'ussd_forward_off',
      'number': numToUse,
    });
    if (!ok) {
      statusFeedback = 'اتصال به گوشی اندروید برقرار نیست.';
      notifyListeners();
    }
  }

  void clearStatusFeedback() {
    statusFeedback = null;
    notifyListeners();
  }

  Future<List<SmsRecord>> readThreadMessages(String normalizedAddress) async {
    return db.getMessagesForThread(normalizedAddress);
  }

  Future<void> markThreadRead(String normalizedAddress) async {
    final hasUnread = threads.any(
      (t) => t.normalizedAddress == normalizedAddress && t.unreadCount > 0,
    );
    await db.markThreadRead(normalizedAddress);
    if (hasUnread) {
      await refreshLocalData();
    }
  }

  void onAppLifecycleChanged(bool isResumed) {
    if (role == DeviceRole.iosRemote) {
      if (isResumed) {
        remoteTransport.onAppResumed();
      } else {
        remoteTransport.onAppPaused();
      }
    } else if (role == DeviceRole.androidGateway && isResumed) {
      refreshAndroidStatus();
    }
  }

  Future<void> refreshLocalData() async {
    threads = await db.getThreads();
    callLogs = await db.getCallLogs();
    notifyListeners();
  }

  Future<void> _handleAndroidNativeEvent(Map<String, dynamic> event) async {
    final type = event['type']?.toString() ?? '';
    switch (type) {
      case 'service_status':
        final st = event['status'];
        if (st is Map) {
          androidServiceRunning = st['running'] == true;
          androidLanClients = (st['lanClients'] as num?)?.toInt() ?? 0;
          androidBleClients = (st['bleClients'] as num?)?.toInt() ?? 0;
          androidMqttConnected = st['mqttConnected'] == true;
          forwardingActive = st['forwardingActive'] == true;
          if (st['ips'] is List) {
            androidIps = (st['ips'] as List).map((e) => e.toString()).toList();
          }
          notifyListeners();
        }
        break;
      case 'sms_received':
      case 'sms_outgoing':
        final rec = SmsRecord.fromWireJson(event, markUnread: false);
        await db.upsertSms(rec);
        _addLog(
          '${rec.isIncoming ? "پیامک ورودی" : "پیامک خروجی"}: ${rec.displayTitle}',
          via: event['via']?.toString() ?? 'sim',
        );
        await refreshLocalData();
        break;
      case 'sms_status':
        await db.updateSmsStatus(
          event['messageId']?.toString() ?? '',
          event['status']?.toString() ?? 'sent',
          event['detail']?.toString() ?? '',
        );
        await refreshLocalData();
        break;
      case 'call_ringing':
        activeCall = ActiveCallState(
          callId: event['callId']?.toString() ?? '',
          number: event['number']?.toString() ?? 'ناشناس',
          contactName: event['contactName']?.toString() ?? '',
          timestamp: (event['timestamp'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch,
          state: 'ringing',
        );
        _addLog('تماس ورودی: ${activeCall!.displayTitle}', via: 'sim');
        notifyListeners();
        break;
      case 'call_offhook':
      case 'call_idle':
        activeCall = null;
        notifyListeners();
        await syncAndroidSystemHistory();
        break;
      case 'ussd_result':
        forwardingActive = event['forwardingActive'] == true;
        statusFeedback = event['message']?.toString();
        _addLog('پاسخ مخابرات: ${statusFeedback ?? ""}', via: 'ussd');
        notifyListeners();
        break;
    }
  }

  Future<void> _handleRemoteInboundEvent(Map<String, dynamic> event, String via) async {
    final type = event['type']?.toString() ?? '';
    switch (type) {
      case 'sms_received':
        final rec = SmsRecord.fromWireJson(event, markUnread: true);
        await db.upsertSms(rec);
        _addLog('پیامک جدید از ${rec.displayTitle}', via: via);
        await refreshLocalData();
        // If arrived over LAN/MQTT (BLE already notifies natively on iOS), show notification
        if (Platform.isIOS && via != 'ble') {
          await iosBridge.showSmsNotification(
            title: 'پیامک از ${rec.displayTitle}',
            body: rec.body,
            address: rec.address,
          );
        }
        break;

      case 'sms_status':
        final msgId = event['messageId']?.toString() ?? '';
        final status = event['status']?.toString() ?? 'sent';
        final detail = event['detail']?.toString() ?? '';
        await db.updateSmsStatus(msgId, status, detail);
        _addLog('وضعیت پیامک: $detail', via: via);
        await refreshLocalData();
        break;

      case 'call_ringing':
        final callId = event['callId']?.toString() ?? _uuid.v4();
        final number = event['number']?.toString() ?? 'ناشناس';
        final name = event['contactName']?.toString() ?? '';
        activeCall = ActiveCallState(
          callId: callId,
          number: number,
          contactName: name,
          timestamp: (event['timestamp'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch,
          state: 'ringing',
        );
        _addLog('زنگ تماس روی اندروید: ${activeCall!.displayTitle}', via: via);
        if (Platform.isIOS && via != 'ble') {
          await iosBridge.showIncomingCall(
            callId: callId,
            number: number,
            contactName: name,
          );
        }
        notifyListeners();
        break;

      case 'call_offhook':
      case 'call_idle':
        final callId = event['callId']?.toString();
        if (Platform.isIOS) {
          await iosBridge.endIncomingCall(callId);
        }
        if (activeCall != null) {
          await db.upsertCallLog(
            CallRecord(
              id: callId?.isNotEmpty == true ? callId! : _uuid.v4(),
              number: activeCall!.number,
              normalizedNumber: PhoneUtils.normalizePhone(activeCall!.number),
              contactName: activeCall!.contactName,
              timestamp: activeCall!.timestamp,
              durationSec: 0,
              callType: type == 'call_offhook' ? 'incoming' : 'missed',
            ),
          );
        }
        activeCall = null;
        await refreshLocalData();
        break;

      case 'ios_callkit_action':
        final action = event['action']?.toString() ?? '';
        if (action == 'reject') {
          await remoteTransport.sendCommand({
            'id': _uuid.v4(),
            'type': 'call_action',
            'action': 'reject',
            'callId': event['callId']?.toString() ?? '',
          });
          activeCall = null;
          notifyListeners();
        } else if (action == 'answer') {
          await remoteTransport.sendCommand({
            'id': _uuid.v4(),
            'type': 'call_action',
            'action': 'answer',
            'callId': event['callId']?.toString() ?? '',
          });
        }
        break;

      case 'sync_response':
        await _ingestSyncPayload(event);
        syncing = false;
        _addLog('همگام‌سازی کامل با اندروید انجام شد', via: via);
        notifyListeners();
        break;

      case 'ussd_result':
        forwardingActive = event['forwardingActive'] == true;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_prefForwardingActive, forwardingActive);
        statusFeedback = event['message']?.toString() ?? 'انجام شد';
        _addLog('نتیجه دایورت: $statusFeedback', via: via);
        notifyListeners();
        break;
    }
  }

  Future<void> _ingestSyncPayload(Map<String, dynamic> data) async {
    final smsRaw = data['smsList'];
    if (smsRaw is List) {
      final list = <SmsRecord>[];
      for (final item in smsRaw) {
        if (item is Map) {
          list.add(SmsRecord.fromWireJson(Map<String, dynamic>.from(item)));
        }
      }
      await db.upsertSmsBatch(list);
    }

    final callsRaw = data['callLogs'];
    if (callsRaw is List) {
      final list = <CallRecord>[];
      for (final item in callsRaw) {
        if (item is Map) {
          list.add(CallRecord.fromWireJson(Map<String, dynamic>.from(item)));
        }
      }
      await db.upsertCallLogsBatch(list);
    }

    if (data.containsKey('forwardingActive')) {
      forwardingActive = data['forwardingActive'] == true;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefForwardingActive, forwardingActive);
    }

    await refreshLocalData();
  }

  void _addLog(String text, {String via = ''}) {
    logs.insert(
      0,
      BridgeLogEntry(
        timestamp: DateTime.now().millisecondsSinceEpoch,
        text: text,
        via: via,
      ),
    );
    if (logs.length > 60) {
      logs.removeLast();
    }
  }

  @override
  void dispose() {
    _androidEventSub?.cancel();
    remoteTransport.stop();
    super.dispose();
  }
}
