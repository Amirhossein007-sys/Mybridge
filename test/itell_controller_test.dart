import 'package:flutter_test/flutter_test.dart';
import 'package:itell_ios/services/itell_bridge.dart';
import 'package:itell_ios/services/itell_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeItellBridge extends ItellBridge {
  final List<String> actions = [];

  @override
  Future<bool> configureLink({
    required String deviceId,
    required String pskB64,
    required bool enabled,
    List<String> lanIps = const [],
    int lanPort = 8765,
  }) async {
    actions.add('configure:$deviceId:$enabled');
    return true;
  }

  @override
  Future<void> requestNotificationPermission() async {}

  @override
  Future<bool> sendSms({
    required String to,
    required String body,
    String? messageId,
    int? simSlot,
  }) async {
    actions.add('sms:$to:$body');
    return true;
  }

  @override
  Future<bool> dial(
    String number, {
    bool talkOnIphone = true,
    String? callId,
    String contactName = '',
    int? simSlot,
  }) async {
    actions.add('dial:$number:$talkOnIphone');
    return true;
  }

  @override
  Future<bool> answer({String? callId}) async {
    actions.add('answer:$callId');
    return true;
  }

  @override
  Future<bool> hangup({String? callId}) async {
    actions.add('hangup:$callId');
    return true;
  }
}

void main() {
  test('ItellDevice.tryParse supports plain JSON pairing payloads', () {
    final jsonDev = ItellDevice.tryParse(
      '{"deviceId":"pb_1234","pskB64":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","name":"Pixel"}',
    );
    expect(jsonDev, isNotNull);
    expect(jsonDev!.deviceId, 'pb_1234');
    expect(jsonDev.name, 'Pixel');
  });

  test('ItellController deduplicates sync SMS/calls and keeps locally answered calls alive on offhook', () async {
    SharedPreferences.setMockInitialValues({});
    final bridge = FakeItellBridge();
    final ctrl = ItellController(bridge: bridge);
    ctrl.handleEventForTest({'type': 'ble_state', 'connected': true});

    final syncEvent = {
      'type': 'sync',
      'name': 'Samsung S24',
      'ips': ['192.168.43.1'],
      'lanPort': 8765,
      'sms': [
        {'id': 's1', 'from': '+989121112233', 'name': 'علی', 'body': 'سلام', 'ts': 1000, 'out': false},
      ],
      'calls': [
        {'id': 'c1', 'number': '09121112233', 'name': 'علی', 'kind': 'incoming', 'ts': 2000},
      ],
    };

    ctrl.handleEventForTest(syncEvent);
    ctrl.handleEventForTest(syncEvent);
    expect(ctrl.threads.length, 1);
    expect(ctrl.threads.first.messages.length, 1);
    expect(ctrl.callLog.length, 1);

    ctrl.handleEventForTest({
      'type': 'contacts',
      'page': 0,
      'items': [
        {'id': '1', 'name': 'سارا', 'number': '09129998877'},
      ],
    });
    expect(ctrl.contacts.length, 1);

    // Incoming call -> answer on iPhone -> offhook should NOT clear call
    ctrl.handleEventForTest({
      'type': 'ring',
      'callId': 'call_1',
      'number': '09121112233',
      'name': 'علی',
    });
    await ctrl.answerOnIphone();
    expect(ctrl.lastError, isNull);
    ctrl.handleEventForTest({'type': 'end', 'state': 'offhook', 'callId': 'call_1'});
    expect(ctrl.ringingNumber, '09121112233');
    expect(ctrl.callIsActive, isTrue);

    // Idle ends call
    ctrl.handleEventForTest({'type': 'end', 'state': 'idle', 'callId': 'call_1'});
    expect(ctrl.ringingNumber, isNull);
    expect(ctrl.callIsActive, isFalse);
  });
}
