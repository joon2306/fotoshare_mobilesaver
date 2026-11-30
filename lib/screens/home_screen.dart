import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:photo_manager/photo_manager.dart';

import '../models/event.dart';
import '../models/event_rules.dart';
import '../services/ios_capture_control.dart';
import '../services/saver_store.dart';

/// The app screen. It reads state and writes events and settings. The capture
/// service does all scanning and uploading, so this screen never does.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.store, this.iosCapture});
  final SaverStore store;
  final IosCaptureControl? iosCapture;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  SaverStore get store => widget.store;
  NotificationPermission _notification = NotificationPermission.granted;
  bool _exactAlarms = true;
  bool _ignoringBattery = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final iosCapture = widget.iosCapture;
    if (iosCapture != null) {
      iosCapture.addListener(_refresh);
      iosCapture.refresh();
    } else {
      FlutterForegroundTask.addTaskDataCallback(_onServiceMessage);
      _checkSetup();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.iosCapture?.removeListener(_refresh);
    if (widget.iosCapture == null) {
      FlutterForegroundTask.removeTaskDataCallback(_onServiceMessage);
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refresh();
      final iosCapture = widget.iosCapture;
      if (iosCapture != null) {
        iosCapture.refresh();
      } else {
        _checkSetup();
      }
    }
  }

  /// The service reports after each cycle. Reload what it wrote.
  void _onServiceMessage(Object data) {
    if (data is Map && data['type'] == 'state') _refresh();
  }

  Future<void> _refresh() async {
    await store.load();
    if (mounted) setState(() {});
  }

  Future<void> _checkSetup() async {
    final notification =
        await FlutterForegroundTask.checkNotificationPermission();
    final exact = await FlutterForegroundTask.canScheduleExactAlarms;
    final battery = await FlutterForegroundTask.isIgnoringBatteryOptimizations;
    if (!mounted) return;
    setState(() {
      _notification = notification;
      _exactAlarms = exact;
      _ignoringBattery = battery;
    });
  }

  void message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  // -------------------------------------------------------------------
  // Pairing
  // -------------------------------------------------------------------

  Future<void> pair() async {
    final raw = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const PairScreen()),
    );
    if (raw == null) return;
    try {
      await store.pairFromQr(raw, 'Saver ${Platform.operatingSystem}');
      await store.control?.wake();
      await _refresh();
      message('Connected to Fotoshare server');
    } catch (e) {
      message(e.toString());
    }
  }

  // -------------------------------------------------------------------
  // Events
  // -------------------------------------------------------------------

  Future<DateTime?> _pickDateTime(DateTime initial) async {
    final d = await showDatePicker(
      context: context,
      initialDate: initial.toLocal(),
      firstDate: DateTime.now().subtract(const Duration(days: 365)),
      lastDate: DateTime.now().add(const Duration(days: 3650)),
    );
    if (!mounted || d == null) return null;
    final t = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial.toLocal()),
    );
    if (t == null) return null;
    return DateTime(d.year, d.month, d.day, t.hour, t.minute).toUtc();
  }

  /// Creates an event, or edits one. A scheduled event can change everything;
  /// an active one can only change its end time.
  Future<void> _editEvent({BoothEvent? existing}) async {
    final now = DateTime.now().toUtc();
    final scheduled = existing == null || now.isBefore(existing.start.toUtc());
    final name = TextEditingController(text: existing?.name ?? '');
    DateTime start = existing?.start ?? now.add(const Duration(minutes: 1));
    DateTime end = existing?.end ?? start.add(const Duration(hours: 4));

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(existing == null ? 'Schedule event' : 'Edit event'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: name,
                  maxLength: 100,
                  enabled: scheduled,
                  decoration: const InputDecoration(labelText: 'Event name'),
                ),
                ListTile(
                  title: const Text('Start'),
                  subtitle: Text(start.toLocal().toString()),
                  enabled: scheduled,
                  onTap: !scheduled
                      ? null
                      : () async {
                          final picked = await _pickDateTime(start);
                          if (picked != null) set(() => start = picked);
                        },
                ),
                ListTile(
                  title: const Text('End'),
                  subtitle: Text(end.toLocal().toString()),
                  onTap: () async {
                    final picked = await _pickDateTime(end);
                    if (picked != null) set(() => end = picked);
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;

    final others = store.events.where((e) => e.id != existing?.id);
    final editingActive = existing != null && !scheduled;
    final error = validateEvent(
      editingActive ? existing.name : name.text,
      editingActive ? existing.start : start,
      end,
      DateTime.now().toUtc(),
      others,
    );
    if (error != null) {
      message(error);
      return;
    }
    try {
      if (existing == null) {
        await store.addEvent(
          BoothEvent(
            id: DateTime.now().microsecondsSinceEpoch.toString(),
            name: name.text.trim(),
            start: start,
            end: end,
          ),
        );
        message('Event saved');
        if (Platform.isAndroid) await _offerBatteryExemption();
      } else {
        await store.updateEvent(
          BoothEvent(
            id: existing.id,
            name: scheduled ? name.text.trim() : existing.name,
            start: scheduled ? start : existing.start,
            end: end,
            uploaded: existing.uploaded,
            failed: existing.failed,
          ),
        );
        message('Event updated');
      }
    } catch (e) {
      message(e.toString());
    }
    await _refresh();
  }

  Future<void> _endNow(BoothEvent e) async {
    final now = DateTime.now().toUtc();
    final error = validateEndNow(e, now);
    if (error != null) {
      message(error);
      return;
    }
    await store.endNow(e.id, now);
    message('${e.name} ended. Collecting finished videos for 15 more minutes.');
    await _refresh();
  }

  Future<void> _cancel(BoothEvent e) async {
    final error = validateCancel(e, DateTime.now().toUtc());
    if (error != null) {
      message(error);
      return;
    }
    await store.cancelEvent(e.id);
    message('Event cancelled');
    await _refresh();
  }

  Future<void> _offerBatteryExemption() async {
    if (await FlutterForegroundTask.isIgnoringBatteryOptimizations) return;
    if (!mounted) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Keep uploads running'),
        content: const Text(
          'Allow the Saver to ignore battery optimisation. Otherwise Android '
          'may stop the capture service while the screen is off, and videos '
          'will upload late.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Allow'),
          ),
        ],
      ),
    );
    if (yes == true) {
      await FlutterForegroundTask.requestIgnoreBatteryOptimization();
      await _checkSetup();
    }
  }

  // -------------------------------------------------------------------
  // Build
  // -------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final paired = store.server != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Fotoshare Saver'),
        actions: [
          IconButton(
            tooltip: 'Scan pairing QR',
            onPressed: pair,
            icon: const Icon(Icons.qr_code_scanner),
          ),
        ],
      ),
      floatingActionButton: paired
          ? FloatingActionButton.extended(
              onPressed: () => _editEvent(),
              icon: const Icon(Icons.add),
              label: const Text('New event'),
            )
          : null,
      body: !paired ? _pairPrompt() : _content(),
    );
  }

  Widget _pairPrompt() => Center(
    child: Padding(
      padding: const EdgeInsets.all(28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.qr_code_2, size: 72),
          const SizedBox(height: 16),
          const Text(
            'Pair with the Fotoshare server',
            style: TextStyle(fontSize: 20),
          ),
          const SizedBox(height: 8),
          const Text(
            'Scan the pairing QR code shown on the booth PC to schedule events and upload videos.',
          ),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: pair,
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('Scan pairing QR'),
          ),
        ],
      ),
    ),
  );

  Widget _content() => RefreshIndicator(
    onRefresh: () async {
      await store.requestScan();
      await _refresh();
    },
    child: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          child: ListTile(
            leading: const Icon(Icons.cloud_done, color: Colors.green),
            title: const Text('Connected to Fotoshare server'),
            subtitle: Text(store.server!),
          ),
        ),
        if (widget.iosCapture case final capture?)
          ..._iosSetup(capture)
        else if (!_setupComplete)
          _setupCard(),
        if (store.events.isEmpty)
          const Padding(
            padding: EdgeInsets.all(32),
            child: Text(
              'No events yet. Create an event to start collecting videos.',
              textAlign: TextAlign.center,
            ),
          ),
        ...store.events.map(_eventCard),
        const SizedBox(height: 16),
        const Text(
          'Upload queue',
          style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
        ),
        if (store.queue.isEmpty)
          const ListTile(title: Text('No videos queued')),
        ...store.queue.map(_queueTile),
        SwitchListTile(
          title: const Text('Upload on Wi-Fi only'),
          value: store.wifiOnly,
          onChanged: (v) async {
            await store.setWifiOnly(v);
            await _refresh();
          },
        ),
        OutlinedButton.icon(
          onPressed: () async {
            await store.requestScan();
            message('Scanning the gallery');
          },
          icon: const Icon(Icons.sync),
          label: const Text('Scan gallery now'),
        ),
      ],
    ),
  );

  bool get _setupComplete =>
      _notification == NotificationPermission.granted &&
      _exactAlarms &&
      _ignoringBattery;

  List<Widget> _iosSetup(IosCaptureControl capture) => [
    if (capture.photos != null && capture.photos?.isAuth != true)
      Card(
        child: ListTile(
          leading: const Icon(Icons.photo_library_outlined),
          title: const Text('Allow Full Access to Photos'),
          subtitle: const Text(
            'Saver needs Full Access to find new videos from LumaBooth.',
          ),
          trailing: TextButton(
            onPressed: capture.requestPhotos,
            child: Text(
              capture.photos == PermissionState.notDetermined
                  ? 'Allow'
                  : 'Settings',
            ),
          ),
        ),
      ),
    if (capture.location != null && capture.location != 'always')
      Card(
        child: ListTile(
          leading: const Icon(Icons.location_on_outlined),
          title: const Text('Enable uploads while LumaBooth is open'),
          subtitle: Text(
            'Saver uploads while it’s open until you allow Always location access. '
            'Your location is never stored or sent.'
            '${capture.location == 'whenInUse' ? ' If no prompt appears, select Always in Settings.' : ''}',
          ),
          trailing: switch (capture.location) {
            'notDetermined' => TextButton(
              onPressed: capture.requestLocation,
              child: const Text('Allow'),
            ),
            'whenInUse' => TextButton(
              onPressed: capture.requestLocation,
              child: const Text('Allow Always'),
            ),
            _ => TextButton(
              onPressed: capture.openSettings,
              child: const Text('Settings'),
            ),
          },
        ),
      ),
    if (capture.notifications != null && capture.notifications != 'granted')
      Card(
        child: ListTile(
          leading: const Icon(Icons.notifications_outlined),
          title: const Text('Enable event reminders'),
          subtitle: const Text(
            'Saver can remind you to open it before an event and alert you when access changes.',
          ),
          trailing: TextButton(
            onPressed: capture.requestNotifications,
            child: Text(
              capture.notifications == 'notDetermined' ? 'Allow' : 'Settings',
            ),
          ),
        ),
      ),
    if (capture.lowPower)
      const Card(
        child: ListTile(
          leading: Icon(Icons.battery_alert_outlined),
          title: Text('Low Power Mode is on'),
          subtitle: Text('Turn it off before an event for background uploads.'),
        ),
      ),
    if (capture.keepAliveRunning && capture.photos?.isAuth == true)
      const ListTile(
        leading: Icon(Icons.check_circle_outline),
        title: Text('Background capture is ready'),
      ),
  ];

  Widget _setupCard() => Card(
    color: Theme.of(context).colorScheme.errorContainer,
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Setup needed',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          if (_notification != NotificationPermission.granted)
            ListTile(
              dense: true,
              title: const Text('Allow notifications'),
              subtitle: const Text('The capture notification shows progress.'),
              trailing: TextButton(
                onPressed: () async {
                  await FlutterForegroundTask.requestNotificationPermission();
                  await _checkSetup();
                },
                child: const Text('Allow'),
              ),
            ),
          if (!_exactAlarms)
            ListTile(
              dense: true,
              title: const Text('Allow alarms & reminders'),
              subtitle: const Text(
                'Starts capture on time. Without it, start may be a few minutes late.',
              ),
              trailing: TextButton(
                onPressed: () async {
                  await FlutterForegroundTask.openAlarmsAndRemindersSettings();
                  await _checkSetup();
                },
                child: const Text('Open'),
              ),
            ),
          if (!_ignoringBattery)
            ListTile(
              dense: true,
              title: const Text('Ignore battery optimisation'),
              subtitle: const Text(
                'Keeps uploads running while the screen is off.',
              ),
              trailing: TextButton(
                onPressed: _offerBatteryExemption,
                child: const Text('Allow'),
              ),
            ),
        ],
      ),
    ),
  );

  Widget _eventCard(BoothEvent e) {
    final active = e.status == 'Active';
    final scheduled = e.status == 'Scheduled';
    final queued = store.queue.where((q) => q.eventId == e.id).toList();
    return Card(
      child: ExpansionTile(
        leading: Icon(
          active ? Icons.radio_button_checked : Icons.event,
          color: active ? Colors.green : null,
        ),
        title: Text(e.name),
        subtitle: Text(
          '${e.status} · ${e.start.toLocal()} – ${e.end.toLocal()}',
        ),
        trailing: PopupMenuButton<String>(
          onSelected: (action) {
            switch (action) {
              case 'edit':
                _editEvent(existing: e);
              case 'end':
                _endNow(e);
              case 'cancel':
                _cancel(e);
            }
          },
          itemBuilder: (_) => [
            if (e.status != 'Finished')
              const PopupMenuItem(value: 'edit', child: Text('Edit')),
            if (active)
              const PopupMenuItem(value: 'end', child: Text('End now')),
            if (scheduled)
              const PopupMenuItem(value: 'cancel', child: Text('Cancel event')),
          ],
        ),
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Uploaded: ${e.uploaded} · Failed: ${e.failed}'),
                for (final q in queued)
                  ListTile(
                    dense: true,
                    title: Text(q.name),
                    subtitle: Text(q.status),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _queueTile(QueuedVideo q) {
    final retryable = q.status == 'Failed' || q.status == 'Server storage full';
    return ListTile(
      leading: Icon(q.status == 'Uploaded' ? Icons.check_circle : Icons.movie),
      title: Text(q.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        '${q.recordedAt.toLocal()} · ${q.status}'
        '${q.reason == null ? '' : ' · ${q.reason}'}',
      ),
      trailing: retryable
          ? IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Retry',
              onPressed: () async {
                await store.retry(q.mediaId);
                await _refresh();
              },
            )
          : null,
    );
  }
}

class PairScreen extends StatefulWidget {
  const PairScreen({super.key});
  @override
  State<PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<PairScreen> {
  bool done = false;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Scan pairing QR')),
    body: MobileScanner(
      onDetect: (capture) {
        if (done || capture.barcodes.isEmpty) return;
        final value = capture.barcodes.first.rawValue;
        if (value == null) return;
        done = true;
        Navigator.pop(context, value);
      },
      errorBuilder: (context, error, child) =>
          Center(child: Text('Camera unavailable: $error')),
    ),
  );
}
