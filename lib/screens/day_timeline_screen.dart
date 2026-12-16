import 'dart:async';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/camera_info.dart';
import '../models/timeline_models.dart';
import '../services/blue_iris_client.dart';
import '../services/native_stream_bridge.dart';

enum _EventFilter { all, motion, person, vehicle }

/// Clean, high-performance Day-Only Timeline Playback Screen.
/// Single shared codebase for iOS & Android using native zero-copy GPU decoding (`/time/{cam}`).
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
  int _windowMinutes = 1440; // Default full 24h day view so the whole day is immediately visible
  int _speedPct = 100;
  bool _isPlaying = true;
  bool _isDragging = false;
  _EventFilter _filter = _EventFilter.all;

  Timer? _clockTimer;
  DateTime _lastClockTick = DateTime.now();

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
    _clockTimer?.cancel();
    _eventSub?.cancel();
    _disposePlaybackStream();
    _zoomController.dispose();
    super.dispose();
  }

  Future<void> _loadCalendarDates() async {
    final dates = await widget.client.getRecordedCalendarDates(widget.camera.id);
    if (mounted) {
      setState(() => _recordedDates = dates);
    }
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
    }
  }

  void _onClockTick() {
    final now = DateTime.now();
    final dtMs = now.difference(_lastClockTick).inMilliseconds;
    _lastClockTick = now;

    if (!mounted || !_isPlaying || _isDragging || _streamStatus != 'Live') return;
    final advance = (dtMs * (_speedPct / 100.0)).round();
    final next = (_playheadUtcMs + advance).clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
    if (next != _playheadUtcMs) {
      setState(() => _playheadUtcMs = next);
    }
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
      initialTarget = (data.events.last.utcMs - 4000).clamp(data.dayStartUtcMs, data.dayEndUtcMs);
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
      await _seekToUtcMs(initialTarget, autoPlay: true);
    } else {
      _disposePlaybackStream();
      setState(() => _streamStatus = 'No recordings on this day');
    }
  }

  Future<void> _seekToUtcMs(int utcMs, {bool? autoPlay}) async {
    final target = utcMs.clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
    final playing = autoPlay ?? _isPlaying;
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
        case _EventFilter.motion:
          return e.kind == TimelineEventKind.motion || e.kind == TimelineEventKind.alert;
        case _EventFilter.person:
          return e.kind == TimelineEventKind.person;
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
      _seekToUtcMs(target.utcMs - 3000, autoPlay: true);
    }
  }

  void _togglePlayPause() {
    HapticFeedback.selectionClick();
    if (_isPlaying) {
      _seekToUtcMs(_playheadUtcMs, autoPlay: false);
    } else {
      _seekToUtcMs(_playheadUtcMs, autoPlay: true);
    }
  }

  void _changeSpeed(int speedPct) {
    if (speedPct == _speedPct) return;
    HapticFeedback.selectionClick();
    setState(() => _speedPct = speedPct);
    if (_isPlaying) {
      _seekToUtcMs(_playheadUtcMs, autoPlay: true);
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

  String _formatDateLabel(DateTime d) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final today = _todayLocal();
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
            // 1. Clean Top Header + Generous Date Selector Bar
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
                      const SizedBox(width: 64),
                    ],
                  ),
                  // Full-width clear Date Picker bar (<  📅 Dec 16, 2026 • Today ▾  >)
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

            // 2. Large, Full-Width, Never-Cropped Hardware Video Canvas
            Expanded(
              flex: 5,
              child: Container(
                color: Colors.black,
                width: double.infinity,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (_handle != null)
                      GestureDetector(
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
                      ),

                    // Top-left live timestamp pill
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

                    // Top-right speed pill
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

                    // Loading / Seeking / Empty status overlay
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
              ),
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
                    // Playhead time + Visible Time-Frame Range Selector (30m | 2h | 6h | 24h)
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

                    // Interactive Ruler: Tap anywhere (in 24h) or drag smoothly to scrub!
                    SizedBox(
                      height: 78,
                      width: double.infinity,
                      child: LayoutBuilder(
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
                            },
                            onHorizontalDragStart: (details) {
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
                              _seekToUtcMs(_playheadUtcMs, autoPlay: true);
                            },
                            child: CustomPaint(
                              painter: _DayTimelinePainter(
                                timeline: _timeline,
                                filteredEvents: _filteredEvents,
                                playheadUtcMs: _playheadUtcMs,
                                windowMs: windowMs,
                                isFullDay: isFullDay,
                                isDark: isDark,
                              ),
                            ),
                          );
                        },
                      ),
                    ),

                    // Filter Pills (All | Motion | Person | Vehicle)
                    Wrap(
                      spacing: 8,
                      children: [
                        _filterChip('All', _EventFilter.all, isDark, onSurface, borderColor),
                        _filterChip('Motion', _EventFilter.motion, isDark, onSurface, borderColor),
                        _filterChip('Person', _EventFilter.person, isDark, onSurface, borderColor),
                        _filterChip('Vehicle', _EventFilter.vehicle, isDark, onSurface, borderColor),
                      ],
                    ),

                    // Transport Controls (Prev Event | -10s | Play/Pause | +10s | Next Event)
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
                          onPressed: () => _seekToUtcMs(_playheadUtcMs - 10000),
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
                          onPressed: () => _seekToUtcMs(_playheadUtcMs + 10000),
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

                    // Speed Selector Bar (0.5x | 1x | 2x | 4x | 8x)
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

  Widget _filterChip(String label, _EventFilter value, bool isDark, Color onSurface, Color borderColor) {
    final active = _filter == value;
    return GestureDetector(
      onTap: () {
        HapticFeedback.selectionClick();
        setState(() => _filter = value);
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
        decoration: BoxDecoration(
          color: active
              ? const Color(0xFFDC2626).withValues(alpha: isDark ? 0.25 : 0.14)
              : (isDark ? const Color(0xFF151923) : const Color(0xFFF8FAFC)),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: active ? const Color(0xFFDC2626) : borderColor),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? (isDark ? Colors.white : const Color(0xFFDC2626)) : onSurface,
            fontSize: 12,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

/// Custom Calendar Bottom Sheet with amber dots on every date that has Blue Iris recordings.
/// Works identically and reliably on both iOS and Android in Light & Dark modes.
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
    final firstWeekday = _visibleMonth.weekday % 7; // Sunday = 0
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
              // Month header + Today button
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

              // Weekday labels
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

              // Month day grid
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

  _DayTimelinePainter({
    required this.timeline,
    required this.filteredEvents,
    required this.playheadUtcMs,
    required this.windowMs,
    required this.isFullDay,
    required this.isDark,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final leftUtcMs = isFullDay ? timeline.dayStartUtcMs : (playheadUtcMs - windowMs ~/ 2);
    final rightUtcMs = isFullDay ? timeline.dayEndUtcMs : (playheadUtcMs + windowMs ~/ 2);
    final spanMs = (rightUtcMs - leftUtcMs).clamp(1, 24 * 3600 * 1000);

    double xFor(int utcMs) => ((utcMs - leftUtcMs) / spanMs) * size.width;

    const trackTop = 18.0;
    const trackHeight = 28.0;
    final trackRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, trackTop, size.width, trackHeight),
      const Radius.circular(7),
    );

    canvas.drawRRect(
      trackRect,
      Paint()..color = isDark ? const Color(0xFF161C28) : const Color(0xFFE2E8F0),
    );

    // Continuous recorded footage bars (deep blue)
    final segPaint = Paint()..color = isDark ? const Color(0xFF1E3A5F) : const Color(0xFF93C5FD);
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

    // Color-coded Motion / Person / Vehicle / Animal markers
    for (final ev in filteredEvents) {
      if (ev.utcMs < leftUtcMs || ev.utcMs > rightUtcMs) continue;
      final x = xFor(ev.utcMs);
      final color = switch (ev.kind) {
        TimelineEventKind.person => const Color(0xFFF59E0B),
        TimelineEventKind.vehicle => const Color(0xFF38BDF8),
        TimelineEventKind.animal => const Color(0xFF10B981),
        TimelineEventKind.alert => const Color(0xFFEF4444),
        TimelineEventKind.motion => const Color(0xFFEF4444),
      };
      canvas.drawRect(
        Rect.fromLTWH(x - 1.5, trackTop, 3.0, trackHeight),
        Paint()..color = color,
      );
    }
    canvas.restore();

    // Ruler ticks & crisp time labels
    final tickPaint = Paint()
      ..color = isDark ? const Color(0xFF3B4354) : const Color(0xFF94A3B8)
      ..strokeWidth = 1.0;

    final stepMin = isFullDay
        ? 240 // Every 4 hours across 24h (12a, 4a, 8a, 12p, 4p, 8p)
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
      canvas.drawLine(Offset(x, trackTop - 7), Offset(x, trackTop - 2), tickPaint);
      canvas.drawLine(Offset(x, trackTop + trackHeight + 2), Offset(x, trackTop + trackHeight + 7), tickPaint);

      final local = DateTime.fromMillisecondsSinceEpoch(t, isUtc: true).toLocal();
      final h12 = local.hour % 12 == 0 ? 12 : local.hour % 12;
      final mm = local.minute.toString().padLeft(2, '0');
      final ampm = local.hour >= 12 ? 'PM' : 'AM';
      final labelText = isFullDay ? '$h12$ampm' : '$h12:$mm $ampm';
      final tp = TextPainter(
        text: TextSpan(
          text: labelText,
          style: TextStyle(
            color: isDark ? const Color(0xFF9CA3AF) : const Color(0xFF64748B),
            fontSize: 10,
            fontWeight: FontWeight.w500,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset((x - tp.width / 2).clamp(0.0, size.width - tp.width), trackTop + trackHeight + 10));
    }

    // Glowing Red playhead needle (tracks actual position in 24h mode, centered in zoomed modes)
    final playheadX = isFullDay ? xFor(playheadUtcMs).clamp(2.0, size.width - 2.0) : size.width / 2;
    canvas.drawLine(
      Offset(playheadX, 4),
      Offset(playheadX, trackTop + trackHeight + 10),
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
        oldDelegate.isDark != isDark;
  }
}
