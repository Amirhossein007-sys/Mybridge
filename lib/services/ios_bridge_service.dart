import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

class IosBridgeService {
  static const _method = MethodChannel('com.phonebridge/ios_bridge');
  static const _events = EventChannel('com.phonebridge/ios_events');

  bool get isSupported => Platform.isIOS;

  Stream<Map<String, dynamic>> get eventStream {
    if (!isSupported) return const Stream.empty();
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

  Future<bool> requestPermissions() async {
    if (!isSupported) return true;
    return (await _method.invokeMethod<bool>('requestPermissions')) ?? false;
  }

  Future<bool> configureBle({
    required String bridgeId,
    required String aesKeyB64,
    required bool enabled,
  }) async {
    if (!isSupported) return false;
    return (await _method.invokeMethod<bool>('configureBle', {
          'bridgeId': bridgeId,
          'aesKeyB64': aesKeyB64,
          'enabled': enabled,
        })) ??
        false;
  }

  Future<Map<String, dynamic>> getBleStatus() async {
    if (!isSupported) return {'connected': false, 'scanning': false};
    final res = await _method.invokeMapMethod<String, dynamic>('getBleStatus');
    return res ?? {'connected': false, 'scanning': false};
  }

  Future<bool> sendBleMessage(String envelope) async {
    if (!isSupported) return false;
    return (await _method.invokeMethod<bool>('sendBleMessage', {
          'envelope': envelope,
        })) ??
        false;
  }

  Future<void> rescanBle() async {
    if (!isSupported) return;
    await _method.invokeMethod('rescanBle');
  }

  Future<void> showIncomingCall({
    required String callId,
    required String number,
    required String contactName,
  }) async {
    if (!isSupported) return;
    await _method.invokeMethod('showIncomingCall', {
      'callId': callId,
      'number': number,
      'contactName': contactName,
    });
  }

  Future<void> endIncomingCall(String? callId) async {
    if (!isSupported) return;
    await _method.invokeMethod('endIncomingCall', {
      'callId': ?callId,
    });
  }

  Future<void> showSmsNotification({
    required String title,
    required String body,
    required String address,
  }) async {
    if (!isSupported) return;
    await _method.invokeMethod('showSmsNotification', {
      'title': title,
      'body': body,
      'address': address,
    });
  }
}
