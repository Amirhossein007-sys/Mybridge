import '../utils/phone_utils.dart';

class SmsRecord {
  final String id;
  final String address;
  final String normalizedAddress;
  final String contactName;
  final String body;
  final int timestamp;
  final bool isIncoming;
  final String status; // sending, sent, delivered, failed, received
  final String statusDetail;
  final bool isRead;

  const SmsRecord({
    required this.id,
    required this.address,
    required this.normalizedAddress,
    required this.contactName,
    required this.body,
    required this.timestamp,
    required this.isIncoming,
    required this.status,
    this.statusDetail = '',
    this.isRead = true,
  });

  String get displayTitle => contactName.isNotEmpty ? contactName : address;

  SmsRecord copyWith({
    String? status,
    String? statusDetail,
    bool? isRead,
    String? contactName,
  }) {
    return SmsRecord(
      id: id,
      address: address,
      normalizedAddress: normalizedAddress,
      contactName: contactName ?? this.contactName,
      body: body,
      timestamp: timestamp,
      isIncoming: isIncoming,
      status: status ?? this.status,
      statusDetail: statusDetail ?? this.statusDetail,
      isRead: isRead ?? this.isRead,
    );
  }

  Map<String, dynamic> toDbMap() => {
        'id': id,
        'address': address,
        'normalized_address': normalizedAddress,
        'contact_name': contactName,
        'body': body,
        'timestamp': timestamp,
        'is_incoming': isIncoming ? 1 : 0,
        'status': status,
        'status_detail': statusDetail,
        'is_read': isRead ? 1 : 0,
      };

  factory SmsRecord.fromDbMap(Map<String, dynamic> map) {
    return SmsRecord(
      id: map['id'] as String,
      address: map['address'] as String,
      normalizedAddress: map['normalized_address'] as String,
      contactName: (map['contact_name'] as String?) ?? '',
      body: (map['body'] as String?) ?? '',
      timestamp: (map['timestamp'] as num).toInt(),
      isIncoming: (map['is_incoming'] as num) == 1,
      status: (map['status'] as String?) ?? 'received',
      statusDetail: (map['status_detail'] as String?) ?? '',
      isRead: (map['is_read'] as num?) != 0,
    );
  }

  factory SmsRecord.fromWireJson(Map<String, dynamic> json, {bool markUnread = false}) {
    final addr = (json['address'] ?? '').toString();
    final norm = PhoneUtils.normalizePhone(addr);
    return SmsRecord(
      id: (json['id'] ?? '${addr}_${json['timestamp']}').toString(),
      address: addr,
      normalizedAddress: norm.isNotEmpty ? norm : addr,
      contactName: (json['contactName'] ?? '').toString(),
      body: (json['body'] ?? '').toString(),
      timestamp: (json['timestamp'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch,
      isIncoming: json['isIncoming'] is bool ? json['isIncoming'] as bool : true,
      status: (json['status'] ?? 'received').toString(),
      statusDetail: (json['detail'] ?? '').toString(),
      isRead: !markUnread,
    );
  }
}

class SmsThreadSummary {
  final String normalizedAddress;
  final String displayAddress;
  final String contactName;
  final String latestBody;
  final int latestTimestamp;
  final bool latestIsIncoming;
  final int unreadCount;

  const SmsThreadSummary({
    required this.normalizedAddress,
    required this.displayAddress,
    required this.contactName,
    required this.latestBody,
    required this.latestTimestamp,
    required this.latestIsIncoming,
    required this.unreadCount,
  });

  String get title => contactName.isNotEmpty ? contactName : displayAddress;
}
