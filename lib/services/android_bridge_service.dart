import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../models/pairing_config.dart';

class AndroidBridgeService {
  static const _method = MethodChannel('com.phonebridge/android_bridge');
  static const _events = EventChannel('com.phonebridge/android_events');

  bool get isSupported => Platform.isAndroid;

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

  Future<bool> startService() async {
    if (!isSupported) return false;
    return (await _method.invokeMethod<bool>('startService')) ?? false;
  }

  Future<bool> stopService() async {
    if (!isSupported) return false;
    return (await _method.invokeMethod<bool>('stopService')) ?? false;
  }

  Future<Map<String, dynamic>> getServiceStatus() async {
    if (!isSupported) return {};
    final res = await _method.invokeMapMethod<String, dynamic>('getServiceStatus');
    return res ?? {};
  }

  Future<PairingConfig?> getPairingConfig() async {
    if (!isSupported) return null;
    final raw = await _method.invokeMethod<String>('getPairingConfig');
    if (raw == null || raw.isEmpty) return null;
    return PairingConfig.fromJson(Map<String, dynamic>.from(jsonDecode(raw) as Map));
  }

  Future<PairingConfig?> regeneratePairingConfig() async {
    if (!isSupported) return null;
    final raw = await _method.invokeMethod<String>('regeneratePairingConfig');
    if (raw == null || raw.isEmpty) return null;
    return PairingConfig.fromJson(Map<String, dynamic>.from(jsonDecode(raw) as Map));
  }

  Future<bool> updateConfig({
    String? bridgeId,
    String? aesKeyB64,
    int? lanPort,
    String? mqttHost,
    int? mqttPort,
    bool? mqttUseTls,
    String? iphoneNumber,
    bool? autoBoot,
  }) async {
    if (!isSupported) return false;
    return (await _method.invokeMethod<bool>('updateConfig', {
          'bridgeId': bridgeId,
          'aesKeyB64': aesKeyB64,
          'lanPort': lanPort,
          'mqttHost': mqttHost,
          'mqttPort': mqttPort,
          'mqttUseTls': mqttUseTls,
          'iphoneNumber': iphoneNumber,
          'autoBoot': autoBoot,
        })) ??
        false;
  }

  Future<Map<String, dynamic>?> getSystemSyncData() async {
    if (!isSupported) return null;
    final raw = await _method.invokeMethod<String>('getSystemSyncData');
    if (raw == null || raw.isEmpty) return null;
    return Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  Future<Map<String, dynamic>> sendLocalSms({
    required String messageId,
    required String to,
    required String body,
  }) async {
    if (!isSupported) return {'ok': false, 'error': 'Not Android'};
    final res = await _method.invokeMapMethod<String, dynamic>('sendLocalSms', {
      'messageId': messageId,
      'to': to,
      'body': body,
    });
    return res ?? {'ok': false};
  }

  Future<Map<String, dynamic>> executeCallAction({
    required String action,
    String number = '',
  }) async {
    if (!isSupported) return {'ok': false, 'message': 'Not Android'};
    final res = await _method.invokeMapMethod<String, dynamic>('executeCallAction', {
      'action': action,
      'number': number,
    });
    return res ?? {'ok': false};
  }

  Future<bool> isBatteryOptimizationIgnored() async {
    if (!isSupported) return true;
    return (await _method.invokeMethod<bool>('isBatteryOptimizationIgnored')) ?? false;
  }

  Future<bool> requestIgnoreBatteryOptimization() async {
    if (!isSupported) return false;
    return (await _method.invokeMethod<bool>('requestIgnoreBatteryOptimization')) ?? false;
  }
}
