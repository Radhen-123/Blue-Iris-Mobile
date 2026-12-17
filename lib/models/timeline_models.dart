import 'camera_info.dart';

enum TimelineEventKind { motion, person, vehicle, animal, alert }

class TimelineSegment {
  final int startUtcMs;
  final int endUtcMs;

  const TimelineSegment({
    required this.startUtcMs,
    required this.endUtcMs,
  });
}

class TimelineEvent {
  final int utcMs;
  final int endUtcMs;
  final TimelineEventKind kind;
  final String label;

  const TimelineEvent({
    required this.utcMs,
    required this.endUtcMs,
    required this.kind,
    required this.label,
  });

  static TimelineEventKind kindFromAlert(AiAlertInfo? ai) {
    if (ai == null) return TimelineEventKind.motion;
    switch (ai.kind) {
      case AiDetectionKind.person:
        return TimelineEventKind.person;
      case AiDetectionKind.vehicle:
        return TimelineEventKind.vehicle;
      case AiDetectionKind.animal:
        return TimelineEventKind.animal;
      case AiDetectionKind.package:
      case AiDetectionKind.other:
        return TimelineEventKind.alert;
    }
  }
}

class DayTimelineData {
  final DateTime localDay;
  final int dayStartUtcMs;
  final int dayEndUtcMs;
  final List<TimelineSegment> segments;
  final List<TimelineEvent> events;

  const DayTimelineData({
    required this.localDay,
    required this.dayStartUtcMs,
    required this.dayEndUtcMs,
    required this.segments,
    required this.events,
  });

  static DayTimelineData empty(DateTime localDay) {
    final start = DateTime(localDay.year, localDay.month, localDay.day);
    final end = start.add(const Duration(days: 1));
    return DayTimelineData(
      localDay: start,
      dayStartUtcMs: start.toUtc().millisecondsSinceEpoch,
      dayEndUtcMs: end.toUtc().millisecondsSinceEpoch,
      segments: const [],
      events: const [],
    );
  }

  bool get hasRecordings => segments.isNotEmpty || events.isNotEmpty;

  int? get latestRecordedUtcMs {
    int? best;
    for (final s in segments) {
      if (best == null || s.endUtcMs > best) best = s.endUtcMs;
    }
    for (final e in events) {
      if (best == null || e.utcMs > best) best = e.utcMs;
    }
    return best;
  }
}

/// Single alert entry returned directly by Blue Iris `cmd: "alertlist"`.
class AlertFeedItem {
  final String cameraId;
  final int utcMs;
  final String path;
  final String title;
  final String memo;
  final TimelineEventKind kind;

  const AlertFeedItem({
    required this.cameraId,
    required this.utcMs,
    required this.path,
    required this.title,
    required this.memo,
    required this.kind,
  });
}

