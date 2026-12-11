import 'dart:io';

import 'package:flutter/services.dart';

import '../models/event.dart';
import '../models/event_rules.dart';

/// The platform channel on the app engine and, on Android, the service engine.
class NativeBridge {
  static const _channel = MethodChannel('com.fotoshare.saver/platform');

  bool get _android => Platform.isAndroid;

  void onIosCaptureStateChanged(Future<void> Function() onChanged) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'iosCaptureStateChanged') await onChanged();
    });
  }

  Future<Map<String, dynamic>> iosCaptureState() async =>
      (await _channel.invokeMapMethod<String, dynamic>('iosCaptureState'))!;

  Future<bool> startKeepAlive() async =>
      await _channel.invokeMethod<bool>('startKeepAlive') ?? false;

  Future<void> stopKeepAlive() => _channel.invokeMethod<void>('stopKeepAlive');

  Future<void> requestIosLocation() =>
      _channel.invokeMethod<void>('requestIosLocation');

  Future<void> requestIosNotifications() =>
      _channel.invokeMethod<void>('requestIosNotifications');

  Future<void> openIosSettings() =>
      _channel.invokeMethod<void>('openIosSettings');

  Future<void> warnIosPhotosLost() =>
      _channel.invokeMethod<void>('warnIosPhotosLost');

  Future<String> appVersion() async {
    try {
      return await _channel.invokeMethod<String>('appVersion') ?? 'unknown';
    } on MissingPluginException {
      return 'unknown';
    } on PlatformException {
      return 'unknown';
    }
  }

  Future<void> syncIosReminders(Iterable<BoothEvent> events) =>
      _channel.invokeMethod<void>('syncIosReminders', [
        for (final event in events)
          {
            'id': event.id,
            'name': event.name,
            'startMillis': event.start.millisecondsSinceEpoch,
          },
      ]);

  /// Acquires a lease on Android's process-wide Wi-Fi binding.
  Future<int?> bindBoothWifi({bool heartbeat = false}) async {
    if (!_android) return null;
    return _channel.invokeMethod<int>('bindBoothWifi', {
      'heartbeat': heartbeat,
    });
  }

  Future<void> unbindBoothWifi(int lease) async {
    if (!_android) return;
    await _channel.invokeMethod<void>('unbindBoothWifi', {'lease': lease});
  }

  /// Finds the booth server on the local network. Returns null if not found.
  Future<String?> discoverServer(String serverId) async {
    final address = await _channel
        .invokeMethod<String>('discoverServer', {'serverId': serverId})
        .timeout(const Duration(seconds: 7), onTimeout: () => null);
    return (address == null || address.isEmpty) ? null : address;
  }

  /// Stores every window that has not ended, and replaces the native start
  /// alarms with one per window that has not started yet. The stored list lets
  /// boot restore the schedule without Dart running. [pendingWork] tells boot
  /// whether uploads are still waiting.
  Future<void> syncSchedule(
    List<AlarmPlan> windows, {
    required bool pendingWork,
  }) async {
    if (!_android) return;
    await _channel.invokeMethod<void>('syncSchedule', {
      'events': [
        for (final plan in windows)
          {
            'id': plan.eventId,
            'startMillis': plan.startMillis,
            'endMillis': plan.endMillis,
          },
      ],
      'pendingWork': pendingWork,
    });
  }
}
