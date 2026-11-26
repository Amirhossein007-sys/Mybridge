import '../utils/phone_utils.dart';

class CallRecord {
  final String id;
  final String number;
  final String normalizedNumber;
  final String contactName;
  final int timestamp;
  final int durationSec;
  final String callType; // incoming, outgoing, missed, rejected, other

  const CallRecord({
    required this.id,
    required this.number,
    required this.normalizedNumber,
    required this.contactName,
    required this.timestamp,
    required this.durationSec,
    required this.callType,
  });

  String get displayTitle => contactName.isNotEmpty ? contactName : number;

  Map<String, dynamic> toDbMap() => {
        'id': id,
        'number': number,
        'normalized_number': normalizedNumber,
        'contact_name': contactName,
        'timestamp': timestamp,
        'duration_sec': durationSec,
        'call_type': callType,
      };

  factory CallRecord.fromDbMap(Map<String, dynamic> map) {
    return CallRecord(
      id: map['id'] as String,
      number: map['number'] as String,
      normalizedNumber: map['normalized_number'] as String,
      contactName: (map['contact_name'] as String?) ?? '',
      timestamp: (map['timestamp'] as num).toInt(),
      durationSec: (map['duration_sec'] as num?)?.toInt() ?? 0,
      callType: (map['call_type'] as String?) ?? 'incoming',
    );
  }

  factory CallRecord.fromWireJson(Map<String, dynamic> json) {
    final numStr = (json['number'] ?? '').toString();
    final norm = PhoneUtils.normalizePhone(numStr);
    return CallRecord(
      id: (json['id'] ?? '${numStr}_${json['timestamp']}').toString(),
      number: numStr,
      normalizedNumber: norm.isNotEmpty ? norm : numStr,
      contactName: (json['contactName'] ?? '').toString(),
      timestamp: (json['timestamp'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch,
      durationSec: (json['durationSec'] as num?)?.toInt() ?? 0,
      callType: (json['callType'] ?? 'incoming').toString(),
    );
  }
}

class ActiveCallState {
  final String callId;
  final String number;
  final String contactName;
  final int timestamp;
  final String state; // ringing, offhook, idle

  const ActiveCallState({
    required this.callId,
    required this.number,
    required this.contactName,
    required this.timestamp,
    required this.state,
  });

  String get displayTitle => contactName.isNotEmpty ? contactName : number;
}
