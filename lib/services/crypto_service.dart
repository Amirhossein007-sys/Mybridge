import 'dart:convert';
import 'package:cryptography/cryptography.dart';

class CryptoService {
  static final AesGcm _aesGcm = AesGcm.with256bits();

  static Future<String> encryptEnvelope(String plainJson, String keyB64) async {
    final keyBytes = base64Decode(keyB64);
    if (keyBytes.length != 32) {
      throw ArgumentError('AES-256 key must be exactly 32 bytes');
    }
    final secretKey = SecretKey(keyBytes);
    final secretBox = await _aesGcm.encrypt(
      utf8.encode(plainJson),
      secretKey: secretKey,
    );
    return jsonEncode({
      'v': 1,
      'iv': base64Encode(secretBox.nonce),
      'ct': base64Encode(secretBox.cipherText),
      'tag': base64Encode(secretBox.mac.bytes),
    });
  }

  static Future<String?> decryptEnvelope(String envelopeJson, String keyB64) async {
    try {
      final keyBytes = base64Decode(keyB64);
      if (keyBytes.length != 32) return null;

      final decoded = jsonDecode(envelopeJson);
      if (decoded is! Map) return null;
      if (decoded['v'] != 1) return null;

      final iv = base64Decode(decoded['iv'].toString());
      final ct = base64Decode(decoded['ct'].toString());
      final tag = base64Decode(decoded['tag'].toString());

      final secretBox = SecretBox(
        ct,
        nonce: iv,
        mac: Mac(tag),
      );
      final plainBytes = await _aesGcm.decrypt(
        secretBox,
        secretKey: SecretKey(keyBytes),
      );
      return utf8.decode(plainBytes);
    } catch (_) {
      return null;
    }
  }
}
