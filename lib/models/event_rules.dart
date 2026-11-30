import 'dart:math';

import 'event.dart';

const maxReportedWindows = 100;

String? validateEvent(
  String name,
  DateTime start,
  DateTime end,
  DateTime now,
  Iterable<BoothEvent> existing,
) {
  final normalized = name.trim();
  if (normalized.isEmpty) return 'Event name is required';
  if (normalized.length > 100) {
    return 'Event name must be 100 characters or less';
  }
  if (!end.isAfter(start)) return 'End time must be after start time';
  if (!end.isAfter(now)) return 'End time must be in the future';
  for (final event in existing) {
    if (start.isBefore(event.end) && end.isAfter(event.start)) {
      return "This window overlaps with '${event.name}'";
    }
  }
  if (existing.where((event) => captureEndsAt(event).isAfter(now)).length >=
      maxReportedWindows) {
    return 'Up to $maxReportedWindows active or upcoming events can be scheduled';
  }
  return null;
}

/// Ending an event early sets its end to now. Only an active event can be
/// ended, and it must still have a window left to end.
String? validateEndNow(BoothEvent event, DateTime now) {
  if (now.isBefore(event.start)) {
    return 'Only an active event can be ended; cancel a scheduled one instead';
  }
  if (!now.isBefore(event.end)) return 'This event has already ended';
  return null;
}

/// Only events that have not started can be cancelled.
String? validateCancel(BoothEvent event, DateTime now) {
  if (!now.isBefore(event.start)) {
    return 'Only a scheduled event can be cancelled; end an active one instead';
  }
  return null;
}

/// Exponential backoff for transient upload failures: 10 s, 20 s, 40 s, ...
/// capped at 5 minutes. [attempt] is the 1-based count of consecutive failures.
Duration uploadRetryDelay(int attempt) {
  final exponent = min(max(attempt, 0), 6);
  final seconds = min(300, 5 * (1 << exponent));
  return Duration(seconds: seconds);
}

const captureGracePeriod = Duration(minutes: 15);
const iosCaptureLeadTime = Duration(hours: 12);

DateTime captureEndsAt(BoothEvent event) =>
    event.end.toUtc().add(captureGracePeriod);

bool isInsideCaptureWindow(DateTime recordedAt, BoothEvent event) =>
    !recordedAt.toUtc().isBefore(event.start.toUtc()) &&
    recordedAt.toUtc().isBefore(captureEndsAt(event));

/// When an earlier event is in its grace period, the newer event takes
/// precedence from its scheduled start.
BoothEvent? eventForRecording(
  DateTime recordedAt,
  Iterable<BoothEvent> events,
) {
  BoothEvent? match;
  for (final event in events) {
    if (isInsideCaptureWindow(recordedAt, event) &&
        (match == null || event.start.isAfter(match.start))) {
      match = event;
    }
  }
  return match;
}

bool shouldPrepareIosCapture(Iterable<BoothEvent> events, DateTime now) =>
    events.any(
      (e) =>
          !e.finalScanDone &&
          captureEndsAt(e).isAfter(now) &&
          !e.start.isAfter(now.add(iosCaptureLeadTime)),
    );

/// A video is stable when two consecutive checks report the same non-zero
/// size, which means the camera has stopped writing it.
bool isStableSize(int previous, int current) =>
    previous >= 0 && current > 0 && previous == current;

/// Where a gallery scan starts. A full-window scan starts at the earliest
/// event start. Otherwise scanning starts a little before the last scan, so
/// videos that were still being written at the last check are seen again.
DateTime scanLowerBound({
  required DateTime? lastScanAt,
  required DateTime earliestStart,
  required bool fullWindow,
}) {
  if (fullWindow || lastScanAt == null) return earliestStart.toUtc();
  final lookback = lastScanAt.toUtc().subtract(captureGracePeriod);
  return lookback.isAfter(earliestStart.toUtc())
      ? lookback
      : earliestStart.toUtc();
}

/// The one scan due after an event ends, before its checks stop.
bool isFinalScanDue(BoothEvent event, DateTime now) =>
    !event.finalScanDone && !now.isBefore(captureEndsAt(event));

class AlarmPlan {
  const AlarmPlan({
    required this.eventId,
    required this.startMillis,
    required this.endMillis,
  });
  final String eventId;
  final int startMillis;
  final int endMillis;
}

/// Every window that has not ended yet. Boot uses this list to decide whether
/// the service must restart, and native code schedules start alarms from it.
List<AlarmPlan> windowPlans(Iterable<BoothEvent> events, DateTime now) => [
  for (final e in events)
    if (captureEndsAt(e).isAfter(now))
      AlarmPlan(
        eventId: e.id,
        startMillis: e.start.toUtc().millisecondsSinceEpoch,
        endMillis: captureEndsAt(e).millisecondsSinceEpoch,
      ),
];

/// Start alarms are needed only for windows that have not started yet.
List<AlarmPlan> startAlarmsFor(Iterable<BoothEvent> events, DateTime now) =>
    windowPlans(
      events,
      now,
    ).where((p) => p.startMillis > now.toUtc().millisecondsSinceEpoch).toList();
