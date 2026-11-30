import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/event.dart';
import '../models/event_rules.dart';

/// SQLite storage shared by the app screen and the capture service. Each
/// isolate opens its own connection to the same file. SharedPreferences is
/// not used because each isolate keeps its own cached copy, so writes from
/// one can be overwritten by the other.
class SaverDb {
  SaverDb._(this._db);

  final Database _db;

  static Future<SaverDb> open({String? path}) async {
    final file = path ?? p.join(await getDatabasesPath(), 'saver.db');
    final db = await openDatabase(
      file,
      version: 2,
      onUpgrade: (db, oldVersion, _) async {
        if (oldVersion < 2) {
          final now = DateTime.now().toUtc();
          await db.rawUpdate(
            'UPDATE events SET final_scan_done = 0 '
            'WHERE final_scan_done = 1 AND julianday("end") > julianday(?)',
            [now.subtract(captureGracePeriod).toIso8601String()],
          );
        }
      },
      onCreate: (db, _) async {
        await db.execute('''
          CREATE TABLE events (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            start TEXT NOT NULL,
            end TEXT NOT NULL,
            uploaded INTEGER NOT NULL DEFAULT 0,
            failed INTEGER NOT NULL DEFAULT 0,
            final_scan_done INTEGER NOT NULL DEFAULT 0
          )''');
        await db.execute('''
          CREATE TABLE queue (
            media_id TEXT PRIMARY KEY,
            event_id TEXT NOT NULL,
            name TEXT NOT NULL,
            recorded_at TEXT NOT NULL,
            status TEXT NOT NULL,
            reason TEXT,
            size INTEGER NOT NULL DEFAULT -1
          )''');
        await db.execute(
          'CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT)',
        );
      },
    );
    return SaverDb._(db);
  }

  Future<void> close() => _db.close();

  Future<List<BoothEvent>> events() async {
    final rows = await _db.query('events', orderBy: 'start ASC');
    return [
      for (final r in rows)
        BoothEvent(
          id: r['id'] as String,
          name: r['name'] as String,
          start: DateTime.parse(r['start'] as String).toUtc(),
          end: DateTime.parse(r['end'] as String).toUtc(),
          uploaded: r['uploaded'] as int,
          failed: r['failed'] as int,
          finalScanDone: (r['final_scan_done'] as int) == 1,
        ),
    ];
  }

  Future<List<QueuedVideo>> queue() async {
    final rows = await _db.query('queue', orderBy: 'recorded_at ASC');
    return [
      for (final r in rows)
        QueuedVideo(
          mediaId: r['media_id'] as String,
          eventId: r['event_id'] as String,
          name: r['name'] as String,
          recordedAt: DateTime.parse(r['recorded_at'] as String).toUtc(),
          status: r['status'] as String,
          reason: r['reason'] as String?,
          size: r['size'] as int,
        ),
    ];
  }

  /// Capture-service writes: queue rows and the event fields the service owns
  /// (counters and the final-scan flag). Screen-owned fields are not touched.
  Future<void> saveProgress({
    Iterable<BoothEvent> events = const [],
    Iterable<QueuedVideo> queued = const [],
  }) async {
    await _db.transaction((txn) async {
      final batch = txn.batch();
      for (final e in events) {
        batch.update(
          'events',
          {'uploaded': e.uploaded, 'failed': e.failed},
          where: 'id = ?',
          whereArgs: [e.id],
        );
        if (e.finalScanDone) {
          // A final scan from an in-flight cycle must not close an edited
          // window with a different start or end.
          batch.update(
            'events',
            {'final_scan_done': 1},
            where: 'id = ? AND start = ? AND "end" = ?',
            whereArgs: [
              e.id,
              e.start.toUtc().toIso8601String(),
              e.end.toUtc().toIso8601String(),
            ],
          );
        }
      }
      for (final q in queued) {
        batch.insert('queue', {
          'media_id': q.mediaId,
          'event_id': q.eventId,
          'name': q.name,
          'recorded_at': q.recordedAt.toUtc().toIso8601String(),
          'status': q.status,
          'reason': q.reason,
          'size': q.size,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
  }

  /// Screen-side writes touch only the fields the screen owns, so they never
  /// overwrite the counters the capture service is updating.
  Future<void> insertEvent(BoothEvent e) async {
    await _db.insert('events', {
      'id': e.id,
      'name': e.name,
      'start': e.start.toUtc().toIso8601String(),
      'end': e.end.toUtc().toIso8601String(),
      'uploaded': 0,
      'failed': 0,
      'final_scan_done': 0,
    });
  }

  Future<void> updateEventDetails(BoothEvent e) async {
    await _db.update(
      'events',
      {
        'name': e.name,
        'start': e.start.toUtc().toIso8601String(),
        'end': e.end.toUtc().toIso8601String(),
        // An edited window must be scanned again in full.
        'final_scan_done': 0,
      },
      where: 'id = ?',
      whereArgs: [e.id],
    );
  }

  Future<void> deleteEvent(String id) async {
    await _db.delete('events', where: 'id = ?', whereArgs: [id]);
  }

  /// Used by the screen to retry a video while the capture service is not
  /// running. The service reads the queue when it starts.
  Future<void> setQueueStatus(String mediaId, String status) async {
    await _db.update(
      'queue',
      {'status': status, 'reason': null},
      where: 'media_id = ?',
      whereArgs: [mediaId],
    );
  }

  Future<String?> setting(String key) async {
    final rows = await _db.query(
      'settings',
      where: 'key = ?',
      whereArgs: [key],
    );
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  Future<void> putSetting(String key, String? value) async {
    await _db.insert('settings', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> savePairing({
    required String address,
    required String token,
    required String? serverId,
  }) async {
    final batch = _db.batch();
    final settings = {
      'server': address,
      'deviceToken': token,
      'serverId': serverId,
    };
    for (final entry in settings.entries) {
      batch.insert('settings', {
        'key': entry.key,
        'value': entry.value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<bool> updateServerAddress(String serverId, String address) async {
    final changed = await _db.rawUpdate(
      "UPDATE settings SET value = ? WHERE key = 'server' "
      "AND (SELECT value FROM settings WHERE key = 'serverId') = ?",
      [address, serverId],
    );
    return changed != 0;
  }
}
