import 'dart:async';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/camera_info.dart';
import '../services/blue_iris_client.dart';
import '../services/live_stream_pool.dart';
import '../services/native_stream_bridge.dart';
import '../widgets/live_camera_tile.dart';
import 'day_timeline_screen.dart';

/// Pro Solo Full Screen live camera viewer.
/// - Instant 0ms entry from Grid via `LiveStreamPool` (zero "Connecting..." flash).
/// - Clean top bar (Back, Camera Name, Timeline shortcut, Quality picker).
/// - Unclipped centered bottom pill bar (Speaker, Hold-to-Talk Mic, Zoom toggle, PTZ).
/// - Never crops video (`BoxFit.contain`), supports Portrait & Landscape auto-rotate.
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

  bool _audioListening = false;
  bool _talking = false;
  bool _talkPointerDown = false;
  bool _resumeAudioAfterTalk = false;
  bool _pausedPoolForTimeline = false;
  int _soloStreamEpoch = 0;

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
    // Keep ONLY {prev, current, next} warm (max 3 decoders) so swiping Left/Right is 0ms instant
    // while keeping Solo super light on CPU/RAM!
    _trimPoolToActiveWindow(_currentIndex);
  }

  void _trimPoolToActiveWindow(int centerIdx) {
    final keep = <String>{};
    for (int i = centerIdx - 1; i <= centerIdx + 1; i++) {
      if (i >= 0 && i < widget.cameras.length) {
        keep.add('${widget.siteId}_${widget.cameras[i].id}');
      }
    }
    LiveStreamPool.instance.disposeAllExceptKeys(keep);
  }

  void _goToAdjacentCamera(int delta) {
    final target = _currentIndex + delta;
    if (target < 0 || target >= widget.cameras.length) return;
    HapticFeedback.selectionClick();
    _pageController.animateToPage(
      target,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
    _scheduleHudHide();
  }

  @override
  void dispose() {
    _stopActivePtz();
    NativeStreamBridge.stopTalkback();
    NativeStreamBridge.stopAudioListen();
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
    if (_ptzOpen || _talking) return;
    _hudTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && !_ptzOpen && !_talking) {
        setState(() => _hudVisible = false);
      }
    });
  }

  void _toggleHud() {
    setState(() => _hudVisible = !_hudVisible);
    if (_hudVisible) _scheduleHudHide();
  }

  Future<void> _toggleAudioListen() async {
    HapticFeedback.selectionClick();
    if (_audioListening) {
      setState(() => _audioListening = false);
      await NativeStreamBridge.stopAudioListen();
    } else {
      final url = widget.client.buildAudioListenUrl(_currentCamera);
      setState(() => _audioListening = true);
      final ok = await NativeStreamBridge.startAudioListen(
        url: url,
        userAgent: BlueIrisClient.browserUserAgent,
      );
      if (!ok && mounted) setState(() => _audioListening = false);
    }
    _scheduleHudHide();
  }

  Future<void> _startTalkback() async {
    _talkPointerDown = true;
    if (_talking) return;
    HapticFeedback.mediumImpact();
    _hudTimer?.cancel();

    _resumeAudioAfterTalk = _audioListening;
    if (_audioListening) {
      await NativeStreamBridge.stopAudioListen();
    }

    if (!_talkPointerDown || !mounted) {
      await _restoreAudioIfNeeded();
      return;
    }

    setState(() => _talking = true);
    final url = widget.client.buildAudioTalkUrl(_currentCamera);
    final res = await NativeStreamBridge.startTalkback(
      url: url,
      userAgent: BlueIrisClient.browserUserAgent,
    );

    if (!mounted) return;
    // If the user released their finger while the permission dialog or native start was in flight,
    // stop immediately so Hold-to-Talk NEVER gets stuck in "Talking..."!
    if (!_talkPointerDown) {
      await _stopTalkback();
      return;
    }

    if (res != 'ok') {
      setState(() => _talking = false);
      if (res == 'denied') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Microphone permission is required for two-way talkback.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      await _restoreAudioIfNeeded();
    }
  }

  Future<void> _restoreAudioIfNeeded() async {
    if (_resumeAudioAfterTalk && mounted) {
      _resumeAudioAfterTalk = false;
      await NativeStreamBridge.startAudioListen(
        url: widget.client.buildAudioListenUrl(_currentCamera),
        userAgent: BlueIrisClient.browserUserAgent,
      );
    }
  }

  Future<void> _stopTalkback() async {
    _talkPointerDown = false;
    if (!_talking) return;
    HapticFeedback.lightImpact();
    setState(() => _talking = false);
    await NativeStreamBridge.stopTalkback();
    await _restoreAudioIfNeeded();
    _scheduleHudHide();
  }

  Future<void> _openDayTimeline() async {
    HapticFeedback.selectionClick();
    _stopActivePtz();
    await _stopTalkback();
    final wasListening = _audioListening;
    if (_audioListening) {
      setState(() => _audioListening = false);
      await NativeStreamBridge.stopAudioListen();
    }
    // Free background live decoders so Timeline Playback gets 100% CPU/GPU/bandwidth
    _pausedPoolForTimeline = true;
    await LiveStreamPool.instance.disposeAll();
    if (!mounted) return;

    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    if (!mounted) return;

    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DayTimelineScreen(
          client: widget.client,
          camera: _currentCamera,
          isCellular: widget.isCellular,
        ),
      ),
    );

    if (!mounted) return;
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    setState(() => _soloStreamEpoch++);
    if (wasListening) {
      setState(() => _audioListening = true);
      await NativeStreamBridge.startAudioListen(
        url: widget.client.buildAudioListenUrl(_currentCamera),
        userAgent: BlueIrisClient.browserUserAgent,
      );
    }
    _scheduleHudHide();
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
    final bottomInset = MediaQuery.of(context).padding.bottom;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          Navigator.of(context).pop(_pausedPoolForTimeline);
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            PageView.builder(
              controller: _pageController,
              allowImplicitScrolling: true,
              physics: _isZoomed ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
              itemCount: widget.cameras.length,
              onPageChanged: (idx) async {
                _stopActivePtz();
                await _stopTalkback();
                _zoomController.value = Matrix4.identity();
                setState(() {
                  _currentIndex = idx;
                  _selectedQuality = VideoQuality.auto;
                  if (!widget.cameras[idx].isPtzSupported) _ptzOpen = false;
                });
                _trimPoolToActiveWindow(idx);
                if (_audioListening) {
                  await NativeStreamBridge.startAudioListen(
                    url: widget.client.buildAudioListenUrl(widget.cameras[idx]),
                    userAgent: BlueIrisClient.browserUserAgent,
                  );
                }
              },
              itemBuilder: (context, idx) {
                final pageCam = widget.cameras[idx];
                final isCurrent = idx == _currentIndex;
                final isAdjacent = (idx - _currentIndex).abs() == 1;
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
                      quality: isCurrent ? _selectedQuality : VideoQuality.q360p,
                      isGrid: !isCurrent, // Adjacent ±1 cameras pre-warm at ultra-light 360p for 0ms swipe!
                      isCellular: widget.isCellular,
                      isAppActive: isCurrent || isAdjacent,
                      streamEpoch: _soloStreamEpoch,
                      showNameOverlay: false,
                      onTap: _toggleHud,
                      onAuthExpired: widget.onAuthExpired,
                    ),
                  ),
                );
              },
            ),

            // Top HUD bar: Back | Camera Name | Timeline | Quality
            if (_hudVisible || _talking)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: EdgeInsets.fromLTRB(6, MediaQuery.of(context).padding.top + 6, 10, 12),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xD9000000), Colors.transparent],
                    ),
                  ),
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back_ios_new, color: Colors.white, size: 20),
                        onPressed: () => Navigator.of(context).pop(_pausedPoolForTimeline),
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
                            Row(
                              children: [
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0xFF10B981)),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  '${_currentIndex + 1}/${widget.cameras.length} • ${_selectedQuality.label}${_audioListening ? ' • Audio' : ''}',
                                  style: const TextStyle(color: Color(0xFFD1D5DB), fontSize: 11),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      if (defaultTargetPlatform == TargetPlatform.iOS)
                        _hudChip(
                          '${_selectedQuality.label} ▾',
                          onTap: () {
                            showCupertinoModalPopup<void>(
                              context: context,
                              builder: (ctx) => CupertinoActionSheet(
                                title: const Text('Stream Quality'),
                                actions: [
                                  for (final q in qualityOptions)
                                    CupertinoActionSheetAction(
                                      onPressed: () {
                                        Navigator.of(ctx).pop();
                                        setState(() => _selectedQuality = q);
                                      },
                                      child: Text(
                                        q == _selectedQuality ? '✓ ${q.label}' : q.label,
                                        style: TextStyle(
                                          color: q == _selectedQuality ? const Color(0xFFEF4444) : null,
                                          fontWeight: q == _selectedQuality ? FontWeight.w700 : FontWeight.w400,
                                        ),
                                      ),
                                    ),
                                ],
                                cancelButton: CupertinoActionSheetAction(
                                  isDefaultAction: true,
                                  onPressed: () => Navigator.of(ctx).pop(),
                                  child: const Text('Cancel'),
                                ),
                              ),
                            );
                          },
                        )
                      else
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

            // Active Push-to-Talk banner
            if (_talking)
              Positioned(
                top: MediaQuery.of(context).padding.top + 62,
                left: 0,
                right: 0,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                    decoration: BoxDecoration(
                      color: const Color(0xE6DC2626),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: const Color(0xFFFCA5A5)),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.mic, color: Colors.white, size: 15),
                        SizedBox(width: 6),
                        Text(
                          'TALKING TO CAMERA…',
                          style: TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.w700, letterSpacing: 0.4),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

            // Center-Left & Center-Right Swipe Hint Arrows (appear & hide cleanly with the HUD)
            if (_hudVisible && !_isZoomed && widget.cameras.length > 1) ...[
              if (_currentIndex > 0)
                Positioned(
                  left: MediaQuery.of(context).padding.left + 10,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: GestureDetector(
                      onTap: () => _goToAdjacentCamera(-1),
                      child: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0x9910141D),
                          border: Border.all(color: const Color(0x55FFFFFF)),
                        ),
                        child: Icon(
                          defaultTargetPlatform == TargetPlatform.iOS
                              ? CupertinoIcons.chevron_left
                              : Icons.chevron_left_rounded,
                          color: Colors.white,
                          size: 24,
                        ),
                      ),
                    ),
                  ),
                ),
              if (_currentIndex < widget.cameras.length - 1)
                Positioned(
                  right: MediaQuery.of(context).padding.right + 10,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: GestureDetector(
                      onTap: () => _goToAdjacentCamera(1),
                      child: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0x9910141D),
                          border: Border.all(color: const Color(0x55FFFFFF)),
                        ),
                        child: Icon(
                          defaultTargetPlatform == TargetPlatform.iOS
                              ? CupertinoIcons.chevron_right
                              : Icons.chevron_right_rounded,
                          color: Colors.white,
                          size: 24,
                        ),
                      ),
                    ),
                  ),
                ),
            ],

            // Clean, Unclipped Floating Bottom Action Bar: Speaker | Hold to Talk | Timeline | PTZ
            if (_hudVisible || _talking)
              Positioned(
                left: 16,
                right: 16,
                bottom: bottomInset + 18,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    decoration: BoxDecoration(
                      color: const Color(0xD910141D),
                      borderRadius: BorderRadius.circular(28),
                      border: Border.all(color: const Color(0xFF2B3242)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _circleDockIcon(
                          icon: _audioListening ? Icons.volume_up_rounded : Icons.volume_off_rounded,
                          active: _audioListening,
                          activeColor: const Color(0xFF10B981),
                          tooltip: _audioListening ? 'Mute audio' : 'Listen to audio',
                          onTap: _toggleAudioListen,
                        ),
                        const SizedBox(width: 10),
                        Listener(
                          behavior: HitTestBehavior.opaque,
                          onPointerDown: (_) => _startTalkback(),
                          onPointerUp: (_) => _stopTalkback(),
                          onPointerCancel: (_) => _stopTalkback(),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 140),
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                            decoration: BoxDecoration(
                              color: _talking ? const Color(0xFFDC2626) : const Color(0xFF1E2433),
                              borderRadius: BorderRadius.circular(22),
                              border: Border.all(
                                color: _talking ? const Color(0xFFFCA5A5) : const Color(0xFF394257),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _talking ? Icons.mic : Icons.mic_none_rounded,
                                  color: Colors.white,
                                  size: 18,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  _talking ? 'Talking…' : 'Hold to Talk',
                                  style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w600),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        _circleDockIcon(
                          icon: defaultTargetPlatform == TargetPlatform.iOS
                              ? CupertinoIcons.clock
                              : Icons.history_rounded,
                          active: false,
                          activeColor: const Color(0xFFDC2626),
                          tooltip: 'Day Timeline Playback',
                          onTap: _openDayTimeline,
                        ),
                        if (cam.isPtzSupported) ...[
                          const SizedBox(width: 10),
                          _circleDockIcon(
                            icon: Icons.control_camera_rounded,
                            active: _ptzOpen,
                            activeColor: const Color(0xFF38BDF8),
                            tooltip: 'PTZ Controls',
                            onTap: () {
                              setState(() {
                                _ptzOpen = !_ptzOpen;
                                if (!_ptzOpen) _stopActivePtz();
                              });
                              if (!_ptzOpen) _scheduleHudHide();
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),

            // Auto-shown Hardware PTZ Control Pad
            if (_ptzOpen && cam.isPtzSupported)
              Positioned(
                right: 14,
                bottom: bottomInset + 78,
                child: _buildPtzPad(),
              ),
          ],
        ),
      ),
    );
  }

  Widget _circleDockIcon({
    required IconData icon,
    required bool active,
    required Color activeColor,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: active ? activeColor.withValues(alpha: 0.25) : const Color(0xFF1B202D),
            border: Border.all(color: active ? activeColor : const Color(0xFF333B4E)),
          ),
          child: Icon(icon, color: active ? activeColor : Colors.white, size: 19),
        ),
      ),
    );
  }

  Widget _hudChip(String text, {IconData? icon, bool active = false, VoidCallback? onTap}) {
    final child = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: active ? const Color(0xFF0284C7) : const Color(0xCC161A24),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: active ? const Color(0xFF38BDF8) : const Color(0xFF333A4A)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, color: Colors.white, size: 14),
            const SizedBox(width: 5),
          ],
          Text(
            text,
            style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ],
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
