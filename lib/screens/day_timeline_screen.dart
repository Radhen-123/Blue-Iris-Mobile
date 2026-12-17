import 'dart:async';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/camera_info.dart';
import '../models/timeline_models.dart';
import '../services/blue_iris_client.dart';
import '../services/native_stream_bridge.dart';

/// Compact, high-performance Day-Only Timeline Playback Screen (shared iOS & Android).
/// - Smooth zero-copy hardware decoding (`/time/{cam}`, 16px-aligned, zero dropped P-frames).
/// - Maximizes video area with a tight bottom deck (Date Picker + Ruler + Transport + Speed).
/// - Color-coded AI/Motion markers on the timeline (Person=Red, Motion=Blue, Vehicle=Amber, Animal=Green)
///   with subtle color legend dots (no cluttered filter buttons).
/// - Motion-Only auto-skip (default ON) jumps straight across empty gaps.
/// - Ultra-clean cinema Landscape HUD (tap video to show/hide).
class DayTimelineScreen extends StatefulWidget {
  final BlueIrisClient client;
  final CameraInfo camera;
  final bool isCellular;
  final int? initialUtcMs;

  const DayTimelineScreen({
    super.key,
    required this.client,
    required this.camera,
    required this.isCellular,
    this.initialUtcMs,
  });

  @override
  State<DayTimelineScreen> createState() => _DayTimelineScreenState();
}

class _DayTimelineScreenState extends State<DayTimelineScreen> {
  static const List<int> _speedChoices = [50, 100, 200, 400, 800];
  static const List<(int minutes, String label)> _rangeChoices = [
    (30, '30m'),
    (120, '2h'),
    (360, '6h'),
    (1440, '24h'),
  ];

  static const Color _colorPerson = Color(0xFFEF4444); // Red
  static const Color _colorMotion = Color(0xFF3B82F6); // Blue
  static const Color _colorVehicle = Color(0xFFF59E0B); // Amber

  final TransformationController _zoomController = TransformationController();
  final String _opaqueId = 'tl_${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';

  DateTime _selectedDay = _todayLocal();
  Set<DateTime> _recordedDates = const {};
  DayTimelineData _timeline = DayTimelineData.empty(_todayLocal());
  bool _loadingDay = true;

  NativeStreamHandle? _handle;
  StreamSubscription<NativeStreamEvent>? _eventSub;
  int _frameW = 1280;
  int _frameH = 720;
  String _streamStatus = 'Loading…';

  final ValueNotifier<int> _playheadNotifier = ValueNotifier<int>(DateTime.now().toUtc().millisecondsSinceEpoch);
  int get _playheadUtcMs => _playheadNotifier.value;
  set _playheadUtcMs(int v) => _playheadNotifier.value = v;
  int _windowMinutes = 1440; // Full 24h day view by default
  int _speedPct = 100;
  bool _isPlaying = true;
  bool _isDragging = false;
  bool _motionOnly = true;
  bool _audioEnabled = false; // Muted by default (1-tap speaker to unmute at 1x)

  bool _landscapeHudVisible = true;
  bool _savingSnapshot = false;
  bool _exportingClip = false;
  Timer? _hudHideTimer;
  DateTime _lastGapSkipAt = DateTime.fromMillisecondsSinceEpoch(0);

  static DateTime _todayLocal() {
    final n = DateTime.now();
    return DateTime(n.year, n.month, n.day);
  }

  @override
  void initState() {
    super.initState();
    _frameW = widget.camera.width > 0 ? widget.camera.width : 1280;
    _frameH = widget.camera.height > 0 ? widget.camera.height : 720;
    _eventSub = NativeStreamBridge.events.listen(_onNativeEvent);
    _loadCalendarDates();
    if (widget.initialUtcMs != null) {
      final dtLocal = DateTime.fromMillisecondsSinceEpoch(widget.initialUtcMs!, isUtc: true).toLocal();
      _selectedDay = DateTime(dtLocal.year, dtLocal.month, dtLocal.day);
      _loadDay(_selectedDay, overrideTargetUtcMs: widget.initialUtcMs);
    } else {
      _loadDay(_selectedDay);
    }
  }

  @override
  void dispose() {
    _hudHideTimer?.cancel();
    _eventSub?.cancel();
    _disposePlaybackStream();
    _playheadNotifier.dispose();
    _zoomController.dispose();
    super.dispose();
  }

  Future<void> _loadCalendarDates() async {
    final dates = await widget.client.getRecordedCalendarDates(widget.camera.id);
    if (mounted) setState(() => _recordedDates = dates);
  }

  void _scheduleLandscapeHudHide() {
    _hudHideTimer?.cancel();
    if (_isDragging) return;
    _hudHideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && !_isDragging) {
        setState(() => _landscapeHudVisible = false);
      }
    });
  }

  void _toggleLandscapeHud() {
    setState(() => _landscapeHudVisible = !_landscapeHudVisible);
    if (_landscapeHudVisible) _scheduleLandscapeHudHide();
  }

  void _onNativeEvent(NativeStreamEvent ev) {
    final h = _handle;
    if (h == null || ev.streamId != h.streamId || !mounted) return;
    if (ev.type == 'frameSize' && ev.width != null && ev.height != null && ev.width! >= 64 && ev.height! >= 64) {
      setState(() {
        _frameW = ev.width!;
        _frameH = ev.height!;
      });
    } else if (ev.type == 'status' && ev.statusText != null && ev.statusText != _streamStatus) {
      setState(() => _streamStatus = ev.statusText!);
    } else if (ev.type == 'frameUtc' && ev.frameUtcMs != null && !_isDragging) {
      final utc = ev.frameUtcMs!.clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
      if ((utc - _playheadUtcMs).abs() >= 150) {
        _playheadUtcMs = utc; // Always locked 100% to the real rendered Blue Iris output frame!
      }
      _skipNonMotionGapIfNeeded(utc);
    } else if (ev.type == 'eof') {
      // Blue Iris finished streaming this clip — advance to next event/segment if Skip Gaps is ON, else pause cleanly
      if (_motionOnly) {
        final nextEv = _findNextEventAfter(_playheadUtcMs + 3000);
        if (nextEv != null) {
          _seekToUtcMs(nextEv.utcMs, autoPlay: true);
          return;
        }
      }
      setState(() {
        _isPlaying = false;
        _streamStatus = 'End of clip';
      });
    }
  }

  TimelineEvent? _findNextEventAfter(int utcMs) {
    for (final e in _timeline.events) {
      if (e.utcMs > utcMs) return e;
    }
    return null;
  }

  /// Blue Iris's `&skipdeadair=1` only skips between separate BVR files — inside a combined BVR file
  /// it dims/freezes the video during non-motion gaps. When Skip Gaps is ON, jump cleanly across
  /// those non-motion gaps straight to Blue Iris's next recorded event.
  void _skipNonMotionGapIfNeeded(int renderedUtcMs) {
    if (!_motionOnly || !_isPlaying || _isDragging || _timeline.events.isEmpty) return;
    if (DateTime.now().difference(_lastGapSkipAt).inMilliseconds < 3000) return;

    // Keep playing verbatim through the entire motion event (small 1.2s tail grace so we never cut off
    // real footage while minimizing Blue Iris's dimmed pause before jumping to the next event).
    for (final ev in _timeline.events) {
      if (renderedUtcMs >= ev.utcMs - 5000 && renderedUtcMs <= ev.endUtcMs + 1200) {
        return;
      }
    }

    // We are in a dimmed non-motion gap — jump straight to the next event reported by Blue Iris!
    final nextEv = _findNextEventAfter(renderedUtcMs + 1000);
    if (nextEv != null) {
      _lastGapSkipAt = DateTime.now();
      _seekToUtcMs(nextEv.utcMs, autoPlay: true);
    }
  }

  Future<void> _loadDay(DateTime localDay, {int? overrideTargetUtcMs}) async {
    final cleanDay = DateTime(localDay.year, localDay.month, localDay.day);
    setState(() {
      _selectedDay = cleanDay;
      _loadingDay = true;
      _streamStatus = 'Loading timeline…';
    });

    final data = await widget.client.getDayTimeline(widget.camera.id, cleanDay);
    if (!mounted) return;

    int initialTarget;
    if (overrideTargetUtcMs != null) {
      initialTarget = overrideTargetUtcMs.clamp(data.dayStartUtcMs, data.dayEndUtcMs);
    } else if (data.events.isNotEmpty) {
      // Start directly on the latest real motion/AI event so we never land in empty pre-clip space ("No video")
      initialTarget = data.events.last.utcMs;
    } else if (data.segments.isNotEmpty) {
      initialTarget = data.segments.last.startUtcMs;
    } else {
      initialTarget = data.dayStartUtcMs + 12 * 3600 * 1000;
    }

    setState(() {
      _timeline = data;
      _loadingDay = false;
      _playheadUtcMs = initialTarget;
      _isPlaying = data.hasRecordings;
    });

    if (data.hasRecordings) {
      await _seekToUtcMs(initialTarget, autoPlay: true);
    } else {
      _disposePlaybackStream();
      setState(() => _streamStatus = 'No recordings on this day');
    }
  }

  Future<void> _seekToUtcMs(int utcMs, {bool? autoPlay}) async {
    final target = utcMs.clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
    final playing = autoPlay ?? _isPlaying;
    _lastGapSkipAt = DateTime.now();

    setState(() {
      _playheadUtcMs = target;
      _isPlaying = playing;
      _streamStatus = playing ? 'Seeking…' : 'Paused';
    });

    if (!playing) {
      _disposePlaybackStream();
      return;
    }

    final url = widget.client.buildTimelinePlaybackUrl(
      widget.camera,
      startUtcMs: target,
      speedPct: _speedPct,
      opaqueId: _opaqueId,
      isCellular: widget.isCellular,
      skipDeadAir: _motionOnly,
      enableAudio: _audioEnabled,
    );
    final fallbackJpeg = widget.client.buildTimelineJpegUrl(widget.camera, target);

    if (_handle != null) {
      await NativeStreamBridge.updateStream(
        streamId: _handle!.streamId,
        url: url,
        fallbackImageUrl: fallbackJpeg,
      );
      return;
    }

    final created = await NativeStreamBridge.createStream(
      url: url,
      fallbackImageUrl: fallbackJpeg,
      width: _frameW.clamp(320, 1280),
      height: _frameH.clamp(192, 720),
      userAgent: BlueIrisClient.browserUserAgent,
    );
    if (!mounted) {
      if (created != null) NativeStreamBridge.disposeStream(created.streamId);
      return;
    }
    setState(() => _handle = created);
  }

  void _disposePlaybackStream() {
    final h = _handle;
    _handle = null;
    if (h != null) NativeStreamBridge.disposeStream(h.streamId);
  }

  void _jumpEvent({required bool next}) {
    HapticFeedback.selectionClick();
    final list = _timeline.events;
    if (list.isEmpty) return;

    TimelineEvent? target;
    if (next) {
      for (final e in list) {
        if (e.utcMs > _playheadUtcMs + 3000) {
          target = e;
          break;
        }
      }
    } else {
      for (int i = list.length - 1; i >= 0; i--) {
        if (list[i].utcMs < _playheadUtcMs - 5000) {
          target = list[i];
          break;
        }
      }
    }
    if (target != null) {
      _seekToUtcMs(target.utcMs, autoPlay: true);
    }
  }

  void _togglePlayPause() {
    HapticFeedback.selectionClick();
    _seekToUtcMs(_playheadUtcMs, autoPlay: !_isPlaying);
  }

  void _toggleAudio() {
    HapticFeedback.selectionClick();
    setState(() => _audioEnabled = !_audioEnabled);
    if (_isPlaying && _speedPct == 100) {
      _seekToUtcMs(_playheadUtcMs, autoPlay: true);
    }
  }

  void _selectSpeed(int speedPct) {
    if (speedPct == _speedPct) return;
    HapticFeedback.selectionClick();
    setState(() => _speedPct = speedPct);
    if (_isPlaying) {
      _seekToUtcMs(_playheadUtcMs, autoPlay: true);
    }
  }

  Widget _buildSpeedDropdown({required bool isDark, required Color onSurface, required Color bg, required Color border, bool glass = false}) {
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      decoration: BoxDecoration(
        color: glass
            ? (_speedPct != 100 ? const Color(0xFFDC2626).withValues(alpha: 0.3) : const Color(0xCC141822))
            : (_speedPct != 100
                ? const Color(0xFFDC2626).withValues(alpha: isDark ? 0.25 : 0.14)
                : bg),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: _speedPct != 100 ? const Color(0xFFDC2626) : (glass ? const Color(0xFF333B4E) : border),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '${_formatSpeed(_speedPct)} ▾',
            style: TextStyle(
              color: glass
                  ? Colors.white
                  : (_speedPct != 100 ? const Color(0xFFDC2626) : onSurface),
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );

    if (isIos) {
      return GestureDetector(
        onTap: () {
          showCupertinoModalPopup<void>(
            context: context,
            builder: (ctx) => CupertinoActionSheet(
              title: const Text('Playback Speed'),
              actions: [
                for (final sp in _speedChoices)
                  CupertinoActionSheetAction(
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      _selectSpeed(sp);
                    },
                    child: Text(
                      sp == _speedPct ? '✓ ${_formatSpeed(sp)}' : _formatSpeed(sp),
                      style: TextStyle(
                        color: sp == _speedPct ? const Color(0xFFDC2626) : null,
                        fontWeight: sp == _speedPct ? FontWeight.w700 : FontWeight.w400,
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
        child: chip,
      );
    }

    return PopupMenuButton<int>(
      color: isDark ? const Color(0xFF141821) : Colors.white,
      onSelected: _selectSpeed,
      itemBuilder: (_) => [
        for (final sp in _speedChoices)
          PopupMenuItem<int>(
            value: sp,
            child: Row(
              children: [
                SizedBox(
                  width: 18,
                  child: sp == _speedPct
                      ? const Icon(Icons.check, size: 16, color: Color(0xFFDC2626))
                      : null,
                ),
                Text(
                  _formatSpeed(sp),
                  style: TextStyle(
                    color: sp == _speedPct ? const Color(0xFFDC2626) : onSurface,
                    fontWeight: sp == _speedPct ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
      ],
      child: chip,
    );
  }

  void _stepDay(int deltaDays) {
    final next = _selectedDay.add(Duration(days: deltaDays));
    if (next.isAfter(_todayLocal())) return;
    HapticFeedback.selectionClick();
    _loadDay(next);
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

  Future<void> _saveTimelineSnapshot() async {
    if (_savingSnapshot) return;
    HapticFeedback.selectionClick();
    setState(() => _savingSnapshot = true);
    try {
      final url = widget.client.buildTimelineJpegUrl(widget.camera, _playheadUtcMs);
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
        final safeName = widget.camera.name.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
        final fileName = '${safeName}_$_playheadUtcMs.jpg';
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

  Future<void> _exportCurrentClip() async {
    if (_exportingClip) return;
    HapticFeedback.selectionClick();
    setState(() => _exportingClip = true);
    _showToast('Exporting current clip…');

    File? tempFile;
    try {
      // Match the exact motion/AI event currently playing so we only export this clip
      TimelineEvent? currentEv;
      for (final ev in _timeline.events) {
        if (_playheadUtcMs >= ev.utcMs - 5000 && _playheadUtcMs <= ev.endUtcMs + 5000) {
          currentEv = ev;
          break;
        }
      }

      final exportUrl = await widget.client.buildCurrentClipExportUrl(
        widget.camera.id,
        targetUtcMs: _playheadUtcMs,
        eventStartUtcMs: currentEv?.utcMs,
        eventEndUtcMs: currentEv?.endUtcMs,
      );
      if (exportUrl == null) {
        _showToast('No recorded clip found at current time.');
        return;
      }

      final safeName = widget.camera.name.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
      final fileName = '${safeName}_clip_$_playheadUtcMs.mp4';
      tempFile = File('${Directory.systemTemp.path}${Platform.pathSeparator}$fileName');

      final http = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8)
        ..badCertificateCallback = (_, __, ___) => true;
      try {
        final req = await http.getUrl(Uri.parse(exportUrl)).timeout(const Duration(seconds: 8));
        req.headers.set(HttpHeaders.userAgentHeader, BlueIrisClient.browserUserAgent);
        final resp = await req.close().timeout(const Duration(seconds: 20));
        if (resp.statusCode != 200) {
          _showToast('Blue Iris rejected clip export (HTTP ${resp.statusCode}).');
          return;
        }
        final sink = tempFile.openWrite();
        try {
          await for (final chunk in resp.timeout(const Duration(seconds: 30))) {
            sink.add(chunk);
          }
          await sink.flush();
        } finally {
          await sink.close();
        }
      } finally {
        http.close(force: true);
      }

      if (!await tempFile.exists() || await tempFile.length() < 1024) {
        _showToast('Exported clip was empty.');
        return;
      }

      final saved = await NativeStreamBridge.saveVideoToGallery(
        filePath: tempFile.path,
        fileName: fileName,
      );
      _showToast(saved ? 'Clip saved to Photos' : 'Could not save clip to Photos');
    } catch (_) {
      _showToast('Clip export failed.');
    } finally {
      if (tempFile != null) {
        try {
          if (await tempFile.exists()) await tempFile.delete();
        } catch (_) {}
      }
      if (mounted) setState(() => _exportingClip = false);
    }
  }

  Widget _buildTimelineActionsMenu({
    required bool isDark,
    required bool isIos,
    required Color onSurface,
    bool glass = false,
  }) {
    return PopupMenuButton<String>(
      tooltip: 'Snapshot & Export',
      color: isDark || glass ? const Color(0xFF141821) : Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: isDark || glass ? const Color(0xFF2B3242) : const Color(0xFFE5E7EB),
        ),
      ),
      onSelected: (action) {
        if (action == 'snapshot') {
          _saveTimelineSnapshot();
        } else if (action == 'export') {
          _exportCurrentClip();
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem<String>(
          value: 'snapshot',
          height: 40,
          child: Row(
            children: [
              Icon(
                isIos ? CupertinoIcons.camera : Icons.camera_alt_outlined,
                color: glass ? Colors.white : onSurface,
                size: 18,
              ),
              const SizedBox(width: 10),
              Text(
                _savingSnapshot ? 'Saving Snapshot…' : 'Save Snapshot',
                style: TextStyle(color: glass ? Colors.white : onSurface, fontSize: 13.5),
              ),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: 'export',
          height: 40,
          child: Row(
            children: [
              Icon(
                isIos ? CupertinoIcons.share : Icons.download_rounded,
                color: glass ? Colors.white : onSurface,
                size: 18,
              ),
              const SizedBox(width: 10),
              Text(
                _exportingClip ? 'Exporting Clip…' : 'Export Current Clip',
                style: TextStyle(color: glass ? Colors.white : onSurface, fontSize: 13.5),
              ),
            ],
          ),
        ),
      ],
      child: Container(
        width: 30,
        height: 30,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: glass
              ? const Color(0xCC141822)
              : (isDark ? const Color(0xFF171B24) : const Color(0xFFF1F5F9)),
          border: Border.all(
            color: glass
                ? const Color(0xFF333B4E)
                : (isDark ? const Color(0xFF2B3242) : const Color(0xFFCBD5E1)),
          ),
        ),
        child: (_savingSnapshot || _exportingClip)
            ? Padding(
                padding: const EdgeInsets.all(7),
                child: CircularProgressIndicator(
                  strokeWidth: 1.8,
                  color: glass ? Colors.white : const Color(0xFFDC2626),
                ),
              )
            : Icon(
                isIos ? CupertinoIcons.ellipsis : Icons.more_horiz_rounded,
                color: glass ? Colors.white : onSurface,
                size: 17,
              ),
      ),
    );
  }

  Future<void> _openCalendarSheet() async {
    HapticFeedback.selectionClick();
    final picked = await showModalBottomSheet<DateTime>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _RecordedCalendarSheet(
        selectedDay: _selectedDay,
        recordedDates: _recordedDates,
      ),
    );
    if (picked != null && mounted) _loadDay(picked);
  }

  String _formatDateCompact(DateTime d) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final today = _todayLocal();
    if (d == today) return 'Today';
    if (d == today.subtract(const Duration(days: 1))) return 'Yesterday';
    return '${months[d.month - 1]} ${d.day}';
  }

  String _formatTimeOfDay(int utcMs) {
    final dt = DateTime.fromMillisecondsSinceEpoch(utcMs, isUtc: true).toLocal();
    final h12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final mm = dt.minute.toString().padLeft(2, '0');
    final ss = dt.second.toString().padLeft(2, '0');
    final ampm = dt.hour >= 12 ? 'PM' : 'AM';
    return '$h12:$mm:$ss $ampm';
  }

  String _formatFullTimestamp(int utcMs) {
    final dt = DateTime.fromMillisecondsSinceEpoch(utcMs, isUtc: true).toLocal();
    return '${dt.month}/${dt.day}/${dt.year}  ${_formatTimeOfDay(utcMs)}';
  }

  String _formatSpeed(int pct) => pct == 50 ? '0.5×' : '${pct ~/ 100}×';

  @override
  Widget build(BuildContext context) {
    return OrientationBuilder(
      builder: (context, orientation) {
        if (orientation == Orientation.landscape) {
          return _buildLandscapeView(context);
        }
        return _buildPortraitView(context);
      },
    );
  }

  /// Ultra-clean full-screen Landscape Playback:
  /// Tap video to show/hide sleek translucent top & bottom glass bars.
  Widget _buildLandscapeView(BuildContext context) {
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    final pad = MediaQuery.of(context).padding;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          _buildVideoCanvas(
            isIos: isIos,
            onSingleTap: _toggleLandscapeHud,
            showCornerBadges: !_landscapeHudVisible,
          ),

          // Slim Translucent Top Glass Bar
          if (_landscapeHudVisible)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Container(
                padding: EdgeInsets.fromLTRB(pad.left + 8, pad.top + 4, pad.right + 12, 8),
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
                      visualDensity: VisualDensity.compact,
                      icon: Icon(isIos ? CupertinoIcons.back : Icons.arrow_back, color: Colors.white, size: 20),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    Expanded(
                      child: ValueListenableBuilder<int>(
                        valueListenable: _playheadNotifier,
                        builder: (_, utcMs, __) => Text(
                          '${widget.camera.name}  •  ${_formatTimeOfDay(utcMs)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                    _glassChip(
                      label: _motionOnly ? 'Skip Gaps' : 'All Video',
                      active: _motionOnly,
                      activeColor: _colorMotion,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() => _motionOnly = !_motionOnly);
                        _seekToUtcMs(_playheadUtcMs, autoPlay: _isPlaying);
                        _scheduleLandscapeHudHide();
                      },
                    ),
                    const SizedBox(width: 6),
                    _glassChip(
                      label: _rangeChoices.firstWhere((e) => e.$1 == _windowMinutes).$2,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        final idx = _rangeChoices.indexWhere((e) => e.$1 == _windowMinutes);
                        setState(() => _windowMinutes = _rangeChoices[(idx + 1) % _rangeChoices.length].$1);
                        _scheduleLandscapeHudHide();
                      },
                    ),
                    const SizedBox(width: 6),
                    _buildTimelineActionsMenu(
                      isDark: true,
                      isIos: isIos,
                      onSurface: Colors.white,
                      glass: true,
                    ),
                  ],
                ),
              ),
            ),

          // Slim Translucent Bottom Glass Dock: 46px Ruler + Single Clean Row (Date | Transport | Speed)
          if (_landscapeHudVisible)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                padding: EdgeInsets.fromLTRB(pad.left + 14, 8, pad.right + 14, pad.bottom + 6),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [Color(0xEB05070B), Colors.transparent],
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      height: 48,
                      width: double.infinity,
                      child: _buildInteractiveRuler(isDark: true, compact: true),
                    ),
                    Row(
                      children: [
                        _glassChip(
                          icon: isIos ? CupertinoIcons.calendar : Icons.calendar_today_rounded,
                          label: _formatDateCompact(_selectedDay),
                          onTap: _openCalendarSheet,
                        ),
                        const Spacer(),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            _jumpEvent(next: false);
                            _scheduleLandscapeHudHide();
                          },
                          icon: const Icon(Icons.skip_previous_rounded, color: Colors.white, size: 22),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            _seekToUtcMs(_playheadUtcMs - 10000);
                            _scheduleLandscapeHudHide();
                          },
                          icon: const Icon(Icons.replay_10_rounded, color: Colors.white, size: 22),
                        ),
                        GestureDetector(
                          onTap: () {
                            _togglePlayPause();
                            _scheduleLandscapeHudHide();
                          },
                          child: Container(
                            width: 38,
                            height: 38,
                            margin: const EdgeInsets.symmetric(horizontal: 6),
                            decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0xFFDC2626)),
                            child: Icon(
                              _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 22,
                            ),
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            _seekToUtcMs(_playheadUtcMs + 10000);
                            _scheduleLandscapeHudHide();
                          },
                          icon: const Icon(Icons.forward_10_rounded, color: Colors.white, size: 22),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            _jumpEvent(next: true);
                            _scheduleLandscapeHudHide();
                          },
                          icon: const Icon(Icons.skip_next_rounded, color: Colors.white, size: 22),
                        ),
                        const Spacer(),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            _toggleAudio();
                            _scheduleLandscapeHudHide();
                          },
                          icon: Icon(
                            _audioEnabled ? Icons.volume_up_rounded : Icons.volume_off_rounded,
                            color: _audioEnabled ? const Color(0xFF10B981) : const Color(0xFF9CA3AF),
                            size: 20,
                          ),
                          tooltip: _audioEnabled ? 'Mute recorded audio' : 'Unmute recorded audio',
                        ),
                        const SizedBox(width: 4),
                        _buildSpeedDropdown(
                          isDark: true,
                          onSurface: Colors.white,
                          bg: const Color(0xCC141822),
                          border: const Color(0xFF333B4E),
                          glass: true,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Compact Portrait Day-Timeline:
  /// Slim 1-row top bar -> Huge Video Canvas -> Tight Bottom Deck (Ruler + Legend + Transport + Date Picker & Speed).
  Widget _buildPortraitView(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    final onSurface = theme.colorScheme.onSurface;
    final onSurfaceVariant = theme.colorScheme.onSurfaceVariant;
    final surfaceBg = isDark ? const Color(0xFF0C0E14) : Colors.white;
    final cardBg = isDark ? const Color(0xFF141822) : const Color(0xFFF1F5F9);
    final borderColor = isDark ? const Color(0xFF232938) : const Color(0xFFE2E8F0);
    final isToday = _selectedDay == _todayLocal();

    return Scaffold(
      backgroundColor: isDark ? const Color(0xFF090B10) : const Color(0xFFF3F4F6),
      body: SafeArea(
        child: Column(
          children: [
            // 1. Ultra-Slim Single-Row Header (< Live | Camera Name | Motion Only)
            Container(
              height: 48,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              decoration: BoxDecoration(
                color: surfaceBg,
                border: Border(bottom: BorderSide(color: borderColor, width: 0.8)),
              ),
              child: Row(
                children: [
                  TextButton.icon(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(
                      isIos ? CupertinoIcons.back : Icons.arrow_back,
                      size: 19,
                      color: isIos ? const Color(0xFF0284C7) : onSurface,
                    ),
                    label: Text(
                      'Live',
                      style: TextStyle(
                        color: isIos ? const Color(0xFF0284C7) : onSurface,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      widget.camera.name,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: onSurface, fontSize: 15, fontWeight: FontWeight.w700),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: GestureDetector(
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() => _motionOnly = !_motionOnly);
                        _seekToUtcMs(_playheadUtcMs, autoPlay: _isPlaying);
                      },
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 140),
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                        decoration: BoxDecoration(
                          color: _motionOnly
                              ? _colorMotion.withValues(alpha: isDark ? 0.24 : 0.14)
                              : cardBg,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: _motionOnly ? _colorMotion : borderColor),
                        ),
                        child: Text(
                          _motionOnly ? 'Skip Gaps' : 'All Video',
                          style: TextStyle(
                            color: _motionOnly ? _colorMotion : onSurfaceVariant,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: _buildTimelineActionsMenu(
                      isDark: isDark,
                      isIos: isIos,
                      onSurface: onSurface,
                    ),
                  ),
                ],
              ),
            ),

            // 2. Maximum-Area Uncropped Hardware Video Canvas
            Expanded(
              child: _buildVideoCanvas(isIos: isIos, onSingleTap: null, showCornerBadges: true),
            ),

            // 3. Compact Bottom Control Deck (takes minimal height, Date Picker right at bottom!)
            Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: surfaceBg,
                border: Border(top: BorderSide(color: borderColor, width: 0.8)),
              ),
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Row A: Current time + subtle color legend + 30m|2h|6h|24h range selector
                  Row(
                    children: [
                      ValueListenableBuilder<int>(
                        valueListenable: _playheadNotifier,
                        builder: (_, utcMs, __) => Text(
                          _formatTimeOfDay(utcMs),
                          style: TextStyle(color: onSurface, fontSize: 12.5, fontWeight: FontWeight.w700),
                        ),
                      ),
                      const SizedBox(width: 10),
                      _legendDot(_colorPerson, 'Person', onSurfaceVariant),
                      const SizedBox(width: 7),
                      _legendDot(_colorMotion, 'Motion', onSurfaceVariant),
                      const SizedBox(width: 7),
                      _legendDot(_colorVehicle, 'Car', onSurfaceVariant),
                      const Spacer(),
                      Container(
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          color: cardBg,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: borderColor),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final (mins, lbl) in _rangeChoices)
                              GestureDetector(
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  setState(() => _windowMinutes = mins);
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: _windowMinutes == mins ? const Color(0xFFDC2626) : Colors.transparent,
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    lbl,
                                    style: TextStyle(
                                      color: _windowMinutes == mins ? Colors.white : onSurfaceVariant,
                                      fontSize: 10.5,
                                      fontWeight: _windowMinutes == mins ? FontWeight.w700 : FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),

                  // Row B: Crisp 58px Interactive Day Ruler
                  SizedBox(
                    height: 58,
                    width: double.infinity,
                    child: _buildInteractiveRuler(isDark: isDark, compact: true),
                  ),
                  const SizedBox(height: 6),

                  // Row C: Transport Controls
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _jumpEvent(next: false),
                        icon: Icon(Icons.skip_previous_rounded, color: onSurface, size: 26),
                        tooltip: 'Previous motion',
                      ),
                      const SizedBox(width: 4),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _seekToUtcMs(_playheadUtcMs - 10000),
                        icon: Icon(Icons.replay_10_rounded, color: onSurface, size: 25),
                        tooltip: '-10s',
                      ),
                      const SizedBox(width: 10),
                      GestureDetector(
                        onTap: _togglePlayPause,
                        child: Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: const Color(0xFFDC2626),
                            boxShadow: [
                              BoxShadow(
                                color: const Color(0xFFDC2626).withValues(alpha: 0.3),
                                blurRadius: 8,
                              ),
                            ],
                          ),
                          child: Icon(
                            _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                            color: Colors.white,
                            size: 25,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _seekToUtcMs(_playheadUtcMs + 10000),
                        icon: Icon(Icons.forward_10_rounded, color: onSurface, size: 25),
                        tooltip: '+10s',
                      ),
                      const SizedBox(width: 4),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _jumpEvent(next: true),
                        icon: Icon(Icons.skip_next_rounded, color: onSurface, size: 26),
                        tooltip: 'Next motion',
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),

                  // Row D: Date Picker (< 📅 Dec 7 ▾ >) + Compact Speed Pill at Bottom
                  Row(
                    children: [
                      _iconCircleBtn(
                        icon: isIos ? CupertinoIcons.chevron_left : Icons.chevron_left,
                        color: onSurface,
                        bg: cardBg,
                        border: borderColor,
                        onTap: () => _stepDay(-1),
                      ),
                      const SizedBox(width: 6),
                      Material(
                        color: cardBg,
                        borderRadius: BorderRadius.circular(18),
                        child: InkWell(
                          onTap: _openCalendarSheet,
                          borderRadius: BorderRadius.circular(18),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(color: borderColor),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  isIos ? CupertinoIcons.calendar : Icons.calendar_today_rounded,
                                  size: 14,
                                  color: const Color(0xFFDC2626),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  _formatDateCompact(_selectedDay),
                                  style: TextStyle(color: onSurface, fontSize: 12.5, fontWeight: FontWeight.w600),
                                ),
                                Icon(
                                  isIos ? CupertinoIcons.chevron_down : Icons.arrow_drop_down,
                                  size: 15,
                                  color: onSurfaceVariant,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      _iconCircleBtn(
                        icon: isIos ? CupertinoIcons.chevron_right : Icons.chevron_right,
                        color: isToday ? onSurfaceVariant.withValues(alpha: 0.3) : onSurface,
                        bg: cardBg,
                        border: borderColor,
                        onTap: isToday ? null : () => _stepDay(1),
                      ),
                      const Spacer(),
                      // Recorded audio mute/unmute toggle
                      _iconCircleBtn(
                        icon: _audioEnabled ? Icons.volume_up_rounded : Icons.volume_off_rounded,
                        color: _audioEnabled ? const Color(0xFF10B981) : onSurfaceVariant,
                        bg: _audioEnabled
                            ? const Color(0xFF10B981).withValues(alpha: isDark ? 0.2 : 0.12)
                            : cardBg,
                        border: _audioEnabled ? const Color(0xFF10B981) : borderColor,
                        onTap: _toggleAudio,
                      ),
                      const SizedBox(width: 8),
                      // Playback speed dropdown (0.5x / 1x / 2x / 4x / 8x)
                      _buildSpeedDropdown(
                        isDark: isDark,
                        onSurface: onSurface,
                        bg: cardBg,
                        border: borderColor,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _legendDot(Color color, String label, Color textColor) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(shape: BoxShape.circle, color: color),
        ),
        const SizedBox(width: 3),
        Text(label, style: TextStyle(color: textColor, fontSize: 10, fontWeight: FontWeight.w500)),
      ],
    );
  }

  Widget _buildVideoCanvas({
    required bool isIos,
    required VoidCallback? onSingleTap,
    required bool showCornerBadges,
  }) {
    return Container(
      color: Colors.black,
      width: double.infinity,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_handle != null)
            GestureDetector(
              onTap: onSingleTap,
              onDoubleTap: () {
                final cur = _zoomController.value.getMaxScaleOnAxis();
                if (cur > 1.1) {
                  _zoomController.value = Matrix4.identity();
                } else {
                  final sz = MediaQuery.of(context).size;
                  _zoomController.value = Matrix4.diagonal3Values(2.5, 2.5, 1.0)
                    ..setTranslationRaw((sz.width / 2) * -1.5, (sz.height * 0.25) * -1.5, 0.0);
                }
              },
              child: InteractiveViewer(
                transformationController: _zoomController,
                minScale: 1.0,
                maxScale: 8.0,
                child: RepaintBoundary(
                  child: FittedBox(
                    fit: BoxFit.contain,
                    child: SizedBox(
                      width: _frameW.toDouble(),
                      height: _frameH.toDouble(),
                      child: Texture(
                        textureId: _handle!.textureId,
                        filterQuality: FilterQuality.low,
                      ),
                    ),
                  ),
                ),
              ),
            )
          else if (onSingleTap != null)
            GestureDetector(onTap: onSingleTap, behavior: HitTestBehavior.opaque),

          if (showCornerBadges)
            Positioned(
              top: 8,
              left: 10,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xBF0B0E14),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: ValueListenableBuilder<int>(
                  valueListenable: _playheadNotifier,
                  builder: (_, utcMs, __) => Text(
                    _formatFullTimestamp(utcMs),
                    style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ),

          if (showCornerBadges)
            Positioned(
              top: 8,
              right: 10,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xBF0B0E14),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  _formatSpeed(_speedPct),
                  style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700),
                ),
              ),
            ),

          if (_loadingDay || _streamStatus != 'Live')
            Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  color: const Color(0xCC0D1017),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_loadingDay || (_isPlaying && _timeline.hasRecordings)) ...[
                      SizedBox(
                        width: 14,
                        height: 14,
                        child: isIos
                            ? const CupertinoActivityIndicator(radius: 7, color: Colors.white)
                            : const CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFDC2626)),
                      ),
                      const SizedBox(width: 9),
                    ],
                    Text(
                      _loadingDay ? 'Loading day timeline…' : _streamStatus,
                      style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildInteractiveRuler({required bool isDark, required bool compact}) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.clamp(1.0, 4000.0);
        final isFullDay = _windowMinutes >= 1440;
        final windowMs = _windowMinutes * 60 * 1000;

        int utcFromTapX(double localX) {
          final frac = (localX / width).clamp(0.0, 1.0);
          if (isFullDay) {
            return _timeline.dayStartUtcMs +
                (frac * (_timeline.dayEndUtcMs - _timeline.dayStartUtcMs)).round();
          }
          final leftMs = _playheadUtcMs - windowMs ~/ 2;
          return (leftMs + (frac * windowMs).round())
              .clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) {
            HapticFeedback.selectionClick();
            _seekToUtcMs(utcFromTapX(details.localPosition.dx), autoPlay: true);
            if (compact) _scheduleLandscapeHudHide();
          },
          onHorizontalDragStart: (details) {
            _hudHideTimer?.cancel();
            _isDragging = true;
            if (isFullDay) _playheadUtcMs = utcFromTapX(details.localPosition.dx);
          },
          onHorizontalDragUpdate: (details) {
            if (isFullDay) {
              _playheadUtcMs = utcFromTapX(details.localPosition.dx);
            } else {
              final deltaMs = (-details.delta.dx / width * windowMs).round();
              _playheadUtcMs = (_playheadUtcMs + deltaMs)
                  .clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
            }
          },
          onHorizontalDragEnd: (_) {
            _isDragging = false;
            _seekToUtcMs(_playheadUtcMs, autoPlay: true);
            if (compact) _scheduleLandscapeHudHide();
          },
          child: RepaintBoundary(
            child: ValueListenableBuilder<int>(
              valueListenable: _playheadNotifier,
              builder: (_, utcMs, __) => CustomPaint(
                painter: _DayTimelinePainter(
                  timeline: _timeline,
                  playheadUtcMs: utcMs,
                  windowMs: windowMs,
                  isFullDay: isFullDay,
                  isDark: isDark,
                  compact: compact,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _glassChip({
    IconData? icon,
    required String label,
    bool active = false,
    Color activeColor = const Color(0xFFDC2626),
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: active ? activeColor.withValues(alpha: 0.3) : const Color(0xCC141822),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: active ? activeColor : const Color(0xFF333B4E)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 13, color: Colors.white),
              const SizedBox(width: 5),
            ],
            Text(
              label,
              style: const TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    );
  }

  Widget _iconCircleBtn({
    required IconData icon,
    required Color color,
    required Color bg,
    required Color border,
    required VoidCallback? onTap,
  }) {
    return Material(
      color: bg,
      shape: CircleBorder(side: BorderSide(color: border)),
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: SizedBox(width: 30, height: 30, child: Icon(icon, size: 17, color: color)),
      ),
    );
  }
}

/// Custom Calendar Bottom Sheet with amber dots on every date that has Blue Iris recordings.
class _RecordedCalendarSheet extends StatefulWidget {
  final DateTime selectedDay;
  final Set<DateTime> recordedDates;

  const _RecordedCalendarSheet({
    required this.selectedDay,
    required this.recordedDates,
  });

  @override
  State<_RecordedCalendarSheet> createState() => _RecordedCalendarSheetState();
}

class _RecordedCalendarSheetState extends State<_RecordedCalendarSheet> {
  late DateTime _visibleMonth;

  @override
  void initState() {
    super.initState();
    _visibleMonth = DateTime(widget.selectedDay.year, widget.selectedDay.month, 1);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final sheetBg = isDark ? const Color(0xFF11151E) : Colors.white;
    final onSurface = theme.colorScheme.onSurface;
    final onSurfaceVariant = theme.colorScheme.onSurfaceVariant;
    final borderColor = isDark ? const Color(0xFF242B3B) : const Color(0xFFE2E8F0);

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final daysInMonth = DateTime(_visibleMonth.year, _visibleMonth.month + 1, 0).day;
    final firstWeekday = _visibleMonth.weekday % 7;
    const months = [
      'January', 'February', 'March', 'April', 'May', 'June',
      'July', 'August', 'September', 'October', 'November', 'December',
    ];
    const weekdays = ['Su', 'Mo', 'Tu', 'We', 'Th', 'Fr', 'Sa'];

    final media = MediaQuery.of(context);
    final isLandscape = media.orientation == Orientation.landscape;

    return Align(
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: isLandscape ? 460 : double.infinity,
          maxHeight: media.size.height * 0.90,
        ),
        child: Container(
          decoration: BoxDecoration(
            color: sheetBg,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
            border: Border(top: BorderSide(color: borderColor)),
          ),
          child: SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(14, isLandscape ? 8 : 14, 14, isLandscape ? 10 : 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      IconButton(
                        visualDensity: isLandscape ? VisualDensity.compact : VisualDensity.standard,
                        icon: Icon(Icons.chevron_left, color: onSurface),
                        onPressed: () => setState(() {
                          _visibleMonth = DateTime(_visibleMonth.year, _visibleMonth.month - 1, 1);
                        }),
                      ),
                      Expanded(
                        child: Text(
                          '${months[_visibleMonth.month - 1]} ${_visibleMonth.year}',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: onSurface,
                            fontSize: isLandscape ? 14.5 : 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        visualDensity: isLandscape ? VisualDensity.compact : VisualDensity.standard,
                        icon: Icon(Icons.chevron_right, color: onSurface),
                        onPressed: (_visibleMonth.year == today.year && _visibleMonth.month >= today.month)
                            ? null
                            : () => setState(() {
                                  _visibleMonth = DateTime(_visibleMonth.year, _visibleMonth.month + 1, 1);
                                }),
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(today),
                        child: const Text('Today', style: TextStyle(color: Color(0xFFDC2626), fontWeight: FontWeight.w700)),
                      ),
                    ],
                  ),
                  SizedBox(height: isLandscape ? 2 : 6),
                  Row(
                    children: [
                      for (final wd in weekdays)
                        Expanded(
                          child: Center(
                            child: Text(
                              wd,
                              style: TextStyle(color: onSurfaceVariant, fontSize: 11, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ),
                    ],
                  ),
                  SizedBox(height: isLandscape ? 4 : 8),
                  GridView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 7,
                      mainAxisSpacing: isLandscape ? 3 : 4,
                      crossAxisSpacing: isLandscape ? 3 : 4,
                      childAspectRatio: isLandscape ? 1.85 : 1.0,
                    ),
                    itemCount: firstWeekday + daysInMonth,
                    itemBuilder: (context, idx) {
                      if (idx < firstWeekday) return const SizedBox.shrink();
                      final dayNum = idx - firstWeekday + 1;
                      final date = DateTime(_visibleMonth.year, _visibleMonth.month, dayNum);
                      final isFuture = date.isAfter(today);
                      final isSelected = date == widget.selectedDay;
                      final hasRec = widget.recordedDates.contains(date);

                      return GestureDetector(
                        onTap: isFuture ? null : () => Navigator.of(context).pop(date),
                        child: Container(
                          decoration: BoxDecoration(
                            color: isSelected
                                ? const Color(0xFFDC2626)
                                : hasRec
                                    ? const Color(0xFFF59E0B).withValues(alpha: isDark ? 0.16 : 0.14)
                                    : Colors.transparent,
                            borderRadius: BorderRadius.circular(8),
                            border: date == today && !isSelected
                                ? Border.all(color: onSurfaceVariant.withValues(alpha: 0.5))
                                : null,
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(
                                '$dayNum',
                                style: TextStyle(
                                  color: isSelected
                                      ? Colors.white
                                      : isFuture
                                          ? onSurfaceVariant.withValues(alpha: 0.3)
                                          : onSurface,
                                  fontSize: isLandscape ? 12 : 13.5,
                                  fontWeight: (isSelected || hasRec) ? FontWeight.w700 : FontWeight.w400,
                                ),
                              ),
                              if (hasRec)
                                Container(
                                  margin: EdgeInsets.only(top: isLandscape ? 1 : 2),
                                  width: isLandscape ? 4 : 5,
                                  height: isLandscape ? 4 : 5,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: isSelected ? Colors.white : const Color(0xFFF59E0B),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                  SizedBox(height: isLandscape ? 4 : 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0xFFF59E0B)),
                      ),
                      const SizedBox(width: 6),
                      Text('Dates with recorded footage', style: TextStyle(color: onSurfaceVariant, fontSize: 11)),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DayTimelinePainter extends CustomPainter {
  final DayTimelineData timeline;
  final int playheadUtcMs;
  final int windowMs;
  final bool isFullDay;
  final bool isDark;
  final bool compact;

  _DayTimelinePainter({
    required this.timeline,
    required this.playheadUtcMs,
    required this.windowMs,
    required this.isFullDay,
    required this.isDark,
    required this.compact,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final leftUtcMs = isFullDay ? timeline.dayStartUtcMs : (playheadUtcMs - windowMs ~/ 2);
    final rightUtcMs = isFullDay ? timeline.dayEndUtcMs : (playheadUtcMs + windowMs ~/ 2);
    final spanMs = (rightUtcMs - leftUtcMs).clamp(1, 24 * 3600 * 1000);

    double xFor(int utcMs) => ((utcMs - leftUtcMs) / spanMs) * size.width;

    final trackTop = compact ? 8.0 : 16.0;
    final trackHeight = compact ? 22.0 : 26.0;
    final trackRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, trackTop, size.width, trackHeight),
      const Radius.circular(6),
    );

    canvas.drawRRect(
      trackRect,
      Paint()..color = isDark ? const Color(0xFF161C28) : const Color(0xFFE2E8F0),
    );

    // Continuous recorded footage bars
    final segPaint = Paint()..color = isDark ? const Color(0xFF1E324F) : const Color(0xFFBFDBFE);
    canvas.save();
    canvas.clipRRect(trackRect);
    for (final seg in timeline.segments) {
      if (seg.endUtcMs < leftUtcMs || seg.startUtcMs > rightUtcMs) continue;
      final x1 = xFor(seg.startUtcMs).clamp(0.0, size.width);
      final x2 = xFor(seg.endUtcMs).clamp(0.0, size.width);
      if (x2 - x1 >= 1.0) {
        canvas.drawRect(Rect.fromLTWH(x1, trackTop, x2 - x1, trackHeight), segPaint);
      }
    }

    // Color-coded AI & Motion markers: Person=Red, Motion=Blue, Vehicle=Amber, Animal=Green
    for (final ev in timeline.events) {
      if (ev.utcMs < leftUtcMs || ev.utcMs > rightUtcMs) continue;
      final x1 = xFor(ev.utcMs);
      final x2 = xFor(ev.endUtcMs);
      final markerW = (x2 - x1).clamp(3.0, size.width);
      final color = switch (ev.kind) {
        TimelineEventKind.person => const Color(0xFFEF4444), // Red
        TimelineEventKind.vehicle => const Color(0xFFF59E0B), // Amber
        TimelineEventKind.animal => const Color(0xFF10B981), // Green
        TimelineEventKind.alert => const Color(0xFFEF4444), // Red
        TimelineEventKind.motion => const Color(0xFF3B82F6), // Blue
      };
      canvas.drawRect(
        Rect.fromLTWH(x1, trackTop, markerW, trackHeight),
        Paint()..color = color,
      );
    }
    canvas.restore();

    final tickPaint = Paint()
      ..color = isDark ? const Color(0xFF3B4354) : const Color(0xFF94A3B8)
      ..strokeWidth = 1.0;

    final stepMin = isFullDay
        ? 240
        : windowMs <= 30 * 60 * 1000
            ? 5
            : windowMs <= 120 * 60 * 1000
                ? 30
                : 60;
    final stepMs = stepMin * 60 * 1000;
    final firstTickMs = isFullDay ? timeline.dayStartUtcMs : (((leftUtcMs ~/ stepMs) + 1) * stepMs);

    for (int t = firstTickMs; t <= rightUtcMs; t += stepMs) {
      final x = xFor(t);
      if (x < 6 || x > size.width - 6) continue;
      canvas.drawLine(Offset(x, trackTop - 4), Offset(x, trackTop - 1), tickPaint);
      canvas.drawLine(Offset(x, trackTop + trackHeight + 1), Offset(x, trackTop + trackHeight + 4), tickPaint);

      final local = DateTime.fromMillisecondsSinceEpoch(t, isUtc: true).toLocal();
      final h12 = local.hour % 12 == 0 ? 12 : local.hour % 12;
      final mm = local.minute.toString().padLeft(2, '0');
      final ampm = local.hour >= 12 ? 'PM' : 'AM';
      final labelText = isFullDay ? '$h12$ampm' : '$h12:$mm $ampm';
      final tp = TextPainter(
        text: TextSpan(
          text: labelText,
          style: TextStyle(
            color: isDark ? const Color(0xFFD1D5DB) : const Color(0xFF64748B),
            fontSize: 9.5,
            fontWeight: FontWeight.w500,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset((x - tp.width / 2).clamp(0.0, size.width - tp.width), trackTop + trackHeight + 6));
    }

    final playheadX = isFullDay ? xFor(playheadUtcMs).clamp(2.0, size.width - 2.0) : size.width / 2;
    canvas.drawLine(
      Offset(playheadX, 2),
      Offset(playheadX, trackTop + trackHeight + 7),
      Paint()
        ..color = const Color(0xFFEF4444)
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _DayTimelinePainter oldDelegate) {
    return oldDelegate.playheadUtcMs != playheadUtcMs ||
        oldDelegate.windowMs != windowMs ||
        oldDelegate.isFullDay != isFullDay ||
        oldDelegate.timeline != timeline ||
        oldDelegate.isDark != isDark ||
        oldDelegate.compact != compact;
  }
}
