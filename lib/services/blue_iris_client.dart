import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import '../models/camera_info.dart';
import '../models/site_profile.dart';
import '../models/timeline_models.dart';

/// Direct-to-Blue-Iris JSON API client and stream URL builder.
/// Ports all production reliability fixes from Signal Direct Desktop:
/// - Browser User-Agent headers (prevents Blue Iris 5.9.9+/6.0 empty-response IP auto-bans)
/// - Two-step MD5 challenge-response login reading server's `system name`
/// - LAN-first -> WAN automatic failover for dual-address sites
/// - Exponential backoff on forcible socket reset so IP auto-bans can expire cleanly
class BlueIrisClient {
  static const String browserUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  late final HttpClient _http;
  String _baseUrl = '';
  String _username = '';
  String _password = '';
  String? _session;
  String _systemName = 'Blue Iris';
  String _serverVersion = '';
  List<String> _profileNames = const [];
  int _activeProfileIndex = -1;
  int _activeProfileLock = 0;
  bool _isAdmin = false;
  bool _canChangeProfile = true;
  String? _lastError;
  bool _usingLanEndpoint = false;
  DateTime _nextReconnectAllowedAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _consecutiveFailures = 0;

  BlueIrisClient() {
    _http = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..idleTimeout = const Duration(seconds: 15)
      ..maxConnectionsPerHost = 6
      ..badCertificateCallback = (_, __, ___) => true;
  }

  String get baseUrl => _baseUrl;
  String? get session => _session;
  bool get isAuthenticated => _session != null && _session!.isNotEmpty;
  String get systemName => _systemName;
  String get serverVersion => _serverVersion;
  List<String> get profileNames => _profileNames;
  int get activeProfileIndex => _activeProfileIndex;
  int get activeProfileLock => _activeProfileLock;
  bool get isAdmin => _isAdmin;
  bool get canChangeProfile => _canChangeProfile;
  String get activeProfileName {
    if (_activeProfileIndex >= 0 &&
        _activeProfileIndex < _profileNames.length &&
        _profileNames[_activeProfileIndex].trim().isNotEmpty) {
      return _profileNames[_activeProfileIndex].trim();
    }
    if (_activeProfileIndex == 0) return 'Inactive';
    if (_activeProfileIndex > 0) return 'Profile $_activeProfileIndex';
    return 'Profile';
  }
  String? get lastError => _lastError;
  bool get usingLanEndpoint => _usingLanEndpoint;
  bool get isBackingOff => DateTime.now().isBefore(_nextReconnectAllowedAt);

  /// Connects directly to the Blue Iris server (probing optional LAN IP first for ~650ms when available,
  /// then seamlessly falling back to the port-forwarded WAN IP/domain).
  Future<bool> connectToSite(SiteProfile site, String password, {bool preferLan = true}) async {
    _username = site.username.trim();
    _password = password;
    _lastError = null;
    _session = null;
    _usingLanEndpoint = false;

    final scheme = site.useHttps ? 'https' : 'http';
    String chosenHost = site.wanHost.trim();
    int chosenPort = site.wanPort;

    if (preferLan && site.hasLanFallback) {
      final lanReachable = await _probeTcp(site.lanHost.trim(), site.lanPort, const Duration(milliseconds: 650));
      if (lanReachable) {
        chosenHost = site.lanHost.trim();
        chosenPort = site.lanPort;
        _usingLanEndpoint = true;
      }
    }

    _baseUrl = '$scheme://$chosenHost:$chosenPort';
    final ok = await authenticate();
    if (!ok && _usingLanEndpoint && site.wanHost.trim().isNotEmpty) {
      // LAN port responded to TCP but auth/HTTP failed — fall back to WAN
      _usingLanEndpoint = false;
      _baseUrl = '$scheme://${site.wanHost.trim()}:${site.wanPort}';
      return authenticate();
    }
    return ok;
  }

  Future<bool> authenticate() async {
    if (_baseUrl.isEmpty || _username.isEmpty) {
      _lastError = 'Server address and username are required.';
      return false;
    }

    try {
      // Step 1: Request login challenge session
      final challenge = await _postJson({'cmd': 'login'});
      final challengeSession = challenge['session'] as String?;
      if (challengeSession == null || challengeSession.isEmpty) {
        _lastError = 'Server did not return a login challenge.';
        return false;
      }

      // Step 2: MD5(username:session:password)
      final raw = '$_username:$challengeSession:$_password';
      final md5Hex = md5.convert(utf8.encode(raw)).toString();

      final loginResp = await _postJson({
        'cmd': 'login',
        'session': challengeSession,
        'response': md5Hex,
      });

      final result = loginResp['result'] as String?;
      if (result == 'success') {
        _session = (loginResp['session'] as String?) ?? challengeSession;
        final data = loginResp['data'];
        if (data is Map<String, dynamic>) {
          final sysName = (data['system name'] as String?)?.trim();
          if (sysName != null && sysName.isNotEmpty) {
            _systemName = sysName;
          }
          _serverVersion = (data['version'] as String?) ?? '';
          _isAdmin = data['admin'] == true;
          // Check Blue Iris non-admin "Allow profile changes" flag when present; otherwise default to admin
          // (and if Blue Iris omits a dedicated key, allow attempt unless server explicitly rejects).
          if (data.containsKey('profile_change')) {
            _canChangeProfile = _isAdmin || data['profile_change'] == true;
          } else if (data.containsKey('profiles_rw')) {
            _canChangeProfile = _isAdmin || data['profiles_rw'] == true;
          } else if (data.containsKey('profile') && data['profile'] is bool) {
            _canChangeProfile = _isAdmin || data['profile'] == true;
          } else if (data.containsKey('admin')) {
            // Note: Blue Iris non-admin users with "Allow profile changes" may still have admin=false;
            // we only disable if an explicit false permission flag or server rejection occurs.
            _canChangeProfile = true;
          }
          final rawProfiles = data['profiles'];
          if (rawProfiles is List) {
            _profileNames = rawProfiles.map((e) => (e?.toString() ?? '').trim()).toList();
          }
        }
        _consecutiveFailures = 0;
        _nextReconnectAllowedAt = DateTime.fromMillisecondsSinceEpoch(0);
        _lastError = null;
        return true;
      }

      final failMsg = (loginResp['data'] is Map && (loginResp['data'] as Map)['reason'] != null)
          ? (loginResp['data'] as Map)['reason'].toString()
          : 'Invalid username or password.';
      _lastError = failMsg;
      _session = null;
      return false;
    } on SocketException catch (e) {
      _session = null;
      final isReset = e.message.toLowerCase().contains('reset') || e.message.toLowerCase().contains('closed');
      _scheduleBackoff(forciblyClosed: isReset);
      _lastError = isReset
          ? 'Blue Iris closed the connection. Check Blue Iris Status → Connections for a blocked IP.'
          : 'Cannot reach Blue Iris server (${e.message}).';
      return false;
    } on TimeoutException {
      _session = null;
      _scheduleBackoff(forciblyClosed: false);
      _lastError = 'Connection timed out reaching $_baseUrl.';
      return false;
    } catch (e) {
      _session = null;
      _scheduleBackoff(forciblyClosed: false);
      _lastError = 'Sign-in failed: $e';
      return false;
    }
  }

  Future<bool> keepAlive() async {
    if (_baseUrl.isEmpty || isBackingOff) return false;
    final cur = _session;
    if (cur != null && cur.isNotEmpty) {
      try {
        final resp = await _postJson({'cmd': 'status', 'session': cur});
        if (resp['result'] == 'success') {
          _parseStatusProfileData(resp);
          _consecutiveFailures = 0;
          return true;
        }
      } catch (_) {
        // Fall through to clean re-authenticate
      }
    }
    return authenticate();
  }

  void _parseStatusProfileData(Map<String, dynamic> resp) {
    final data = resp['data'];
    if (data is! Map<String, dynamic>) return;
    final prof = data['profile'];
    if (prof is num) {
      _activeProfileIndex = prof.toInt();
    } else if (prof is String) {
      _activeProfileIndex = int.tryParse(prof) ?? _activeProfileIndex;
    }
    final lock = data['lock'];
    if (lock is num) {
      _activeProfileLock = lock.toInt();
    } else if (lock is String) {
      _activeProfileLock = int.tryParse(lock) ?? _activeProfileLock;
    }
  }

  Future<bool> refreshProfileStatus() async {
    final cur = _session;
    if (cur == null || cur.isEmpty || isBackingOff) return false;
    try {
      final resp = await _postJson({'cmd': 'status', 'session': cur});
      if (resp['result'] == 'success') {
        _parseStatusProfileData(resp);
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// Switches the active Blue Iris profile (`lockMode`: 0=Auto Schedule, 1=Temp, 2=Hold).
  /// Returns `null` on success, or the Blue Iris rejection reason string (e.g. `admin required`).
  Future<String?> setProfile(int profileIndex, {int lockMode = 2}) async {
    final cur = _session;
    if (cur == null || cur.isEmpty || isBackingOff) return 'Not connected to Blue Iris.';
    try {
      final payload = lockMode == 0
          ? <String, dynamic>{'cmd': 'status', 'session': cur, 'lock': 0}
          : <String, dynamic>{'cmd': 'status', 'session': cur, 'profile': profileIndex, 'lock': lockMode};
      final resp = await _postJson(payload);
      _parseStatusProfileData(resp);
      if (resp['result'] == 'success') {
        return null;
      }
      // Blue Iris v6 can apply the change even when returning a non-success status;
      // verify actual server state before reporting an error.
      await refreshProfileStatus();
      if ((lockMode == 0 && _activeProfileLock == 0) ||
          (lockMode != 0 && _activeProfileIndex == profileIndex)) {
        return null;
      }
      final data = resp['data'];
      if (data is Map && data['reason'] != null) {
        final reason = data['reason'].toString();
        final lower = reason.toLowerCase();
        if (lower.contains('admin') || lower.contains('permission') || lower.contains('denied')) {
          _canChangeProfile = false;
        }
        return reason;
      }
      return 'Blue Iris rejected the profile change.';
    } catch (e) {
      return e.toString();
    }
  }

  Future<List<CameraInfo>> getCameras() async {
    final cur = _session;
    if (cur == null || cur.isEmpty || isBackingOff) return const [];

    try {
      final resp = await _postJson({'cmd': 'camlist', 'session': cur});
      final data = resp['data'];
      if (data is! List) return const [];

      final list = <CameraInfo>[];
      for (final item in data) {
        if (item is! Map<String, dynamic>) continue;
        final id = (item['optionValue'] as String?) ?? '';
        var name = (item['optionDisplay'] as String?) ?? '';

        if (id.isEmpty || id == 'index' || id.startsWith('@') || name.startsWith('+')) continue;
        if (item['group'] is List) continue;
        if (item['isEnabled'] == false) continue;

        final online = item['isOnline'] == true;
        final noSignal = item['isNoSignal'] == true;
        final recording = item['isRecording'] == true || item['manrec'] == true;
        final ptz = item['ptz'] == true || item['ptzSupported'] == true;
        final width = (item['width'] as num?)?.toInt() ?? 0;
        final height = (item['height'] as num?)?.toInt() ?? 0;

        list.add(CameraInfo(
          id: id,
          name: name.isEmpty ? id : name,
          isOnline: online,
          isNoSignal: noSignal,
          isRecording: recording,
          isPtzSupported: ptz,
          width: width,
          height: height,
        ));
      }
      return list;
    } catch (_) {
      return const [];
    }
  }

  Future<Map<String, AiAlertInfo>> getRecentAiDetections({int lookbackSeconds = 18}) async {
    final cur = _session;
    if (cur == null || cur.isEmpty || isBackingOff) return const {};

    try {
      final cutoffSec = (DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000) - lookbackSeconds;
      final resp = await _postJson({
        'cmd': 'alertlist',
        'session': cur,
        'camera': 'index',
        'startdate': cutoffSec,
      });
      final data = resp['data'];
      if (data is! List) return const {};

      final map = <String, AiAlertInfo>{};
      for (final item in data) {
        if (item is! Map<String, dynamic>) continue;
        final camId = (item['camera'] as String?) ?? '';
        if (camId.isEmpty) continue;
        final dateSec = (item['date'] as num?)?.toInt() ?? 0;
        if (dateSec < cutoffSec) continue;

        final memo = item['memo'] as String?;
        final plate = item['plate'] as String?;
        final parsed = AiMemoParser.parse(
          memo,
          plate: plate,
          timestampUtc: DateTime.fromMillisecondsSinceEpoch(dateSec * 1000, isUtc: true),
        );
        if (parsed != null) {
          final existing = map[camId];
          if (existing == null || parsed.timestampUtc.isAfter(existing.timestampUtc)) {
            map[camId] = parsed;
          }
        }
      }
      return map;
    } catch (_) {
      return const {};
    }
  }

  /// Hardware PTZ command (`cmd: "ptz"`).
  /// Button: 0=Left, 1=Right, 2=Up, 3=Down, 4=Home, 5=ZoomIn, 6=ZoomOut,
  /// 7=UpLeft, 8=UpRight, 9=DownLeft, 10=DownRight, 11=FocusNear, 12=FocusFar,
  /// 19=Light/IR On, 20=Light/IR Off, 21=Light/IR Auto, 101..120=Preset 1..20.
  /// upDown: 0=step/preset, 1=press-and-hold start, 2=release stop.
  Future<bool> sendPtzCommand(String cameraId, int button, {int upDown = 0}) async {
    final cur = _session;
    if (cur == null || cur.isEmpty || isBackingOff) return false;
    try {
      final resp = await _postJson({
        'cmd': 'ptz',
        'session': cur,
        'camera': cameraId,
        'button': button,
        'updown': upDown,
      });
      return resp['result'] == 'success';
    } catch (_) {
      return false;
    }
  }

  /// Toggles manual/force recording on a camera (`cmd: "camconfig", manrec: true/false`).
  Future<bool> setForceRecord(String cameraId, {required bool enable}) async {
    final cur = _session;
    if (cur == null || cur.isEmpty || isBackingOff) return false;
    try {
      final resp = await _postJson({
        'cmd': 'camconfig',
        'session': cur,
        'camera': cameraId,
        'manrec': enable,
      });
      return resp['result'] == 'success';
    } catch (_) {
      return false;
    }
  }

  /// Resolves the Blue Iris native MP4 export URL (`/file/clips/{path}?mp4=1...`)
  /// for the exact recorded clip currently playing at `targetUtcMs`.
  /// When `eventStartUtcMs` and `eventEndUtcMs` are provided (current motion/AI event),
  /// exports just that event slice (capped to 5 min) instead of an entire 8-hour BVR file.
  Future<String?> buildCurrentClipExportUrl(
    String cameraId, {
    required int targetUtcMs,
    int? eventStartUtcMs,
    int? eventEndUtcMs,
  }) async {
    final cur = _session;
    if (cur == null || cur.isEmpty || isBackingOff) return null;
    try {
      final startSec = (targetUtcMs ~/ 1000) - (12 * 3600);
      final endSec = (targetUtcMs ~/ 1000) + (12 * 3600);
      final resp = await _postJson({
        'cmd': 'cliplist',
        'session': cur,
        'camera': cameraId,
        'startdate': startSec,
        'enddate': endSec,
        'tiles': false,
      });
      final data = resp['data'];
      if (data is! List || data.isEmpty) return null;

      String? matchedPath;
      int matchedStartMs = 0;
      int matchedDurMs = 0;
      int bestDist = 1 << 60;

      for (final item in data) {
        if (item is! Map<String, dynamic>) continue;
        final path = (item['path'] as String?)?.trim() ?? '';
        if (path.isEmpty) continue;
        final dateSec = (item['date'] as num?)?.toInt() ?? 0;
        final msec = (item['msec'] as num?)?.toInt() ?? 0;
        if (dateSec <= 0) continue;
        final clipStart = dateSec * 1000;
        final clipEnd = clipStart + (msec > 0 ? msec : 60000);

        if (targetUtcMs >= clipStart - 5000 && targetUtcMs <= clipEnd + 5000) {
          matchedPath = path;
          matchedStartMs = clipStart;
          matchedDurMs = msec > 0 ? msec : 60000;
          break;
        }
        final dist = (targetUtcMs - clipStart).abs();
        if (dist < bestDist) {
          bestDist = dist;
          matchedPath = path;
          matchedStartMs = clipStart;
          matchedDurMs = msec > 0 ? msec : 60000;
        }
      }

      if (matchedPath == null) return null;

      int sliceStartMs = matchedStartMs;
      int sliceDurMs = matchedDurMs;

      if (eventStartUtcMs != null && eventEndUtcMs != null && eventEndUtcMs > eventStartUtcMs) {
        sliceStartMs = eventStartUtcMs.clamp(matchedStartMs, matchedStartMs + matchedDurMs);
        sliceDurMs = (eventEndUtcMs - sliceStartMs).clamp(5000, 300000);
      } else if (sliceDurMs > 180000) {
        // Long continuous BVR file without an event boundary: export 60s centered around playhead
        sliceStartMs = (targetUtcMs - 15000).clamp(matchedStartMs, matchedStartMs + matchedDurMs);
        sliceDurMs = 60000;
      }

      final posOffsetMs = (sliceStartMs - matchedStartMs).clamp(0, matchedDurMs);
      final encPath = Uri.encodeComponent(matchedPath);
      return '$_baseUrl/file/clips/$encPath?session=$cur&mp4=1&pos=$posOffsetMs&dur=$sliceDurMs';
    } catch (_) {
      return null;
    }
  }

  /// Fetches recent alerts directly from Blue Iris `cmd: "alertlist"` (including any offline/signal alerts
  /// that Blue Iris itself logs in `alertlist`).
  Future<List<AlertFeedItem>> getAlertFeed({String cameraId = 'index', int lookbackHours = 48}) async {
    final cur = _session;
    if (cur == null || cur.isEmpty || isBackingOff) return const [];
    try {
      final cutoffSec = (DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000) - (lookbackHours * 3600);
      final resp = await _postJson({
        'cmd': 'alertlist',
        'session': cur,
        'camera': cameraId,
        'startdate': cutoffSec,
      });
      final data = resp['data'];
      if (data is! List) return const [];

      final items = <AlertFeedItem>[];
      for (final item in data) {
        if (item is! Map<String, dynamic>) continue;
        final camId = (item['camera'] as String?)?.trim() ?? '';
        if (camId.isEmpty) continue;
        final dateSec = (item['date'] as num?)?.toInt() ?? 0;
        if (dateSec <= 0) continue;

        final path = (item['path'] as String?)?.trim() ?? '';
        final memo = (item['memo'] as String?)?.trim() ?? '';
        final plate = (item['plate'] as String?)?.trim();
        final ai = AiMemoParser.parse(
          memo,
          plate: plate,
          timestampUtc: DateTime.fromMillisecondsSinceEpoch(dateSec * 1000, isUtc: true),
        );

        String title;
        TimelineEventKind kind;
        if (ai != null) {
          title = ai.label;
          kind = TimelineEvent.kindFromAlert(ai);
        } else if (memo.isNotEmpty) {
          title = memo;
          final lower = memo.toLowerCase();
          if (lower.contains('signal') || lower.contains('offline') || lower.contains('lost') || lower.contains('disconnect')) {
            kind = TimelineEventKind.alert;
          } else {
            kind = TimelineEventKind.motion;
          }
        } else {
          title = 'Motion';
          kind = TimelineEventKind.motion;
        }

        items.add(AlertFeedItem(
          cameraId: camId,
          utcMs: dateSec * 1000,
          path: path,
          title: title,
          memo: memo,
          kind: kind,
        ));
      }
      items.sort((a, b) => b.utcMs.compareTo(a.utcMs));
      return items;
    } catch (_) {
      return const [];
    }
  }

  /// Thumbnail URL for an item from `cmd: "alertlist"`.
  String buildAlertThumbUrl(AlertFeedItem alert) {
    final s = _session ?? '';
    if (alert.path.isNotEmpty) {
      return '$_baseUrl/thumbs/${Uri.encodeComponent(alert.path)}?session=$s';
    }
    return '$_baseUrl/image/${Uri.encodeComponent(alert.cameraId)}?session=$s&w=320&q=65';
  }

  /// Full-resolution JPEG snapshot URL for saving to device Photos.
  String buildFullSnapshotUrl(CameraInfo camera) {
    final id = Uri.encodeComponent(camera.id);
    final ts = DateTime.now().millisecondsSinceEpoch;
    return '$_baseUrl/image/$id?session=${_session ?? ''}&q=95&t=$ts';
  }

  /// Builds aspect-preserving Blue Iris `/video/{cam}/2.0` binary H.264/HEVC stream URL.
  /// Automatically uses sub-streams (`&decode=-1`) in grid/cellular views and full main stream in Solo HD/4K.
  String buildRealtimeVideoUrl(
    CameraInfo camera, {
    required VideoQuality quality,
    required String opaqueId,
    required bool isGrid,
    required bool isCellular,
    bool enableAudio = false,
  }) {
    final s = _session ?? '';
    final id = Uri.encodeComponent(camera.id);
    final audioArg = (!isGrid && enableAudio) ? '1' : '0';
    final base = '$_baseUrl/video/$id/2.0?session=$s&opaque=$opaqueId&audio=$audioArg&stream=0&extend=2&d2w=0';

    VideoQuality effective = quality;
    if (effective == VideoQuality.auto) {
      if (isGrid) {
        effective = VideoQuality.q360p; // Crisp on 2-col phone tiles while cutting decode CPU/RAM by ~50%
      } else {
        effective = camera.nativeBestQuality; // Never compromise Solo quality on cellular or Wi-Fi
      }
    }

    final (boxW, boxH, qVal, kbps, gop, extra) = switch (effective) {
      VideoQuality.q2160p => (3840, 2160, 21, 6000, 60, '&decode=1'),
      VideoQuality.q1440p => (2560, 1440, 22, 3800, 60, '&decode=1'),
      VideoQuality.q1080p => (1920, 1080, 23, 2400, 60, isGrid ? '&decode=-1' : ''),
      VideoQuality.q720p => (1280, 720, 24, 1200, 45, isGrid ? '&decode=-1' : ''),
      VideoQuality.q480p => (camera.isPanoramic ? 960 : 848, 480, 26, 650, 30, '&decode=-1'),
      VideoQuality.q360p => (camera.isPanoramic ? 848 : 640, 368, 28, 450, 30, '&decode=-1'),
      VideoQuality.auto => (camera.isPanoramic ? 848 : 640, 368, 28, 450, 30, '&decode=-1'),
    };

    final (w, h) = _computeAspectPreservingSize(camera, boxW, boxH);
    // On Cellular Grid tiles only, cap framerate to 12 fps without reducing resolution or bitrate
    final fpsArg = (isGrid && isCellular) ? '&fps=12' : '';
    // Omit zfl=1 so Blue Iris sends complete, uncorrupted H.264 frames (no green horizontal macroblock tear lines)
    return '$base&w=$w&h=$h&q=$qVal&kbps=$kbps&gop=$gop&preset=1$fpsArg$extra';
  }

  /// Lightweight JPEG snapshot URL for instant cold-start tile backdrops and budget-device overflow tiles.
  String buildSnapshotCacheUrl(CameraInfo camera, {int width = 420, int quality = 62}) {
    final id = Uri.encodeComponent(camera.id);
    final ts = DateTime.now().millisecondsSinceEpoch;
    return '$_baseUrl/image/$id?session=${_session ?? ''}&w=$width&q=$quality&t=$ts';
  }

  String buildCompositorImageUrl(CameraInfo camera) {
    final id = Uri.encodeComponent(camera.id);
    final ts = DateTime.now().millisecondsSinceEpoch;
    return '$_baseUrl/image/$id?session=${_session ?? ''}&q=85&t=$ts';
  }

  /// Live audio stream URL (`GET /audio/{cam}` — standard Blue Iris WAV/PCM live audio feed).
  String buildAudioListenUrl(CameraInfo camera) {
    final id = Uri.encodeComponent(camera.id);
    return '$_baseUrl/audio/$id?session=${_session ?? ''}';
  }

  /// Two-way push-to-talk backchannel URL (`POST /audio/{cam}` — 8kHz 16-bit mono PCM/WAV).
  String buildAudioTalkUrl(CameraInfo camera) {
    final id = Uri.encodeComponent(camera.id);
    return '$_baseUrl/audio/$id?session=${_session ?? ''}';
  }

  /// Queries Blue Iris's fast clip-calendar index (`cmd: "cliplist", tiles: true`)
  /// to return all local calendar dates that have recorded footage.
  Future<Set<DateTime>> getRecordedCalendarDates(String cameraId) async {
    final dates = <DateTime>{};
    final cur = _session;
    if (cur == null || cur.isEmpty || isBackingOff) return dates;

    try {
      final resp = await _postJson({
        'cmd': 'cliplist',
        'camera': cameraId.isEmpty ? 'index' : cameraId,
        'tiles': true,
        'session': cur,
      });
      final data = resp['data'];
      if (data is List) {
        for (final item in data) {
          if (item is! Map<String, dynamic>) continue;
          final unixSec = (item['date'] as num?)?.toInt() ?? 0;
          if (unixSec > 0) {
            final local = DateTime.fromMillisecondsSinceEpoch(unixSec * 1000, isUtc: true).toLocal();
            dates.add(DateTime(local.year, local.month, local.day));
          }
        }
      }
    } catch (_) {}
    return dates;
  }

  /// Queries Blue Iris's native high-speed `cmd: "timeline"` aggregator (1-second resolution)
  /// for all recorded footage spans and motion/AI alert markers on a local calendar day.
  Future<DayTimelineData> getDayTimeline(String cameraId, DateTime localDay) async {
    final startLocal = DateTime(localDay.year, localDay.month, localDay.day);
    final endLocal = startLocal.add(const Duration(days: 1));
    final dayStartUtcMs = startLocal.toUtc().millisecondsSinceEpoch;
    final dayEndUtcMs = endLocal.toUtc().millisecondsSinceEpoch;
    final cur = _session;
    if (cur == null || cur.isEmpty || isBackingOff) {
      return DayTimelineData.empty(startLocal);
    }

    final startSec = dayStartUtcMs ~/ 1000;
    final endSec = (dayEndUtcMs + 999) ~/ 1000;
    const msecpp = 1000;
    final baseMs = startSec * 1000;

    final segments = <TimelineSegment>[];
    final events = <TimelineEvent>[];

    try {
      final resp = await _postJson({
        'cmd': 'timeline',
        'camera': cameraId,
        'startdate': startSec,
        'enddate': endSec,
        'msecpp': msecpp,
        'session': cur,
      });
      final data = resp['data'];
      if (data is Map<String, dynamic>) {
        final clips = data['clips'];
        if (clips is List) {
          for (final c in clips) {
            if (c is! Map<String, dynamic>) continue;
            final x1 = (c['x1'] as num?)?.toInt() ?? 0;
            final x2 = (c['x2'] as num?)?.toInt() ?? x1;
            final sMs = (baseMs + x1 * msecpp).clamp(dayStartUtcMs, dayEndUtcMs);
            final eMs = (baseMs + x2 * msecpp).clamp(sMs + msecpp, dayEndUtcMs);
            segments.add(TimelineSegment(startUtcMs: sMs, endUtcMs: eMs));
          }
        }

        final alerts = data['alerts'];
        if (alerts is List) {
          const flagFlagged = 1 << 1;
          const flagExternal = 1 << 20;
          const flagPerson = 1 << 26;
          const flagVehicle = 1 << 27;
          const flagWildlife = 1 << 31;

          for (final a in alerts) {
            if (a is! Map<String, dynamic>) continue;
            final x1 = (a['x1'] as num?)?.toInt() ?? 0;
            final x2 = (a['x2'] as num?)?.toInt() ?? (x1 + 1);
            final flags = (a['type'] as num?)?.toInt() ?? 0;
            final sMs = (baseMs + x1 * msecpp).clamp(dayStartUtcMs, dayEndUtcMs);
            final eMs = (baseMs + x2 * msecpp).clamp(sMs + msecpp, dayEndUtcMs);

            final TimelineEventKind kind;
            final String label;
            if ((flags & flagPerson) != 0) {
              kind = TimelineEventKind.person;
              label = 'Person';
            } else if ((flags & flagVehicle) != 0) {
              kind = TimelineEventKind.vehicle;
              label = 'Vehicle';
            } else if ((flags & flagWildlife) != 0) {
              kind = TimelineEventKind.animal;
              label = 'Animal';
            } else if ((flags & (flagFlagged | flagExternal)) != 0) {
              kind = TimelineEventKind.alert;
              label = 'Alert';
            } else {
              kind = TimelineEventKind.motion;
              label = 'Motion';
            }
            events.add(TimelineEvent(utcMs: sMs, endUtcMs: eMs, kind: kind, label: label));
          }
        }
      }
    } catch (_) {}

    segments.sort((a, b) => a.startUtcMs.compareTo(b.startUtcMs));
    events.sort((a, b) => a.utcMs.compareTo(b.utcMs));

    return DayTimelineData(
      localDay: startLocal,
      dayStartUtcMs: dayStartUtcMs,
      dayEndUtcMs: dayEndUtcMs,
      segments: segments,
      events: events,
    );
  }

  /// Builds Blue Iris's native `/time/{cam}` recorded playback stream URL.
  /// Uses `d2w=0&decode=1` WITHOUT `zfl=1` so Blue Iris delivers complete, smoothly paced H.264 frames
  /// (eliminating flickering, half-frames, and disappearing objects).
  String buildTimelinePlaybackUrl(
    CameraInfo camera, {
    required int startUtcMs,
    required int speedPct,
    required String opaqueId,
    required bool isCellular,
    bool skipDeadAir = true,
    bool enableAudio = false,
  }) {
    final s = _session ?? '';
    final id = Uri.encodeComponent(camera.id);
    final clampedSpeed = speedPct.clamp(50, 800);
    // Keep full HD playback quality on both Wi-Fi and cellular
    const boxW = 1280;
    const boxH = 720;
    const qVal = 28;
    const kbps = 1400;
    final skipArg = skipDeadAir ? '&skipdeadair=1' : '&skipdeadair=0';
    final audioArg = (enableAudio && clampedSpeed == 100) ? '1' : '0';
    final (w, h) = _computeAspectPreservingSize(camera, boxW, boxH);
    return '$_baseUrl/time/$id?session=$s&opaque=$opaqueId&pos=$startUtcMs&audio=$audioArg&stream=0'
        '&d2w=0&decode=1&q=$qVal&w=$w&h=$h&kbps=$kbps&gop=30&preset=1&speed=$clampedSpeed$skipArg&extend=2';
  }

  /// Isolated single-frame JPEG preview at a specific recorded UTC timestamp.
  String buildTimelineJpegUrl(CameraInfo camera, int targetUtcMs) {
    final s = _session ?? '';
    final id = Uri.encodeComponent(camera.id);
    return '$_baseUrl/time/$id?jpeg&isolate&pos=$targetUtcMs&session=$s&w=960&h=540&q=78&d2w=0';
  }

  /// Aligns dimensions to 16-pixel H.264/HEVC macroblock boundaries so Android MediaCodec
  /// never hits YUV chroma-stride misalignment (purple/green horizontal striping).
  static (int, int) _computeAspectPreservingSize(CameraInfo cam, int boxW, int boxH) {
    if (cam.width < 120 || cam.height < 90) {
      return ((boxW & ~15).clamp(160, 3840), (boxH & ~15).clamp(128, 2160));
    }
    if ((cam.width < cam.height) != (boxW < boxH)) {
      final tmp = boxW;
      boxW = boxH;
      boxH = tmp;
    }
    final scale = (boxW / cam.width < boxH / cam.height ? boxW / cam.width : boxH / cam.height).clamp(0.0, 1.0);
    final outW = (((cam.width * scale).round() + 7) & ~15).clamp(160, 3840);
    final outH = (((cam.height * scale).round() + 7) & ~15).clamp(128, 2160);
    return (outW, outH);
  }

  Future<Map<String, dynamic>> _postJson(Map<String, dynamic> body) async {
    final uri = Uri.parse('$_baseUrl/json');
    final req = await _http.postUrl(uri).timeout(const Duration(seconds: 6));
    final payloadBytes = utf8.encode(jsonEncode(body));
    req.followRedirects = false;
    req.headers.set(HttpHeaders.userAgentHeader, browserUserAgent);
    req.headers.set(HttpHeaders.acceptHeader, 'application/json, text/javascript, text/plain, */*; q=0.01');
    req.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');
    req.headers.set('X-Requested-With', 'XMLHttpRequest');
    req.headers.contentType = ContentType.json;
    req.contentLength = payloadBytes.length;

    req.add(payloadBytes);
    final resp = await req.close().timeout(const Duration(seconds: 7));
    final text = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 6));
    if (text.isEmpty) {
      throw const SocketException('Connection reset by peer (empty response)');
    }
    final decoded = jsonDecode(text);
    if (decoded is Map<String, dynamic>) return decoded;
    throw const FormatException('Unexpected JSON response');
  }

  Future<bool> _probeTcp(String host, int port, Duration timeout) async {
    try {
      final sock = await Socket.connect(host, port, timeout: timeout);
      sock.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  void _scheduleBackoff({required bool forciblyClosed}) {
    _consecutiveFailures++;
    final sec = forciblyClosed
        ? switch (_consecutiveFailures) {
            1 => 4,
            2 => 10,
            3 => 30,
            4 => 90,
            _ => 240,
          }
        : (2 << (_consecutiveFailures - 1).clamp(0, 5)).clamp(2, 60);
    _nextReconnectAllowedAt = DateTime.now().add(Duration(seconds: sec));
  }

  void clearSession() {
    _session = null;
  }

  void dispose() {
    _http.close(force: true);
  }
}

