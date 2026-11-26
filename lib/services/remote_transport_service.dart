import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:web_socket_channel/io.dart';

import '../models/pairing_config.dart';
import 'crypto_service.dart';
import 'ios_bridge_service.dart';

class RemoteTransportState {
  final bool lanConnected;
  final String? lanEndpoint;
  final bool mqttConnected;
  final bool bleConnected;
  final bool bleScanning;

  const RemoteTransportState({
    this.lanConnected = false,
    this.lanEndpoint,
    this.mqttConnected = false,
    this.bleConnected = false,
    this.bleScanning = false,
  });

  bool get anyConnected => lanConnected || mqttConnected || bleConnected;

  RemoteTransportState copyWith({
    bool? lanConnected,
    String? lanEndpoint,
    bool? mqttConnected,
    bool? bleConnected,
    bool? bleScanning,
  }) {
    return RemoteTransportState(
      lanConnected: lanConnected ?? this.lanConnected,
      lanEndpoint: lanEndpoint ?? this.lanEndpoint,
      mqttConnected: mqttConnected ?? this.mqttConnected,
      bleConnected: bleConnected ?? this.bleConnected,
      bleScanning: bleScanning ?? this.bleScanning,
    );
  }
}

class RemoteTransportService {
  final IosBridgeService iosBridge;
  final void Function(Map<String, dynamic> event, String via) onEvent;
  final void Function(RemoteTransportState state) onStateChanged;

  RemoteTransportService({
    required this.iosBridge,
    required this.onEvent,
    required this.onStateChanged,
  });

  PairingConfig? _config;
  bool _running = false;
  bool _appPaused = false;
  RemoteTransportState _state = const RemoteTransportState();

  // LAN WebSocket
  IOWebSocketChannel? _wsChannel;
  StreamSubscription? _wsSub;
  Timer? _lanReconnectTimer;
  int _lanBackoffSeconds = 5;
  BonsoirDiscovery? _discovery;
  StreamSubscription? _discoverySub;
  Timer? _discoveryStopTimer;
  final List<String> _discoveredIps = [];

  // MQTT TLS
  MqttServerClient? _mqttClient;
  StreamSubscription? _mqttSub;

  // Native iOS BLE + CallKit events
  StreamSubscription? _iosNativeSub;

  // Deduplication cache
  final List<String> _seenQueue = [];
  final Set<String> _seenSet = {};

  RemoteTransportState get currentState => _state;

  Future<void> start(PairingConfig config) async {
    await stop();
    _config = config;
    if (!config.isValid) return;
    _running = true;
    _appPaused = false;
    _lanBackoffSeconds = 5;

    // 1. Native iOS BLE & CallKit stream
    _iosNativeSub = iosBridge.eventStream.listen((event) {
      final type = event['type']?.toString() ?? '';
      if (type == 'ble_state') {
        _updateState(_state.copyWith(
          bleConnected: event['connected'] == true,
          bleScanning: event['scanning'] == true,
        ));
        return;
      }
      if (type == 'ios_callkit_action') {
        onEvent(event, 'callkit');
        return;
      }
      _dispatchDeduped(event, event['_via']?.toString() ?? 'ble');
    });

    if (Platform.isIOS) {
      await iosBridge.configureBle(
        bridgeId: config.bridgeId,
        aesKeyB64: config.aesKeyB64,
        enabled: config.enableBle,
      );
    }

    // 2. Local Wi-Fi mDNS Discovery (bounded 20s window) + Direct LAN WebSocket
    if (config.enableLan) {
      _startMdnsDiscovery(config);
      _connectLanBestIp();
    }

    // 3. Cloud MQTT over TLS (120s keepalive for low battery impact)
    if (config.enableMqtt) {
      _connectMqtt(config);
    }
  }

  Future<void> stop() async {
    _running = false;
    _lanReconnectTimer?.cancel();
    _lanReconnectTimer = null;
    await _stopMdnsDiscovery();

    await _wsSub?.cancel();
    _wsSub = null;
    try {
      await _wsChannel?.sink.close();
    } catch (_) {}
    _wsChannel = null;
    _discoveredIps.clear();

    await _mqttSub?.cancel();
    _mqttSub = null;
    try {
      _mqttClient?.disconnect();
    } catch (_) {}
    _mqttClient = null;

    await _iosNativeSub?.cancel();
    _iosNativeSub = null;

    if (Platform.isIOS) {
      try {
        await iosBridge.configureBle(bridgeId: '', aesKeyB64: '', enabled: false);
      } catch (_) {}
    }

    _updateState(const RemoteTransportState());
  }

  void onAppPaused() {
    _appPaused = true;
    _lanReconnectTimer?.cancel();
    _lanReconnectTimer = null;
    _stopMdnsDiscovery();
  }

  void onAppResumed() {
    _appPaused = false;
    if (!_running) return;
    reconnectNow();
  }

  Future<bool> sendCommand(Map<String, dynamic> payload) async {
    final cfg = _config;
    if (cfg == null || !cfg.isValid) return false;
    final plain = jsonEncode(payload);
    final envelope = await CryptoService.encryptEnvelope(plain, cfg.aesKeyB64);

    bool sentAny = false;

    if (_state.lanConnected && _wsChannel != null) {
      try {
        _wsChannel!.sink.add(envelope);
        sentAny = true;
      } catch (_) {}
    }

    if (_state.mqttConnected && _mqttClient != null) {
      try {
        final builder = MqttClientPayloadBuilder()..addUTF8String(envelope);
        _mqttClient!.publishMessage(
          'phonebridge/v1/${cfg.bridgeId}/to_android',
          MqttQos.atLeastOnce,
          builder.payload!,
        );
        sentAny = true;
      } catch (_) {}
    }

    if (Platform.isIOS && _state.bleConnected && cfg.enableBle) {
      try {
        final ok = await iosBridge.sendBleMessage(envelope);
        if (ok) sentAny = true;
      } catch (_) {}
    }

    return sentAny;
  }

  void reconnectNow() {
    final cfg = _config;
    if (!_running || cfg == null) return;
    _lanBackoffSeconds = 5;
    if (cfg.enableLan && !_state.lanConnected) {
      _startMdnsDiscovery(cfg);
      _connectLanBestIp();
    }
    if (cfg.enableMqtt && !_state.mqttConnected) {
      _connectMqtt(cfg);
    }
    if (Platform.isIOS && cfg.enableBle && !_state.bleConnected) {
      iosBridge.rescanBle();
    }
  }

  void _updateState(RemoteTransportState next) {
    _state = next;
    onStateChanged(next);
  }

  Future<void> _startMdnsDiscovery(PairingConfig cfg) async {
    await _stopMdnsDiscovery();
    if (!_running || _appPaused || !cfg.enableLan) return;
    try {
      final discovery = BonsoirDiscovery(type: '_phonebridge._tcp', printLogs: false);
      _discovery = discovery;
      await discovery.initialize();
      _discoverySub = discovery.eventStream?.listen((event) {
        if (!_running) return;
        if (event is BonsoirDiscoveryServiceFoundEvent) {
          event.service.resolve(discovery.serviceResolver);
        } else if (event is BonsoirDiscoveryServiceResolvedEvent ||
            event is BonsoirDiscoveryServiceUpdatedEvent) {
          final svc = event.service;
          if (svc == null) return;
          final attrId = svc.attributes['bridgeId'];
          if (attrId != null && attrId.isNotEmpty && attrId != cfg.bridgeId) {
            return;
          }
          for (final addr in svc.hostAddresses) {
            if (addr.contains('.') && !_discoveredIps.contains(addr)) {
              _discoveredIps.insert(0, addr);
            }
          }
          if (!_state.lanConnected && _discoveredIps.isNotEmpty) {
            _connectLanBestIp();
          }
        }
      });
      await discovery.start();
      // Battery safeguard: stop multicast DNS scan automatically after 20s
      _discoveryStopTimer = Timer(const Duration(seconds: 20), () {
        _stopMdnsDiscovery();
      });
    } catch (_) {}
  }

  Future<void> _stopMdnsDiscovery() async {
    _discoveryStopTimer?.cancel();
    _discoveryStopTimer = null;
    await _discoverySub?.cancel();
    _discoverySub = null;
    try {
      await _discovery?.stop();
    } catch (_) {}
    _discovery = null;
  }

  Future<void> _connectLanBestIp() async {
    final cfg = _config;
    if (!_running || _appPaused || cfg == null || !cfg.enableLan) return;

    final candidates = <String>{
      ..._discoveredIps,
      ...cfg.lanIps,
    }.toList();

    for (final ip in candidates) {
      if (!_running || _appPaused) return;
      final ok = await _tryConnectWs(ip, cfg.lanPort, cfg.aesKeyB64);
      if (ok) {
        _lanBackoffSeconds = 5;
        await _stopMdnsDiscovery();
        return;
      }
    }

    _scheduleLanReconnect();
  }

  Future<bool> _tryConnectWs(String ip, int port, String aesKeyB64) async {
    try {
      await _wsSub?.cancel();
      try {
        await _wsChannel?.sink.close();
      } catch (_) {}

      final uri = Uri.parse('ws://$ip:$port');
      final ch = IOWebSocketChannel.connect(
        uri,
        connectTimeout: const Duration(seconds: 4),
        pingInterval: const Duration(seconds: 45),
      );
      await ch.ready;
      if (!_running) {
        await ch.sink.close();
        return false;
      }

      _wsChannel = ch;
      _updateState(_state.copyWith(
        lanConnected: true,
        lanEndpoint: '$ip:$port',
      ));

      _wsSub = ch.stream.listen(
        (raw) async {
          if (raw is! String) return;
          final plain = await CryptoService.decryptEnvelope(raw, aesKeyB64);
          if (plain == null) return;
          try {
            final map = jsonDecode(plain);
            if (map is Map) {
              _dispatchDeduped(Map<String, dynamic>.from(map), 'lan');
            }
          } catch (_) {}
        },
        onError: (_) => _onLanDisconnected(),
        onDone: _onLanDisconnected,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  void _onLanDisconnected() {
    if (_state.lanConnected) {
      _updateState(_state.copyWith(lanConnected: false));
    }
    _scheduleLanReconnect();
  }

  void _scheduleLanReconnect() {
    if (!_running || _appPaused || !(_config?.enableLan ?? false)) return;
    _lanReconnectTimer?.cancel();
    final delay = Duration(seconds: _lanBackoffSeconds);
    _lanBackoffSeconds = (_lanBackoffSeconds * 2).clamp(5, 60);
    _lanReconnectTimer = Timer(delay, () {
      if (_running && !_appPaused && !_state.lanConnected) {
        _connectLanBestIp();
      }
    });
  }

  Future<void> _connectMqtt(PairingConfig cfg) async {
    try {
      await _mqttSub?.cancel();
      try {
        _mqttClient?.disconnect();
      } catch (_) {}

      final clientId =
          'pb_ios_${cfg.bridgeId.substring(cfg.bridgeId.length > 6 ? cfg.bridgeId.length - 6 : 0)}_${DateTime.now().millisecondsSinceEpoch % 10000}';
      final client = MqttServerClient.withPort(cfg.mqttHost, clientId, cfg.mqttPort);
      client.secure = cfg.mqttUseTls;
      client.keepAlivePeriod = 120;
      client.connectionTimeout = 10000;
      client.autoReconnect = true;
      client.resubscribeOnAutoReconnect = true;
      client.logging(on: false);
      client.connectionMessage = MqttConnectMessage()
          .withClientIdentifier(clientId)
          .startClean()
          .withWillQos(MqttQos.atLeastOnce);

      client.onConnected = () {
        if (!_running) return;
        _updateState(_state.copyWith(mqttConnected: true));
      };
      client.onDisconnected = () {
        _updateState(_state.copyWith(mqttConnected: false));
      };
      client.onAutoReconnect = () {
        _updateState(_state.copyWith(mqttConnected: false));
      };
      client.onAutoReconnected = () {
        if (_running) {
          _updateState(_state.copyWith(mqttConnected: true));
        }
      };

      _mqttClient = client;
      final status = await client.connect();
      if (!_running) {
        client.disconnect();
        return;
      }

      if (status?.state == MqttConnectionState.connected) {
        _updateState(_state.copyWith(mqttConnected: true));
        final subTopic = 'phonebridge/v1/${cfg.bridgeId}/to_ios';
        client.subscribe(subTopic, MqttQos.atLeastOnce);

        _mqttSub = client.updates?.listen((events) async {
          for (final ev in events) {
            final rec = ev.payload;
            if (rec is! MqttPublishMessage) continue;
            final raw = MqttPublishPayload.bytesToStringAsString(rec.payload.message);
            final plain = await CryptoService.decryptEnvelope(raw, cfg.aesKeyB64);
            if (plain == null) continue;
            try {
              final map = jsonDecode(plain);
              if (map is Map) {
                _dispatchDeduped(Map<String, dynamic>.from(map), 'mqtt');
              }
            } catch (_) {}
          }
        });
      }
    } catch (_) {
      _updateState(_state.copyWith(mqttConnected: false));
    }
  }

  void _dispatchDeduped(Map<String, dynamic> event, String via) {
    final id = event['id']?.toString() ?? '';
    if (id.isNotEmpty) {
      if (_seenSet.contains(id)) return;
      _seenSet.add(id);
      _seenQueue.add(id);
      if (_seenQueue.length > 500) {
        final oldest = _seenQueue.removeAt(0);
        _seenSet.remove(oldest);
      }
    }
    onEvent(event, via);
  }
}
