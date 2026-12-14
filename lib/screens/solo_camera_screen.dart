import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/camera_info.dart';
import '../services/blue_iris_client.dart';
import '../widgets/live_camera_tile.dart';

/// Distraction-free Solo Full Screen live camera viewer.
/// - Never crops video (`BoxFit.contain`), supports Portrait & Landscape auto-rotate.
/// - Pinch-to-zoom (1.0x - 8.0x) & pan, swipe left/right between cameras when zoomed out.
/// - Manual quality selector pill (Auto / 4K / 1440p / 1080p / 720p / 480p / 360p).
/// - Auto-shown press-and-hold Hardware PTZ Control Pad when `camera.isPtzSupported == true`.
class SoloCameraScreen extends StatefulWidget {
  final String siteId;
  final BlueIrisClient client;
  final List<CameraInfo> cameras;
  final int initialIndex;
  final bool isCellular;
  final VoidCallback onAuthExpired;

  const SoloCameraScreen({
    super.key,
    required this.siteId,
    required this.client,
    required this.cameras,
    required this.initialIndex,
    required this.isCellular,
    required this.onAuthExpired,
  });

  @override
  State<SoloCameraScreen> createState() => _SoloCameraScreenState();
}

class _SoloCameraScreenState extends State<SoloCameraScreen> {
  late final PageController _pageController;
  final TransformationController _zoomController = TransformationController();
  late int _currentIndex;
  VideoQuality _selectedQuality = VideoQuality.auto;
  bool _hudVisible = true;
  bool _ptzOpen = false;
  bool _isZoomed = false;
  double _currentScale = 1.0;
  Timer? _hudTimer;
  int? _activePtzButton;

  CameraInfo get _currentCamera => widget.cameras[_currentIndex];

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex.clamp(0, widget.cameras.length - 1);
    _pageController = PageController(initialPage: _currentIndex);
    _zoomController.addListener(_onZoomChanged);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _scheduleHudHide();
  }

  @override
  void dispose() {
    _stopActivePtz();
    _hudTimer?.cancel();
    _zoomController.removeListener(_onZoomChanged);
    _zoomController.dispose();
    _pageController.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  void _onZoomChanged() {
    final scale = _zoomController.value.getMaxScaleOnAxis();
    final zoomed = scale > 1.05;
    if ((zoomed != _isZoomed || (scale - _currentScale).abs() > 0.05) && mounted) {
      setState(() {
        _isZoomed = zoomed;
        _currentScale = scale;
      });
    }
  }

  void _setZoomScale(double targetScale) {
    final clamped = targetScale.clamp(1.0, 8.0);
    if (clamped <= 1.02) {
      _zoomController.value = Matrix4.identity();
    } else {
      final size = MediaQuery.of(context).size;
      final dx = (size.width / 2) * (1 - clamped);
      final dy = (size.height / 2) * (1 - clamped);
      _zoomController.value = Matrix4.diagonal3Values(clamped, clamped, 1.0)
        ..setTranslationRaw(dx, dy, 0.0);
    }
    _scheduleHudHide();
  }

  void _toggleDoubleTapZoom() {
    if (_isZoomed) {
      _setZoomScale(1.0);
    } else {
      _setZoomScale(2.5);
    }
  }

  void _scheduleHudHide() {
    _hudTimer?.cancel();
    if (_ptzOpen) return;
    _hudTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && !_ptzOpen) {
        setState(() => _hudVisible = false);
      }
    });
  }

  void _toggleHud() {
    setState(() => _hudVisible = !_hudVisible);
    if (_hudVisible) _scheduleHudHide();
  }

  void _startPtzHold(int button) {
    _stopActivePtz();
    _activePtzButton = button;
    widget.client.sendPtzCommand(_currentCamera.id, button, upDown: 1);
  }

  void _stopActivePtz() {
    final btn = _activePtzButton;
    _activePtzButton = null;
    if (btn != null) {
      widget.client.sendPtzCommand(_currentCamera.id, btn, upDown: 2);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cam = _currentCamera;
    final qualityOptions = cam.supportedSoloQualities;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          PageView.builder(
            controller: _pageController,
            physics: _isZoomed ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
            itemCount: widget.cameras.length,
            onPageChanged: (idx) {
              _stopActivePtz();
              _zoomController.value = Matrix4.identity();
              setState(() {
                _currentIndex = idx;
                _selectedQuality = VideoQuality.auto;
                if (!widget.cameras[idx].isPtzSupported) _ptzOpen = false;
              });
            },
            itemBuilder: (context, idx) {
              final pageCam = widget.cameras[idx];
              return GestureDetector(
                onTap: _toggleHud,
                onDoubleTap: _toggleDoubleTapZoom,
                child: InteractiveViewer(
                  transformationController: _zoomController,
                  minScale: 1.0,
                  maxScale: 8.0,
                  child: LiveCameraTile(
                    key: ValueKey('solo_${widget.siteId}_${pageCam.id}'),
                    siteId: widget.siteId,
                    client: widget.client,
                    camera: pageCam,
                    quality: idx == _currentIndex ? _selectedQuality : VideoQuality.auto,
                    isGrid: false,
                    isCellular: widget.isCellular,
                    isAppActive: idx == _currentIndex,
                    streamEpoch: 0,
                    showNameOverlay: false,
                    onTap: _toggleHud,
                    onAuthExpired: widget.onAuthExpired,
                  ),
                ),
              );
            },
          ),

          // Top HUD bar
          if (_hudVisible)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Container(
                padding: EdgeInsets.fromLTRB(8, MediaQuery.of(context).padding.top + 6, 10, 10),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0xCC000000), Colors.transparent],
                  ),
                ),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back_ios_new, color: Colors.white, size: 20),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            cam.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700),
                          ),
                          Text(
                            '${_currentIndex + 1} / ${widget.cameras.length}  •  ${_selectedQuality.label}',
                            style: const TextStyle(color: Color(0xFF9CA3AF), fontSize: 11),
                          ),
                        ],
                      ),
                    ),
                    if (_isZoomed)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: _hudChip('1× Reset', onTap: () => _zoomController.value = Matrix4.identity()),
                      ),
                    if (cam.isPtzSupported)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: _hudChip(
                          'PTZ',
                          active: _ptzOpen,
                          onTap: () {
                            setState(() {
                              _ptzOpen = !_ptzOpen;
                              if (!_ptzOpen) _stopActivePtz();
                            });
                            if (!_ptzOpen) _scheduleHudHide();
                          },
                        ),
                      ),
                    PopupMenuButton<VideoQuality>(
                      color: const Color(0xFF141821),
                      onSelected: (q) => setState(() => _selectedQuality = q),
                      itemBuilder: (_) => qualityOptions
                          .map((q) => PopupMenuItem(
                                value: q,
                                child: Text(
                                  q.label,
                                  style: TextStyle(
                                    color: q == _selectedQuality ? const Color(0xFFEF4444) : Colors.white,
                                    fontWeight: q == _selectedQuality ? FontWeight.w700 : FontWeight.w400,
                                  ),
                                ),
                              ))
                          .toList(),
                      child: _hudChip('${_selectedQuality.label} ▾'),
                    ),
                  ],
                ),
              ),
            ),

          // Bottom-left one-tap Digital Zoom controls (- / 1.0x / +) alongside pinch-to-zoom & double-tap
          if (_hudVisible)
            Positioned(
              left: 14,
              bottom: MediaQuery.of(context).padding.bottom + 18,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0xCC121620),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFF333A4A)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GestureDetector(
                      onTap: () => _setZoomScale(_currentScale - 0.75),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        child: Icon(Icons.zoom_out, color: Colors.white, size: 20),
                      ),
                    ),
                    GestureDetector(
                      onTap: () => _setZoomScale(1.0),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                        child: Text(
                          '${_currentScale.toStringAsFixed(1)}×',
                          style: TextStyle(
                            color: _isZoomed ? const Color(0xFF38BDF8) : Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                    GestureDetector(
                      onTap: () => _setZoomScale(_currentScale + 0.75),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        child: Icon(Icons.zoom_in, color: Colors.white, size: 20),
                      ),
                    ),
                  ],
                ),
              ),
            ),

          // Auto-shown Hardware PTZ Control Pad
          if (_ptzOpen && cam.isPtzSupported)
            Positioned(
              right: 14,
              bottom: MediaQuery.of(context).padding.bottom + 18,
              child: _buildPtzPad(),
            ),
        ],
      ),
    );
  }

  Widget _hudChip(String text, {bool active = false, VoidCallback? onTap}) {
    final child = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: active ? const Color(0xFF0284C7) : const Color(0xCC161A24),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: active ? const Color(0xFF38BDF8) : const Color(0xFF333A4A)),
      ),
      child: Text(
        text,
        style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600),
      ),
    );
    return onTap != null ? GestureDetector(onTap: onTap, child: child) : child;
  }

  Widget _buildPtzPad() {
    return Container(
      width: 176,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xE610131C),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0x6638BDF8)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Text('PTZ CONTROL', style: TextStyle(color: Color(0xFF38BDF8), fontSize: 10.5, fontWeight: FontWeight.w700)),
              const Spacer(),
              GestureDetector(
                onTap: () {
                  _stopActivePtz();
                  setState(() => _ptzOpen = false);
                  _scheduleHudHide();
                },
                child: const Icon(Icons.close, color: Color(0xFF9CA3AF), size: 18),
              ),
            ],
          ),
          const SizedBox(height: 8),
          GridView.count(
            crossAxisCount: 3,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 4,
            crossAxisSpacing: 4,
            children: [
              _ptzHoldBtn('↖', 7),
              _ptzHoldBtn('▲', 2),
              _ptzHoldBtn('↗', 8),
              _ptzHoldBtn('◀', 0),
              _ptzStepBtn('⌂', 4),
              _ptzHoldBtn('▶', 1),
              _ptzHoldBtn('↙', 9),
              _ptzHoldBtn('▼', 3),
              _ptzHoldBtn('↘', 10),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(child: _ptzHoldBtn('Zoom −', 6, height: 32)),
              const SizedBox(width: 4),
              Expanded(child: _ptzHoldBtn('Zoom +', 5, height: 32)),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              for (int p = 1; p <= 6; p++) ...[
                Expanded(child: _ptzStepBtn('$p', 100 + p, height: 28)),
                if (p < 6) const SizedBox(width: 3),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _ptzHoldBtn(String label, int code, {double height = 42}) {
    return GestureDetector(
      onTapDown: (_) => _startPtzHold(code),
      onTapUp: (_) => _stopActivePtz(),
      onTapCancel: _stopActivePtz,
      child: Container(
        height: height,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: const Color(0xFF1D2230),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: const Color(0xFF333B4E)),
        ),
        child: Text(label, style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
      ),
    );
  }

  Widget _ptzStepBtn(String label, int code, {double height = 42}) {
    return GestureDetector(
      onTap: () => widget.client.sendPtzCommand(_currentCamera.id, code, upDown: 0),
      child: Container(
        height: height,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: const Color(0xFF1D2230),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: const Color(0xFF333B4E)),
        ),
        child: Text(label, style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
      ),
    );
  }
}

