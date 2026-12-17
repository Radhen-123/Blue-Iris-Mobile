import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../models/camera_info.dart';
import '../models/timeline_models.dart';
import '../services/blue_iris_client.dart';

/// Clean chronological Alerts feed directly from Blue Iris `cmd: "alertlist"`.
/// - Displays AI detections (Person/Vehicle/Animal), Motion, and any Offline/Signal alerts
///   that Blue Iris itself logs in `alertlist` (no synthetic tracking).
/// - Tapping any alert opens `DayTimelineScreen` directly at that alert's timestamp.
class AlertsTabView extends StatefulWidget {
  final BlueIrisClient client;
  final List<CameraInfo> cameras;
  final void Function(AlertFeedItem alert, CameraInfo camera) onOpenAlert;

  const AlertsTabView({
    super.key,
    required this.client,
    required this.cameras,
    required this.onOpenAlert,
  });

  @override
  State<AlertsTabView> createState() => _AlertsTabViewState();
}

class _AlertsTabViewState extends State<AlertsTabView> {
  String _selectedCameraId = 'index';
  List<AlertFeedItem> _alerts = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadAlerts();
  }

  @override
  void didUpdateWidget(covariant AlertsTabView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.client.baseUrl != widget.client.baseUrl ||
        oldWidget.client.session != widget.client.session) {
      _selectedCameraId = 'index';
      _loadAlerts();
    }
  }

  Future<void> _loadAlerts() async {
    if (!mounted) return;
    setState(() => _loading = true);
    final items = await widget.client.getAlertFeed(cameraId: _selectedCameraId, lookbackHours: 48);
    if (!mounted) return;
    setState(() {
      _alerts = items;
      _loading = false;
    });
  }

  CameraInfo? _findCamera(String cameraId) {
    final lower = cameraId.toLowerCase();
    for (final c in widget.cameras) {
      if (c.id.toLowerCase() == lower) return c;
    }
    return null;
  }

  Color _dotColor(TimelineEventKind kind) {
    return switch (kind) {
      TimelineEventKind.person => const Color(0xFFEF4444),
      TimelineEventKind.vehicle => const Color(0xFFF59E0B),
      TimelineEventKind.animal => const Color(0xFF10B981),
      TimelineEventKind.motion => const Color(0xFF3B82F6),
      TimelineEventKind.alert => const Color(0xFFF97316),
    };
  }

  String _formatAlertTime(int utcMs) {
    final dt = DateTime.fromMillisecondsSinceEpoch(utcMs, isUtc: true).toLocal();
    final diff = DateTime.now().difference(dt);
    String rel;
    if (diff.inSeconds < 60) {
      rel = 'Just now';
    } else if (diff.inMinutes < 60) {
      rel = '${diff.inMinutes}m ago';
    } else if (diff.inHours < 24) {
      rel = '${diff.inHours}h ago';
    } else {
      rel = '${diff.inDays}d ago';
    }
    final h12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final min = dt.minute.toString().padLeft(2, '0');
    final ampm = dt.hour >= 12 ? 'PM' : 'AM';
    return '$rel • $h12:$min $ampm';
  }

  String _selectedCameraName() {
    if (_selectedCameraId == 'index') return 'All Cameras';
    return _findCamera(_selectedCameraId)?.name ?? _selectedCameraId;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    final onSurface = theme.colorScheme.onSurface;
    final onSurfaceVariant = theme.colorScheme.onSurfaceVariant;
    final cardBg = isDark ? const Color(0xFF10131A) : Colors.white;
    final cardBorder = isDark ? const Color(0xFF1F2430) : const Color(0xFFE2E8F0);

    return Column(
      children: [
        // Compact camera filter bar
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
          child: Row(
            children: [
              Text(
                'Recent Alerts',
                style: TextStyle(color: onSurfaceVariant, fontSize: 11.5, fontWeight: FontWeight.w600),
              ),
              const Spacer(),
              PopupMenuButton<String>(
                tooltip: 'Filter by camera',
                color: isDark ? const Color(0xFF151922) : Colors.white,
                onSelected: (camId) {
                  if (camId != _selectedCameraId) {
                    setState(() => _selectedCameraId = camId);
                    _loadAlerts();
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem<String>(
                    value: 'index',
                    height: 36,
                    child: Text(
                      'All Cameras',
                      style: TextStyle(
                        color: _selectedCameraId == 'index' ? const Color(0xFFDC2626) : onSurface,
                        fontSize: 13,
                        fontWeight: _selectedCameraId == 'index' ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                  ),
                  for (final c in widget.cameras)
                    PopupMenuItem<String>(
                      value: c.id,
                      height: 36,
                      child: Text(
                        c.name,
                        style: TextStyle(
                          color: _selectedCameraId == c.id ? const Color(0xFFDC2626) : onSurface,
                          fontSize: 13,
                          fontWeight: _selectedCameraId == c.id ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                    ),
                ],
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                    color: isDark ? const Color(0xFF171B24) : const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: cardBorder),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 130),
                        child: Text(
                          _selectedCameraName(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: onSurface, fontSize: 11.5, fontWeight: FontWeight.w600),
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        isIos ? CupertinoIcons.chevron_down : Icons.arrow_drop_down,
                        color: onSurfaceVariant,
                        size: isIos ? 12 : 16,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),

        Expanded(
          child: _loading && _alerts.isEmpty
              ? Center(
                  child: isIos
                      ? const CupertinoActivityIndicator(radius: 12)
                      : const CircularProgressIndicator(color: Color(0xFFDC2626), strokeWidth: 2.2),
                )
              : RefreshIndicator(
                  color: const Color(0xFFDC2626),
                  displacement: 56,
                  onRefresh: _loadAlerts,
                  child: _alerts.isEmpty
                      ? ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          children: [
                            const SizedBox(height: 120),
                            Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    isIos ? CupertinoIcons.bell_slash : Icons.notifications_none_rounded,
                                    color: onSurfaceVariant,
                                    size: 36,
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    'No recent alerts in the last 48h',
                                    style: TextStyle(color: onSurfaceVariant, fontSize: 13),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        )
                      : ListView.separated(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
                          itemCount: _alerts.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 6),
                          itemBuilder: (ctx, idx) {
                            final alert = _alerts[idx];
                            final cam = _findCamera(alert.cameraId);
                            final camLabel = cam?.name ?? alert.cameraId;
                            final thumbUrl = widget.client.buildAlertThumbUrl(alert);
                            final dot = _dotColor(alert.kind);

                            return GestureDetector(
                              onTap: () {
                                final targetCam = cam ??
                                    CameraInfo(
                                      id: alert.cameraId,
                                      name: alert.cameraId,
                                      isOnline: true,
                                      isNoSignal: false,
                                      isRecording: false,
                                      isPtzSupported: false,
                                      width: 1280,
                                      height: 720,
                                    );
                                widget.onOpenAlert(alert, targetCam);
                              },
                              child: Container(
                                height: 76,
                                decoration: BoxDecoration(
                                  color: cardBg,
                                  borderRadius: BorderRadius.circular(9),
                                  border: Border.all(color: cardBorder),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: Row(
                                  children: [
                                    // Crisp 16:9 event thumbnail with detection color dot
                                    SizedBox(
                                      width: 120,
                                      height: 76,
                                      child: Stack(
                                        fit: StackFit.expand,
                                        children: [
                                          Container(color: const Color(0xFF07090D)),
                                          Image.network(
                                            thumbUrl,
                                            headers: const {'User-Agent': BlueIrisClient.browserUserAgent},
                                            fit: BoxFit.cover,
                                            filterQuality: FilterQuality.low,
                                            errorBuilder: (_, __, ___) => Center(
                                              child: Icon(
                                                Icons.videocam_outlined,
                                                color: onSurfaceVariant.withValues(alpha: 0.5),
                                                size: 22,
                                              ),
                                            ),
                                          ),
                                          Positioned(
                                            top: 5,
                                            right: 5,
                                            child: Container(
                                              width: 8,
                                              height: 8,
                                              decoration: BoxDecoration(
                                                shape: BoxShape.circle,
                                                color: dot,
                                                border: Border.all(color: Colors.black54, width: 1),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Expanded(
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          children: [
                                            Text(
                                              alert.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: onSurface,
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              camLabel,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: onSurfaceVariant,
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w500,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              _formatAlertTime(alert.utcMs),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: onSurfaceVariant.withValues(alpha: 0.8),
                                                fontSize: 10.5,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    Padding(
                                      padding: const EdgeInsets.only(right: 8),
                                      child: Icon(
                                        isIos ? CupertinoIcons.chevron_right : Icons.chevron_right_rounded,
                                        color: onSurfaceVariant,
                                        size: 18,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),
        ),
      ],
    );
  }
}

