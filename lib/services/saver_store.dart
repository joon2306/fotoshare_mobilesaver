import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:photo_manager/photo_manager.dart';

import '../models/event.dart';
import '../models/event_rules.dart';
import 'native_bridge.dart';
import 'saver_db.dart';

/// How the app screen reaches the capture service. The service itself passes
/// null for this, because it is the thing being controlled.
abstract class CaptureControl {
  Future<bool> isRunning();

  /// Sends a command to a running service.
  Future<void> send(Map<String, Object?> command);

  /// Tells a running service that data changed, or starts it if it is not
  /// running. Starting it runs one cycle, which stops it again when there is
  /// no work left.
  Future<void> wake();
}

/// A failure that retrying will not fix. [rejected] marks a server rejection
/// (status "Rejected by server"); otherwise the item becomes "Failed" and waits
/// for the user to tap Retry.
class _NonRetryable implements Exception {
  const _NonRetryable(this.message, {this.rejected = false});
  final String message;
  final bool rejected;
  @override
  String toString() => message;
}

/// The server discarded the upload session. The upload starts again from zero.
class _RestartUpload implements Exception {
  const _RestartUpload();
}

class _StorageFull implements Exception {
  const _StorageFull();
  @override
  String toString() => 'Server storage full';
}

/// Statuses the engine still has to deliver.
const _pendingStatuses = {
  'Queued',
  'Waiting for Wi-Fi',
  'Waiting for network',
  'Server storage full',
  'Uploading',
};

class GalleryFiles {
  const GalleryFiles();

  Future<({bool exists, File? file})> open(String mediaId) async {
    final asset = await AssetEntity.fromId(mediaId);
    return (exists: asset != null, file: await asset?.originFile);
  }

  Future<void> clearCache() => PhotoManager.clearFileCache();
}

/// The capture engine owns scan and upload progress. The screen uses a separate
/// store for reads and for writes to event details and settings.
class SaverStore {
  SaverStore({
    required this.db,
    NativeBridge? bridge,
    this.control,
    http.Client? client,
    this._gallery = const GalleryFiles(),
    DateTime Function()? clock,
  }) : bridge = bridge ?? NativeBridge(),
       _client = client ?? http.Client(),
       _clock = clock ?? DateTime.now;

  final SaverDb db;
  final NativeBridge bridge;
  final http.Client _client;
  final GalleryFiles _gallery;
  final DateTime Function() _clock;

  /// Set in the app screen. Null inside the capture service.
  final CaptureControl? control;

  final events = <BoothEvent>[];
  final queue = <QueuedVideo>[];
  String? server, deviceToken, serverId;
  bool wifiOnly = true;
  bool permissionGranted = true;
  DateTime? lastScanAt;

  /// Called after the engine changes state, so the screen can refresh.
  Future<void> Function()? onChanged;

  bool _fullScanNeeded = true;
  bool _cycleRunning = false;
  bool _cycleAgain = false;
  int _attempt = 0;
  final _retryAfter = <String, DateTime>{};
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Future<void>? _heartbeat;
  Timer? _heartbeatDue;
  DateTime? _lastHeartbeat;
  static const _appId = 'fotoshare_saver';
  Future<String>? _appVersion;
  Future<String> _version() => _appVersion ??= bridge.appVersion();
  bool _scheduleHeartbeatPending = false;
  bool _disposed = false;

  DateTime get _now => _clock().toUtc();

  Future<void> load() async {
    if (Platform.isIOS && control == null) await _clearGalleryCache();
    final loadedEvents = await db.events();
    final loadedQueue = await db.queue();
    events
      ..clear()
      ..addAll(loadedEvents);
    queue
      ..clear()
      ..addAll(loadedQueue);
    await _loadSettings();
    lastScanAt = DateTime.tryParse(await db.setting('lastScanAt') ?? '')
        ?.toUtc();
  }

  Future<void> _loadSettings() async {
    server = await db.setting('server');
    deviceToken = await db.setting('deviceToken');
    serverId = await db.setting('serverId');
    wifiOnly = (await db.setting('wifiOnly')) != 'false';
  }

  /// Re-reads events and settings the screen may have changed. The queue is
  /// not re-read: the engine is its only writer while it runs.
  Future<void> reloadFromDb() async {
    final loadedEvents = await db.events();
    events
      ..clear()
      ..addAll(loadedEvents);
    await _loadSettings();
    _fullScanNeeded = true;
  }

  void watchConnectivity() {
    _connectivitySub ??= Connectivity().onConnectivityChanged.listen(
      (_) => runCycle(),
    );
  }

  Future<void> dispose() async {
    _disposed = true;
    _heartbeatDue?.cancel();
    await _connectivitySub?.cancel();
    _connectivitySub = null;
    _client.close();
    await _heartbeat;
  }

  // ---------------------------------------------------------------------
  // Engine: one pass, run by the capture service.
  // ---------------------------------------------------------------------

  /// One pass: find the server, scan, check file sizes, and upload. Returns
  /// true if work remains, so the service should keep running.
  Future<bool> runCycle({bool fullScan = false}) async {
    if (_cycleRunning) {
      _cycleAgain = true;
      return true;
    }
    _cycleRunning = true;
    try {
      var full = fullScan;
      do {
        _cycleAgain = false;
        final scanWholeWindow = full || _fullScanNeeded;
        _fullScanNeeded = false;
        await _cycleOnce(fullScan: scanWholeWindow);
        full = false;
      } while (_cycleAgain);
    } finally {
      _cycleRunning = false;
    }
    return workRemaining(_now);
  }

  Future<void> _cycleOnce({required bool fullScan}) async {
    final now = _now;
    var scanWholeWindow = fullScan;
    // iOS checks access without prompting in IosCaptureControl. On Android
    // refresh permission even if only the upload queue still has work.
    if (Platform.isAndroid && workRemaining(now)) {
      final hadAccess = permissionGranted;
      try {
        permissionGranted =
            (await PhotoManager.requestPermissionExtend()).isAuth;
      } catch (_) {
        permissionGranted = false;
      }
      scanWholeWindow = scanWholeWindow || (!hadAccess && permissionGranted);
    }
    if ((server == null || _attempt > 0) && serverId != null) {
      await discoverServer();
    }

    for (final item in queue) {
      if ((_pendingStatuses.contains(item.status) ||
              item.status == 'Recording') &&
          _eventFor(item.eventId) == null) {
        item.status = 'Failed';
        item.reason = 'Event no longer exists';
        _retryAfter.remove(item.mediaId);
      }
    }

    final started = events
        .where((e) => !e.finalScanDone && !now.isBefore(e.start.toUtc()))
        .toList();
    final due = started.where((e) => isFinalScanDue(e, now)).toList();
    if (permissionGranted && started.isNotEmpty) {
      // A scan after a window ends must look at the whole window.
      try {
        await _scanGallery(
          started,
          fullWindow: scanWholeWindow || due.isNotEmpty,
        );
        for (final e in due) {
          e.finalScanDone = true;
        }
      } catch (error) {
        _fullScanNeeded = true;
        rethrow;
      }
    }

    if (permissionGranted) {
      await _checkRecording();
      await _uploadPending(now);
    }
    await _persist();
    await _syncNative(now);
    await onChanged?.call();
  }

  /// True while the service has something to do: a window still open, a video
  /// still being written, an upload waiting, or a retry scheduled.
  bool workRemaining(DateTime now) {
    if (events.any((e) => !e.finalScanDone && !now.isBefore(e.start.toUtc()))) {
      return true;
    }
    for (final q in queue) {
      if (q.status == 'Recording' || _pendingStatuses.contains(q.status)) {
        return true;
      }
      if (_retryAfter.containsKey(q.mediaId)) return true;
    }
    return false;
  }

  /// Gallery scan for the given windows. New videos enter as "Recording" and
  /// become "Queued" only after [_checkRecording] sees their size unchanged.
  Future<void> _scanGallery(
    List<BoothEvent> targets, {
    required bool fullWindow,
  }) async {
    final earliest = targets
        .map((e) => e.start.toUtc())
        .reduce((a, b) => a.isBefore(b) ? a : b);
    final latest = targets
        .map(captureEndsAt)
        .reduce((a, b) => a.isAfter(b) ? a : b);
    final scanStart = DateTime.now().toUtc();
    final minDate = scanLowerBound(
      lastScanAt: lastScanAt,
      earliestStart: earliest,
      fullWindow: fullWindow || (lastScanAt?.isAfter(scanStart) ?? false),
    );

    final paths = await PhotoManager.getAssetPathList(
      onlyAll: true,
      type: RequestType.video,
      filterOption: FilterOptionGroup(
        videoOption: const FilterOption(needTitle: true),
        createTimeCond: DateTimeCond(min: minDate, max: latest),
        orders: [
          const OrderOption(type: OrderOptionType.createDate, asc: true),
        ],
      ),
    );
    final seen = queue.map((q) => q.mediaId).toSet();
    final targetIds = targets.map((e) => e.id).toSet();
    for (final album in paths) {
      final count = await album.assetCountAsync;
      const pageSize = 100;
      for (var start = 0; start < count; start += pageSize) {
        final assets = await album.getAssetListRange(
          start: start,
          end: min(start + pageSize, count),
        );
        for (final a in assets) {
          if (a.type != AssetType.video || seen.contains(a.id)) continue;
          final recorded = a.createDateTime.toUtc();
          final event = eventForRecording(recorded, events);
          if (event == null || !targetIds.contains(event.id)) continue;
          queue.add(
            QueuedVideo(
              mediaId: a.id,
              eventId: event.id,
              name: a.title ?? 'video.mp4',
              recordedAt: recorded,
              status: Platform.isIOS ? 'Queued' : 'Recording',
            ),
          );
          seen.add(a.id);
        }
      }
    }
    lastScanAt = scanStart;
  }

  /// Promotes "Recording" videos to "Queued" once their size is unchanged
  /// between two checks, so a file still being written is not uploaded early.
  Future<void> _checkRecording() async {
    for (final q in queue.where((q) => q.status == 'Recording').toList()) {
      if (Platform.isIOS) {
        // These rows were created by an older version of Saver.
        q.status = 'Queued';
        continue;
      }
      final asset = await _gallery.open(q.mediaId);
      if (!asset.exists) {
        q.status = 'Deleted before upload';
        continue;
      }
      final file = asset.file;
      if (file == null) {
        q.status = 'Failed';
        q.reason = 'Gallery video is unavailable';
        continue;
      }
      final size = await file.length();
      if (isStableSize(q.size, size)) {
        q.status = 'Queued';
      } else {
        q.size = size;
      }
    }
  }

  bool _isCandidate(QueuedVideo q, DateTime now) {
    final retryAt = _retryAfter[q.mediaId];
    return _pendingStatuses.contains(q.status) &&
        (retryAt == null || !now.isBefore(retryAt));
  }

  Future<void> _uploadPending(DateTime now) async {
    if (server == null || deviceToken == null) return;
    final candidates = queue.where((q) => _isCandidate(q, now)).toList();
    if (candidates.isEmpty) return;

    final bindWifi = Platform.isAndroid && wifiOnly;
    final lease = bindWifi ? await bridge.bindBoothWifi() : null;
    if ((bindWifi && lease == null) ||
        (!Platform.isAndroid && wifiOnly && !await _hasWifi())) {
      for (final q in candidates) {
        q.status = 'Waiting for Wi-Fi';
      }
      return;
    }

    try {
      for (final item in candidates) {
        final event = _eventFor(item.eventId);
        var openedGallery = false;
        try {
          if (event == null) {
            throw const _NonRetryable('Event no longer exists');
          }
          openedGallery = true;
          final asset = await _gallery.open(item.mediaId);
          if (!asset.exists) {
            item.status = 'Deleted before upload';
            _retryAfter.remove(item.mediaId);
            continue;
          }
          final file = asset.file;
          if (file == null) {
            throw const _NonRetryable('Gallery video is unavailable');
          }
          item.status = 'Uploading';
          item.reason = null;
          await _persist();
          await _upload(item, file, event.name);
          item.status = 'Uploaded';
          item.reason = null;
          _retryAfter.remove(item.mediaId);
          _attempt = 0;
          event.uploaded++;
        } catch (e) {
          item.reason = e.toString().replaceFirst('Exception: ', '');
          if (e is _NonRetryable) {
            // Terminal: sending the same bytes again would fail the same way.
            // Move on; the user can inspect or retry this one.
            item.status = e.rejected ? 'Rejected by server' : 'Failed';
            _retryAfter.remove(item.mediaId);
            event?.failed++;
            continue;
          }
          // Transient: keep the video queued and retry after a backoff. The
          // rest of the queue waits, so order is kept.
          if (e is _StorageFull) {
            item.status = 'Server storage full';
            _retryAfter[item.mediaId] = _now.add(const Duration(minutes: 5));
          } else {
            _attempt++;
            item.status = 'Waiting for network';
            _retryAfter[item.mediaId] = _now.add(uploadRetryDelay(_attempt));
          }
          break;
        } finally {
          if (Platform.isIOS && openedGallery) await _clearGalleryCache();
        }
      }
    } finally {
      if (lease != null) await _releaseWifi(lease);
    }
  }

  Future<void> _clearGalleryCache() async {
    try {
      await _gallery.clearCache();
    } catch (error) {
      debugPrint('Saver could not clear the Photos file cache: $error');
    }
  }

  Future<void> _releaseWifi(int lease) async {
    try {
      await bridge.unbindBoothWifi(lease);
    } catch (error) {
      debugPrint('Saver could not release booth Wi-Fi: $error');
    }
  }

  BoothEvent? _eventFor(String id) =>
      events.where((e) => e.id == id).firstOrNull;

  Future<bool> _hasWifi() async {
    final status = await Connectivity().checkConnectivity();
    return status.contains(ConnectivityResult.wifi);
  }

  Future<void> _persist() async {
    await db.saveProgress(events: events, queued: queue);
    await db.putSetting('lastScanAt', lastScanAt?.toIso8601String());
  }

  Future<void> _syncNative(DateTime now) async {
    try {
      await bridge.syncSchedule(
        windowPlans(events, now),
        pendingWork: workRemaining(now),
      );
    } catch (_) {
      // Alarms are re-synced on the next change. Not fatal here.
    }
  }

  Future<bool> discoverServer() async {
    final expected = serverId;
    if (expected == null) return false;
    try {
      final address = await bridge.discoverServer(expected);
      if (address == null || serverId != expected) return false;
      final updated = address.replaceAll(RegExp(r'/$'), '');
      if (!await db.updateServerAddress(expected, updated)) return false;
      server = updated;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Capture timers can call this even during a long upload. A schedule
  /// change queues one fresh snapshot behind a heartbeat already in flight.
  Future<void> sendHeartbeat({bool scheduleChanged = false}) {
    if (_disposed || server == null || deviceToken == null) {
      return Future.value();
    }
    if (scheduleChanged) {
      _heartbeatDue?.cancel();
      _heartbeatDue = null;
      _scheduleHeartbeatPending = true;
    }
    final sending = _heartbeat;
    if (sending != null) return sending;
    final last = _lastHeartbeat;
    final elapsed = last == null ? null : _now.difference(last);
    const interval = Duration(seconds: 60);
    if (!_scheduleHeartbeatPending &&
        elapsed != null &&
        elapsed >= Duration.zero &&
        elapsed < interval) {
      _heartbeatDue ??= Timer(interval - elapsed, () {
        _heartbeatDue = null;
        unawaited(sendHeartbeat());
      });
      return Future.value();
    }
    _heartbeatDue?.cancel();
    _heartbeatDue = null;
    return _heartbeat = _drainHeartbeats();
  }

  Future<void> _drainHeartbeats() async {
    try {
      do {
        _scheduleHeartbeatPending = false;
        _lastHeartbeat = _now;
        await _postHeartbeat();
      } while (_scheduleHeartbeatPending && !_disposed);
    } finally {
      _heartbeat = null;
    }
  }

  Future<void> _postHeartbeat() async {
    int? lease;
    Timer? timeout;
    try {
      final uri = Uri.parse('$server/api/devices/heartbeat');
      final token = deviceToken;
      if (Platform.isAndroid && wifiOnly) {
        lease = await bridge.bindBoothWifi(heartbeat: true);
        if (lease == null) return;
      }
      if (_disposed) return;
      final now = _now;
      final windows = (await db.events())
          .where((event) => captureEndsAt(event).isAfter(now))
          .take(maxReportedWindows)
          .toList();
      final uploads = control == null ? queue : await db.queue();
      final pending = uploads
          .where(
            (q) =>
                q.status == 'Recording' || _pendingStatuses.contains(q.status),
          )
          .length;
      final monitoring = windows.any(
        (event) => isInsideCaptureWindow(now, event),
      );
      final state = monitoring
          ? 'monitoring'
          : pending > 0
          ? 'finishing_uploads'
          : windows.isNotEmpty
          ? 'waiting'
          : 'idle';
      final version = await _version();
      final abort = Completer<void>();
      final request =
          http.AbortableRequest('POST', uri, abortTrigger: abort.future)
            ..headers['Authorization'] = 'Bearer $token'
            ..headers['X-Fotoshare-App'] = '$_appId/$version'
            ..headers['Content-Type'] = 'application/json'
            ..body = jsonEncode({
              'state': state,
              'pendingUploads': pending,
              'appVersion': version,
              'platform': Platform.operatingSystem,
              'windows': [
                for (final event in windows)
                  {
                    'eventId': event.id,
                    'eventName': event.name,
                    'start': event.start.toUtc().toIso8601String(),
                    'end': event.end.toUtc().toIso8601String(),
                    'graceEnd': captureEndsAt(event).toIso8601String(),
                  },
              ],
            });
      timeout = Timer(const Duration(seconds: 5), abort.complete);
      final response = await _client.send(request);
      await response.stream.drain<void>();
      if (response.statusCode != 204) {
        debugPrint('Saver heartbeat returned HTTP ${response.statusCode}');
        if (response.statusCode == 401 && !_disposed && serverId != null) {
          unawaited(discoverServer());
        }
      }
    } catch (error) {
      debugPrint('Saver heartbeat failed: $error');
      if (!_disposed && serverId != null) {
        // Refresh the address for the next heartbeat. The failed request
        // itself is never retried.
        unawaited(discoverServer());
      }
    } finally {
      timeout?.cancel();
      if (lease != null) await _releaseWifi(lease);
    }
  }

  // ---------------------------------------------------------------------
  // Upload of one video.
  // ---------------------------------------------------------------------

  /// Sends one video. Resumes from the server's byte count after transient
  /// failures, and starts over when the server discards the session.
  Future<void> _upload(QueuedVideo q, File f, String eventName) async {
    for (var restarts = 0; ; restarts++) {
      try {
        await _uploadSession(q, f, eventName);
        return;
      } on _RestartUpload {
        if (restarts >= 2) {
          throw Exception('Upload kept failing verification; will retry later');
        }
      }
    }
  }

  Future<void> _uploadSession(QueuedVideo q, File f, String eventName) async {
    final bytes = await f.length();
    final digest = await sha256.bind(f.openRead()).first;
    final headers = {
      'Authorization': 'Bearer $deviceToken',
      'X-Fotoshare-App': '$_appId/${await _version()}',
      'Content-Type': 'application/json',
    };

    // Sessions are keyed by mediaId on the server, per device. The device
    // token is never sent as part of a key.
    final init = await _client
        .post(
          Uri.parse('$server/api/uploads'),
          headers: headers,
          body: jsonEncode({
            'eventName': eventName,
            'fileName': q.name,
            'size': bytes,
            'sha256': digest.toString(),
            'recordedAt': q.recordedAt.toUtc().toIso8601String(),
            'mediaId': q.mediaId,
          }),
        )
        .timeout(const Duration(seconds: 30));
    final start = _decodeBody(init.body);
    switch (init.statusCode) {
      case 200:
        // 200 with alreadyUploaded: the video is on the server already. 200
        // with an uploadId: a session was resumed, so bytes still need sending.
        if (start['alreadyUploaded'] == true) return;
        break;
      case 201:
        break;
      case 507:
        throw const _StorageFull();
      case 415:
        throw _rejected(start);
      case 401 || 404 || 413:
        throw _NonRetryable('Upload start rejected (${init.statusCode})');
      default:
        throw Exception('Upload start failed (${init.statusCode})');
    }
    final id = start['uploadId'];
    if (id == null) throw Exception('Upload start returned no uploadId');
    int offset = (start['receivedBytes'] as num?)?.toInt() ?? 0;
    if (offset < 0 || offset > bytes) offset = 0;

    final raf = await f.open();
    var stalledChunks = 0;
    try {
      while (offset < bytes) {
        await raf.setPosition(offset);
        final chunk = await raf.read(min(4 * 1024 * 1024, bytes - offset));
        if (chunk.isEmpty) throw StateError('Gallery file ended during upload');
        TimeoutException? chunkTimeout;
        try {
          final res = await _client
              .put(
                Uri.parse('$server/api/uploads/$id/chunks'),
                headers: {
                  ...headers,
                  'Upload-Offset': '$offset',
                  'Content-Type': 'application/octet-stream',
                },
                body: chunk,
              )
              .timeout(const Duration(minutes: 2));
          if (res.statusCode == 204) {
            offset += chunk.length;
            stalledChunks = 0;
            continue;
          }
          if (res.statusCode == 415) throw _rejected(_decodeBody(res.body));
          if (res.statusCode == 507) throw const _StorageFull();
          if (const {401, 404, 413}.contains(res.statusCode)) {
            throw _NonRetryable('Upload rejected (${res.statusCode})');
          }
          // Anything else (e.g. 409 offset_mismatch): ask the server below how
          // much it has.
        } on _NonRetryable {
          rethrow;
        } on _StorageFull {
          rethrow;
        } on TimeoutException catch (error) {
          chunkTimeout = error;
        } on Exception {
          // Connection reset, timeout and similar. The server may or may not
          // have stored the chunk, so reconcile rather than guess.
        }
        final s = await _client
            .get(Uri.parse('$server/api/uploads/$id'), headers: headers)
            .timeout(const Duration(seconds: 30));
        if (s.statusCode == 404) {
          throw _NonRetryable('Upload session expired (404)');
        }
        if (s.statusCode == 507) throw const _StorageFull();
        if (s.statusCode != 200) {
          throw Exception(
            'Unable to reconcile upload progress (${s.statusCode})',
          );
        }
        final body = _decodeBody(s.body);
        final received = body['received'] ?? body['receivedBytes'];
        if (received is! int || received < 0 || received > bytes) {
          throw StateError('Server returned an invalid upload offset');
        }
        if (chunkTimeout != null && received <= offset) throw chunkTimeout;
        stalledChunks = received > offset ? 0 : stalledChunks + 1;
        if (stalledChunks >= 3) {
          throw StateError('Upload could not make progress');
        }
        offset = received;
      }
    } finally {
      await raf.close();
    }

    final done = await _client
        .post(Uri.parse('$server/api/uploads/$id/complete'), headers: headers)
        .timeout(const Duration(minutes: 2));
    switch (done.statusCode) {
      case 200:
      case 201:
        return;
      case 415:
        throw _rejected(_decodeBody(done.body));
      case 507:
        throw const _StorageFull();
      case 404:
        throw _NonRetryable('Upload session expired (404)');
      case 422:
        // Checksum mismatch: the server discarded the session. Start again.
        throw const _RestartUpload();
      default:
        throw Exception('Upload completion failed (${done.statusCode})');
    }
  }

  _NonRetryable _rejected(Map<String, dynamic> body) {
    final reason = body['error'] ?? body['reason'] ?? 'unsupported_media_type';
    return _NonRetryable('Rejected by server: $reason', rejected: true);
  }

  Map<String, dynamic> _decodeBody(String body) {
    try {
      final decoded = jsonDecode(body);
      return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  // ---------------------------------------------------------------------
  // Commands from the capture service's handler.
  // ---------------------------------------------------------------------

  /// Applies a command sent by the app screen. The caller runs a cycle after.
  Future<void> handleCommand(Map<Object?, Object?> command) async {
    switch (command['cmd']) {
      case 'changed':
        await reloadFromDb();
      case 'retry':
        final id = command['id'] as String?;
        final item = queue.where((q) => q.mediaId == id).firstOrNull;
        if (item != null) {
          item.status = 'Queued';
          item.reason = null;
          _retryAfter.remove(item.mediaId);
        }
      case 'scan':
        _fullScanNeeded = true;
    }
  }

  // ---------------------------------------------------------------------
  // App-screen writes. They touch only fields the screen owns, then wake the
  // capture service so it reschedules alarms and re-checks the window.
  // ---------------------------------------------------------------------

  Future<void> pairFromQr(String raw, String deviceName) async {
    final data = jsonDecode(raw) as Map<String, dynamic>;
    final uri = Uri.parse(data['address'] as String);
    final response = await _client
        .post(
          uri.resolve('/api/pair'),
          headers: {
            'Content-Type': 'application/json',
            'X-Fotoshare-App': '$_appId/${await _version()}',
          },
          body: jsonEncode({
            'app': _appId,
            'deviceName': deviceName,
            'pairingToken': data['pairingToken'],
          }),
        )
        .timeout(const Duration(seconds: 15));
    if (response.statusCode != 201) {
      throw StateError('Pairing failed: HTTP ${response.statusCode}');
    }
    final paired = _decodeBody(response.body);
    final id = paired['serverId'] as String?;
    if (data['serverId'] != null && data['serverId'] != id) {
      throw StateError('The server did not match its pairing code');
    }
    final address = uri.toString().replaceAll(RegExp(r'/$'), '');
    final token = paired['deviceToken'] as String;
    await db.savePairing(address: address, token: token, serverId: id);
    server = address;
    deviceToken = token;
    serverId = id;
    unawaited(sendHeartbeat(scheduleChanged: true));
  }

  Future<void> setWifiOnly(bool value) async {
    wifiOnly = value;
    await db.putSetting('wifiOnly', value.toString());
    await control?.wake();
  }

  Future<void> addEvent(BoothEvent e) async {
    await db.insertEvent(e);
    events.add(e);
    await _writeSchedule();
    await control?.wake();
  }

  Future<void> updateEvent(BoothEvent e) async {
    await db.updateEventDetails(e);
    final index = events.indexWhere((x) => x.id == e.id);
    if (index >= 0) events[index] = e;
    await _writeSchedule();
    await control?.wake();
  }

  Future<void> cancelEvent(String id) async {
    await db.deleteEvent(id);
    events.removeWhere((e) => e.id == id);
    await _writeSchedule();
    await control?.wake();
  }

  /// Retry from the screen. A running service owns the queue, so it gets the
  /// command. Otherwise the row is updated directly and the service started.
  Future<void> retry(String mediaId) async {
    final c = control;
    if (c == null) return;
    if (await c.isRunning()) {
      await c.send({'cmd': 'retry', 'id': mediaId});
    } else {
      await db.setQueueStatus(mediaId, 'Queued');
      await c.wake();
    }
  }

  Future<void> requestScan() async {
    final c = control;
    if (c == null) return;
    if (await c.isRunning()) {
      await c.send({'cmd': 'scan'});
    } else {
      await c.wake();
    }
  }

  /// Ends the scheduled portion now and starts the capture grace period.
  Future<void> endNow(String id, DateTime now) async {
    final index = events.indexWhere((e) => e.id == id);
    if (index < 0) return;
    final e = events[index];
    e.end = now.toUtc();
    e.finalScanDone = false;
    await db.updateEventDetails(e);
    await _writeSchedule();
    await control?.wake();
  }

  /// Native schedule written from the screen, so boot can restore it.
  Future<void> _writeSchedule() async {
    unawaited(sendHeartbeat(scheduleChanged: true));
    try {
      await bridge.syncSchedule(
        windowPlans(events, DateTime.now()),
        pendingWork: queue.any((q) => _pendingStatuses.contains(q.status)),
      );
    } catch (_) {
      // Re-synced by the service on its next cycle.
    }
  }

  BoothEvent? eventById(String id) => _eventFor(id);
}

extension FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
