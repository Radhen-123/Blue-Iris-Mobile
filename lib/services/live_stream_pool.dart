import 'dart:async';
import 'package:flutter/foundation.dart';
import '../models/camera_info.dart';
import 'blue_iris_client.dart';
import 'native_stream_bridge.dart';

/// A shared, reference-counted native hardware video stream.
/// Multiple views (e.g. Grid tile + Solo Full Screen) attach to the exact same GPU `textureId`
/// so switching between Grid and Full Screen is instant (0ms, zero "Connecting..." flash).
class PooledCameraStream extends ChangeNotifier {
  final String key;
  final String opaqueId;

  NativeStreamHandle? handle;
  int frameWidth;
  int frameHeight;
  String statusText = 'Connecting…';
  bool everLive = false;
  bool isRecording;
  bool isMotion = false;
  bool isTriggered = false;

  int _refCount = 0;
  bool _creating = false;
  bool _disposed = false;
  String? _activeUrl;
  String? _activeFallbackUrl;
  Timer? _idleDisposeTimer;
  VoidCallback? _onAuthExpired;

  PooledCameraStream({
    required this.key,
    required this.opaqueId,
    required this.frameWidth,
    required this.frameHeight,
    required this.isRecording,
  });

  bool get isDisposed => _disposed;
  int get refCount => _refCount;

  void _attach(VoidCallback onAuthExpired) {
    _idleDisposeTimer?.cancel();
    _idleDisposeTimer = null;
    _refCount++;
    _onAuthExpired = onAuthExpired;
  }

  void _detach(void Function(PooledCameraStream) onEvict) {
    _refCount = (_refCount - 1).clamp(0, 999);
    if (_refCount == 0 && !_disposed) {
      _idleDisposeTimer?.cancel();
      _idleDisposeTimer = Timer(const Duration(milliseconds: 500), () {
        if (_refCount == 0 && !_disposed) {
          onEvict(this);
        }
      });
    }
  }

  Future<void> ensureStream({
    required String url,
    required String fallbackImageUrl,
    required VoidCallback onAuthExpired,
  }) async {
    if (_disposed) return;
    _onAuthExpired = onAuthExpired;

    if (handle != null) {
      if (url != _activeUrl || fallbackImageUrl != _activeFallbackUrl) {
        _activeUrl = url;
        _activeFallbackUrl = fallbackImageUrl;
        await NativeStreamBridge.updateStream(
          streamId: handle!.streamId,
          url: url,
          fallbackImageUrl: fallbackImageUrl,
        );
      }
      return;
    }

    if (_creating) {
      _activeUrl = url;
      _activeFallbackUrl = fallbackImageUrl;
      return;
    }

    _creating = true;
    _activeUrl = url;
    _activeFallbackUrl = fallbackImageUrl;
    try {
      await LiveStreamPool.instance.waitForCreateSlot();
      if (_disposed || _refCount == 0) return;
      final created = await NativeStreamBridge.createStream(
        url: url,
        fallbackImageUrl: fallbackImageUrl,
        width: frameWidth.clamp(320, 640),
        height: frameHeight.clamp(192, 368),
        userAgent: BlueIrisClient.browserUserAgent,
      );
      if (_disposed || _refCount == 0) {
        if (created != null) {
          NativeStreamBridge.disposeStream(created.streamId);
        }
        return;
      }
      handle = created;
      notifyListeners();

      // If URL changed while createStream() was in flight (e.g. user tapped Solo immediately),
      // upgrade the live stream right away.
      if (created != null && _activeUrl != null && _activeUrl != url) {
        await NativeStreamBridge.updateStream(
          streamId: created.streamId,
          url: _activeUrl!,
          fallbackImageUrl: _activeFallbackUrl ?? fallbackImageUrl,
        );
      }
    } finally {
      _creating = false;
    }
  }

  void _handleEvent(NativeStreamEvent ev) {
    if (_disposed) return;
    var changed = false;
    switch (ev.type) {
      case 'frameSize':
        if (ev.width != null && ev.height != null && ev.width! >= 64 && ev.height! >= 64) {
          if (ev.width != frameWidth || ev.height != frameHeight) {
            frameWidth = ev.width!;
            frameHeight = ev.height!;
            changed = true;
          }
        }
      case 'telemetry':
        if (ev.isRecording != null && ev.isRecording != isRecording) {
          isRecording = ev.isRecording!;
          changed = true;
        }
        if (ev.isMotion != null && ev.isMotion != isMotion) {
          isMotion = ev.isMotion!;
          changed = true;
        }
        if (ev.isTriggered != null && ev.isTriggered != isTriggered) {
          isTriggered = ev.isTriggered!;
          changed = true;
        }
      case 'status':
        if (ev.statusText != null && ev.statusText != statusText) {
          statusText = ev.statusText!;
          if (statusText == 'Live') everLive = true;
          changed = true;
        }
      case 'authExpired':
        _onAuthExpired?.call();
    }
    if (changed) notifyListeners();
  }

  void _disposeNow({bool callNative = true}) {
    if (_disposed) return;
    _disposed = true;
    _idleDisposeTimer?.cancel();
    _idleDisposeTimer = null;
    final h = handle;
    handle = null;
    if (callNative && h != null) {
      NativeStreamBridge.disposeStream(h.streamId);
    }
    dispose();
  }
}

/// Global singleton pool managing active zero-copy hardware video streams.
class LiveStreamPool {
  LiveStreamPool._() {
    _eventSub = NativeStreamBridge.events.listen(_onNativeEvent);
    _loadHardwareDecoderLimit();
  }

  static final LiveStreamPool instance = LiveStreamPool._();

  final Map<String, PooledCameraStream> _streams = {};
  final Set<String> _previouslyLiveKeys = {};
  StreamSubscription<NativeStreamEvent>? _eventSub;
  int _opaqueSeq = 0;
  DateTime _nextCreateSlot = DateTime.fromMillisecondsSinceEpoch(0);
  int _maxHardwareDecoders = 8;

  /// Real hardware H.264 decoder instance limit queried from Android MediaCodecList / iOS VideoToolbox.
  int get maxHardwareDecoders => _maxHardwareDecoders;

  /// Reserve 1 hardware decoder slot for instant Solo view; remaining slots serve Grid tiles.
  int get maxGridHardwareStreams => (_maxHardwareDecoders - 1).clamp(3, 15);

  /// Returns true if a Grid tile can acquire a dedicated hardware H.264 decoder without spilling
  /// into slow, battery-draining CPU software decoding on budget devices.
  bool canAcquireGridHardwareStream(String siteId, String cameraId) {
    final key = '${siteId}_$cameraId';
    if (_streams.containsKey(key)) return true;
    return _streams.length < maxGridHardwareStreams;
  }

  Future<void> _loadHardwareDecoderLimit() async {
    _maxHardwareDecoders = await NativeStreamBridge.getMaxHardwareDecoders();
  }

  /// Lightly staggers concurrent stream creations (~45ms apart) so returning from Solo
  /// or opening a 10-camera grid never chokes MediaCodec or Blue Iris with simultaneous handshakes.
  Future<void> waitForCreateSlot() async {
    final now = DateTime.now();
    final scheduled = now.isAfter(_nextCreateSlot) ? now : _nextCreateSlot;
    _nextCreateSlot = scheduled.add(const Duration(milliseconds: 45));
    final delay = scheduled.difference(now);
    if (delay > Duration.zero) {
      await Future<void>.delayed(delay);
    }
  }

  bool wasPreviouslyLive(String siteId, String cameraId) =>
      _previouslyLiveKeys.contains('${siteId}_$cameraId');

  void _onNativeEvent(NativeStreamEvent ev) {
    for (final s in _streams.values) {
      if (s.handle?.streamId == ev.streamId) {
        s._handleEvent(ev);
        if (s.everLive) _previouslyLiveKeys.add(s.key);
        return;
      }
    }
  }

  PooledCameraStream acquire({
    required String siteId,
    required CameraInfo camera,
    required VoidCallback onAuthExpired,
  }) {
    final key = '${siteId}_${camera.id}';
    var stream = _streams[key];
    if (stream == null || stream.isDisposed) {
      _opaqueSeq++;
      stream = PooledCameraStream(
        key: key,
        opaqueId: 'm${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}_$_opaqueSeq',
        frameWidth: camera.width > 0 ? camera.width : 1280,
        frameHeight: camera.height > 0 ? camera.height : 720,
        isRecording: camera.isRecording,
      );
      _streams[key] = stream;
    }
    stream._attach(onAuthExpired);
    return stream;
  }

  void release(PooledCameraStream stream) {
    stream._detach((evicted) {
      if (_streams[evicted.key] == evicted) {
        _streams.remove(evicted.key);
      }
      evicted._disposeNow(callNative: true);
    });
  }

  /// Disposes every pooled decoder EXCEPT keys in `keepKeys` (e.g. keeps {prev, current, next}
  /// warm in Solo for 0ms instant swiping while keeping total decoders <= 3!).
  Future<void> disposeAllExceptKeys(Set<String> keepKeys) async {
    final toRemove = _streams.values.where((s) => !keepKeys.contains(s.key)).toList();
    for (final s in toRemove) {
      _streams.remove(s.key);
      s._disposeNow(callNative: true);
    }
  }

  Future<void> disposeAllExcept(String keepKey) => disposeAllExceptKeys({keepKey});

  Future<void> disposeAll() async {
    final all = _streams.values.toList();
    _streams.clear();
    _nextCreateSlot = DateTime.fromMillisecondsSinceEpoch(0);
    for (final s in all) {
      s._disposeNow(callNative: false);
    }
    await NativeStreamBridge.disposeAllStreams();
  }

  void shutdown() {
    _eventSub?.cancel();
    _eventSub = null;
  }
}

