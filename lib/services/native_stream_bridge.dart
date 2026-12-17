import 'dart:async';
import 'package:flutter/services.dart';

class NativeStreamHandle {
  final int streamId;
  final int textureId;

  const NativeStreamHandle({required this.streamId, required this.textureId});
}

class NativeStreamEvent {
  final int streamId;
  final String type; // 'frameSize' | 'telemetry' | 'status' | 'authExpired' | 'frameUtc'
  final int? width;
  final int? height;
  final bool? isRecording;
  final bool? isMotion;
  final bool? isTriggered;
  final String? statusText;
  final int? frameUtcMs;

  const NativeStreamEvent({
    required this.streamId,
    required this.type,
    this.width,
    this.height,
    this.isRecording,
    this.isMotion,
    this.isTriggered,
    this.statusText,
    this.frameUtcMs,
  });

  factory NativeStreamEvent.fromMap(Map<dynamic, dynamic> map) {
    return NativeStreamEvent(
      streamId: (map['streamId'] as num?)?.toInt() ?? -1,
      type: (map['type'] as String?) ?? '',
      width: (map['width'] as num?)?.toInt(),
      height: (map['height'] as num?)?.toInt(),
      isRecording: map['rec'] as bool?,
      isMotion: map['motion'] as bool?,
      isTriggered: map['triggered'] as bool?,
      statusText: map['status'] as String?,
      frameUtcMs: (map['utcMs'] as num?)?.toInt(),
    );
  }
}

/// Platform bridge to zero-copy hardware video decoders:
/// - iOS: Swift VideoToolbox (VTDecompressionSession -> IOSurface CVPixelBuffer -> Metal FlutterTexture)
/// - Android: Kotlin MediaCodec Async Hardware -> SurfaceProducer GPU texture
class NativeStreamBridge {
  static const _methodChannel = MethodChannel('signal_direct/video_stream');
  static const _eventChannel = EventChannel('signal_direct/video_events');

  static Stream<NativeStreamEvent>? _events;

  static Stream<NativeStreamEvent> get events {
    _events ??= _eventChannel
        .receiveBroadcastStream()
        .where((e) => e is Map)
        .map((e) => NativeStreamEvent.fromMap(e as Map));
    return _events!;
  }

  static Future<int> getMaxHardwareDecoders() async {
    try {
      final res = await _methodChannel.invokeMethod<int>('getMaxHardwareDecoders');
      return (res ?? 8).clamp(4, 16);
    } catch (_) {
      return 8;
    }
  }

  static Future<NativeStreamHandle?> createStream({
    required String url,
    required String fallbackImageUrl,
    required int width,
    required int height,
    required String userAgent,
  }) async {
    try {
      final res = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('createStream', {
        'url': url,
        'fallbackImageUrl': fallbackImageUrl,
        'width': width,
        'height': height,
        'userAgent': userAgent,
      });
      if (res == null) return null;
      return NativeStreamHandle(
        streamId: (res['streamId'] as num).toInt(),
        textureId: (res['textureId'] as num).toInt(),
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> updateStream({
    required int streamId,
    required String url,
    required String fallbackImageUrl,
  }) async {
    try {
      await _methodChannel.invokeMethod('updateStream', {
        'streamId': streamId,
        'url': url,
        'fallbackImageUrl': fallbackImageUrl,
      });
    } catch (_) {}
  }

  static Future<void> disposeStream(int streamId) async {
    try {
      await _methodChannel.invokeMethod('disposeStream', {'streamId': streamId});
    } catch (_) {}
  }

  static Future<void> disposeAllStreams() async {
    try {
      await _methodChannel.invokeMethod('disposeAllStreams');
    } catch (_) {}
  }

  /// Starts native live audio playback from Blue Iris `GET /audio/{cam}`.
  static Future<bool> startAudioListen({
    required String url,
    required String userAgent,
  }) async {
    try {
      final ok = await _methodChannel.invokeMethod<bool>('startAudioListen', {
        'url': url,
        'userAgent': userAgent,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Stops native live audio playback.
  static Future<void> stopAudioListen() async {
    try {
      await _methodChannel.invokeMethod('stopAudioListen');
    } catch (_) {}
  }

  /// Starts native two-way Push-to-Talk microphone streaming to Blue Iris `POST /audio/{cam}`.
  /// Returns `'ok'`, `'denied'`, or an error message string.
  static Future<String> startTalkback({
    required String url,
    required String userAgent,
  }) async {
    try {
      final res = await _methodChannel.invokeMethod<String>('startTalkback', {
        'url': url,
        'userAgent': userAgent,
      });
      return res ?? 'error';
    } catch (e) {
      return 'error: $e';
    }
  }

  /// Stops active Push-to-Talk microphone transmission.
  static Future<void> stopTalkback() async {
    try {
      await _methodChannel.invokeMethod('stopTalkback');
    } catch (_) {}
  }

  /// Saves JPEG snapshot bytes natively to the device's Photos / Gallery.
  static Future<bool> saveImageToGallery({
    required Uint8List bytes,
    required String fileName,
  }) async {
    try {
      final ok = await _methodChannel.invokeMethod<bool>('saveImageToGallery', {
        'bytes': bytes,
        'fileName': fileName,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Saves an exported MP4 video file natively to the device's Photos / Movies Gallery.
  static Future<bool> saveVideoToGallery({
    required String filePath,
    required String fileName,
  }) async {
    try {
      final ok = await _methodChannel.invokeMethod<bool>('saveVideoToGallery', {
        'filePath': filePath,
        'fileName': fileName,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }
}

