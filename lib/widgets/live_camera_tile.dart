import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:visibility_detector/visibility_detector.dart';
import '../models/camera_info.dart';
import '../services/blue_iris_client.dart';
import '../services/live_stream_pool.dart';
import '../services/snapshot_cache_service.dart';

/// Zero-copy GPU-rendered live camera tile backed by `LiveStreamPool`.
/// - Instant Grid <-> Full Screen handoff (shares the exact same live GPU textureId — 0ms!).
/// - Instant (<50ms) cold-start cached snapshot backdrop while first H.264 keyframe arrives.
/// - Smart hardware decoder budget: enforces device's true MediaCodec/VideoToolbox limit and
///   seamlessly uses lightweight JPEG refresh for overflow tiles on budget phones.
/// - Never crops video (`BoxFit.contain`), clean border-only Rec/Motion indicator, and
///   non-overlapping bottom camera label bar on Grid tiles.
class LiveCameraTile extends StatefulWidget {
  final String siteId;
  final BlueIrisClient client;
  final CameraInfo camera;
  final VideoQuality quality;
  final bool isGrid;
  final bool isCellular;
  final bool isAppActive;
  final int streamEpoch;
  final bool showNameOverlay;
  final bool suppressUrlUpdates;
  final bool enableAudio;
  final VoidCallback onTap;
  final VoidCallback onAuthExpired;

  const LiveCameraTile({
    super.key,
    required this.siteId,
    required this.client,
    required this.camera,
    required this.quality,
    required this.isGrid,
    required this.isCellular,
    required this.isAppActive,
    required this.streamEpoch,
    this.showNameOverlay = true,
    this.suppressUrlUpdates = false,
    this.enableAudio = false,
    required this.onTap,
    required this.onAuthExpired,
  });

  @override
  State<LiveCameraTile> createState() => _LiveCameraTileState();
}

class _LiveCameraTileState extends State<LiveCameraTile> {
  PooledCameraStream? _stream;
  Timer? _hideReleaseTimer;
  Timer? _connectingDelayTimer;
  Timer? _overflowPollTimer;
  Timer? _snapshotRefreshTimer;
  Uint8List? _snapshotBytes;
  bool _isVisibleOnScreen = true;
  bool _allowConnectingBadge = false;
  bool _isOverflowSnapshotMode = false;
  bool _overflowFetchBusy = false;

  @override
  void initState() {
    super.initState();
    _loadInitialSnapshot();
    _resetConnectingDelay();
    if (widget.isAppActive) {
      _attachAndEnsureStream();
    }
  }

  void _loadInitialSnapshot() {
    _snapshotBytes = SnapshotCacheService.instance.getMemoryCached(widget.siteId, widget.camera.id);
    if (_snapshotBytes == null) {
      final expectedSite = widget.siteId;
      final expectedCam = widget.camera.id;
      SnapshotCacheService.instance.loadCached(expectedSite, expectedCam).then((bytes) {
        if (!mounted || bytes == null) return;
        if (widget.siteId != expectedSite || widget.camera.id != expectedCam) return;
        setState(() => _snapshotBytes = bytes);
      });
    }
  }

  void _scheduleSnapshotCacheUpdate() {
    if (!widget.client.isAuthenticated) return;
    _snapshotRefreshTimer?.cancel();
    _snapshotRefreshTimer = Timer(const Duration(seconds: 2), () {
      if (!mounted || !widget.isAppActive || !widget.client.isAuthenticated) return;
      final snapUrl = widget.client.buildSnapshotCacheUrl(widget.camera, width: 420, quality: 58);
      SnapshotCacheService.instance.scheduleBackgroundRefresh(
        siteId: widget.siteId,
        cameraId: widget.camera.id,
        url: snapUrl,
        onUpdated: (bytes) {
          if (mounted) setState(() => _snapshotBytes = bytes);
        },
      );
    });
  }

  void _resetConnectingDelay() {
    _connectingDelayTimer?.cancel();
    final wasLive = LiveStreamPool.instance.wasPreviouslyLive(widget.siteId, widget.camera.id);
    // If we already have a cached snapshot or camera was previously live, suppress the
    // "Connecting..." spinner briefly so launches & Solo -> Grid returns feel instantaneous.
    final suppressInitially = wasLive || _snapshotBytes != null;
    _allowConnectingBadge = !suppressInitially;
    if (suppressInitially) {
      _connectingDelayTimer = Timer(const Duration(milliseconds: 3500), () {
        if (mounted && !_isOverflowSnapshotMode && (_stream?.statusText != 'Live')) {
          setState(() => _allowConnectingBadge = true);
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant LiveCameraTile oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (!widget.isAppActive) {
      _detachStream();
      _stopOverflowPolling();
      return;
    }

    final targetChanged = oldWidget.siteId != widget.siteId ||
        oldWidget.camera.id != widget.camera.id ||
        oldWidget.streamEpoch != widget.streamEpoch;

    if (targetChanged) {
      _detachStream();
      _stopOverflowPolling();
      _loadInitialSnapshot();
      _resetConnectingDelay();
      if (_isVisibleOnScreen) {
        _attachAndEnsureStream();
      }
      return;
    }

    final urlSettingsChanged = oldWidget.quality != widget.quality ||
        oldWidget.isGrid != widget.isGrid ||
        oldWidget.isCellular != widget.isCellular ||
        oldWidget.enableAudio != widget.enableAudio ||
        (!oldWidget.isAppActive && widget.isAppActive) ||
        (oldWidget.suppressUrlUpdates && !widget.suppressUrlUpdates);

    if (urlSettingsChanged && _isVisibleOnScreen) {
      if (oldWidget.suppressUrlUpdates && !widget.suppressUrlUpdates) {
        _resetConnectingDelay();
      }
      _attachAndEnsureStream();
    }
  }

  @override
  void dispose() {
    _connectingDelayTimer?.cancel();
    _hideReleaseTimer?.cancel();
    _snapshotRefreshTimer?.cancel();
    _stopOverflowPolling();
    _detachStream();
    super.dispose();
  }

  void _onStreamChanged() {
    if (!mounted) return;
    if (_stream?.statusText == 'Live') {
      _scheduleSnapshotCacheUpdate();
    }
    setState(() {});
  }

  void _attachAndEnsureStream() {
    if (!mounted || !widget.isAppActive || !_isVisibleOnScreen || !widget.client.isAuthenticated) {
      return;
    }

    if (_stream == null || _stream!.isDisposed) {
      // Enforce real chip hardware H.264 decoder limit on Grid tiles so budget devices
      // never spill into slow CPU software decoding or show black tiles.
      if (widget.isGrid &&
          !LiveStreamPool.instance.canAcquireGridHardwareStream(widget.siteId, widget.camera.id)) {
        _startOverflowPolling();
        return;
      }

      _stopOverflowPolling();
      final acquired = LiveStreamPool.instance.acquire(
        siteId: widget.siteId,
        camera: widget.camera,
        onAuthExpired: widget.onAuthExpired,
      );
      _stream = acquired;
      acquired.addListener(_onStreamChanged);
    }

    if (widget.suppressUrlUpdates) return;

    final stream = _stream!;
    final url = widget.client.buildRealtimeVideoUrl(
      widget.camera,
      quality: widget.quality,
      opaqueId: stream.opaqueId,
      isGrid: widget.isGrid,
      isCellular: widget.isCellular,
      enableAudio: widget.enableAudio,
    );
    final fallbackUrl = widget.client.buildCompositorImageUrl(widget.camera);

    stream.ensureStream(
      url: url,
      fallbackImageUrl: fallbackUrl,
      onAuthExpired: widget.onAuthExpired,
    );
  }

  void _startOverflowPolling() {
    if (_isOverflowSnapshotMode) return;
    _isOverflowSnapshotMode = true;
    _pollOverflowOnce();
    _overflowPollTimer?.cancel();
    _overflowPollTimer = Timer.periodic(const Duration(milliseconds: 850), (_) {
      if (!mounted || !widget.isAppActive || !_isVisibleOnScreen || widget.suppressUrlUpdates) return;
      // If a hardware decoder slot opened up (e.g. user scrolled), upgrade seamlessly to H.264!
      if (LiveStreamPool.instance.canAcquireGridHardwareStream(widget.siteId, widget.camera.id)) {
        _stopOverflowPolling();
        _attachAndEnsureStream();
        return;
      }
      _pollOverflowOnce();
    });
    if (mounted) setState(() {});
  }

  void _stopOverflowPolling() {
    _overflowPollTimer?.cancel();
    _overflowPollTimer = null;
    _isOverflowSnapshotMode = false;
  }

  Future<void> _pollOverflowOnce() async {
    if (_overflowFetchBusy || !widget.client.isAuthenticated) return;
    _overflowFetchBusy = true;
    try {
      final url = widget.client.buildSnapshotCacheUrl(widget.camera, width: 480, quality: 72);
      final bytes = await SnapshotCacheService.instance.fetchLiveSnapshot(
        siteId: widget.siteId,
        cameraId: widget.camera.id,
        url: url,
      );
      if (mounted && bytes != null) {
        setState(() => _snapshotBytes = bytes);
      }
    } finally {
      _overflowFetchBusy = false;
    }
  }

  void _detachStream() {
    final s = _stream;
    _stream = null;
    if (s != null) {
      s.removeListener(_onStreamChanged);
      LiveStreamPool.instance.release(s);
    }
  }

  void _onVisibilityChanged(VisibilityInfo info) {
    final visibleNow = info.visibleFraction > 0.08;
    if (visibleNow == _isVisibleOnScreen) return;
    _isVisibleOnScreen = visibleNow;

    _hideReleaseTimer?.cancel();
    if (visibleNow) {
      _attachAndEnsureStream();
    } else if (!widget.suppressUrlUpdates) {
      // Release hardware decoder when scrolled off-screen to preserve SoC budget & battery
      _hideReleaseTimer = Timer(const Duration(milliseconds: 450), () {
        if (!_isVisibleOnScreen && !widget.suppressUrlUpdates && mounted) {
          _stopOverflowPolling();
          _detachStream();
          setState(() {});
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final stream = _stream;
    final handle = stream?.handle;
    final frameW = stream?.frameWidth ?? (widget.camera.width > 0 ? widget.camera.width : 1280);
    final frameH = stream?.frameHeight ?? (widget.camera.height > 0 ? widget.camera.height : 720);
    final isLive = (stream?.statusText == 'Live') || (_isOverflowSnapshotMode && _snapshotBytes != null);
    final statusText = _isOverflowSnapshotMode
        ? (_snapshotBytes != null ? 'Live' : 'Connecting…')
        : (stream?.statusText ?? (_isVisibleOnScreen ? 'Connecting…' : 'Paused'));
    final isRecording = stream?.isRecording ?? widget.camera.isRecording;
    final isMotion = stream?.isMotion ?? false;
    final isTriggered = stream?.isTriggered ?? false;

    final hasMotionAlert = isMotion || isTriggered;
    final Color borderColor;
    final double borderWidth;
    if (hasMotionAlert) {
      borderColor = const Color(0xFFEF4444); // Bright Red on Motion / Alert
      borderWidth = 2.5;
    } else if (isRecording) {
      borderColor = const Color(0xFFDC2626); // Crisp Red on Recording
      borderWidth = 1.8;
    } else {
      borderColor = isDark ? const Color(0xFF1E2430) : const Color(0xFFD1D5DB);
      borderWidth = 1.0;
    }

    final showBottomBar = widget.showNameOverlay && widget.isGrid;

    final videoArea = Stack(
      fit: StackFit.expand,
      children: [
        // 1. Instant (<50ms) cached snapshot backdrop on cold start / site switch (or Smart Overflow JPEG)
        if (_snapshotBytes != null && (!isLive || _isOverflowSnapshotMode || handle == null))
          Image.memory(
            _snapshotBytes!,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            filterQuality: FilterQuality.low,
          ),

        // 2. Zero-copy native hardware GPU texture — NEVER cropped (BoxFit.contain)
        if (handle != null && !_isOverflowSnapshotMode)
          RepaintBoundary(
            child: FittedBox(
              fit: BoxFit.contain,
              child: SizedBox(
                width: frameW.toDouble(),
                height: frameH.toDouble(),
                child: Texture(
                  textureId: handle.textureId,
                  filterQuality: FilterQuality.low,
                ),
              ),
            ),
          ),

        // 3. Subtle connecting indicator ONLY when no snapshot is available or after grace period
        if (!isLive && _allowConnectingBadge)
          Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: const Color(0xBF0D0F13),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 11,
                    height: 11,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: Color(0xFFF59E0B),
                    ),
                  ),
                  const SizedBox(width: 7),
                  Text(
                    statusText,
                    style: const TextStyle(color: Color(0xFFD1D5DB), fontSize: 11),
                  ),
                ],
              ),
            ),
          ),
      ],
    );

    return VisibilityDetector(
      key: ValueKey('vis_${widget.siteId}_${widget.camera.id}_${widget.isGrid}_${widget.streamEpoch}'),
      onVisibilityChanged: _onVisibilityChanged,
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          decoration: BoxDecoration(
            color: const Color(0xFF050608),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: borderColor, width: borderWidth),
          ),
          clipBehavior: Clip.antiAlias,
          child: showBottomBar
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: videoArea),
                    Container(
                      height: 21,
                      padding: const EdgeInsets.symmetric(horizontal: 7),
                      color: isDark ? const Color(0xFF0E1118) : const Color(0xFFF8FAFC),
                      child: Row(
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: hasMotionAlert
                                  ? const Color(0xFFEF4444)
                                  : isLive
                                      ? const Color(0xFF10B981)
                                      : const Color(0xFFEAB308),
                            ),
                          ),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              widget.camera.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isDark ? const Color(0xFFE5E7EB) : const Color(0xFF111827),
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              : videoArea,
        ),
      ),
    );
  }
}
