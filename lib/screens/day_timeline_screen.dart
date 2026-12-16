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

/// Clean Day-Only Timeline Playback Screen — 100% shared codebase for iOS & Android.
/// Uses the native zero-copy GPU hardware video engine (VideoToolbox on iOS / MediaCodec on Android).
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
  static const List<int> _windowMinutesChoices = [30, 120, 360, 1440]; // 30m, 2h, 6h, 24h

  final TransformationController _zoomController = TransformationController();
  final String _opaqueId = 'tl_${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';

  DateTime _selectedDay = DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day);
  DayTimelineData _timeline = DayTimelineData.empty(DateTime.now());
  bool _loadingDay = true;

  NativeStreamHandle? _handle;
  StreamSubscription<NativeStreamEvent>? _eventSub;
  int _frameW = 1280;
  int _frameH = 720;
  String _streamStatus = 'Connecting…';

  int _playheadUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
  int _windowMinutes = 120; // Default zoomed 2-hour window like our clean mockup
  int _speedPct = 100;
  bool _isPlaying = true;
  bool _isDragging = false;
  _EventFilter _filter = _EventFilter.all;

  Timer? _clockTimer;
  DateTime _lastClockTick = DateTime.now();

  @override
  void initState() {
    super.initState();
    _frameW = widget.camera.width > 0 ? widget.camera.width : 1280;
    _frameH = widget.camera.height > 0 ? widget.camera.height : 720;
    _eventSub = NativeStreamBridge.events.listen(_onNativeEvent);
    _clockTimer = Timer.periodic(const Duration(milliseconds: 250), (_) => _onClockTick());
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

  void _onNativeEvent(NativeStreamEvent ev) {
    final h = _handle;
    if (h == null || ev.streamId != h.streamId || !mounted) return;
    if (ev.type == 'frameSize' && ev.width != null && ev.height != null && ev.width! >= 64 && ev.height! >= 64) {
      setState(() {
        _frameW = ev.width!;
        _frameH = ev.height!;
      });
    } else if (ev.type == 'status' && ev.statusText != null) {
      if (ev.statusText != _streamStatus) {
        setState(() => _streamStatus = ev.statusText!);
      }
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
    });

    final data = await widget.client.getDayTimeline(widget.camera.id, cleanDay);
    if (!mounted) return;

    int initialTarget;
    if (data.events.isNotEmpty) {
      // Jump to the latest event (with 4s lead-in) for immediate useful playback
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
    final fallbackUrl = widget.client.buildCompositorImageUrl(widget.camera);

    if (_handle != null) {
      await NativeStreamBridge.updateStream(
        streamId: _handle!.streamId,
        url: url,
        fallbackImageUrl: fallbackUrl,
      );
      return;
    }

    final created = await NativeStreamBridge.createStream(
      url: url,
      fallbackImageUrl: fallbackUrl,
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

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDay,
      firstDate: now.subtract(const Duration(days: 365)),
      lastDate: now,
    );
    if (picked != null && mounted) {
      _loadDay(picked);
    }
  }

  void _stepDay(int deltaDays) {
    final next = _selectedDay.add(Duration(days: deltaDays));
    final today = DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day);
    if (next.isAfter(today)) return;
    HapticFeedback.selectionClick();
    _loadDay(next);
  }

  String _formatDateLabel(DateTime d) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final suffix = d == today
        ? ', Today'
        : d == today.subtract(const Duration(days: 1))
            ? ', Yesterday'
            : '';
    return '${months[d.month - 1]} ${d.day}$suffix';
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

  String _formatSpeed(int pct) {
    if (pct == 50) return '0.5×';
    return '${pct ~/ 100}×';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    final onSurface = theme.colorScheme.onSurface;
    final onSurfaceVariant = theme.colorScheme.onSurfaceVariant;
    final surfaceBg = isDark ? const Color(0xFF0C0E14) : Colors.white;
    final borderColor = isDark ? const Color(0xFF1F2430) : const Color(0xFFE2E8F0);
    final today = DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day);
    final isToday = _selectedDay == today;

    return Scaffold(
      backgroundColor: isDark ? const Color(0xFF090B10) : const Color(0xFFF3F4F6),
      body: SafeArea(
        child: Column(
          children: [
            // 1. Clean Top Header (< Live | Camera Name | Zoom Window) + Date Switcher Pill
            Container(
              padding: const EdgeInsets.fromLTRB(6, 4, 10, 8),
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
                          size: isIos ? 20 : 20,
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
                      // Timeline zoom window toggle (30m / 2h / 6h / 24h)
                      GestureDetector(
                        onTap: () {
                          HapticFeedback.selectionClick();
                          final idx = _windowMinutesChoices.indexOf(_windowMinutes);
                          final next = _windowMinutesChoices[(idx + 1) % _windowMinutesChoices.length];
                          setState(() => _windowMinutes = next);
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                          decoration: BoxDecoration(
                            color: isDark ? const Color(0xFF171B24) : const Color(0xFFF1F5F9),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: borderColor),
                          ),
                          child: Text(
                            _windowMinutes < 60 ? '${_windowMinutes}m' : '${_windowMinutes ~/ 60}h',
                            style: TextStyle(color: onSurface, fontSize: 11.5, fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  // Date switcher pill (< Dec 16, Today >)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    decoration: BoxDecoration(
                      color: isDark ? const Color(0xFF151923) : const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: borderColor),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GestureDetector(
                          onTap: () => _stepDay(-1),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            child: Icon(
                              isIos ? CupertinoIcons.chevron_left : Icons.chevron_left,
                              size: 16,
                              color: onSurfaceVariant,
                            ),
                          ),
                        ),
                        GestureDetector(
                          onTap: _pickDate,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                            child: Text(
                              _formatDateLabel(_selectedDay),
                              style: TextStyle(color: onSurface, fontSize: 12.5, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ),
                        GestureDetector(
                          onTap: isToday ? null : () => _stepDay(1),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            child: Icon(
                              isIos ? CupertinoIcons.chevron_right : Icons.chevron_right,
                              size: 16,
                              color: isToday ? onSurfaceVariant.withValues(alpha: 0.3) : onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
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

                    // Loading / Seeking / Empty overlay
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

            // 3. Clean Day-Only Timeline Scrubber + Filter Pills + Transport + Speed Bar
            Expanded(
              flex: 4,
              child: Container(
                width: double.infinity,
                color: surfaceBg,
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    // Floating playhead time pill
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                      decoration: BoxDecoration(
                        color: isDark ? const Color(0xFF171C27) : const Color(0xFFF1F5F9),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: borderColor),
                      ),
                      child: Text(
                        _formatTimeOfDay(_playheadUtcMs),
                        style: TextStyle(color: onSurface, fontSize: 12.5, fontWeight: FontWeight.w700),
                      ),
                    ),

                    // Interactive 24h Day Ruler (drag horizontally to scrub smoothly)
                    SizedBox(
                      height: 76,
                      width: double.infinity,
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final width = constraints.maxWidth.clamp(1.0, 4000.0);
                          final windowMs = _windowMinutes * 60 * 1000;
                          return GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onHorizontalDragStart: (_) {
                              setState(() => _isDragging = true);
                            },
                            onHorizontalDragUpdate: (details) {
                              final deltaMs = (-details.delta.dx / width * windowMs).round();
                              final next = (_playheadUtcMs + deltaMs)
                                  .clamp(_timeline.dayStartUtcMs, _timeline.dayEndUtcMs);
                              setState(() => _playheadUtcMs = next);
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
                            width: 54,
                            height: 54,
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
                              size: 30,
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
                        color: isDark ? const Color(0xFF141822) : const Color(0xFFF1F5F9),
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
          border: Border.all(
            color: active ? const Color(0xFFDC2626) : borderColor,
          ),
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

class _DayTimelinePainter extends CustomPainter {
  final DayTimelineData timeline;
  final List<TimelineEvent> filteredEvents;
  final int playheadUtcMs;
  final int windowMs;
  final bool isDark;

  _DayTimelinePainter({
    required this.timeline,
    required this.filteredEvents,
    required this.playheadUtcMs,
    required this.windowMs,
    required this.isDark,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final centerX = size.width / 2;
    final leftUtcMs = playheadUtcMs - windowMs ~/ 2;
    final rightUtcMs = playheadUtcMs + windowMs ~/ 2;

    double xFor(int utcMs) => ((utcMs - leftUtcMs) / windowMs) * size.width;

    final trackTop = 18.0;
    final trackHeight = 26.0;
    final trackRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, trackTop, size.width, trackHeight),
      const Radius.circular(6),
    );

    // Base track background
    canvas.drawRRect(
      trackRect,
      Paint()..color = isDark ? const Color(0xFF161C28) : const Color(0xFFE2E8F0),
    );

    // Continuous recorded footage bars (deep blue)
    final segPaint = Paint()..color = isDark ? const Color(0xFF1E3A5F) : const Color(0xFF93C5FD);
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

    // Subtle ruler ticks & time labels below track
    final tickPaint = Paint()
      ..color = isDark ? const Color(0xFF3B4354) : const Color(0xFF94A3B8)
      ..strokeWidth = 1.0;

    final stepMin = windowMs <= 30 * 60 * 1000
        ? 5
        : windowMs <= 120 * 60 * 1000
            ? 30
            : windowMs <= 360 * 60 * 1000
                ? 60
                : 240;
    final stepMs = stepMin * 60 * 1000;
    final firstTickMs = ((leftUtcMs ~/ stepMs) + 1) * stepMs;

    for (int t = firstTickMs; t <= rightUtcMs; t += stepMs) {
      final x = xFor(t);
      canvas.drawLine(Offset(x, trackTop - 8), Offset(x, trackTop - 2), tickPaint);
      canvas.drawLine(Offset(x, trackTop + trackHeight + 2), Offset(x, trackTop + trackHeight + 8), tickPaint);

      final local = DateTime.fromMillisecondsSinceEpoch(t, isUtc: true).toLocal();
      final h12 = local.hour % 12 == 0 ? 12 : local.hour % 12;
      final mm = local.minute.toString().padLeft(2, '0');
      final ampm = local.hour >= 12 ? 'PM' : 'AM';
      final tp = TextPainter(
        text: TextSpan(
          text: '$h12:$mm $ampm',
          style: TextStyle(
            color: isDark ? const Color(0xFF9CA3AF) : const Color(0xFF64748B),
            fontSize: 10,
            fontWeight: FontWeight.w500,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(x - tp.width / 2, trackTop + trackHeight + 10));
    }

    // Glowing Red center playhead needle
    canvas.drawLine(
      Offset(centerX, 4),
      Offset(centerX, trackTop + trackHeight + 10),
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
        oldDelegate.timeline != timeline ||
        oldDelegate.filteredEvents.length != filteredEvents.length ||
        oldDelegate.isDark != isDark;
  }
}
