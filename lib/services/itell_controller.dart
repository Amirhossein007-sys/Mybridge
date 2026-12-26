import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'itell_bridge.dart';

class ItellDevice {
  final String deviceId;
  final String pskB64;
  final String name;
  final List<String> lanIps;
  final int lanPort;

  /// True when the pairing secret lives in the iOS Keychain (not in prefs).
  final bool pskStored;

  const ItellDevice({
    required this.deviceId,
    required this.pskB64,
    required this.name,
    this.lanIps = const [],
    this.lanPort = 8765,
    this.pskStored = false,
  });

  ItellDevice copyWith({
    String? deviceId,
    String? pskB64,
    String? name,
    List<String>? lanIps,
    int? lanPort,
    bool? pskStored,
  }) {
    return ItellDevice(
      deviceId: deviceId ?? this.deviceId,
      pskB64: pskB64 ?? this.pskB64,
      name: name ?? this.name,
      lanIps: lanIps ?? this.lanIps,
      lanPort: lanPort ?? this.lanPort,
      pskStored: pskStored ?? this.pskStored,
    );
  }

  Map<String, dynamic> toJson({bool includePsk = true}) => {
        'v': 1,
        'deviceId': deviceId,
        if (includePsk) 'pskB64': pskB64,
        if (!includePsk) 'pskStored': true,
        'name': name,
        'lanIps': lanIps,
        'lanPort': lanPort,
      };

  factory ItellDevice.fromJson(Map<String, dynamic> json) {
    final rawIps = json['lanIps'] ?? json['ips'];
    return ItellDevice(
      deviceId: (json['deviceId'] ?? '').toString(),
      pskB64: (json['pskB64'] ?? '').toString(),
      name: (json['name'] ?? 'Android').toString(),
      lanIps: rawIps is List ? rawIps.map((e) => e.toString()).toList() : const [],
      lanPort: (json['lanPort'] as num?)?.toInt() ?? 8765,
      pskStored: json['pskStored'] == true || (json['pskB64'] ?? '').toString().isNotEmpty,
    );
  }

  /// A valid pairing key is 32 raw bytes (base64/base64url) or 64 hex chars.
  static bool looksLikeKey(String key) {
    final k = key.trim();
    if (k.length < 16) return false;
    try {
      final bytes = base64Url.decode(base64Url.normalize(k));
      if (bytes.length == 32) return true;
    } catch (_) {}
    return RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(k);
  }

  static ItellDevice? tryParse(String rawInput) {
    var text = rawInput.trim();
    if (text.isEmpty) return null;
    for (final prefix in ['PB1:', 'IT1:', 'IT2:', 'ITELL:']) {
      if (text.startsWith(prefix)) {
        text = text.substring(prefix.length).trim();
        break;
      }
    }
    Map<String, dynamic>? map;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) map = Map<String, dynamic>.from(decoded);
    } catch (_) {}
    if (map == null) {
      try {
        final normalized = base64Url.normalize(text);
        final decoded = jsonDecode(utf8.decode(base64Url.decode(normalized)));
        if (decoded is Map) map = Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    if (map != null) {
      final id = (map['deviceId'] ?? map['bridgeId'] ?? map['id'] ?? map['device'] ?? '')
          .toString();
      final key = (map['pskB64'] ?? map['aesKeyB64'] ?? map['key'] ?? map['psk'] ??
              map['secret'] ?? '')
          .toString();
      final name = (map['name'] ?? map['deviceName'] ?? 'Android Gateway').toString();
      if (id.isNotEmpty && looksLikeKey(key)) {
        final rawIps = map['ips'] ?? map['lanIps'];
        return ItellDevice(
          deviceId: id,
          pskB64: key,
          name: name,
          lanIps: rawIps is List ? rawIps.map((e) => e.toString()).toList() : const [],
          lanPort: (map['lanPort'] as num?)?.toInt() ?? 8765,
        );
      }
      return null;
    }
    // Manual entry: only accept something that actually looks like a key.
    if (looksLikeKey(text)) {
      return ItellDevice(deviceId: 'manual', pskB64: text, name: 'Android');
    }
    return null;
  }
}

class ItellThread {
  final String address;
  final String normalizedAddress;
  String name;
  final List<Map<String, dynamic>> messages;

  ItellThread({
    required this.address,
    required this.normalizedAddress,
    required this.name,
    List<Map<String, dynamic>>? messages,
  }) : messages = messages ?? [];

  String get title => name.isNotEmpty ? name : address;
}

class ItellCallEntry {
  final String id;
  final String number;
  final String name;
  final int timestamp;
  final String kind; // incoming / outgoing / missed

  ItellCallEntry({
    required this.id,
    required this.number,
    required this.name,
    required this.timestamp,
    required this.kind,
  });
}

class ItellContact {
  final String id;
  final String name;
  final String number;

  const ItellContact({
    required this.id,
    required this.name,
    required this.number,
  });

  String get displayTitle => name.isNotEmpty ? name : number;
}

class ItellSim {
  final int slotIndex;
  final String displayName;
  final String carrierName;
  final String number;

  const ItellSim({
    required this.slotIndex,
    required this.displayName,
    this.carrierName = '',
    this.number = '',
  });
}

class ItellController extends ChangeNotifier {
  final ItellBridge bridge;

  ItellController({ItellBridge? bridge}) : bridge = bridge ?? ItellBridge();

  static const _prefDevice = 'itell_device_json';
  static const int _maxMessagesPerThread = 300;
  static const int _maxCallLog = 100;
  static const int _maxContacts = 5000;
  static const int _maxDedupKeys = 4000;

  bool paired = false;
  ItellDevice? device;
  bool bleConnected = false;
  bool bleScanning = false;
  int signal = 0; // 0..4
  int gatewayBattery = -1;
  bool gatewayShellReady = false;
  int selectedSimSlot = -1;
  final List<ItellSim> sims = [];

  /// Last user-facing error (cleared on the next successful action).
  String? lastError;

  String? activeCallId;
  String? ringingNumber;
  String? ringingName;
  bool callIsActive = false;
  int callStartedAtMs = 0;
  bool locallyAnswered = false;
  bool audioRelayActive = false;
  String audioRelayMode = '';
  String? audioRelayMessage;

  final List<ItellThread> threads = [];
  final List<ItellCallEntry> callLog = [];
  final List<ItellContact> contacts = [];
  final List<String> eventFeed = [];
  final Set<String> _seenSmsKeys = {};
  final Set<String> _seenCallKeys = {};

  StreamSubscription? _eventSub;
  bool initialized = false;

  static String normalizePhone(String raw) {
    const fa = ['۰', '۱', '۲', '۳', '۴', '۵', '۶', '۷', '۸', '۹'];
    var s = raw.trim();
    for (var i = 0; i < 10; i++) {
      s = s.replaceAll(fa[i], '$i');
    }
    if (RegExp(r'[a-zA-Z\u0600-\u06FF]').hasMatch(s)) return s.toLowerCase();
    var digits = s.replaceAll(RegExp(r'[^0-9+]'), '');
    if (digits.startsWith('0098')) digits = '0${digits.substring(4)}';
    if (digits.startsWith('+98')) digits = '0${digits.substring(3)}';
    if (digits.startsWith('98') && digits.length >= 12) digits = '0${digits.substring(2)}';
    if (digits.startsWith('9') && digits.length == 10) digits = '0$digits';
    return digits;
  }

  void _fail(String message) {
    lastError = message;
    notifyListeners();
  }

  void clearError() {
    if (lastError == null) return;
    lastError = null;
    notifyListeners();
  }

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefDevice);
    if (raw != null && raw.isNotEmpty) {
      try {
        final map = Map<String, dynamic>.from(jsonDecode(raw) as Map);
        final loaded = ItellDevice.fromJson(map);
        final legacyPsk = loaded.pskB64;
        paired = true;
        device = loaded;
        await bridge.requestNotificationPermission();
        final ok = await bridge.configureLink(
          deviceId: loaded.deviceId,
          pskB64: legacyPsk, // empty => native reuses the Keychain secret
          enabled: true,
          lanIps: loaded.lanIps,
          lanPort: loaded.lanPort,
        );
        if (legacyPsk.isNotEmpty) {
          // The native side just moved the secret into the Keychain; scrub prefs.
          device = ItellDevice(
            deviceId: loaded.deviceId,
            pskB64: '',
            name: loaded.name,
            lanIps: loaded.lanIps,
            lanPort: loaded.lanPort,
            pskStored: true,
          );
          await prefs.setString(_prefDevice, jsonEncode(device!.toJson(includePsk: false)));
        }
        _listenEvents();
        if (!ok) lastError = 'اتصال به گیت‌وی برقرار نشد؛ بلوتوث و برنامه اندروید را بررسی کنید.';
      } catch (_) {
        paired = false;
        device = null;
      }
    }
    initialized = true;
    notifyListeners();
  }

  void _listenEvents() {
    _eventSub?.cancel();
    _eventSub = bridge.eventStream.listen(_onEvent);
  }

  @visibleForTesting
  void handleEventForTest(Map<String, dynamic> event) => _onEvent(event);

  Future<bool> pairWith(ItellDevice dev) async {
    device = dev;
    paired = true;
    final ok = await bridge.configureLink(
      deviceId: dev.deviceId,
      pskB64: dev.pskB64,
      enabled: true,
      lanIps: dev.lanIps,
      lanPort: dev.lanPort,
    );
    if (ok) {
      final prefs = await SharedPreferences.getInstance();
      final safe = ItellDevice(
        deviceId: dev.deviceId,
        pskB64: '',
        name: dev.name,
        lanIps: dev.lanIps,
        lanPort: dev.lanPort,
        pskStored: true,
      );
      device = safe;
      await prefs.setString(_prefDevice, jsonEncode(safe.toJson(includePsk: false)));
      await bridge.requestNotificationPermission();
      lastError = null;
    } else {
      lastError = 'شروع اتصال ناموفق بود؛ کد جفت‌سازی یا دسترسی بلوتوث را بررسی کنید.';
    }
    _listenEvents();
    notifyListeners();
    return ok;
  }

  Future<void> unpair() async {
    await _eventSub?.cancel();
    _eventSub = null;
    await bridge.configureLink(deviceId: '', pskB64: '', enabled: false);
    device = null;
    paired = false;
    bleConnected = false;
    bleScanning = false;
    signal = 0;
    gatewayBattery = -1;
    gatewayShellReady = false;
    selectedSimSlot = -1;
    sims.clear();
    threads.clear();
    callLog.clear();
    contacts.clear();
    eventFeed.clear();
    _seenSmsKeys.clear();
    _seenCallKeys.clear();
    activeCallId = null;
    ringingNumber = null;
    ringingName = null;
    callIsActive = false;
    callStartedAtMs = 0;
    locallyAnswered = false;
    audioRelayActive = false;
    audioRelayMode = '';
    audioRelayMessage = null;
    lastError = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefDevice);
    notifyListeners();
  }

  // ---- Event handling ----

  void _onEvent(Map<String, dynamic> event) {
    final type = event['type']?.toString() ?? '';
    switch (type) {
      case 'ble_state':
        bleConnected = event['connected'] == true;
        bleScanning = event['scanning'] == true;
        if (!bleConnected) {
          signal = 0;
          if (callIsActive || ringingNumber != null) {
            audioRelayActive = false;
            audioRelayMode = '';
            audioRelayMessage = 'اتصال بلوتوث قطع شد';
          }
        } else {
          lastError = null;
        }
        break;
      case 'handshake_error':
        lastError = event['message']?.toString() ?? 'خطا در احراز هویت گیت‌وی';
        break;
      case 'handshake_ok':
        lastError = null;
        break;
      case 'link_quality':
        signal = (event['signal'] as num?)?.toInt() ?? 0;
        break;
      case 'gateway_info':
        gatewayBattery = (event['battery'] as num?)?.toInt() ?? gatewayBattery;
        gatewayShellReady = event['shellReady'] == true;
        if (event['simSlot'] is num) {
          selectedSimSlot = (event['simSlot'] as num).toInt();
        }
        if (event['sims'] is List) {
          sims
            ..clear()
            ..addAll((event['sims'] as List).whereType<Map>().map((m) => ItellSim(
                  slotIndex: (m['slotIndex'] as num?)?.toInt() ?? 0,
                  displayName: (m['displayName'] ?? '').toString(),
                  carrierName: (m['carrierName'] ?? '').toString(),
                  number: (m['number'] ?? '').toString(),
                )));
        }
        final name = event['name']?.toString();
        final ips = event['ips'];
        final port = (event['lanPort'] as num?)?.toInt();
        if (device != null) {
          device = device!.copyWith(
            name: (name != null && name.isNotEmpty) ? name : null,
            lanIps: ips is List ? ips.map((e) => e.toString()).toList() : null,
            lanPort: port,
          );
        }
        break;
      case 'sms_received':
      case 'sms_sent':
        _addSms(event);
        break;
      case 'sms_status':
        _applySmsStatus(event);
        break;
      case 'call_log':
        _addCallLog(event);
        break;
      case 'ring':
        activeCallId = event['callId']?.toString();
        ringingNumber = event['number']?.toString() ?? '';
        ringingName = event['name']?.toString() ?? '';
        callIsActive = false;
        locallyAnswered = false;
        callStartedAtMs = 0;
        break;
      case 'outgoing':
        activeCallId = event['callId']?.toString() ?? activeCallId;
        ringingNumber = event['number']?.toString() ?? ringingNumber ?? '';
        ringingName = event['name']?.toString() ?? ringingName ?? '';
        callIsActive = true;
        if (callStartedAtMs == 0) callStartedAtMs = DateTime.now().millisecondsSinceEpoch;
        break;
      case 'call_answered_locally':
        locallyAnswered = true;
        callIsActive = true;
        callStartedAtMs = DateTime.now().millisecondsSinceEpoch;
        break;
      case 'end':
        final state = event['state']?.toString() ?? 'idle';
        if (state == 'offhook' && locallyAnswered) {
          callIsActive = true;
        } else {
          // Either the call ended, or it was answered on the Android phone itself.
          ringingNumber = null;
          ringingName = null;
          activeCallId = null;
          callIsActive = false;
          callStartedAtMs = 0;
          locallyAnswered = false;
          audioRelayActive = false;
          audioRelayMode = '';
        }
        break;
      case 'audio_relay':
        audioRelayActive = event['active'] == true;
        audioRelayMode = event['mode']?.toString() ?? '';
        audioRelayMessage = event['message']?.toString();
        break;
      case 'contacts':
        _ingestContacts(event);
        break;
      case 'sync':
        _ingestSync(event);
        break;
    }
    eventFeed.insert(0, _feedLine(event));
    if (eventFeed.length > 40) eventFeed.removeLast();
    notifyListeners();
  }

  /// Debug feed: never stores message bodies or other sensitive payloads.
  String _feedLine(Map<String, dynamic> event) {
    final time = DateTime.now().toIso8601String().substring(11, 19);
    final safe = Map<String, dynamic>.from(event);
    safe.remove('body');
    safe.remove('sms');
    safe.remove('items');
    safe.remove('contacts');
    var text = safe.toString();
    if (text.length > 220) text = '${text.substring(0, 220)}…';
    return '$time  $text';
  }

  void _remember(Set<String> set, String key) {
    set.add(key);
    while (set.length > _maxDedupKeys) {
      set.remove(set.first);
    }
  }

  ItellThread threadFor(String address, [String name = '']) {
    final norm = normalizePhone(address);
    for (final t in threads) {
      if (t.normalizedAddress == norm) return t;
    }
    final t = ItellThread(address: address, normalizedAddress: norm, name: name);
    threads.add(t);
    return t;
  }

  void _addSms(Map<String, dynamic> event) {
    final address = (event['from'] ?? event['address'] ?? event['to'] ?? '').toString();
    if (address.isEmpty) return;
    final norm = normalizePhone(address);
    final body = (event['body'] ?? '').toString();
    final ts = (event['ts'] as num?)?.toInt() ?? 0;
    final isOut = event['out'] == true || event['type'] == 'sms_sent';
    final msgId = (event['id'] ?? '').toString();
    final dedupKey = msgId.isNotEmpty ? msgId : '$norm|$isOut|$ts|$body';
    if (_seenSmsKeys.contains(dedupKey)) return;
    _remember(_seenSmsKeys, dedupKey);

    final name = (event['name'] ?? '').toString();
    final status = (event['status'] ?? (isOut ? 'sent' : 'received')).toString();
    final msg = <String, dynamic>{
      'id': msgId,
      'body': body,
      'ts': ts,
      'out': isOut,
      'status': status,
    };
    final thread = threadFor(address, name);
    if (thread.name.isEmpty && name.isNotEmpty) thread.name = name;
    thread.messages.add(msg);
    thread.messages.sort((a, b) => ((a['ts'] as num?)?.toInt() ?? 0)
        .compareTo((b['ts'] as num?)?.toInt() ?? 0));
    if (thread.messages.length > _maxMessagesPerThread) {
      thread.messages.removeRange(0, thread.messages.length - _maxMessagesPerThread);
    }
    notifyListeners();
  }

  void _applySmsStatus(Map<String, dynamic> event) {
    final id = (event['messageId'] ?? event['id'] ?? '').toString();
    if (id.isEmpty) return;
    final raw = (event['status'] ?? '').toString().toLowerCase();
    final status = (raw == 'sent' || raw == 'ok' || raw == 'delivered')
        ? 'sent'
        : (raw == 'failed' || raw == 'error' ? 'failed' : raw);
    for (final t in threads) {
      for (var i = 0; i < t.messages.length; i++) {
        if (t.messages[i]['id'] == id) {
          t.messages[i] = {...t.messages[i], 'status': status};
          notifyListeners();
          return;
        }
      }
    }
  }

  void _addCallLog(Map<String, dynamic> event) {
    final number = (event['number'] ?? '').toString();
    final ts = (event['ts'] as num?)?.toInt() ?? 0;
    final kind = (event['kind'] ?? 'incoming').toString();
    final id = (event['id'] ?? '${normalizePhone(number)}|$kind|$ts').toString();
    if (_seenCallKeys.contains(id)) return;
    _remember(_seenCallKeys, id);

    callLog.add(
      ItellCallEntry(
        id: id,
        number: number,
        name: (event['name'] ?? '').toString(),
        timestamp: ts,
        kind: kind,
      ),
    );
    callLog.sort((a, b) => b.timestamp.compareTo(a.timestamp));
    if (callLog.length > _maxCallLog) callLog.removeLast();
    notifyListeners();
  }

  void _ingestContacts(Map<String, dynamic> event) {
    final page = (event['page'] as num?)?.toInt() ?? 0;
    final items = event['items'];
    if (items is! List) return;
    if (page == 0) contacts.clear();
    for (final item in items) {
      if (item is Map) {
        final numStr = (item['number'] ?? '').toString().trim();
        if (numStr.isEmpty) continue;
        contacts.add(ItellContact(
          id: (item['id'] ?? numStr).toString(),
          name: (item['name'] ?? '').toString().trim(),
          number: numStr,
        ));
        if (contacts.length >= _maxContacts) break;
      }
    }
    notifyListeners();
  }

  void _ingestSync(Map<String, dynamic> event) {
    final smsList = event['sms'];
    if (smsList is List) {
      for (final item in smsList) {
        if (item is Map) _addSms(Map<String, dynamic>.from(item));
      }
    }
    final logs = event['calls'];
    if (logs is List) {
      for (final item in logs) {
        if (item is Map) _addCallLog(Map<String, dynamic>.from(item));
      }
    }
    if (event['battery'] is num) {
      gatewayBattery = (event['battery'] as num).toInt();
    }
    if (event['simSlot'] is num) {
      selectedSimSlot = (event['simSlot'] as num).toInt();
    }
    if (device != null) {
      final ips = event['ips'];
      final port = (event['lanPort'] as num?)?.toInt();
      device = device!.copyWith(
        name: event['name']?.toString(),
        lanIps: ips is List ? ips.map((e) => e.toString()).toList() : null,
        lanPort: port,
      );
    }
    notifyListeners();
  }

  String _lookupContactName(String number) {
    final norm = normalizePhone(number);
    for (final c in contacts) {
      if (normalizePhone(c.number) == norm) return c.name;
    }
    return '';
  }

  // ---- Controls ----

  Future<bool> dial(String number, {bool talkOnIphone = true}) async {
    final clean = number.trim();
    if (clean.isEmpty) return false;
    if (!bleConnected) {
      _fail('اتصال بلوتوث به گوشی اندروید برقرار نیست؛ ابتدا اتصال را برقرار کنید.');
      return false;
    }
    final callId = 'out_${DateTime.now().millisecondsSinceEpoch}';
    final name = _lookupContactName(clean);
    final ok = await bridge.dial(
      clean,
      talkOnIphone: talkOnIphone,
      callId: callId,
      contactName: name,
      simSlot: selectedSimSlot,
    );
    if (!ok) {
      _fail('ارسال دستور تماس ناموفق بود؛ اتصال را دوباره بررسی کنید.');
      return false;
    }
    lastError = null;
    if (talkOnIphone) {
      activeCallId = callId;
      ringingNumber = clean;
      ringingName = name;
      callIsActive = true;
      locallyAnswered = true;
      callStartedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    return true;
  }

  Future<bool> answerOnIphone() async {
    if (!bleConnected) {
      _fail('اتصال بلوتوث برقرار نیست؛ پاسخ به تماس ممکن نشد.');
      return false;
    }
    final ok = await bridge.answer(callId: activeCallId);
    if (!ok) {
      _fail('ارسال پاسخ تماس ناموفق بود.');
      return false;
    }
    locallyAnswered = true;
    callIsActive = true;
    callStartedAtMs = DateTime.now().millisecondsSinceEpoch;
    lastError = null;
    notifyListeners();
    return true;
  }

  Future<void> hangup() async {
    final cid = activeCallId;
    ringingNumber = null;
    ringingName = null;
    activeCallId = null;
    callIsActive = false;
    callStartedAtMs = 0;
    locallyAnswered = false;
    audioRelayActive = false;
    audioRelayMode = '';
    notifyListeners();
    await bridge.hangup(callId: cid);
  }

  Future<bool> setSimSlot(int slot) async {
    if (!bleConnected) {
      _fail('اتصال بلوتوث برقرار نیست.');
      return false;
    }
    final ok = await bridge.setSimSlot(slot);
    if (ok) {
      selectedSimSlot = slot;
      lastError = null;
      notifyListeners();
    } else {
      _fail('تغییر سیم‌کارت ناموفق بود.');
    }
    return ok;
  }

  Future<bool> sendSms(String to, String body) async {
    final clean = body.trim();
    if (to.trim().isEmpty || clean.isEmpty) return false;
    if (!bleConnected) {
      _fail('اتصال بلوتوث برقرار نیست؛ پیامک ارسال نشد.');
      return false;
    }
    final msgId = 'ios_${DateTime.now().millisecondsSinceEpoch}';
    final ts = DateTime.now().millisecondsSinceEpoch;
    _addSms({
      'id': msgId,
      'to': to,
      'body': clean,
      'ts': ts,
      'type': 'sms_sent',
      'status': 'sending',
    });
    final ok = await bridge.sendSms(
      to: to,
      body: clean,
      messageId: msgId,
      simSlot: selectedSimSlot,
    );
    if (!ok) {
      _applySmsStatus({'messageId': msgId, 'status': 'failed'});
      _fail('ارسال پیامک ناموفق بود.');
      return false;
    }
    lastError = null;
    return true;
  }

  Future<bool> sendDtmf(String digit) async {
    if (!bleConnected) return false;
    return bridge.sendDtmf(digit);
  }

  Future<void> rescan() async {
    clearError();
    await bridge.rescan();
  }

  Future<bool> requestSync() async {
    if (!bleConnected) {
      _fail('اتصال بلوتوث برقرار نیست؛ همگام‌سازی انجام نشد.');
      return false;
    }
    return bridge.requestSync();
  }

  @override
  void dispose() {
    _eventSub?.cancel();
    super.dispose();
  }
}
