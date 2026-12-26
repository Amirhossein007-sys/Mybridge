import 'dart:convert';
import 'dart:math';

import 'package:itell_ios/main.dart';
import 'package:itell_ios/models/pairing_config.dart';
import 'package:itell_ios/models/sms_message.dart';
import 'package:itell_ios/services/app_controller.dart';
import 'package:itell_ios/services/crypto_service.dart';
import 'package:itell_ios/services/database_service.dart';
import 'package:itell_ios/utils/phone_utils.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('CryptoService AES-256-GCM roundtrip & wire envelope format', () async {
    final rng = Random.secure();
    final keyBytes = List<int>.generate(32, (_) => rng.nextInt(256));
    final keyB64 = base64Encode(keyBytes);

    const payload = '{"id":"123","type":"sms_received","body":"سلام تست پیامک"}';
    final envelope = await CryptoService.encryptEnvelope(payload, keyB64);

    final decoded = jsonDecode(envelope) as Map<String, dynamic>;
    expect(decoded['v'], 1);
    expect(base64Decode(decoded['iv'] as String).length, 12);
    expect(base64Decode(decoded['tag'] as String).length, 16);

    final decrypted = await CryptoService.decryptEnvelope(envelope, keyB64);
    expect(decrypted, payload);

    // Tampering test
    final badKeyBytes = List<int>.from(keyBytes)..[0] ^= 0xFF;
    final badDecrypt = await CryptoService.decryptEnvelope(
      envelope,
      base64Encode(badKeyBytes),
    );
    expect(badDecrypt, isNull);
  });

  test('PairingConfig encode/decode & validation', () {
    final rng = Random.secure();
    final keyB64 = base64Encode(List<int>.generate(32, (_) => rng.nextInt(256)));
    final cfg = PairingConfig(
      bridgeId: 'pb_a1b2c3d4',
      aesKeyB64: keyB64,
      lanIps: const ['192.168.1.44'],
      lanPort: 8765,
      mqttHost: 'broker.emqx.io',
      mqttPort: 8883,
      mqttUseTls: true,
      iphoneNumber: '09120001122',
    );

    final code = cfg.toPairingCode();
    expect(code.startsWith('PB1:'), isTrue);

    final parsed = PairingConfig.tryParse(code);
    expect(parsed, isNotNull);
    expect(parsed!.bridgeId, 'pb_a1b2c3d4');
    expect(parsed.aesKeyB64, keyB64);
    expect(parsed.lanIps, ['192.168.1.44']);
    expect(parsed.lanPort, 8765);
    expect(parsed.iphoneNumber, '09120001122');

    expect(PairingConfig.tryParse('invalid-code'), isNull);
  });

  test('PhoneUtils normalizes Iranian and international formats', () {
    expect(PhoneUtils.normalizePhone('+989123456789'), '09123456789');
    expect(PhoneUtils.normalizePhone('00989123456789'), '09123456789');
    expect(PhoneUtils.normalizePhone('09123456789'), '09123456789');
    expect(PhoneUtils.normalizePhone('۰۹۱۲۳۴۵۶۷۸۹'), '09123456789');
    expect(PhoneUtils.normalizePhone('BankMelli'), 'bankmelli');
    expect(PhoneUtils.toPersianDigits('14:05'), '۱۴:۰۵');
  });

  test('DatabaseService groups normalized threads and updates SMS status', () async {
    final db = DatabaseService(inMemory: true);
    await db.upsertSms(
      const SmsRecord(
        id: 'm1',
        address: '+989121112233',
        normalizedAddress: '09121112233',
        contactName: 'علی',
        body: 'سلام',
        timestamp: 1000,
        isIncoming: true,
        status: 'received',
        isRead: false,
      ),
    );
    await db.upsertSms(
      const SmsRecord(
        id: 'm2',
        address: '09121112233',
        normalizedAddress: '09121112233',
        contactName: '',
        body: 'خوبی؟',
        timestamp: 2000,
        isIncoming: false,
        status: 'sending',
        isRead: true,
      ),
    );
    await db.updateSmsStatus('m2', 'delivered', 'تحویل داده شد');

    final threads = await db.getThreads();
    expect(threads.length, 1);
    expect(threads.first.title, 'علی');
    expect(threads.first.unreadCount, 1);

    final msgs = await db.getMessagesForThread('09121112233');
    expect(msgs.length, 2);
    expect(msgs.last.status, 'delivered');
  });

  testWidgets('ItellIosApp renders pairing when a device is not paired', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const ItellIosApp());
    await tester.pumpAndSettle();

    expect(find.text('iTell iOS'), findsOneWidget);
    expect(find.text('اسکن QR کد روی اندروید'), findsOneWidget);
  });

  testWidgets('Pairing rejects an invalid code', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const ItellIosApp());
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'invalid-code');
    await tester.tap(find.text('اتصال با کد'));
    await tester.pump();

    expect(
      find.text('کد جفت‌سازی معتبر نیست؛ کد کامل را از برنامه اندروید کپی کنید.'),
      findsOneWidget,
    );
  });
}
