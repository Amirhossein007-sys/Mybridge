import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/call_record.dart';
import '../models/sms_message.dart';

class DatabaseService {
  final bool inMemory;
  Database? _db;
  final Map<String, SmsRecord> _memSms = {};
  final Map<String, CallRecord> _memCalls = {};

  DatabaseService({this.inMemory = false});

  Future<Database> _getDb() async {
    if (_db != null) return _db!;
    final dbDir = await getDatabasesPath();
    final dbPath = p.join(dbDir, 'phone_bridge.db');
    _db = await openDatabase(
      dbPath,
      version: 1,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE sms_messages (
            id TEXT PRIMARY KEY,
            address TEXT NOT NULL,
            normalized_address TEXT NOT NULL,
            contact_name TEXT,
            body TEXT NOT NULL,
            timestamp INTEGER NOT NULL,
            is_incoming INTEGER NOT NULL,
            status TEXT NOT NULL,
            status_detail TEXT,
            is_read INTEGER NOT NULL DEFAULT 1
          )
        ''');
        await db.execute(
          'CREATE INDEX idx_sms_norm_ts ON sms_messages(normalized_address, timestamp DESC)',
        );

        await db.execute('''
          CREATE TABLE call_logs (
            id TEXT PRIMARY KEY,
            number TEXT NOT NULL,
            normalized_number TEXT NOT NULL,
            contact_name TEXT,
            timestamp INTEGER NOT NULL,
            duration_sec INTEGER NOT NULL,
            call_type TEXT NOT NULL
          )
        ''');
        await db.execute(
          'CREATE INDEX idx_call_ts ON call_logs(timestamp DESC)',
        );
      },
    );
    return _db!;
  }

  Future<void> upsertSms(SmsRecord record) async {
    if (inMemory) {
      _memSms[record.id] = record;
      return;
    }
    final db = await _getDb();
    await db.insert(
      'sms_messages',
      record.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> upsertSmsBatch(List<SmsRecord> records) async {
    if (records.isEmpty) return;
    if (inMemory) {
      for (final r in records) {
        _memSms.putIfAbsent(r.id, () => r);
      }
      return;
    }
    final db = await _getDb();
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final r in records) {
        batch.insert(
          'sms_messages',
          r.toDbMap(),
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> updateSmsStatus(String id, String status, String detail) async {
    if (inMemory) {
      final existing = _memSms[id];
      if (existing != null) {
        _memSms[id] = existing.copyWith(status: status, statusDetail: detail);
      }
      return;
    }
    final db = await _getDb();
    await db.update(
      'sms_messages',
      {'status': status, 'status_detail': detail},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> markThreadRead(String normalizedAddress) async {
    if (inMemory) {
      for (final entry in _memSms.entries.toList()) {
        if (entry.value.normalizedAddress == normalizedAddress) {
          _memSms[entry.key] = entry.value.copyWith(isRead: true);
        }
      }
      return;
    }
    final db = await _getDb();
    await db.update(
      'sms_messages',
      {'is_read': 1},
      where: 'normalized_address = ?',
      whereArgs: [normalizedAddress],
    );
  }

  Future<List<SmsThreadSummary>> getThreads() async {
    final List<SmsRecord> allRecords;
    if (inMemory) {
      allRecords = _memSms.values.toList()
        ..sort((a, b) => b.timestamp.compareTo(a.timestamp));
    } else {
      final db = await _getDb();
      final rows = await db.query(
        'sms_messages',
        orderBy: 'timestamp DESC',
      );
      allRecords = rows.map(SmsRecord.fromDbMap).toList();
    }

    final grouped = <String, List<SmsRecord>>{};
    for (final rec in allRecords) {
      grouped.putIfAbsent(rec.normalizedAddress, () => []).add(rec);
    }
    final threads = <SmsThreadSummary>[];
    for (final entry in grouped.entries) {
      final msgs = entry.value;
      final latest = msgs.first;
      String bestName = latest.contactName;
      if (bestName.isEmpty) {
        for (final m in msgs) {
          if (m.contactName.isNotEmpty) {
            bestName = m.contactName;
            break;
          }
        }
      }
      final unread = msgs.where((m) => m.isIncoming && !m.isRead).length;
      threads.add(
        SmsThreadSummary(
          normalizedAddress: entry.key,
          displayAddress: latest.address,
          contactName: bestName,
          latestBody: latest.body,
          latestTimestamp: latest.timestamp,
          latestIsIncoming: latest.isIncoming,
          unreadCount: unread,
        ),
      );
    }
    threads.sort((a, b) => b.latestTimestamp.compareTo(a.latestTimestamp));
    return threads;
  }

  Future<List<SmsRecord>> getMessagesForThread(String normalizedAddress) async {
    if (inMemory) {
      return _memSms.values
          .where((m) => m.normalizedAddress == normalizedAddress)
          .toList()
        ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
    }
    final db = await _getDb();
    final rows = await db.query(
      'sms_messages',
      where: 'normalized_address = ?',
      whereArgs: [normalizedAddress],
      orderBy: 'timestamp ASC',
    );
    return rows.map(SmsRecord.fromDbMap).toList();
  }

  Future<void> upsertCallLog(CallRecord record) async {
    if (inMemory) {
      _memCalls[record.id] = record;
      return;
    }
    final db = await _getDb();
    await db.insert(
      'call_logs',
      record.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> upsertCallLogsBatch(List<CallRecord> records) async {
    if (records.isEmpty) return;
    if (inMemory) {
      for (final r in records) {
        _memCalls[r.id] = r;
      }
      return;
    }
    final db = await _getDb();
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final r in records) {
        batch.insert(
          'call_logs',
          r.toDbMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  Future<List<CallRecord>> getCallLogs({int limit = 100}) async {
    if (inMemory) {
      final list = _memCalls.values.toList()
        ..sort((a, b) => b.timestamp.compareTo(a.timestamp));
      return list.take(limit).toList();
    }
    final db = await _getDb();
    final rows = await db.query(
      'call_logs',
      orderBy: 'timestamp DESC',
      limit: limit,
    );
    return rows.map(CallRecord.fromDbMap).toList();
  }

  Future<void> clearAll() async {
    if (inMemory) {
      _memSms.clear();
      _memCalls.clear();
      return;
    }
    final db = await _getDb();
    await db.delete('sms_messages');
    await db.delete('call_logs');
  }
}
