import 'package:flutter_test/flutter_test.dart';
import 'package:signal_direct_mobile/models/camera_info.dart';

void main() {
  test('CameraInfo panoramic and aspect ratio calculation', () {
    const pano = CameraInfo(
      id: 'YardPano',
      name: 'Yard Panoramic',
      isOnline: true,
      isNoSignal: false,
      isRecording: true,
      isPtzSupported: false,
      width: 3840,
      height: 1080,
    );
    expect(pano.isPanoramic, isTrue);
    expect(pano.nativeAspectRatio, closeTo(3.55, 0.05));
  });

  test('AiMemoParser detects person and vehicle tags', () {
    final parsed = AiMemoParser.parse(
      'person:88%',
      timestampUtc: DateTime.now().toUtc(),
    );
    expect(parsed, isNotNull);
    expect(parsed!.kind, AiDetectionKind.person);
    expect(parsed.label, 'Person 88%');
  });
}

