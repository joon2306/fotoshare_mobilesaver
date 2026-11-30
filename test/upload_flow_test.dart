import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fotoshare_saver/models/event.dart';
import 'package:fotoshare_saver/services/native_bridge.dart';
import 'package:fotoshare_saver/services/saver_db.dart';
import 'package:fotoshare_saver/services/saver_store.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  late DateTime now;
  late File video;
  late BoothEvent event;
  late QueuedVideo item;
  late List<String> requests;

  setUp(() async {
    now = DateTime.utc(2026, 12, 5, 20);
    final temp = Directory(
      Platform.environment['FOTOSHARE_TEST_TMP'] ??
          (Platform.isWindows ? 'D:/temp' : Directory.systemTemp.path),
    );
    final folder = await temp.createTemp('fotoshare_upload_');
    addTearDown(() => folder.delete(recursive: true));
    video = await File('${folder.path}/video.mp4')
        .writeAsBytes(List.generate(8, (i) => i));
    event = BoothEvent(
      id: 'event',
      name: 'Wedding',
      start: now.subtract(const Duration(hours: 2)),
      end: now.subtract(const Duration(hours: 1)),
      finalScanDone: true,
    );
    item = QueuedVideo(
      mediaId: 'asset',
      eventId: event.id,
      name: 'video.mp4',
      recordedAt: event.start,
    );
    requests = [];
  });

  SaverStore storeWith(
    FutureOr<http.Response> Function(http.Request) handle, {
    _UploadDb? db,
  }) {
    final store =
        SaverStore(
            db: db ?? _UploadDb(),
            bridge: _TestBridge(),
            gallery: _VideoFile(video),
            clock: () => now,
            client: MockClient((request) async {
              expect(request.headers['Authorization'], 'Bearer device-token');
              requests.add('${request.method} ${request.url.path}');
              return await handle(request);
            }),
          )
          ..server = 'http://booth.local'
          ..deviceToken = 'device-token'
          ..wifiOnly = false;
    store.events.add(event);
    store.queue.add(item);
    addTearDown(store.dispose);
    return store;
  }

  const start = 'POST /api/uploads';
  const chunk = 'PUT /api/uploads/session/chunks';
  const status = 'GET /api/uploads/session';
  const complete = 'POST /api/uploads/session/complete';
  const rejected = {'error': 'unsupported_media_type', 'rejected': true};
  http.Response reply(int code, [Map<String, Object?> body = const {}]) =>
      http.Response(code == 204 ? '' : jsonEncode(body), code);

  http.Response success(http.Request request, {int completeCode = 201}) {
    switch (requests.last) {
      case start:
        final payload = jsonDecode(request.body) as Map;
        expect(payload['eventName'], 'Wedding');
        expect(payload['mediaId'], 'asset');
        expect(payload['size'], 8);
        expect(payload['sha256'], hasLength(64));
        return reply(201, {'uploadId': 'session'});
      case chunk:
        final offset = int.parse(request.headers['Upload-Offset']!);
        expect(request.bodyBytes, List.generate(8 - offset, (i) => offset + i));
        return reply(204);
      case complete:
        return reply(completeCode);
      default:
        fail('Unexpected request ${requests.last}');
    }
  }

  for (final completion in [200, 201]) {
    test('uploads all bytes and accepts completion $completion', () async {
      final store = storeWith(
        (request) => success(request, completeCode: completion),
      );
      expect(await store.runCycle(), isFalse);
      expect(requests, [start, chunk, complete]);
      expect(item.status, 'Uploaded');
      expect(event.uploaded, 1);
      expect(event.failed, 0);
    });
  }

  test('already uploaded skips chunk and completion requests', () async {
    final store = storeWith((_) => reply(200, {'alreadyUploaded': true}));
    await store.runCycle();
    expect(requests, [start]);
    expect(item.status, 'Uploaded');
  });

  test('resumes from receivedBytes in the start response', () async {
    final store = storeWith((request) {
      if (requests.last == start) {
        return reply(200, {'uploadId': 'session', 'receivedBytes': 3});
      }
      if (requests.last == chunk) expect(request.headers['Upload-Offset'], '3');
      return success(request);
    });
    await store.runCycle();
    expect(requests, [start, chunk, complete]);
    expect(item.status, 'Uploaded');
  });

  for (final conflict in [false, true]) {
    test(
      'reconciles after a ${conflict ? '409' : 'connection reset'}',
      () async {
        final store = storeWith((request) {
          if (requests.last == status) return reply(200, {'received': 3});
          if (requests.last == chunk) {
            if (requests.length == 2) {
              expect(request.headers['Upload-Offset'], '0');
              if (conflict) return reply(409);
              throw const SocketException('Connection reset');
            }
            expect(request.headers['Upload-Offset'], '3');
          }
          return success(request);
        });
        await store.runCycle();
        expect(requests, [start, chunk, status, chunk, complete]);
        expect(item.status, 'Uploaded');
      },
    );
  }

  for (final phase in [start, complete]) {
    test('415 at $phase is terminal and counted once', () async {
      final store = storeWith(
        (request) =>
            requests.last == phase ? reply(415, rejected) : success(request),
      );
      expect(await store.runCycle(), isFalse);
      expect(item.status, 'Rejected by server');
      expect(event.failed, 1);
      final count = requests.length;
      now = now.add(const Duration(minutes: 10));
      await store.runCycle();
      expect(requests, hasLength(count));
      expect(event.failed, 1);
    });
  }

  test('422 restarts from byte zero twice, then backs off', () async {
    final store = storeWith((request) {
      if (requests.last == chunk) expect(request.headers['Upload-Offset'], '0');
      if (requests.last == complete) return reply(422);
      return success(request);
    });
    expect(await store.runCycle(), isTrue);
    expect(requests, [
      for (var i = 0; i < 3; i++) ...[start, chunk, complete],
    ]);
    expect(item.status, 'Waiting for network');
    expect(event.failed, 0);
    await store.runCycle();
    expect(requests, hasLength(9));
  });

  test('404 during reconciliation fails permanently', () async {
    final store = storeWith(
      (request) => switch (requests.last) {
        chunk => reply(409),
        status => reply(404),
        _ => success(request),
      },
    );
    expect(await store.runCycle(), isFalse);
    expect(item.status, 'Failed');
    expect(event.failed, 1);
    now = now.add(const Duration(minutes: 10));
    await store.runCycle();
    expect(requests, [start, chunk, status]);
  });

  test('507 schedules a retry in five minutes', () async {
    final store = storeWith(
      (request) => requests.length == 1 ? reply(507) : success(request),
    );
    await store.runCycle();
    expect(item.status, 'Server storage full');
    expect(event.failed, 0);
    now = now.add(const Duration(minutes: 4, seconds: 59));
    await store.runCycle();
    expect(requests, [start]);
    now = now.add(const Duration(seconds: 1));
    await store.runCycle();
    expect(item.status, 'Uploaded');
    expect(requests, [start, start, chunk, complete]);
  });

  for (final phase in [start, chunk, status, complete]) {
    test(
      'timeout at $phase keeps the video pending and retries with backoff',
      () async {
        var recover = false;
        final store = storeWith((request) {
          if (!recover) {
            if (requests.last == phase) throw TimeoutException('test timeout');
            if (requests.last == chunk && phase == status) return reply(409);
            if (requests.last == status) return reply(200, {'received': 0});
          }
          return success(request);
        });
        await store.runCycle();
        expect(item.status, 'Waiting for network');
        expect(event.failed, 0);
        final count = requests.length;
        recover = true;
        now = now.add(const Duration(seconds: 9));
        await store.runCycle();
        expect(requests, hasLength(count));
        now = now.add(const Duration(seconds: 1));
        await store.runCycle();
        expect(item.status, 'Uploaded');
      },
    );
  }

  test(
    'a queued video with a missing event fails without sending requests',
    () async {
      final store = storeWith((_) => fail('Upload must have an event'));
      store.events.clear();
      expect(await store.runCycle(), isFalse);
      expect(item.status, 'Failed');
      expect(item.reason, 'Event no longer exists');
      expect(requests, isEmpty);
    },
  );
  test(
    'heartbeats run during upload and a schedule edit sends a fresh snapshot',
    () async {
      final nextEvent = BoothEvent(
        id: 'next',
        name: 'Tomorrow',
        start: now.add(const Duration(days: 1)),
        end: now.add(const Duration(days: 1, hours: 2)),
      );
      final db = _UploadDb([nextEvent]);
      final uploadStarted = Completer<void>();
      final finishUpload = Completer<void>();
      final heartbeatStarted = Completer<void>();
      final finishHeartbeat = Completer<void>();
      final heartbeats = <Map<String, dynamic>>[];
      const heartbeat = 'POST /api/devices/heartbeat';
      final store = storeWith((request) async {
        if (request.url.path == '/api/uploads') {
          uploadStarted.complete();
          await finishUpload.future;
          return reply(200, {'alreadyUploaded': true});
        }
        expect(requests.last, heartbeat);
        heartbeats.add(jsonDecode(request.body) as Map<String, dynamic>);
        if (heartbeats.length == 1) {
          heartbeatStarted.complete();
          await finishHeartbeat.future;
        }
        return reply(204);
      }, db: db);

      final cycle = store.runCycle();
      await uploadStarted.future;
      final first = store.sendHeartbeat();
      await heartbeatStarted.future;
      expect(heartbeats.single['state'], 'finishing_uploads');
      expect(heartbeats.single['pendingUploads'], 1);
      expect(heartbeats.single['appVersion'], '1.1.0+5');
      final window = (heartbeats.single['windows'] as List).single as Map;
      expect(window['eventId'], 'next');
      expect(
        window['graceEnd'],
        nextEvent.end.add(const Duration(minutes: 15)).toIso8601String(),
      );
      db.scheduled.clear();
      final scheduleUpdate = store.sendHeartbeat(scheduleChanged: true);
      finishHeartbeat.complete();
      await Future.wait([first, scheduleUpdate]);
      expect(heartbeats.last['windows'], isEmpty);

      finishUpload.complete();
      await cycle;
      now = now.add(const Duration(seconds: 59));
      await store.sendHeartbeat();
      expect(heartbeats, hasLength(2));
      now = now.add(const Duration(seconds: 1));
      await store.sendHeartbeat();
      expect(heartbeats, hasLength(3));
      expect(heartbeats.last['state'], 'idle');
    },
  );
}

class _TestBridge extends NativeBridge {
  @override
  Future<String> appVersion() async => '1.1.0+5';
}

class _VideoFile extends GalleryFiles {
  const _VideoFile(this.file);
  final File file;

  @override
  Future<({bool exists, File? file})> open(String mediaId) async =>
      (exists: true, file: file);
}

class _UploadDb implements SaverDb {
  _UploadDb([Iterable<BoothEvent> scheduled = const []])
    : scheduled = scheduled.toList();
  final List<BoothEvent> scheduled;

  @override
  Future<List<BoothEvent>> events() async => scheduled.toList();

  @override
  Future<void> saveProgress({
    Iterable<BoothEvent> events = const [],
    Iterable<QueuedVideo> queued = const [],
  }) async {}

  @override
  Future<void> putSetting(String key, String? value) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
