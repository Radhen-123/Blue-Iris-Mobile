import 'dart:async';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/camera_info.dart';
import '../models/timeline_models.dart';
import '../services/blue_iris_client.dart';
import '../services/native_stream_bridge.dart';

enum _EventFilter { all, person, motion, vehicle }

/// Clean, high-performance Day-Only Timeline Playback Screen.
/// Single shared codebase for iOS & Android:
/// - Smoothly paced zero-copy hardware decoding (`/time/{cam}` with zero dropped P-frames).
/// - Motion-Only mode (default ON) automatically skips empty gaps straight to motion/AI footage.
/// - Dedicated clutter-free full-screen Landscape HUD (tap to show/hide) + spacious Portrait layout.
/// - Color-coded AI markers: Person = Red, Motion = Blue, Vehicle = Amber, Animal = Green.
class DayTimelineScreen extends StatefulWidget {
  final BlueIrisClient client;
  final CameraInfo camera;
  final bool isCellular;

  const DayTimelineScreen({
    super.key,
    required this.client,
    required this.camera,
    required this.isCellular,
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

  // Consistent AI & Motion color palette
  static const Color _colorPerson = Color(0xFFEF4444); // Red
  static const Color _colorMotion = Color(0xFF3B82F6); // Blue
  static const Color _colorVehicle = Color(0xFFF59E0B); // Amber
  static const Color _colorAnimal = Color(0xFF10B981); // Green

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

  int _playheadUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
  int _windowMinutes = 1440; // Default full 24h day view
  int _speedPct = 100;
  bool _isPlaying = true;
  bool _isDragging = false;
  bool _motionOnly = true; // Auto-skip dead air straight to motion/AI footage
  _EventFilter _filter = _EventFilter.all;

  // Landscape floating HUD auto-hide
  bool _landscapeHudVisible = true;
  Timer? _hudHideTimer;

  // Native frame timestamp sync + fallback clock + motion-skip debounce
  Timer? _clockTimer;
  DateTime _lastClockTick = DateTime.now();
  DateTime _lastNativeUtcAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastAutoSkipAt = DateTime.fromMillisecondsSinceEpoch(0);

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
    _clockTimer = Timer.periodic(const Duration(milliseconds: 250), (_) => _onClockTick());
    _loadCalendarDates();
    _loadDay(_selectedDay);
  }

  @override
  void dispose() {
    _hudHideTimer?.cancel();
    _clockTimer?.cancel();
    _eventSub?.cancel();
    _disposePlaybackStream();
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
      _lastNativeUtcAt = DateTime.now();
      if ((utc - _playheadUtcMs).abs() >= 250) {
        setState(() => _playheadUtcMs = utc);
      }
      _checkMotionOnlyAutoSkip(utc);
    }
  }

  void _onClockTick() {
    final now = DateTime.now();
    final dtMs = now.difference(_lastClockTick).inMilliseconds;
    _lastClockTick = now;

    if (!mounted || !_isPlaying || _isDragging || _streamStatus != 'Live') return;
    // Prefer authoritative native frameUtc; fall back to local clock only if no native tick for >700ms
    if (now.difference(_lastNativeUtcAt).inMilliseconds > 700) {
      final advance = (dtMs * (_speedPct / 100.0)).round();
      final next = (_playheadUtcMs + advance).clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
      if (next != _playheadUtcMs) {
        setState(() => _playheadUtcMs = next);
      }
      _checkMotionOnlyAutoSkip(next);
    }
  }

  /// When Motion-Only mode is enabled, automatically skip empty gaps between motion/AI events
  /// so playback moves seamlessly from one motion event to the next.
  void _checkMotionOnlyAutoSkip(int currentUtcMs) {
    if (!_motionOnly || !_isPlaying || _isDragging) return;
    final events = _filteredEvents;
    if (events.isEmpty) return;

    // Prevent rapid back-to-back auto-skips while a new seek is warming up
    if (DateTime.now().difference(_lastAutoSkipAt).inMilliseconds < 2500) return;

    const leadInMs = 3000;
    const tailPadMs = 3000;

    // Check if we're currently inside (or just approaching) any matching event
    for (final ev in events) {
      if (currentUtcMs >= ev.utcMs - leadInMs - 1000 && currentUtcMs <= ev.endUtcMs + tailPadMs) {
        return; // Inside active motion footage — keep playing smoothly!
      }
    }

    // We are in dead air — jump straight to the next motion/AI event!
    for (final ev in events) {
      if (ev.utcMs > currentUtcMs + 1000) {
        _lastAutoSkipAt = DateTime.now();
        _seekToUtcMs(ev.utcMs - 2000, autoPlay: true, snapToMotion: false);
        return;
      }
    }
  }

  /// Snaps a user-selected timestamp to the nearest matching motion/AI event when Motion-Only is ON.
  int _snapUtcIfMotionOnly(int utcMs) {
    if (!_motionOnly) return utcMs;
    final events = _filteredEvents;
    if (events.isEmpty) return utcMs;

    for (final ev in events) {
      if (utcMs >= ev.utcMs - 3000 && utcMs <= ev.endUtcMs + 3000) {
        return utcMs;
      }
    }
    TimelineEvent nearest = events.first;
    int bestDist = (nearest.utcMs - utcMs).abs();
    for (final ev in events) {
      final d = (ev.utcMs - utcMs).abs();
      if (d < bestDist) {
        bestDist = d;
        nearest = ev;
      }
    }
    return (nearest.utcMs - 2000).clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
  }

  Future<void> _loadDay(DateTime localDay) async {
    final cleanDay = DateTime(localDay.year, localDay.month, localDay.day);
    setState(() {
      _selectedDay = cleanDay;
      _loadingDay = true;
      _streamStatus = 'Loading timeline…';
    });

    final data = await widget.client.getDayTimeline(widget.camera.id, cleanDay);
    if (!mounted) return;

    int initialTarget;
    if (data.events.isNotEmpty) {
      initialTarget = (data.events.last.utcMs - 2500).clamp(data.dayStartUtcMs, data.dayEndUtcMs);
    } else if (data.latestRecordedUtcMs != null) {
      initialTarget = (data.latestRecordedUtcMs! - 15000).clamp(data.dayStartUtcMs, data.dayEndUtcMs);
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
      await _seekToUtcMs(initialTarget, autoPlay: true, snapToMotion: false);
    } else {
      _disposePlaybackStream();
      setState(() => _streamStatus = 'No recordings on this day');
    }
  }

  Future<void> _seekToUtcMs(int utcMs, {bool? autoPlay, bool snapToMotion = true}) async {
    final rawTarget = utcMs.clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
    final target = snapToMotion ? _snapUtcIfMotionOnly(rawTarget) : rawTarget;
    final playing = autoPlay ?? _isPlaying;
    _lastAutoSkipAt = DateTime.now();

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
      height: _frameH.clamp(180, 720),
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
    if (h != null) {
      NativeStreamBridge.disposeStream(h.streamId);
    }
  }

  List<TimelineEvent> get _filteredEvents {
    return _timeline.events.where((e) {
      switch (_filter) {
        case _EventFilter.all:
          return true;
        case _EventFilter.person:
          return e.kind == TimelineEventKind.person;
        case _EventFilter.motion:
          return e.kind == TimelineEventKind.motion || e.kind == TimelineEventKind.alert;
        case _EventFilter.vehicle:
          return e.kind == TimelineEventKind.vehicle;
      }
    }).toList();
  }

  void _jumpEvent({required bool next}) {
    HapticFeedback.selectionClick();
    final list = _filteredEvents;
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
      _seekToUtcMs(target.utcMs - 2000, autoPlay: true, snapToMotion: false);
    }
  }

  void _togglePlayPause() {
    HapticFeedback.selectionClick();
    _seekToUtcMs(_playheadUtcMs, autoPlay: !_isPlaying, snapToMotion: false);
  }

  void _changeSpeed(int speedPct) {
    if (speedPct == _speedPct) return;
    HapticFeedback.selectionClick();
    setState(() => _speedPct = speedPct);
    if (_isPlaying) {
      _seekToUtcMs(_playheadUtcMs, autoPlay: true, snapToMotion: false);
    }
  }

  void _stepDay(int deltaDays) {
    final next = _selectedDay.add(Duration(days: deltaDays));
    if (next.isAfter(_todayLocal())) return;
    HapticFeedback.selectionClick();
    _loadDay(next);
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
    if (picked != null && mounted) {
      _loadDay(picked);
    }
  }

  String _formatDateLabel(DateTime d, {bool compact = false}) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final today = _todayLocal();
    if (compact) {
      return d == today ? 'Today' : '${months[d.month - 1]} ${d.day}';
    }
    final suffix = d == today
        ? ' • Today'
        : d == today.subtract(const Duration(days: 1))
            ? ' • Yesterday'
            : '';
    return '${months[d.month - 1]} ${d.day}, ${d.year}$suffix';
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

  /// Cinema-grade full-screen Landscape Playback with auto-hiding translucent glass HUD (ZERO clutter!).
  Widget _buildLandscapeView(BuildContext context) {
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    final pad = MediaQuery.of(context).padding;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Edge-to-edge full-screen video (never cropped)
          _buildVideoCanvas(
            isIos: isIos,
            onSingleTap: _toggleLandscapeHud,
            showCornerBadges: !_landscapeHudVisible,
          ),

          // Translucent Top Glass Bar
          if (_landscapeHudVisible)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Container(
                padding: EdgeInsets.fromLTRB(pad.left + 8, pad.top + 6, pad.right + 12, 10),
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
                      icon: Icon(isIos ? CupertinoIcons.back : Icons.arrow_back, color: Colors.white, size: 20),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    Expanded(
                      child: Text(
                        '${widget.camera.name}  •  ${_formatTimeOfDay(_playheadUtcMs)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w700),
                      ),
                    ),
                    // Compact Date pill
                    _glassChip(
                      icon: isIos ? CupertinoIcons.calendar : Icons.calendar_today_rounded,
                      label: _formatDateLabel(_selectedDay, compact: true),
                      onTap: _openCalendarSheet,
                    ),
                    const SizedBox(width: 6),
                    // Motion-Only toggle pill
                    _glassChip(
                      label: _motionOnly ? 'Motion Only' : 'All Video',
                      active: _motionOnly,
                      activeColor: _colorMotion,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() => _motionOnly = !_motionOnly);
                        _seekToUtcMs(_playheadUtcMs, autoPlay: _isPlaying, snapToMotion: _motionOnly);
                        _scheduleLandscapeHudHide();
                      },
                    ),
                    const SizedBox(width: 6),
                    // Range cycle pill (24h / 6h / 2h / 30m)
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
                    // Speed cycle pill (0.5x..8x)
                    _glassChip(
                      label: _formatSpeed(_speedPct),
                      active: _speedPct != 100,
                      activeColor: const Color(0xFFDC2626),
                      onTap: () {
                        final idx = _speedChoices.indexOf(_speedPct);
                        _changeSpeed(_speedChoices[(idx + 1) % _speedChoices.length]);
                        _scheduleLandscapeHudHide();
                      },
                    ),
                  ],
                ),
              ),
            ),

          // Translucent Bottom Glass Scrubber + Single-Row Transport
          if (_landscapeHudVisible)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                padding: EdgeInsets.fromLTRB(pad.left + 16, 12, pad.right + 16, pad.bottom + 8),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [Color(0xE605070B), Colors.transparent],
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      height: 58,
                      width: double.infinity,
                      child: _buildInteractiveRuler(isDark: true, compact: true),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            _jumpEvent(next: false);
                            _scheduleLandscapeHudHide();
                          },
                          icon: const Icon(Icons.skip_previous_rounded, color: Colors.white, size: 24),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            _seekToUtcMs(_playheadUtcMs - 10000, snapToMotion: false);
                            _scheduleLandscapeHudHide();
                          },
                          icon: const Icon(Icons.replay_10_rounded, color: Colors.white, size: 24),
                        ),
                        const SizedBox(width: 8),
                        GestureDetector(
                          onTap: () {
                            _togglePlayPause();
                            _scheduleLandscapeHudHide();
                          },
                          child: Container(
                            width: 40,
                            height: 40,
                            decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0xFFDC2626)),
                            child: Icon(
                              _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 24,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            _seekToUtcMs(_playheadUtcMs + 10000, snapToMotion: false);
                            _scheduleLandscapeHudHide();
                          },
                          icon: const Icon(Icons.forward_10_rounded, color: Colors.white, size: 24),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            _jumpEvent(next: true);
                            _scheduleLandscapeHudHide();
                          },
                          icon: const Icon(Icons.skip_next_rounded, color: Colors.white, size: 24),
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

  /// Spacious, clean Portrait Day-Timeline Layout.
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
            // 1. Header + Date Picker Bar
            Container(
              padding: const EdgeInsets.fromLTRB(6, 4, 10, 10),
              decoration: BoxDecoration(
                color: surfaceBg,
                border: Border(bottom: BorderSide(color: borderColor, width: 0.8)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      TextButton.icon(
                        onPressed: () => Navigator.of(context).pop(),
                        icon: Icon(
                          isIos ? CupertinoIcons.back : Icons.arrow_back,
                          size: 20,
                          color: isIos ? const Color(0xFF0284C7) : onSurface,
                        ),
                        label: Text(
                          'Live',
                          style: TextStyle(
                            color: isIos ? const Color(0xFF0284C7) : onSurface,
                            fontSize: 14,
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
                          style: TextStyle(color: onSurface, fontSize: 15.5, fontWeight: FontWeight.w700),
                        ),
                      ),
                      // Motion-Only toggle right in the header
                      GestureDetector(
                        onTap: () {
                          HapticFeedback.selectionClick();
                          setState(() => _motionOnly = !_motionOnly);
                          _seekToUtcMs(_playheadUtcMs, autoPlay: _isPlaying, snapToMotion: _motionOnly);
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
                            _motionOnly ? 'Motion Only' : 'All Video',
                            style: TextStyle(
                              color: _motionOnly ? _colorMotion : onSurfaceVariant,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _iconCircleBtn(
                        icon: isIos ? CupertinoIcons.chevron_left : Icons.chevron_left,
                        color: onSurface,
                        bg: cardBg,
                        border: borderColor,
                        onTap: () => _stepDay(-1),
                      ),
                      const SizedBox(width: 8),
                      Material(
                        color: cardBg,
                        borderRadius: BorderRadius.circular(20),
                        child: InkWell(
                          onTap: _openCalendarSheet,
                          borderRadius: BorderRadius.circular(20),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(color: borderColor),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  isIos ? CupertinoIcons.calendar : Icons.calendar_today_rounded,
                                  size: 15,
                                  color: const Color(0xFFDC2626),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  _formatDateLabel(_selectedDay),
                                  style: TextStyle(color: onSurface, fontSize: 13, fontWeight: FontWeight.w600),
                                ),
                                const SizedBox(width: 4),
                                Icon(
                                  isIos ? CupertinoIcons.chevron_down : Icons.arrow_drop_down,
                                  size: 16,
                                  color: onSurfaceVariant,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _iconCircleBtn(
                        icon: isIos ? CupertinoIcons.chevron_right : Icons.chevron_right,
                        color: isToday ? onSurfaceVariant.withValues(alpha: 0.3) : onSurface,
                        bg: cardBg,
                        border: borderColor,
                        onTap: isToday ? null : () => _stepDay(1),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            // 2. Full-Width Never-Cropped Hardware Video Canvas
            Expanded(
              flex: 5,
              child: _buildVideoCanvas(isIos: isIos, onSingleTap: null, showCornerBadges: true),
            ),

            // 3. Clean Day-Only Timeline Panel
            Expanded(
              flex: 5,
              child: Container(
                width: double.infinity,
                color: surfaceBg,
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    // Playhead Time + Visible Time-Frame Selector (30m | 2h | 6h | 24h)
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: cardBg,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: borderColor),
                          ),
                          child: Text(
                            _formatTimeOfDay(_playheadUtcMs),
                            style: TextStyle(color: onSurface, fontSize: 12.5, fontWeight: FontWeight.w700),
                          ),
                        ),
                        const Spacer(),
                        Container(
                          padding: const EdgeInsets.all(2),
                          decoration: BoxDecoration(
                            color: cardBg,
                            borderRadius: BorderRadius.circular(10),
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
                                  child: AnimatedContainer(
                                    duration: const Duration(milliseconds: 140),
                                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: _windowMinutes == mins
                                          ? const Color(0xFFDC2626)
                                          : Colors.transparent,
                                      borderRadius: BorderRadius.circular(7),
                                    ),
                                    child: Text(
                                      lbl,
                                      style: TextStyle(
                                        color: _windowMinutes == mins ? Colors.white : onSurfaceVariant,
                                        fontSize: 11.5,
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

                    // Interactive 24h / Zoomed Ruler
                    SizedBox(
                      height: 76,
                      width: double.infinity,
                      child: _buildInteractiveRuler(isDark: isDark, compact: false),
                    ),

                    // Color-Coded AI Filter Pills (Person=Red, Motion=Blue, Vehicle=Amber)
                    Wrap(
                      spacing: 7,
                      children: [
                        _filterChip('All', _EventFilter.all, null, isDark, onSurface, borderColor),
                        _filterChip('Person', _EventFilter.person, _colorPerson, isDark, onSurface, borderColor),
                        _filterChip('Motion', _EventFilter.motion, _colorMotion, isDark, onSurface, borderColor),
                        _filterChip('Vehicle', _EventFilter.vehicle, _colorVehicle, isDark, onSurface, borderColor),
                      ],
                    ),

                    // Transport Controls
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          onPressed: () => _jumpEvent(next: false),
                          icon: Icon(Icons.skip_previous_rounded, color: onSurface, size: 28),
                          tooltip: 'Previous event',
                        ),
                        const SizedBox(width: 6),
                        IconButton(
                          onPressed: () => _seekToUtcMs(_playheadUtcMs - 10000, snapToMotion: false),
                          icon: Icon(Icons.replay_10_rounded, color: onSurface, size: 28),
                          tooltip: '-10s',
                        ),
                        const SizedBox(width: 10),
                        GestureDetector(
                          onTap: _togglePlayPause,
                          child: Container(
                            width: 52,
                            height: 52,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: const Color(0xFFDC2626),
                              boxShadow: [
                                BoxShadow(
                                  color: const Color(0xFFDC2626).withValues(alpha: 0.35),
                                  blurRadius: 12,
                                ),
                              ],
                            ),
                            child: Icon(
                              _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 28,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        IconButton(
                          onPressed: () => _seekToUtcMs(_playheadUtcMs + 10000, snapToMotion: false),
                          icon: Icon(Icons.forward_10_rounded, color: onSurface, size: 28),
                          tooltip: '+10s',
                        ),
                        const SizedBox(width: 6),
                        IconButton(
                          onPressed: () => _jumpEvent(next: true),
                          icon: Icon(Icons.skip_next_rounded, color: onSurface, size: 28),
                          tooltip: 'Next event',
                        ),
                      ],
                    ),

                    // Speed Selector Bar
                    Container(
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(
                        color: cardBg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: borderColor),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final sp in _speedChoices)
                            GestureDetector(
                              onTap: () => _changeSpeed(sp),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 140),
                                padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
                                decoration: BoxDecoration(
                                  color: sp == _speedPct ? const Color(0xFFDC2626) : Colors.transparent,
                                  borderRadius: BorderRadius.circular(7),
                                ),
                                child: Text(
                                  _formatSpeed(sp),
                                  style: TextStyle(
                                    color: sp == _speedPct ? Colors.white : onSurfaceVariant,
                                    fontSize: 12,
                                    fontWeight: sp == _speedPct ? FontWeight.w700 : FontWeight.w500,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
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
                child: FittedBox(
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
              ),
            )
          else if (onSingleTap != null)
            GestureDetector(onTap: onSingleTap, behavior: HitTestBehavior.opaque),

          if (showCornerBadges)
            Positioned(
              top: 10,
              left: 10,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0xBF0B0E14),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  _formatFullTimestamp(_playheadUtcMs),
                  style: const TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.w600),
                ),
              ),
            ),

          if (showCornerBadges)
            Positioned(
              top: 10,
              right: 10,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0xBF0B0E14),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  _formatSpeed(_speedPct),
                  style: const TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.w700),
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
            _seekToUtcMs(utcFromTapX(details.localPosition.dx), autoPlay: true, snapToMotion: _motionOnly);
            if (compact) _scheduleLandscapeHudHide();
          },
          onHorizontalDragStart: (details) {
            _hudHideTimer?.cancel();
            setState(() {
              _isDragging = true;
              if (isFullDay) {
                _playheadUtcMs = utcFromTapX(details.localPosition.dx);
              }
            });
          },
          onHorizontalDragUpdate: (details) {
            if (isFullDay) {
              setState(() => _playheadUtcMs = utcFromTapX(details.localPosition.dx));
            } else {
              final deltaMs = (-details.delta.dx / width * windowMs).round();
              final next = (_playheadUtcMs + deltaMs)
                  .clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
              setState(() => _playheadUtcMs = next);
            }
          },
          onHorizontalDragEnd: (_) {
            setState(() => _isDragging = false);
            _seekToUtcMs(_playheadUtcMs, autoPlay: true, snapToMotion: _motionOnly);
            if (compact) _scheduleLandscapeHudHide();
          },
          child: CustomPaint(
            painter: _DayTimelinePainter(
              timeline: _timeline,
              filteredEvents: _filteredEvents,
              playheadUtcMs: _playheadUtcMs,
              windowMs: windowMs,
              isFullDay: isFullDay,
              isDark: isDark,
              compact: compact,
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
        child: SizedBox(
          width: 34,
          height: 34,
          child: Icon(icon, size: 18, color: color),
        ),
      ),
    );
  }

  Widget _filterChip(
    String label,
    _EventFilter value,
    Color? dotColor,
    bool isDark,
    Color onSurface,
    Color borderColor,
  ) {
    final active = _filter == value;
    final accent = dotColor ?? const Color(0xFFDC2626);
    return GestureDetector(
      onTap: () {
        HapticFeedback.selectionClick();
        setState(() => _filter = value);
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: active
              ? accent.withValues(alpha: isDark ? 0.24 : 0.14)
              : (isDark ? const Color(0xFF151923) : const Color(0xFFF8FAFC)),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: active ? accent : borderColor),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (dotColor != null) ...[
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(shape: BoxShape.circle, color: dotColor),
              ),
              const SizedBox(width: 6),
            ],
            Text(
              label,
              style: TextStyle(
                color: active ? (isDark ? Colors.white : accent) : onSurface,
                fontSize: 12,
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ],
        ),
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

    return Container(
      decoration: BoxDecoration(
        color: sheetBg,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
        border: Border(top: BorderSide(color: borderColor)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  IconButton(
                    icon: Icon(Icons.chevron_left, color: onSurface),
                    onPressed: () => setState(() {
                      _visibleMonth = DateTime(_visibleMonth.year, _visibleMonth.month - 1, 1);
                    }),
                  ),
                  Expanded(
                    child: Text(
                      '${months[_visibleMonth.month - 1]} ${_visibleMonth.year}',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: onSurface, fontSize: 16, fontWeight: FontWeight.w700),
                    ),
                  ),
                  IconButton(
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
              const SizedBox(height: 6),
              Row(
                children: [
                  for (final wd in weekdays)
                    Expanded(
                      child: Center(
                        child: Text(
                          wd,
                          style: TextStyle(color: onSurfaceVariant, fontSize: 11.5, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 7,
                  mainAxisSpacing: 4,
                  crossAxisSpacing: 4,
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
                        borderRadius: BorderRadius.circular(10),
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
                              fontSize: 13.5,
                              fontWeight: (isSelected || hasRec) ? FontWeight.w700 : FontWeight.w400,
                            ),
                          ),
                          if (hasRec)
                            Container(
                              margin: const EdgeInsets.only(top: 2),
                              width: 5,
                              height: 5,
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
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0xFFF59E0B)),
                  ),
                  const SizedBox(width: 6),
                  Text('Dates with recorded footage', style: TextStyle(color: onSurfaceVariant, fontSize: 11.5)),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DayTimelinePainter extends CustomPainter {
  final DayTimelineData timeline;
  final List<TimelineEvent> filteredEvents;
  final int playheadUtcMs;
  final int windowMs;
  final bool isFullDay;
  final bool isDark;
  final bool compact;

  _DayTimelinePainter({
    required this.timeline,
    required this.filteredEvents,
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

    final trackTop = compact ? 10.0 : 18.0;
    final trackHeight = compact ? 22.0 : 28.0;
    final trackRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, trackTop, size.width, trackHeight),
      const Radius.circular(7),
    );

    canvas.drawRRect(
      trackRect,
      Paint()..color = isDark ? const Color(0xFF161C28) : const Color(0xFFE2E8F0),
    );

    // Continuous recorded footage bar (subtle slate blue)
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
    for (final ev in filteredEvents) {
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

    // Ruler ticks & time labels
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
      canvas.drawLine(Offset(x, trackTop - 5), Offset(x, trackTop - 1), tickPaint);
      canvas.drawLine(Offset(x, trackTop + trackHeight + 1), Offset(x, trackTop + trackHeight + 5), tickPaint);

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
            fontSize: 10,
            fontWeight: FontWeight.w500,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset((x - tp.width / 2).clamp(0.0, size.width - tp.width), trackTop + trackHeight + 7));
    }

    // Crisp Red playhead needle
    final playheadX = isFullDay ? xFor(playheadUtcMs).clamp(2.0, size.width - 2.0) : size.width / 2;
    canvas.drawLine(
      Offset(playheadX, 2),
      Offset(playheadX, trackTop + trackHeight + 8),
      Paint()
        ..color = const Color(0xFFEF4444)
        ..strokeWidth = 2.6
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _DayTimelinePainter oldDelegate) {
    return oldDelegate.playheadUtcMs != playheadUtcMs ||
        oldDelegate.windowMs != windowMs ||
        oldDelegate.isFullDay != isFullDay ||
        oldDelegate.timeline != timeline ||
        oldDelegate.filteredEvents.length != filteredEvents.length ||
        oldDelegate.isDark != isDark ||
        oldDelegate.compact != compact;
  }
}
