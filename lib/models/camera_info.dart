enum VideoQuality {
  auto('Auto', 0),
  q2160p('4K', 2160),
  q1440p('1440p', 1440),
  q1080p('1080p', 1080),
  q720p('720p', 720),
  q480p('480p', 480),
  q360p('360p', 360);

  const VideoQuality(this.label, this.nominalHeight);
  final String label;
  final int nominalHeight;
}

class CameraInfo {
  final String id;
  final String name;
  final bool isOnline;
  final bool isNoSignal;
  final bool isRecording;
  final bool isPtzSupported;
  final int width;
  final int height;

  const CameraInfo({
    required this.id,
    required this.name,
    required this.isOnline,
    required this.isNoSignal,
    required this.isRecording,
    required this.isPtzSupported,
    required this.width,
    required this.height,
  });

  bool get isCycleStream => id.startsWith('@');

  double get nativeAspectRatio {
    if (width >= 64 && height >= 64) {
      return (width / height).clamp(0.45, 4.2);
    }
    return 16.0 / 9.0;
  }

  /// Wide panoramic cameras (e.g. 32:9 Reolink Duo) automatically span full width in Portrait Grid so they are never squished.
  bool get isPanoramic => nativeAspectRatio >= 2.35;

  List<VideoQuality> get supportedSoloQualities {
    final maxH = height > 0 ? height : 2160;
    final tiers = [
      VideoQuality.q2160p,
      VideoQuality.q1440p,
      VideoQuality.q1080p,
      VideoQuality.q720p,
      VideoQuality.q480p,
      VideoQuality.q360p,
    ].where((q) => q.nominalHeight <= maxH + 180).toList();
    if (tiers.isEmpty) tiers.add(VideoQuality.q720p);
    return [VideoQuality.auto, ...tiers];
  }

  VideoQuality get nativeBestQuality {
    final opts = supportedSoloQualities;
    return opts.length > 1 ? opts[1] : VideoQuality.q1080p;
  }
}

enum AiDetectionKind { person, vehicle, animal, package, other }

class AiAlertInfo {
  final AiDetectionKind kind;
  final String label;
  final DateTime timestampUtc;

  const AiAlertInfo({
    required this.kind,
    required this.label,
    required this.timestampUtc,
  });
}

class AiMemoParser {
  static const _personWords = ['person', 'people', 'pedestrian', 'man', 'woman', 'child', 'face'];
  static const _vehicleWords = ['car', 'truck', 'vehicle', 'pickup', 'suv', 'van', 'bus', 'motorcycle', 'bike', 'plate'];
  static const _animalWords = ['dog', 'cat', 'bird', 'deer', 'bear', 'coyote', 'fox', 'horse', 'cow', 'wildlife', 'animal'];
  static const _packageWords = ['package', 'parcel', 'box', 'delivery'];
  static const _genericWords = {'motion', 'external', 'onvif', 'dio', 'audio', 'global', 'cancelled', 'nothing found'};

  static AiAlertInfo? parse(String? memo, {String? plate, required DateTime timestampUtc}) {
    if (plate != null && plate.trim().isNotEmpty) {
      return AiAlertInfo(
        kind: AiDetectionKind.vehicle,
        label: 'Plate: ${plate.trim()}',
        timestampUtc: timestampUtc,
      );
    }
    if (memo == null || memo.trim().isEmpty) return null;

    final raw = memo.trim();
    if (_genericWords.contains(raw.toLowerCase())) return null;

    final parts = raw.split(RegExp(r'[,;]')).map((s) => s.trim()).where((s) => s.isNotEmpty);
    AiDetectionKind? bestKind;
    String? bestLabel;

    for (final part in parts) {
      final colon = part.indexOf(':');
      final tag = (colon > 0 ? part.substring(0, colon) : part).trim();
      final conf = colon > 0 ? part.substring(colon + 1).trim() : '';
      final lower = tag.toLowerCase();
      if (_genericWords.contains(lower)) continue;

      AiDetectionKind? kind;
      String? label;
      if (_personWords.any(lower.contains)) {
        kind = AiDetectionKind.person;
        label = _fmt('Person', conf);
      } else if (_vehicleWords.any(lower.contains)) {
        kind = AiDetectionKind.vehicle;
        label = _fmt(lower.contains('truck') ? 'Truck' : lower.contains('car') ? 'Car' : 'Vehicle', conf);
      } else if (_animalWords.any(lower.contains)) {
        kind = AiDetectionKind.animal;
        label = _fmt(tag[0].toUpperCase() + tag.substring(1).toLowerCase(), conf);
      } else if (_packageWords.any(lower.contains)) {
        kind = AiDetectionKind.package;
        label = _fmt('Package', conf);
      } else if (conf.endsWith('%')) {
        kind = AiDetectionKind.other;
        label = _fmt(tag[0].toUpperCase() + tag.substring(1).toLowerCase(), conf);
      }

      if (kind != null && label != null) {
        if (bestKind == null || kind.index < bestKind.index) {
          bestKind = kind;
          bestLabel = label;
        }
      }
    }

    if (bestKind == null || bestLabel == null) return null;
    return AiAlertInfo(kind: bestKind, label: bestLabel, timestampUtc: timestampUtc);
  }

  static String _fmt(String name, String conf) => conf.endsWith('%') ? '$name $conf' : name;
}

