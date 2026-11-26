import 'dart:convert';

enum DeviceRole {
  unset,
  androidGateway,
  iosRemote;

  String get storageKey => name;

  static DeviceRole fromStorage(String? value) {
    return DeviceRole.values.firstWhere(
      (e) => e.name == value,
      orElse: () => DeviceRole.unset,
    );
  }
}

class PairingConfig {
  final String bridgeId;
  final String aesKeyB64;
  final List<String> lanIps;
  final int lanPort;
  final String mqttHost;
  final int mqttPort;
  final bool mqttUseTls;
  final String iphoneNumber;
  final String deviceName;
  final bool enableLan;
  final bool enableBle;
  final bool enableMqtt;

  const PairingConfig({
    required this.bridgeId,
    required this.aesKeyB64,
    this.lanIps = const [],
    this.lanPort = 8765,
    this.mqttHost = 'broker.emqx.io',
    this.mqttPort = 8883,
    this.mqttUseTls = true,
    this.iphoneNumber = '',
    this.deviceName = 'Android Gateway',
    this.enableLan = true,
    this.enableBle = true,
    this.enableMqtt = true,
  });

  bool get isValid => bridgeId.isNotEmpty && aesKeyB64.isNotEmpty;

  String? get primaryLanIp => lanIps.isNotEmpty ? lanIps.first : null;

  PairingConfig copyWith({
    String? bridgeId,
    String? aesKeyB64,
    List<String>? lanIps,
    int? lanPort,
    String? mqttHost,
    int? mqttPort,
    bool? mqttUseTls,
    String? iphoneNumber,
    String? deviceName,
    bool? enableLan,
    bool? enableBle,
    bool? enableMqtt,
  }) {
    return PairingConfig(
      bridgeId: bridgeId ?? this.bridgeId,
      aesKeyB64: aesKeyB64 ?? this.aesKeyB64,
      lanIps: lanIps ?? this.lanIps,
      lanPort: lanPort ?? this.lanPort,
      mqttHost: mqttHost ?? this.mqttHost,
      mqttPort: mqttPort ?? this.mqttPort,
      mqttUseTls: mqttUseTls ?? this.mqttUseTls,
      iphoneNumber: iphoneNumber ?? this.iphoneNumber,
      deviceName: deviceName ?? this.deviceName,
      enableLan: enableLan ?? this.enableLan,
      enableBle: enableBle ?? this.enableBle,
      enableMqtt: enableMqtt ?? this.enableMqtt,
    );
  }

  Map<String, dynamic> toJson() => {
        'v': 1,
        'bridgeId': bridgeId,
        'aesKeyB64': aesKeyB64,
        'ips': lanIps,
        'lanPort': lanPort,
        'mqttHost': mqttHost,
        'mqttPort': mqttPort,
        'mqttUseTls': mqttUseTls,
        'iphoneNumber': iphoneNumber,
        'deviceName': deviceName,
        'enableLan': enableLan,
        'enableBle': enableBle,
        'enableMqtt': enableMqtt,
      };

  factory PairingConfig.fromJson(Map<String, dynamic> json) {
    final rawIps = json['ips'];
    final ips = <String>[];
    if (rawIps is List) {
      for (final item in rawIps) {
        final s = item?.toString().trim() ?? '';
        if (s.isNotEmpty) ips.add(s);
      }
    }
    return PairingConfig(
      bridgeId: (json['bridgeId'] ?? '').toString(),
      aesKeyB64: (json['aesKeyB64'] ?? '').toString(),
      lanIps: ips,
      lanPort: (json['lanPort'] as num?)?.toInt() ?? 8765,
      mqttHost: (json['mqttHost'] ?? 'broker.emqx.io').toString(),
      mqttPort: (json['mqttPort'] as num?)?.toInt() ?? 8883,
      mqttUseTls: json['mqttUseTls'] is bool ? json['mqttUseTls'] as bool : true,
      iphoneNumber: (json['iphoneNumber'] ?? '').toString(),
      deviceName: (json['deviceName'] ?? 'Android Gateway').toString(),
      enableLan: json['enableLan'] is bool ? json['enableLan'] as bool : true,
      enableBle: json['enableBle'] is bool ? json['enableBle'] as bool : true,
      enableMqtt: json['enableMqtt'] is bool ? json['enableMqtt'] as bool : true,
    );
  }

  String toPairingCode() {
    final raw = jsonEncode(toJson());
    return 'PB1:${base64UrlEncode(utf8.encode(raw))}';
  }

  static PairingConfig? tryParse(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) return null;
    try {
      String jsonText = trimmed;
      if (trimmed.startsWith('PB1:')) {
        final b64 = trimmed.substring(4).trim();
        jsonText = utf8.decode(base64Url.decode(base64Url.normalize(b64)));
      }
      final map = jsonDecode(jsonText);
      if (map is! Map) return null;
      final cfg = PairingConfig.fromJson(Map<String, dynamic>.from(map));
      if (!cfg.isValid) return null;
      final keyBytes = base64Decode(cfg.aesKeyB64);
      if (keyBytes.length != 32) return null;
      return cfg;
    } catch (_) {
      return null;
    }
  }
}
