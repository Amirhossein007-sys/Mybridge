import 'package:flutter_test/flutter_test.dart';
import 'package:itell_ios/services/itell_bridge.dart';
import 'package:itell_ios/services/itell_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeBridge extends ItellBridge {
  bool smsOk = true;
  final List<String> calls = [];

  @override
  Future<void> requestNotificationPermission() async {}

  @override
  Future<bool> sendSms({
    required String to,
    required String body,
    String? messageId,
    int? simSlot,
  }) async {
    calls.add('sms:$to:$messageId');
    return smsOk;
  }

  @override
  Future<bool> dial(
    String number, {
    bool talkOnIphone = true,
    String? callId,
    String contactName = '',
    int? simSlot,
  }) async {
    calls.add('dial:$number');
    return true;
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('tryParse rejects keys that are not 32 bytes', () {
    expect(ItellDevice.tryParse('123456'), isNull);
    expect(
      ItellDevice.tryParse('{"deviceId":"pb_1","pskB64":"not-a-real-key","name":"X"}'),
      isNull,
    );
    final good = ItellDevice.tryParse(
      '{"deviceId":"pb_1","pskB64":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","name":"Pixel"}',
    );
    expect(good, isNotNull);
    expect(good!.deviceId, 'pb_1');
  });

  test('dial is refused while disconnected and never shows a fake active call', () async {
    final bridge = _FakeBridge();
    final ctrl = ItellController(bridge: bridge);
    final ok = await ctrl.dial('09121112233');
    expect(ok, isFalse);
    expect(ctrl.callIsActive, isFalse);
    expect(ctrl.lastError, isNotNull);
    expect(bridge.calls, isEmpty);
  });

  test('sms delivery status is applied to the message', () async {
    final bridge = _FakeBridge();
    final ctrl = ItellController(bridge: bridge);
    ctrl.handleEventForTest({'type': 'ble_state', 'connected': true});
    final ok = await ctrl.sendSms('09121112233', 'سلام');
    expect(ok, isTrue);
    expect(ctrl.threads.length, 1);
    expect(ctrl.threads.first.messages.single['status'], 'sending');

    final id = ctrl.threads.first.messages.single['id'];
    ctrl.handleEventForTest({'type': 'sms_status', 'messageId': id, 'status': 'sent'});
    expect(ctrl.threads.first.messages.single['status'], 'sent');
  });

  test('failed sms send is marked as failed', () async {
    final bridge = _FakeBridge()..smsOk = false;
    final ctrl = ItellController(bridge: bridge);
    ctrl.handleEventForTest({'type': 'ble_state', 'connected': true});
    final ok = await ctrl.sendSms('09121112233', 'تست');
    expect(ok, isFalse);
    expect(ctrl.threads.first.messages.single['status'], 'failed');
  });

  test('threadFor returns the same thread used by sendSms', () async {
    final ctrl = ItellController(bridge: _FakeBridge());
    ctrl.handleEventForTest({'type': 'ble_state', 'connected': true});
    final thread = ctrl.threadFor('+989121112233', 'علی');
    await ctrl.sendSms('09121112233', 'سلام');
    expect(thread.messages.length, 1);
    expect(identical(ctrl.threads.first, thread), isTrue);
  });

  test('handshake_error surfaces as lastError and clears on handshake_ok', () {
    final ctrl = ItellController(bridge: _FakeBridge());
    ctrl.handleEventForTest({'type': 'handshake_error', 'message': 'اثبات نادرست'});
    expect(ctrl.lastError, 'اثبات نادرست');
    ctrl.handleEventForTest({'type': 'handshake_ok'});
    expect(ctrl.lastError, isNull);
  });
}
