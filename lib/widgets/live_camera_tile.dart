import 'dart:async';
import 'package:flutter/material.dart';
import 'package:visibility_detector/visibility_detector.dart';
import '../models/camera_info.dart';
import '../services/blue_iris_client.dart';
import '../services/live_stream_pool.dart';

/// Zero-copy GPU-rendered live camera tile backed by `LiveStreamPool`.
/// - Instant Grid <-> Full Screen handoff (shares the exact same live GPU textureId — 0ms!).
/// - Never crops video (`FittedBox(fit: BoxFit.contain)` with exact live frame dimensions).
/// - Red border & live badges for Motion / Alert / Recording telemetry.
/// - Viewport-lazy: releases hardware decoder when scrolled off-screen.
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
  bool _isVisibleOnScreen = true;
  bool _allowConnectingBadge = false;

  @override
  void initState() {
    super.initState();
    _resetConnectingDelay();
    if (widget.isAppActive) {
      _attachAndEnsureStream();
    }
  }

  void _resetConnectingDelay() {
    _connectingDelayTimer?.cancel();
    final wasLive = LiveStreamPool.instance.wasPreviouslyLive(widget.siteId, widget.camera.id);
    // For cameras that were already live (e.g. returning from Solo to Grid), wait 3.5s before
    // showing the centered "Connecting..." pill so staggered re-locks feel completely seamless!
    _allowConnectingBadge = !wasLive;
    if (wasLive) {
      _connectingDelayTimer = Timer(const Duration(milliseconds: 3500), () {
        if (mounted && (_stream?.statusText != 'Live')) {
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
      return;
    }

    final targetChanged = oldWidget.siteId != widget.siteId ||
        oldWidget.camera.id != widget.camera.id ||
        oldWidget.streamEpoch != widget.streamEpoch;

    if (targetChanged) {
      _detachStream();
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
    _detachStream();
    super.dispose();
  }

  void _onStreamChanged() {
    if (mounted) setState(() {});
  }

  void _attachAndEnsureStream() {
    if (!mounted || !widget.isAppActive || !_isVisibleOnScreen || !widget.client.isAuthenticated) {
      return;
    }

    if (_stream == null || _stream!.isDisposed) {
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
    final statusText = stream?.statusText ?? (_isVisibleOnScreen ? 'Connecting…' : 'Paused');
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
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Zero-copy native hardware GPU texture — NEVER cropped (BoxFit.contain), bilinear GPU filter (no mipmap VRAM bloat)
              if (handle != null)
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

              // Subtle connecting indicator ONLY until first frame renders (delayed briefly on warm re-attach)
              if (statusText != 'Live' && _allowConnectingBadge)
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

              // Top-left REC pill
              if (isRecording)
                Positioned(
                  top: 6,
                  left: 6,
                  child: _pill('● REC', const Color(0xD97F1D1D), const Color(0xFFEF4444)),
                ),

              // Top-right MOTION / ALERT pill
              if (hasMotionAlert)
                Positioned(
                  top: 6,
                  right: 6,
                  child: _pill(
                    isTriggered ? 'ALERT' : 'MOTION',
                    const Color(0xE6B91C1C),
                    const Color(0xFFFCA5A5),
                  ),
                ),

              // Bottom-left sleek camera name pill (hidden in List View where details appear on the right)
              if (widget.showNameOverlay)
                Positioned(
                  left: 6,
                  bottom: 6,
                  right: 6,
                  child: Align(
                    alignment: Alignment.bottomLeft,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        color: const Color(0xB80A0C10),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: hasMotionAlert
                                  ? const Color(0xFFEF4444)
                                  : statusText == 'Live'
                                      ? const Color(0xFF10B981)
                                      : const Color(0xFFEAB308),
                            ),
                          ),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              widget.camera.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Color(0xFFF3F4F6),
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _pill(String text, Color bg, Color border) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: border.withValues(alpha: 0.85), width: 0.8),
      ),
      child: Text(
        text,
        style: const TextStyle(color: Colors.white, fontSize: 9.5, fontWeight: FontWeight.w700),
      ),
    );
  }
}
