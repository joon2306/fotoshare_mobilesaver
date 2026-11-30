class BoothEvent {
  BoothEvent({
    required this.id,
    required this.name,
    required this.start,
    required this.end,
    this.uploaded = 0,
    this.failed = 0,
    this.finalScanDone = false,
  });

  final String id;
  String name;

  /// Stored in UTC. Changing these is validated by the store, not here.
  DateTime start;
  DateTime end;
  int uploaded;
  int failed;

  /// True once a gallery scan has run after [end], so every video recorded in
  /// the window has been seen. Reset when the window is edited.
  bool finalScanDone;

  String get status {
    final now = DateTime.now();
    if (now.isBefore(start)) return 'Scheduled';
    if (now.isBefore(end)) return 'Active';
    return 'Finished';
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'start': start.toUtc().toIso8601String(),
    'end': end.toUtc().toIso8601String(),
    'uploaded': uploaded,
    'failed': failed,
    'finalScanDone': finalScanDone,
  };

  factory BoothEvent.fromJson(Map<String, dynamic> j) => BoothEvent(
    id: j['id'],
    name: j['name'],
    start: DateTime.parse(j['start']).toUtc(),
    end: DateTime.parse(j['end']).toUtc(),
    uploaded: j['uploaded'] ?? 0,
    failed: j['failed'] ?? 0,
    finalScanDone: j['finalScanDone'] ?? false,
  );
}

class QueuedVideo {
  QueuedVideo({
    required this.mediaId,
    required this.eventId,
    required this.name,
    required this.recordedAt,
    this.status = 'Queued',
    this.reason,
    this.size = -1,
  });

  final String mediaId, eventId, name;
  final DateTime recordedAt;
  String status;
  String? reason;

  /// Size seen at the previous check, or -1 if not measured yet. A video is
  /// queued only after two checks report the same non-zero size.
  int size;

  Map<String, dynamic> toJson() => {
    'mediaId': mediaId,
    'eventId': eventId,
    'name': name,
    'recordedAt': recordedAt.toUtc().toIso8601String(),
    'status': status,
    'reason': reason,
    'size': size,
  };

  factory QueuedVideo.fromJson(Map<String, dynamic> j) => QueuedVideo(
    mediaId: j['mediaId'],
    eventId: j['eventId'],
    name: j['name'],
    recordedAt: DateTime.parse(j['recordedAt']).toUtc(),
    status: j['status'] ?? 'Queued',
    reason: j['reason'],
    size: j['size'] ?? -1,
  );
}
