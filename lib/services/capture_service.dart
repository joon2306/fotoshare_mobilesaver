import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import '../models/event.dart';
import '../models/event_rules.dart';
import 'saver_db.dart';
import 'saver_store.dart';

const captureServiceId = 3601;
const captureChannelId = 'fotoshare_capture';

/// Runs the gallery scan and uploads inside a foreground service with its own
/// Dart engine, so they continue when the app is closed. The service checks
/// every 30 s (see the repeat interval below) and stops itself once no window
/// is open and nothing is left to upload.

/// Call once in each isolate that uses [FlutterForegroundTask]: the app
/// screen and the service.
void configureCaptureService() {
  FlutterForegroundTask.init(
    androidNotificationOptions: AndroidNotificationOptions(
      channelId: captureChannelId,
      channelName: 'Event capture',
      channelDescription: 'Shows while the Saver is collecting event videos.',
      channelImportance: NotificationChannelImportance.LOW,
      priority: NotificationPriority.LOW,
    ),
    iosNotificationOptions: const IOSNotificationOptions(),
    foregroundTaskOptions: ForegroundTaskOptions(
      eventAction: ForegroundTaskEventAction.repeat(30000),
      // Boot is handled by the native BootReceiver, which restarts the service
      // only when a window is open or uploads are waiting.
      autoRunOnBoot: false,
      autoRunOnMyPackageReplaced: false,
      allowWakeLock: true,
      allowWifiLock: true,
    ),
  );
}

/// Entry point the service runs in its own isolate. Must be top-level.
@pragma('vm:entry-point')
void startCaptureTask() {
  FlutterForegroundTask.setTaskHandler(CaptureTaskHandler());
}

class CaptureTaskHandler extends TaskHandler {
  SaverDb? _db;
  SaverStore? _store;
  bool _busy = false;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    configureCaptureService();
    final db = await SaverDb.open();
    _db = db;
    final store = SaverStore(db: db);
    _store = store;
    await store.load();
    store.onChanged = _report;
    store.watchConnectivity();
    await _run(fullScan: true);
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    final store = _store;
    if (store != null && store.workRemaining(DateTime.now().toUtc())) {
      unawaited(store.sendHeartbeat());
    }
    unawaited(_run());
  }

  @override
  void onReceiveData(Object data) {
    final store = _store;
    if (store == null || data is! Map) return;
    unawaited(() async {
      await store.handleCommand(data);
      await _run();
    }());
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    await _store?.dispose();
    await _db?.close();
    _store = null;
    _db = null;
  }

  /// Runs one cycle. Stops the service when no work is left.
  Future<void> _run({bool fullScan = false}) async {
    final store = _store;
    if (store == null || _busy) return;
    _busy = true;
    try {
      final wasWorking = store.workRemaining(DateTime.now().toUtc());
      if (wasWorking) unawaited(store.sendHeartbeat());
      final keepRunning = await store.runCycle(fullScan: fullScan);
      await _updateNotification(store);
      if (!keepRunning) {
        if (wasWorking) await store.sendHeartbeat(scheduleChanged: true);
        if (!store.workRemaining(DateTime.now().toUtc())) {
          await FlutterForegroundTask.stopService();
        }
      }
    } catch (e) {
      debugPrint('capture cycle failed: $e');
    } finally {
      _busy = false;
    }
  }

  Future<void> _report() async {
    FlutterForegroundTask.sendDataToMain({'type': 'state'});
    final store = _store;
    if (store != null) await _updateNotification(store);
  }

  Future<void> _updateNotification(SaverStore store) async {
    await FlutterForegroundTask.updateService(
      notificationTitle: 'Fotoshare Saver',
      notificationText: captureNotificationText(
        events: store.events,
        queue: store.queue,
        permissionGranted: store.permissionGranted,
        now: DateTime.now().toUtc(),
      ),
    );
  }
}

/// Notification line for the service. Pure, so it can be tested.
String captureNotificationText({
  required List<BoothEvent> events,
  required List<QueuedVideo> queue,
  required bool permissionGranted,
  required DateTime now,
}) {
  if (!permissionGranted) {
    return 'Fotoshare cannot see new videos – tap to grant access';
  }
  final active = events.where((e) => isInsideCaptureWindow(now, e)).lastOrNull;
  final uploaded = queue.where((q) => q.status == 'Uploaded').length;
  final pending = queue
      .where(
        (q) =>
            q.status != 'Uploaded' &&
            q.status != 'Rejected by server' &&
            q.status != 'Deleted before upload' &&
            q.status != 'Failed',
      )
      .length;
  if (active != null) {
    final until = captureEndsAt(active).toLocal();
    final hh = until.hour.toString().padLeft(2, '0');
    final mm = until.minute.toString().padLeft(2, '0');
    return '${active.name} – collecting videos until $hh:$mm · '
        '$uploaded uploaded, $pending pending';
  }
  if (pending > 0) return 'Finishing uploads ($pending left)';
  return 'Idle';
}

/// The app screen's side of the service: start it, or tell it to act.
class ForegroundCaptureControl implements CaptureControl {
  @override
  Future<bool> isRunning() => FlutterForegroundTask.isRunningService;

  @override
  Future<void> send(Map<String, Object?> command) async {
    FlutterForegroundTask.sendDataToTask(command);
  }

  @override
  Future<void> wake() async {
    if (await isRunning()) {
      FlutterForegroundTask.sendDataToTask({'cmd': 'changed'});
      return;
    }
    await FlutterForegroundTask.startService(
      serviceId: captureServiceId,
      serviceTypes: [ForegroundServiceTypes.specialUse],
      notificationTitle: 'Fotoshare Saver',
      notificationText: 'Checking for event videos…',
      callback: startCaptureTask,
    );
  }
}
