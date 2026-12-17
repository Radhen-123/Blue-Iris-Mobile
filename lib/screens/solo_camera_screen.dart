import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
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

  bool _savingSnapshot = false;
  bool _forceRecording = false;
  String _flashlightMode = 'auto'; // 'auto' | 'on' | 'off'
  Timer? _flashlightRevertTimer;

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
    _flashlightRevertTimer?.cancel();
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
    // Toggle embedded audio=1 directly on the live /video/{cam}/2.0 stream (lip-synced, works on AAC & PCM!)
    setState(() => _audioListening = !_audioListening);
    _scheduleHudHide();
  }

  Future<void> _startTalkback() async {
    _talkPointerDown = true;
    if (_talking) return;
    HapticFeedback.mediumImpact();
    _hudTimer?.cancel();

    _resumeAudioAfterTalk = _audioListening;
    if (_audioListening) {
      setState(() => _audioListening = false);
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
      setState(() => _audioListening = true);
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
    setState(() {
      _soloStreamEpoch++;
      if (wasListening) _audioListening = true;
    });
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

  void _showToast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg, style: const TextStyle(fontSize: 12.5)),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _saveSnapshot() async {
    if (_savingSnapshot) return;
    HapticFeedback.selectionClick();
    setState(() => _savingSnapshot = true);
    try {
      final url = widget.client.buildFullSnapshotUrl(_currentCamera);
      final http = HttpClient()
        ..connectionTimeout = const Duration(seconds: 6)
        ..badCertificateCallback = (_, __, ___) => true;
      try {
        final req = await http.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 6));
        req.headers.set(HttpHeaders.userAgentHeader, BlueIrisClient.browserUserAgent);
        final resp = await req.close().timeout(const Duration(seconds: 8));
        if (resp.statusCode != 200) {
          _showToast('Could not capture snapshot.');
          return;
        }
        final builder = BytesBuilder(copy: false);
        await for (final chunk in resp.timeout(const Duration(seconds: 8))) {
          builder.add(chunk);
        }
        final bytes = builder.takeBytes();
        if (bytes.length < 100) {
          _showToast('Snapshot was empty.');
          return;
        }
        final safeName = _currentCamera.name.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
        final fileName = '${safeName}_${DateTime.now().millisecondsSinceEpoch}.jpg';
        final saved = await NativeStreamBridge.saveImageToGallery(bytes: bytes, fileName: fileName);
        _showToast(saved ? 'Snapshot saved to Photos' : 'Could not save snapshot to Photos');
      } finally {
        http.close(force: true);
      }
    } catch (_) {
      _showToast('Failed to save snapshot.');
    } finally {
      if (mounted) setState(() => _savingSnapshot = false);
    }
  }

  Future<void> _toggleForceRecord() async {
    HapticFeedback.selectionClick();
    final target = !_forceRecording;
    final ok = await widget.client.setForceRecord(_currentCamera.id, enable: target);
    if (!mounted) return;
    if (ok) {
      setState(() => _forceRecording = target);
      _showToast(target ? 'Manual recording started' : 'Manual recording stopped');
    } else {
      _showToast('Blue Iris rejected force recording (check user permissions).');
    }
  }

  Future<void> _selectFlashlightMode(String mode) async {
    HapticFeedback.selectionClick();
    _flashlightRevertTimer?.cancel();
    final camId = _currentCamera.id;
    setState(() => _flashlightMode = mode);
    await widget.client.setFlashlightMode(camId, mode);

    if (mode == 'on' || mode == 'off') {
      _showToast('Flashlight ${mode.toUpperCase()} — returning to Auto in 10s');
      _flashlightRevertTimer = Timer(const Duration(seconds: 10), () async {
        await widget.client.setFlashlightMode(camId, 'auto');
        if (mounted && _currentCamera.id == camId) {
          setState(() => _flashlightMode = 'auto');
        }
      });
    } else {
      _showToast('Flashlight set to Auto');
    }
  }

  void _showFlashlightPicker() {
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    if (isIos) {
      showCupertinoModalPopup<void>(
        context: context,
        builder: (ctx) => CupertinoActionSheet(
          title: const Text('Camera Flashlight'),
          message: const Text('On / Off automatically reverts to Auto after 10 seconds.'),
          actions: [
            for (final opt in const [('on', 'On (10s)'), ('off', 'Off (10s)'), ('auto', 'Auto')])
              CupertinoActionSheetAction(
                onPressed: () {
                  Navigator.of(ctx).pop();
                  _selectFlashlightMode(opt.$1);
                },
                child: Text(
                  _flashlightMode == opt.$1 ? '✓ ${opt.$2}' : opt.$2,
                  style: TextStyle(
                    color: _flashlightMode == opt.$1 ? const Color(0xFFEF4444) : null,
                    fontWeight: _flashlightMode == opt.$1 ? FontWeight.w700 : FontWeight.w400,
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
      return;
    }

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF141821),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Camera Flashlight',
                style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 2),
              const Text(
                'On or Off automatically switches back to Auto after 10 seconds.',
                style: TextStyle(color: Color(0xFF9CA3AF), fontSize: 11.5),
              ),
              const SizedBox(height: 8),
              for (final opt in const [
                ('on', 'On', Icons.flashlight_on_rounded),
                ('off', 'Off', Icons.flashlight_off_rounded),
                ('auto', 'Auto', Icons.auto_mode_rounded),
              ])
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    opt.$3,
                    color: _flashlightMode == opt.$1 ? const Color(0xFFF59E0B) : Colors.white70,
                    size: 20,
                  ),
                  title: Text(
                    opt.$2,
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: _flashlightMode == opt.$1 ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                  trailing: _flashlightMode == opt.$1
                      ? const Icon(Icons.check_rounded, color: Color(0xFFF59E0B), size: 18)
                      : null,
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _selectFlashlightMode(opt.$1);
                  },
                ),
            ],
          ),
        ),
      ),
    );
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
                _flashlightRevertTimer?.cancel();
                await _stopTalkback();
                _zoomController.value = Matrix4.identity();
                setState(() {
                  _currentIndex = idx;
                  _selectedQuality = VideoQuality.auto;
                  _forceRecording = false;
                  _flashlightMode = 'auto';
                  if (!widget.cameras[idx].isPtzSupported) _ptzOpen = false;
                });
                _trimPoolToActiveWindow(idx);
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
                      enableAudio: isCurrent && _audioListening,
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
                      const SizedBox(width: 6),
                      PopupMenuButton<String>(
                        tooltip: 'Camera actions',
                        color: const Color(0xFF141821),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: const BorderSide(color: Color(0xFF2B3242)),
                        ),
                        onSelected: (action) {
                          switch (action) {
                            case 'snapshot':
                              _saveSnapshot();
                            case 'ptz':
                              setState(() {
                                _ptzOpen = !_ptzOpen;
                                if (!_ptzOpen) _stopActivePtz();
                              });
                              if (!_ptzOpen) _scheduleHudHide();
                            case 'record':
                              _toggleForceRecord();
                            case 'flashlight':
                              _showFlashlightPicker();
                          }
                        },
                        itemBuilder: (_) => [
                          PopupMenuItem<String>(
                            value: 'snapshot',
                            height: 40,
                            child: Row(
                              children: [
                                Icon(
                                  defaultTargetPlatform == TargetPlatform.iOS
                                      ? CupertinoIcons.camera
                                      : Icons.camera_alt_outlined,
                                  color: Colors.white,
                                  size: 18,
                                ),
                                const SizedBox(width: 10),
                                Text(
                                  _savingSnapshot ? 'Saving Snapshot…' : 'Save Snapshot',
                                  style: const TextStyle(color: Colors.white, fontSize: 13.5),
                                ),
                              ],
                            ),
                          ),
                          if (cam.isPtzSupported)
                            PopupMenuItem<String>(
                              value: 'ptz',
                              height: 40,
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.control_camera_rounded,
                                    color: _ptzOpen ? const Color(0xFF38BDF8) : Colors.white,
                                    size: 18,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(
                                    _ptzOpen ? 'Hide PTZ Controls' : 'PTZ Controls',
                                    style: TextStyle(
                                      color: _ptzOpen ? const Color(0xFF38BDF8) : Colors.white,
                                      fontSize: 13.5,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          PopupMenuItem<String>(
                            value: 'record',
                            height: 40,
                            child: Row(
                              children: [
                                Icon(
                                  Icons.fiber_manual_record_rounded,
                                  color: _forceRecording ? const Color(0xFFEF4444) : Colors.white,
                                  size: 18,
                                ),
                                const SizedBox(width: 10),
                                Text(
                                  _forceRecording ? 'Stop Force Record' : 'Force Record',
                                  style: TextStyle(
                                    color: _forceRecording ? const Color(0xFFEF4444) : Colors.white,
                                    fontSize: 13.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          PopupMenuItem<String>(
                            value: 'flashlight',
                            height: 40,
                            child: Row(
                              children: [
                                Icon(
                                  _flashlightMode == 'off'
                                      ? Icons.flashlight_off_rounded
                                      : Icons.flashlight_on_rounded,
                                  color: _flashlightMode == 'on' ? const Color(0xFFF59E0B) : Colors.white,
                                  size: 18,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    'Flashlight (${_flashlightMode[0].toUpperCase()}${_flashlightMode.substring(1)})',
                                    style: const TextStyle(color: Colors.white, fontSize: 13.5),
                                  ),
                                ),
                                const Icon(Icons.chevron_right_rounded, color: Color(0xFF9CA3AF), size: 18),
                              ],
                            ),
                          ),
                        ],
                        child: Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: const Color(0xCC161A24),
                            border: Border.all(color: const Color(0xFF333A4A)),
                          ),
                          child: Icon(
                            defaultTargetPlatform == TargetPlatform.iOS
                                ? CupertinoIcons.ellipsis
                                : Icons.more_horiz_rounded,
                            color: Colors.white,
                            size: 18,
                          ),
                        ),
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
      width: 204,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      decoration: BoxDecoration(
        color: const Color(0xEB0E121B),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0x5538BDF8), width: 1),
        boxShadow: const [
          BoxShadow(color: Color(0x88000000), blurRadius: 18, offset: Offset(0, 6)),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(Icons.control_camera_rounded, color: Color(0xFF38BDF8), size: 14),
              const SizedBox(width: 5),
              const Text(
                'PTZ',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.5,
                ),
              ),
              const Spacer(),
              GestureDetector(
                onTap: () {
                  _stopActivePtz();
                  setState(() => _ptzOpen = false);
                  _scheduleHudHide();
                },
                child: Container(
                  width: 24,
                  height: 24,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: Color(0xFF1E2433),
                  ),
                  child: const Icon(Icons.close_rounded, color: Color(0xFFD1D5DB), size: 15),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          // Modern circular joystick D-pad ring
          Container(
            width: 136,
            height: 136,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xFF171C28),
              border: Border.all(color: const Color(0xFF2D3548), width: 1.2),
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Positioned(top: 6, child: _ptzDirIcon(Icons.keyboard_arrow_up_rounded, 2)),
                Positioned(bottom: 6, child: _ptzDirIcon(Icons.keyboard_arrow_down_rounded, 3)),
                Positioned(left: 6, child: _ptzDirIcon(Icons.keyboard_arrow_left_rounded, 0)),
                Positioned(right: 6, child: _ptzDirIcon(Icons.keyboard_arrow_right_rounded, 1)),
                // Center Home button
                GestureDetector(
                  onTap: () {
                    HapticFeedback.selectionClick();
                    widget.client.sendPtzCommand(_currentCamera.id, 4, upDown: 0);
                  },
                  child: Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: const Color(0xFF232B3D),
                      border: Border.all(color: const Color(0x6638BDF8)),
                    ),
                    child: const Icon(Icons.home_rounded, color: Color(0xFF38BDF8), size: 20),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          // Sleek optical Zoom pill
          Container(
            height: 34,
            decoration: BoxDecoration(
              color: const Color(0xFF171C28),
              borderRadius: BorderRadius.circular(17),
              border: Border.all(color: const Color(0xFF2D3548)),
            ),
            child: Row(
              children: [
                Expanded(child: _ptzZoomHold(Icons.remove_rounded, 'Zoom', 6)),
                Container(width: 1, height: 18, color: const Color(0xFF2D3548)),
                Expanded(child: _ptzZoomHold(Icons.add_rounded, 'Zoom', 5)),
              ],
            ),
          ),
          const SizedBox(height: 8),
          // Scrollable Presets 1-8
          SizedBox(
            height: 28,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: 8,
              separatorBuilder: (_, __) => const SizedBox(width: 4),
              itemBuilder: (_, i) {
                final preset = i + 1;
                return GestureDetector(
                  onTap: () {
                    HapticFeedback.selectionClick();
                    widget.client.sendPtzCommand(_currentCamera.id, 100 + preset, upDown: 0);
                    _showToast('PTZ Preset $preset');
                  },
                  child: Container(
                    width: 28,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: const Color(0xFF1B2130),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFF333C52)),
                    ),
                    child: Text(
                      '$preset',
                      style: const TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.w600),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _ptzDirIcon(IconData icon, int code) {
    final active = _activePtzButton == code;
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) {
        HapticFeedback.selectionClick();
        setState(() => _startPtzHold(code));
      },
      onPointerUp: (_) => setState(_stopActivePtz),
      onPointerCancel: (_) => setState(_stopActivePtz),
      child: Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: active ? const Color(0x4438BDF8) : Colors.transparent,
        ),
        child: Icon(icon, color: active ? const Color(0xFF38BDF8) : Colors.white, size: 28),
      ),
    );
  }

  Widget _ptzZoomHold(IconData icon, String label, int code) {
    final active = _activePtzButton == code;
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) {
        HapticFeedback.selectionClick();
        setState(() => _startPtzHold(code));
      },
      onPointerUp: (_) => setState(_stopActivePtz),
      onPointerCancel: (_) => setState(_stopActivePtz),
      child: Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: active ? const Color(0xFF38BDF8) : Colors.white, size: 17),
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(
                color: active ? const Color(0xFF38BDF8) : const Color(0xFFD1D5DB),
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
