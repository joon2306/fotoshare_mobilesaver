import 'package:flutter_test/flutter_test.dart';
import 'package:fotoshare_saver/models/event.dart';
import 'package:fotoshare_saver/models/event_rules.dart';
import 'package:fotoshare_saver/services/capture_service.dart';

void main() {
  final now = DateTime.utc(2026, 12, 5, 19);
  BoothEvent event(
    String id,
    DateTime start,
    DateTime end, {
    String name = 'Wedding',
    bool finalScanDone = false,
  }) => BoothEvent(
    id: id,
    name: name,
    start: start,
    end: end,
    finalScanDone: finalScanDone,
  );

  group('stability', () {
    test(
      'a video is stable only when two checks match and it is non-empty',
      () {
        expect(isStableSize(-1, 100), isFalse, reason: 'first check');
        expect(isStableSize(100, 100), isTrue);
        expect(isStableSize(100, 150), isFalse, reason: 'still growing');
        expect(isStableSize(0, 0), isFalse, reason: 'empty file');
      },
    );
  });

  group('scan window', () {
    final start = DateTime.utc(2026, 12, 5, 18);
    test('full window starts at the event start', () {
      expect(
        scanLowerBound(
          lastScanAt: DateTime.utc(2026, 12, 5, 20),
          earliestStart: start,
          fullWindow: true,
        ),
        start,
      );
    });
    test(
      'incremental scan starts 15 minutes back and includes delayed renders',
      () {
        final lowerBound = scanLowerBound(
          lastScanAt: DateTime.utc(2026, 12, 5, 20),
          earliestStart: start,
          fullWindow: false,
        );
        expect(lowerBound, DateTime.utc(2026, 12, 5, 19, 45));
        expect(DateTime.utc(2026, 12, 5, 19, 50).isBefore(lowerBound), isFalse);
      },
    );
    test('never starts before the event start', () {
      expect(
        scanLowerBound(
          lastScanAt: DateTime.utc(2026, 12, 5, 18, 1),
          earliestStart: start,
          fullWindow: false,
        ),
        start,
      );
    });
    test('no previous scan means a full scan', () {
      expect(
        scanLowerBound(
          lastScanAt: null,
          earliestStart: start,
          fullWindow: false,
        ),
        start,
      );
    });
  });

  test('final scan is due once after the window ends', () {
    final e = event(
      '1',
      DateTime.utc(2026, 12, 5, 17),
      DateTime.utc(2026, 12, 5, 18),
    );
    expect(isFinalScanDue(e, now), isTrue);
    e.finalScanDone = true;
    expect(isFinalScanDue(e, now), isFalse);
    final live = event(
      '2',
      DateTime.utc(2026, 12, 5, 18),
      DateTime.utc(2026, 12, 5, 23),
    );
    expect(isFinalScanDue(live, now), isFalse, reason: 'still open');
  });

  test('capture and boot recovery include the grace period', () {
    final start = now.subtract(const Duration(hours: 1));
    final e = event('grace', start, now);
    final cutoff = now.add(captureGracePeriod);

    expect(isInsideCaptureWindow(start, e), isTrue);
    expect(isInsideCaptureWindow(now, e), isTrue);
    expect(isInsideCaptureWindow(cutoff, e), isFalse);
    expect(
      isFinalScanDue(e, cutoff.subtract(const Duration(seconds: 1))),
      isFalse,
    );
    expect(isFinalScanDue(e, cutoff), isTrue);
    expect(
      windowPlans([e], now).single.endMillis,
      cutoff.millisecondsSinceEpoch,
    );
    expect(windowPlans([e], cutoff), isEmpty);
  });

  test('an event takes precedence over the previous grace period', () {
    final previous = event(
      'previous',
      now.subtract(const Duration(hours: 1)),
      now,
    );
    final next = event(
      'next',
      now.add(const Duration(minutes: 5)),
      now.add(const Duration(hours: 1)),
    );
    expect(eventForRecording(now, [previous, next])?.id, 'previous');
    expect(eventForRecording(next.start, [previous, next])?.id, 'next');
  });

  test('iOS prepares up to 12 hours early and through grace', () {
    final start = now.add(iosCaptureLeadTime);
    final e = event('ios', start, start.add(const Duration(hours: 1)));
    expect(
      shouldPrepareIosCapture([e], now.subtract(const Duration(seconds: 1))),
      isFalse,
    );
    expect(shouldPrepareIosCapture([e], now), isTrue);
    expect(shouldPrepareIosCapture([e], e.end), isTrue);
    expect(shouldPrepareIosCapture([e], captureEndsAt(e)), isFalse);
  });

  test('start alarms cover only windows that have not started', () {
    final future = event(
      'a',
      DateTime.utc(2026, 12, 5, 20),
      DateTime.utc(2026, 12, 5, 23),
    );
    final active = event(
      'b',
      DateTime.utc(2026, 12, 5, 18),
      DateTime.utc(2026, 12, 5, 23),
    );
    final done = event(
      'c',
      DateTime.utc(2026, 12, 5, 10),
      DateTime.utc(2026, 12, 5, 12),
    );
    expect(startAlarmsFor([future, active, done], now).map((p) => p.eventId), [
      'a',
    ]);
    // Boot needs every window still open, including the active one.
    expect(windowPlans([future, active, done], now).map((p) => p.eventId), [
      'a',
      'b',
    ]);
  });

  test('end now only for an active event, and only before its end', () {
    final active = event(
      'a',
      DateTime.utc(2026, 12, 5, 18),
      DateTime.utc(2026, 12, 5, 23),
    );
    expect(validateEndNow(active, now), isNull);
    final scheduled = event(
      'b',
      DateTime.utc(2026, 12, 5, 20),
      DateTime.utc(2026, 12, 5, 23),
    );
    expect(validateEndNow(scheduled, now), isNotNull);
    final ended = event(
      'c',
      DateTime.utc(2026, 12, 5, 10),
      DateTime.utc(2026, 12, 5, 12),
    );
    expect(validateEndNow(ended, now), 'This event has already ended');
  });

  test('cancel only before the event starts', () {
    final scheduled = event(
      'a',
      DateTime.utc(2026, 12, 5, 20),
      DateTime.utc(2026, 12, 5, 23),
    );
    expect(validateCancel(scheduled, now), isNull);
    final active = event(
      'b',
      DateTime.utc(2026, 12, 5, 18),
      DateTime.utc(2026, 12, 5, 23),
    );
    expect(validateCancel(active, now), isNotNull);
  });

  group('notification text', () {
    final active = event(
      'a',
      DateTime.utc(2026, 12, 5, 18),
      DateTime.utc(2026, 12, 5, 23, 30),
      name: 'Smith Wedding',
    );
    QueuedVideo item(String status) => QueuedVideo(
      mediaId: status,
      eventId: 'a',
      name: 'v.mp4',
      recordedAt: now,
      status: status,
    );

    test('shows the active window and counts', () {
      final text = captureNotificationText(
        events: [active],
        queue: [item('Uploaded'), item('Queued'), item('Uploading')],
        permissionGranted: true,
        now: now,
      );
      expect(text, contains('Smith Wedding'));
      expect(text, contains('1 uploaded, 2 pending'));
    });

    test('after the window, reports remaining uploads', () {
      final text = captureNotificationText(
        events: [active],
        queue: [item('Queued'), item('Queued')],
        permissionGranted: true,
        now: DateTime.utc(2026, 12, 5, 23, 45),
      );
      expect(text, 'Finishing uploads (2 left)');
    });

    test('asks for access when gallery permission is missing', () {
      final text = captureNotificationText(
        events: [active],
        queue: const [],
        permissionGranted: false,
        now: now,
      );
      expect(text, contains('tap to grant access'));
    });
  });
}
