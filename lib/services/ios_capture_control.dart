import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:photo_manager/photo_manager.dart';

import '../models/event_rules.dart';
import 'saver_store.dart';

/// Runs the existing Saver engine on the iOS app's Flutter engine. A native
/// location session lets this engine keep ticking while LumaBooth is in front.
class IosCaptureControl extends ChangeNotifier implements CaptureControl {
  IosCaptureControl(this._store);

  final SaverStore _store;
  final _commands = <Map<String, Object?>>[];
  Timer? _poll;
  StreamSubscription<List<ConnectivityResult>>? _connectivity;
  bool _running = false;
  bool _cycleRequested = false;
  bool _syncReminders = false;
  Set<String> _armedReminders = {};

  PermissionState? photos;
  String? location;
  String? notifications;
  bool lowPower = false;
  bool keepAliveRunning = false;

  static const _photoOptions = PermissionRequestOption();

  void start() {
    if (_poll != null) return;
    _store.bridge.onIosCaptureStateChanged(refresh);
    PhotoManager.addChangeCallback(_onPhotosChanged);
    _connectivity = Connectivity().onConnectivityChanged.listen(
      (_) => _requestCycle(),
    );
    _poll = Timer.periodic(const Duration(seconds: 30), (_) {
      _heartbeatIfActive();
      _requestCycle();
    });
    // On a background relaunch there may be no visible HomeScreen.
    unawaited(refresh());
  }

  Future<void> refresh() async {
    _syncReminders = true;
    _requestCycle();
  }

  @override
  Future<bool> isRunning() async => true;

  @override
  Future<void> wake() => send({'cmd': 'changed'});

  @override
  Future<void> send(Map<String, Object?> command) async {
    _commands.add(command);
    if (command['cmd'] == 'changed') _syncReminders = true;
    _requestCycle();
  }

  Future<void> requestPhotos() async {
    if (photos == PermissionState.notDetermined) {
      await PhotoManager.requestPermissionExtend(requestOption: _photoOptions);
    } else {
      await _store.bridge.openIosSettings();
    }
    await refresh();
  }

  Future<void> requestLocation() async {
    await _store.bridge.requestIosLocation();
    await refresh();
  }

  Future<void> requestNotifications() async {
    if (notifications == 'notDetermined') {
      await _store.bridge.requestIosNotifications();
    } else {
      await _store.bridge.openIosSettings();
    }
    await refresh();
  }

  Future<void> openSettings() => _store.bridge.openIosSettings();

  void _onPhotosChanged(MethodCall _) => _requestCycle();

  bool get _foreground => switch (WidgetsBinding.instance.lifecycleState) {
    AppLifecycleState.resumed || AppLifecycleState.inactive => true,
    _ => false,
  };

  void _heartbeatIfActive() {
    if (keepAliveRunning ||
        (_foreground && _store.workRemaining(DateTime.now().toUtc()))) {
      unawaited(_store.sendHeartbeat());
    }
  }

  void _requestCycle() {
    _cycleRequested = true;
    if (!_running) unawaited(_drain());
  }

  Future<void> _drain() async {
    _running = true;
    try {
      while (_cycleRequested) {
        _cycleRequested = false;
        final commands = _commands.toList();
        _commands.clear();
        try {
          for (final command in commands) {
            await _store.handleCommand(command);
          }
          await _tick();
        } catch (error) {
          debugPrint('iOS capture cycle failed: $error');
        }
        notifyListeners();
      }
    } finally {
      _running = false;
    }
  }

  Future<void> _tick() async {
    final previousPhotos = photos;
    photos = await PhotoManager.getPermissionState(
      requestOption: _photoOptions,
    );
    final galleryAccess = photos?.isAuth == true;
    _store.permissionGranted = galleryAccess;

    final bridge = _store.bridge;
    final state = await bridge.iosCaptureState();
    location = state['location'] as String;
    notifications = state['notifications'] as String;
    lowPower = state['lowPower'] as bool;
    keepAliveRunning = state['running'] as bool;

    final now = DateTime.now().toUtc();
    final prepare = shouldPrepareIosCapture(_store.events, now);
    final work = _store.workRemaining(now);
    if (previousPhotos?.isAuth == true && !galleryAccess && (prepare || work)) {
      await bridge.warnIosPhotosLost();
    }
    var fullScan = previousPhotos?.isAuth != true && galleryAccess;
    final foreground = _foreground;
    if (!keepAliveRunning &&
        foreground &&
        location == 'always' &&
        (prepare || (galleryAccess && work))) {
      keepAliveRunning = await bridge.startKeepAlive();
      fullScan = fullScan || keepAliveRunning;
    }
    _heartbeatIfActive();

    final armed = {
      for (final event in _store.events)
        if (keepAliveRunning &&
            event.start.isAfter(now) &&
            shouldPrepareIosCapture([event], now))
          event.id,
    };
    if (armed.length != _armedReminders.length ||
        !armed.containsAll(_armedReminders)) {
      _syncReminders = true;
    }
    if (_syncReminders && notifications == 'granted') {
      _syncReminders = false;
      try {
        await bridge.syncIosReminders(
          _store.events.where((event) => !armed.contains(event.id)),
        );
        _armedReminders = armed;
      } catch (error) {
        _syncReminders = true;
        debugPrint('iOS event reminders failed: $error');
      }
    }

    final canRun = foreground || keepAliveRunning;
    final watching =
        galleryAccess &&
        canRun &&
        _store.events.any((event) => isInsideCaptureWindow(now, event));
    if (watching != PhotoManager.notifyingOfChange) {
      try {
        if (watching) {
          await PhotoManager.startChangeNotify();
        } else {
          await PhotoManager.stopChangeNotify();
        }
      } catch (error) {
        debugPrint('iOS photo observer failed: $error');
      }
    }

    if (canRun && galleryAccess && work) {
      notifyListeners();
      await _store.runCycle(fullScan: fullScan);
    }
    final afterCycle = DateTime.now().toUtc();
    if (keepAliveRunning &&
        _commands.isEmpty &&
        !shouldPrepareIosCapture(_store.events, afterCycle) &&
        (!galleryAccess || !_store.workRemaining(afterCycle))) {
      await bridge.stopKeepAlive();
      keepAliveRunning = false;
      unawaited(_store.sendHeartbeat(scheduleChanged: true));
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _connectivity?.cancel();
    PhotoManager.removeChangeCallback(_onPhotosChanged);
    super.dispose();
  }
}
