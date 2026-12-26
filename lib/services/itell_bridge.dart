import 'dart:convert';

import 'package:flutter/services.dart';

/// Bridge to the native iOS layer (CoreBluetooth central + CallKit + dual-mode audio + notifications).
class ItellBridge {
  static const _method = MethodChannel('com.itellios/bridge');
  static const _events = EventChannel('com.itellios/events');

  Stream<Map<String, dynamic>> get eventStream {
    return _events.receiveBroadcastStream().map((raw) {
      if (raw is String) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return Map<String, dynamic>.from(decoded);
        }
      }
      return <String, dynamic>{};
    });
  }

  /// Stores the pairing secret and starts (or stops) the BLE link.
  /// lanIps/lanPort enable the LAN HD voice path (call audio over WiFi/hotspot).
  Future<bool> configureLink({
    required String deviceId,
    required String pskB64,
    required bool enabled,
    List<String> lanIps = const [],
    int lanPort = 8765,
  }) async {
    return (await _method.invokeMethod<bool>('configureLink', {
          'deviceId': deviceId,
          'pskB64': pskB64,
          'enabled': enabled,
          'lanIps': lanIps,
          'lanPort': lanPort,
        })) ??
        false;
  }

  Future<Map<String, dynamic>> getLinkStatus() async {
    final res =
        await _method.invokeMapMethod<String, dynamic>('getLinkStatus');
    return res ?? {'connected': false, 'scanning': false};
  }

  Future<void> rescan() async {
    await _method.invokeMethod('rescanBle');
  }

  Future<void> requestNotificationPermission() async {
    await _method.invokeMethod('requestPermissions');
  }

  // ---- Call / SMS control ----

  Future<bool> dial(
    String number, {
    bool talkOnIphone = true,
    String? callId,
    String contactName = '',
    int? simSlot,
  }) async {
    return (await _method.invokeMethod<bool>('dial', {
          'number': number,
          'talkOnIphone': talkOnIphone,
          'callId': ?callId,
          'contactName': contactName,
          'simSlot': ?simSlot,
        })) ??
        false;
  }

  Future<bool> answer({String? callId}) async {
    return (await _method.invokeMethod<bool>('answer', {
          'callId': ?callId,
        })) ??
        false;
  }

  Future<bool> hangup({String? callId}) async {
    return (await _method.invokeMethod<bool>('hangup', {
          'callId': ?callId,
        })) ??
        false;
  }

  Future<bool> stopAudioRelay() async {
    return (await _method.invokeMethod<bool>('stopAudioRelay')) ?? false;
  }

  Future<bool> sendSms({
    required String to,
    required String body,
    String? messageId,
    int? simSlot,
  }) async {
    return (await _method.invokeMethod<bool>('sendSms', {
          'to': to,
          'body': body,
          'messageId': ?messageId,
          'simSlot': ?simSlot,
        })) ??
        false;
  }

  Future<bool> setSimSlot(int simSlot) async {
    return (await _method.invokeMethod<bool>('setSimSlot', {'simSlot': simSlot})) ?? false;
  }

  Future<bool> sendDtmf(String digit) async {
    return (await _method.invokeMethod<bool>('sendDtmf', {'digit': digit})) ??
        false;
  }

  Future<bool> requestSync() async {
    return (await _method.invokeMethod<bool>('requestSync')) ?? false;
  }
}
