import 'package:flutter_test/flutter_test.dart';
import 'package:fotoshare_saver/models/event.dart';
import 'package:fotoshare_saver/models/event_rules.dart';

void main() {
  final now = DateTime.utc(2026, 12, 5, 17);
  BoothEvent event(DateTime start, DateTime end, [String name = 'Wedding']) =>
      BoothEvent(id: '1', name: name, start: start, end: end);

  test('validates required name, ordering, future end and overlap', () {
    expect(
      validateEvent(' ', now, now.add(const Duration(hours: 1)), now, []),
      'Event name is required',
    );
    expect(
      validateEvent('Party', now, now, now, []),
      'End time must be after start time',
    );
    expect(
      validateEvent(
        'Party',
        now.subtract(const Duration(hours: 2)),
        now.subtract(const Duration(hours: 1)),
        now,
        [],
      ),
      'End time must be in the future',
    );
    final existing = [
      event(
        now.add(const Duration(hours: 1)),
        now.add(const Duration(hours: 3)),
      ),
    ];
    expect(
      validateEvent(
        'Party',
        now.add(const Duration(hours: 2)),
        now.add(const Duration(hours: 4)),
        now,
        existing,
      ),
      "This window overlaps with 'Wedding'",
    );
  });

  test('allows event windows that only touch at their boundary', () {
    final existing = [
      event(
        now.add(const Duration(hours: 1)),
        now.add(const Duration(hours: 3)),
      ),
    ];
    expect(
      validateEvent(
        'Party',
        now.add(const Duration(hours: 3)),
        now.add(const Duration(hours: 4)),
        now,
        existing,
      ),
      isNull,
    );
  });

  test('retry backoff doubles and is capped at five minutes', () {
    expect(uploadRetryDelay(1), const Duration(seconds: 10));
    expect(uploadRetryDelay(2), const Duration(seconds: 20));
    expect(uploadRetryDelay(5), const Duration(seconds: 160));
    expect(uploadRetryDelay(6), const Duration(seconds: 300));
    expect(uploadRetryDelay(50), const Duration(seconds: 300));
  });

  test('capture window includes start and excludes the grace cutoff', () {
    final e = event(now, now.add(const Duration(hours: 1)));
    expect(isInsideCaptureWindow(now, e), isTrue);
    expect(
      isInsideCaptureWindow(now.subtract(const Duration(seconds: 1)), e),
      isFalse,
    );
    expect(isInsideCaptureWindow(e.end, e), isTrue);
    expect(isInsideCaptureWindow(captureEndsAt(e), e), isFalse);
  });
}
