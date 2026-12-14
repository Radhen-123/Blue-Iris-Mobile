import 'dart:async';
import 'package:flutter/material.dart';
import 'package:visibility_detector/visibility_detector.dart';
import '../models/camera_info.dart';
import '../services/blue_iris_client.dart';
import '../services/native_stream_bridge.dart';

/// Zero-copy GPU-rendered live camera tile.
/// - Never crops video (uses `FittedBox(fit: BoxFit.contain)` with exact live frame dimensions).
/// - Viewport-lazy: automatically releases hardware decoder when scrolled off-screen.
class LiveCameraTile extends StatefulWidget {
  final BlueIrisClient client;
  final CameraInfo camera;
  final VideoQuality quality;
  final bool isGrid;
  final bool isCellular;
  final bool isAppActive;
  final int streamEpoch;
  final AiAlertInfo? aiAlert;
  final VoidCallback onTap;
  final VoidCallback onAuthExpired;

  const LiveCameraTile({
    super.key,
    required this.client,
    required this.camera,
    required this.quality,
    required this.isGrid,
    required this.isCellular,
    required this.isAppActive,
    required this.streamEpoch,
    this.aiAlert,
    required this.onTap,
    required this.onAuthExpired,
  });

  @override
  State<LiveCameraTile> createState() => _LiveCameraTileState();
}

class _LiveCameraTileState extends State<LiveCameraTile> {
  final String _opaqueId = 'm${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';
  NativeStreamHandle? _handle;
  StreamSubscription<NativeStreamEvent>? _eventSub;
  Timer? _hideReleaseTimer;

  bool _isVisibleOnScreen = true;
  bool _starting = false;
  int _frameW = 0;
  int _frameH = 0;
  bool _isRecording = false;
  bool _isMotion = false;
  bool _isTriggered = false;
  String _statusText = 'Connecting…';

  @override
  void initState() {
    super.initState();
    _isRecording = widget.camera.isRecording;
    _frameW = widget.camera.width > 0 ? widget.camera.width : 1280;
    _frameH = widget.camera.height > 0 ? widget.camera.height : 720;

    _eventSub = NativeStreamBridge.events.listen(_onNativeEvent);
    if (widget.isAppActive) {
      _startOrUpdateStream();
    }
  }

  @override
  void didUpdateWidget(covariant LiveCameraTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.isAppActive) {
      _disposeStream();
      return;
    }

    final needsRestart = oldWidget.camera.id != widget.camera.id ||
        oldWidget.quality != widget.quality ||
        oldWidget.isGrid != widget.isGrid ||
        oldWidget.isCellular != widget.isCellular ||
        oldWidget.streamEpoch != widget.streamEpoch ||
        (!oldWidget.isAppActive && widget.isAppActive);

    if (needsRestart && _isVisibleOnScreen) {
      _startOrUpdateStream();
    }
  }

  @override
  void dispose() {
    _hideReleaseTimer?.cancel();
    _eventSub?.cancel();
    _disposeStream();
    super.dispose();
  }

  void _onNativeEvent(NativeStreamEvent ev) {
    final handle = _handle;
    if (handle == null || ev.streamId != handle.streamId || !mounted) return;

    switch (ev.type) {
      case 'frameSize':
        if (ev.width != null && ev.height != null && ev.width! >= 64 && ev.height! >= 64) {
          if (ev.width != _frameW || ev.height != _frameH) {
            setState(() {
              _frameW = ev.width!;
              _frameH = ev.height!;
            });
          }
        }
      case 'telemetry':
        setState(() {
          _isRecording = ev.isRecording ?? _isRecording;
          _isMotion = ev.isMotion ?? false;
          _isTriggered = ev.isTriggered ?? false;
        });
      case 'status':
        if (ev.statusText != null && ev.statusText != _statusText) {
          setState(() => _statusText = ev.statusText!);
        }
      case 'authExpired':
        widget.onAuthExpired();
    }
  }

  Future<void> _startOrUpdateStream() async {
    if (!mounted || !widget.isAppActive || !_isVisibleOnScreen || !widget.client.isAuthenticated) {
      return;
    }

    final url = widget.client.buildRealtimeVideoUrl(
      widget.camera,
      quality: widget.quality,
      opaqueId: _opaqueId,
      isGrid: widget.isGrid,
      isCellular: widget.isCellular,
    );
    final fallbackUrl = widget.client.buildCompositorImageUrl(widget.camera);

    if (_handle != null) {
      await NativeStreamBridge.updateStream(
        streamId: _handle!.streamId,
        url: url,
        fallbackImageUrl: fallbackUrl,
      );
      return;
    }

    if (_starting) return;
    _starting = true;
    try {
      final created = await NativeStreamBridge.createStream(
        url: url,
        fallbackImageUrl: fallbackUrl,
        width: _frameW,
        height: _frameH,
        userAgent: BlueIrisClient.browserUserAgent,
      );
      if (!mounted || !widget.isAppActive || !_isVisibleOnScreen) {
        if (created != null) {
          NativeStreamBridge.disposeStream(created.streamId);
        }
        return;
      }
      setState(() => _handle = created);
    } finally {
      _starting = false;
    }
  }

  void _disposeStream() {
    final h = _handle;
    _handle = null;
    if (h != null) {
      NativeStreamBridge.disposeStream(h.streamId);
    }
  }

  void _onVisibilityChanged(VisibilityInfo info) {
    final visibleNow = info.visibleFraction > 0.08;
    if (visibleNow == _isVisibleOnScreen) return;
    _isVisibleOnScreen = visibleNow;

    _hideReleaseTimer?.cancel();
    if (visibleNow) {
      _startOrUpdateStream();
    } else {
      // Release hardware decoder quickly after scrolling off-screen to preserve SoC budget & battery
      _hideReleaseTimer = Timer(const Duration(milliseconds: 450), () {
        if (!_isVisibleOnScreen && mounted) {
          _disposeStream();
          setState(() => _statusText = 'Paused');
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasAlert = widget.aiAlert != null || _isTriggered || _isMotion;
    final borderColor = widget.aiAlert != null
        ? const Color(0xFFF59E0B)
        : _isTriggered
            ? const Color(0xFFEF4444)
            : _isMotion
                ? const Color(0xFF38BDF8)
                : const Color(0xFF1E2430);

    return VisibilityDetector(
      key: ValueKey('vis_${widget.camera.id}_${widget.isGrid}'),
      onVisibilityChanged: _onVisibilityChanged,
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          decoration: BoxDecoration(
            color: const Color(0xFF050608),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: borderColor, width: hasAlert ? 1.5 : 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Zero-copy native hardware GPU texture — NEVER cropped (BoxFit.contain)
              if (_handle != null)
                FittedBox(
                  fit: BoxFit.contain,
                  child: SizedBox(
                    width: _frameW.toDouble(),
                    height: _frameH.toDouble(),
                    child: Texture(
                      textureId: _handle!.textureId,
                      filterQuality: FilterQuality.medium,
                    ),
                  ),
                ),

              // Subtle connecting indicator until first frame renders
              if (_statusText != 'Live')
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
                          _statusText,
                          style: const TextStyle(color: Color(0xFFD1D5DB), fontSize: 11),
                        ),
                      ],
                    ),
                  ),
                ),

              // Top-left compact telemetry pills
              Positioned(
                top: 6,
                left: 6,
                right: 6,
                child: Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    if (widget.camera.isCycleStream)
                      _pill('⟳ Cycle', const Color(0xCC0F172A), const Color(0xFF38BDF8)),
                    if (_isRecording && !widget.camera.isCycleStream)
                      _pill('● REC', const Color(0xCC450A0A), const Color(0xFFEF4444)),
                    if (widget.aiAlert != null)
                      _pill(widget.aiAlert!.label, const Color(0xD992400E), const Color(0xFFF59E0B))
                    else if (_isTriggered)
                      _pill('Alert', const Color(0xD9991B1B), const Color(0xFFEF4444))
                    else if (_isMotion)
                      _pill('Motion', const Color(0xCC0369A1), const Color(0xFF38BDF8)),
                  ],
                ),
              ),

              // Bottom-left sleek camera name pill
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
                            color: _statusText == 'Live'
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
        border: Border.all(color: border.withValues(alpha: 0.75), width: 0.8),
      ),
      child: Text(
        text,
        style: const TextStyle(color: Colors.white, fontSize: 9.5, fontWeight: FontWeight.w700),
      ),
    );
  }
}

