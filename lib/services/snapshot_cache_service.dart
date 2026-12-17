import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'blue_iris_client.dart';

/// Ultra-lightweight memory + disk snapshot cache for instant (<50ms) cold-start
/// and site-switch tile backdrops, plus lightweight JPEG overflow refresh on budget devices.
class SnapshotCacheService {
  SnapshotCacheService._();

  static final SnapshotCacheService instance = SnapshotCacheService._();

  static const int _maxMemoryEntries = 36;
  static const int _maxConcurrentFetches = 2;

  final LinkedHashMap<String, Uint8List> _memCache = LinkedHashMap<String, Uint8List>();
  final Map<String, DateTime> _lastRefreshed = {};
  final Set<String> _inFlight = {};
  final List<_SnapshotJob> _queue = [];
  int _activeFetches = 0;

  Directory? _cacheDir;
  HttpClient? _http;

  HttpClient get _client {
    return _http ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..idleTimeout = const Duration(seconds: 10)
      ..maxConnectionsPerHost = 3
      ..badCertificateCallback = (_, __, ___) => true;
  }

  String _cacheKey(String siteId, String cameraId) => '${siteId}_$cameraId';

  String _fileNameForKey(String key) {
    final hash = md5.convert(utf8.encode(key)).toString();
    return 'snap_$hash.jpg';
  }

  Future<Directory> _ensureCacheDir() async {
    if (_cacheDir != null) return _cacheDir!;
    final dir = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}signal_direct_snaps');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cacheDir = dir;
    return dir;
  }

  /// Synchronously returns in-memory cached JPEG bytes if available (0ms).
  Uint8List? getMemoryCached(String siteId, String cameraId) {
    final key = _cacheKey(siteId, cameraId);
    final bytes = _memCache.remove(key);
    if (bytes != null) {
      _memCache[key] = bytes; // Refresh LRU position
    }
    return bytes;
  }

  /// Loads cached JPEG bytes from memory or disk cache (<5ms on cold app start).
  Future<Uint8List?> loadCached(String siteId, String cameraId) async {
    final mem = getMemoryCached(siteId, cameraId);
    if (mem != null) return mem;

    try {
      final key = _cacheKey(siteId, cameraId);
      final dir = await _ensureCacheDir();
      final file = File('${dir.path}${Platform.pathSeparator}${_fileNameForKey(key)}');
      if (await file.exists()) {
        final bytes = await file.readAsBytes();
        if (_looksLikeJpeg(bytes)) {
          _putMemory(key, bytes);
          return bytes;
        }
      }
    } catch (_) {}
    return null;
  }

  /// Quietly refreshes the cached snapshot in the background (throttled so it never
  /// competes with live H.264 stream startups).
  void scheduleBackgroundRefresh({
    required String siteId,
    required String cameraId,
    required String url,
    Duration minInterval = const Duration(seconds: 90),
    void Function(Uint8List bytes)? onUpdated,
  }) {
    final key = _cacheKey(siteId, cameraId);
    final last = _lastRefreshed[key];
    if (last != null && DateTime.now().difference(last) < minInterval) return;
    if (_inFlight.contains(key)) return;

    _inFlight.add(key);
    _queue.add(_SnapshotJob(key: key, url: url, onUpdated: onUpdated));
    _pumpQueue();
  }

  /// Directly fetches a fresh JPEG frame (used by Smart Overflow mode when a budget device
  /// exceeds its hardware H.264 decoder limit).
  Future<Uint8List?> fetchLiveSnapshot({
    required String siteId,
    required String cameraId,
    required String url,
  }) async {
    final bytes = await _downloadJpeg(url);
    if (bytes != null) {
      final key = _cacheKey(siteId, cameraId);
      _putMemory(key, bytes);
      _lastRefreshed[key] = DateTime.now();
      unawaited(_writeDisk(key, bytes));
    }
    return bytes;
  }

  void _pumpQueue() {
    while (_activeFetches < _maxConcurrentFetches && _queue.isNotEmpty) {
      final job = _queue.removeAt(0);
      _activeFetches++;
      _runJob(job);
    }
  }

  Future<void> _runJob(_SnapshotJob job) async {
    try {
      final bytes = await _downloadJpeg(job.url);
      if (bytes != null) {
        _putMemory(job.key, bytes);
        _lastRefreshed[job.key] = DateTime.now();
        unawaited(_writeDisk(job.key, bytes));
        job.onUpdated?.call(bytes);
      }
    } finally {
      _inFlight.remove(job.key);
      _activeFetches--;
      _pumpQueue();
    }
  }

  Future<Uint8List?> _downloadJpeg(String url) async {
    try {
      final req = await _client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 4));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.userAgentHeader, BlueIrisClient.browserUserAgent);
      req.headers.set(HttpHeaders.acceptHeader, 'image/jpeg,image/*,*/*;q=0.8');
      final resp = await req.close().timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        return null;
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(const Duration(seconds: 5))) {
        builder.add(chunk);
        if (builder.length > 512 * 1024) return null; // Guard against runaway payload
      }
      final bytes = builder.takeBytes();
      return _looksLikeJpeg(bytes) ? bytes : null;
    } catch (_) {
      return null;
    }
  }

  void _putMemory(String key, Uint8List bytes) {
    _memCache.remove(key);
    _memCache[key] = bytes;
    while (_memCache.length > _maxMemoryEntries) {
      _memCache.remove(_memCache.keys.first);
    }
  }

  Future<void> _writeDisk(String key, Uint8List bytes) async {
    try {
      final dir = await _ensureCacheDir();
      final file = File('${dir.path}${Platform.pathSeparator}${_fileNameForKey(key)}');
      await file.writeAsBytes(bytes, flush: false);
    } catch (_) {}
  }

  static bool _looksLikeJpeg(Uint8List bytes) =>
      bytes.length >= 4 && bytes[0] == 0xFF && bytes[1] == 0xD8;
}

class _SnapshotJob {
  final String key;
  final String url;
  final void Function(Uint8List bytes)? onUpdated;

  _SnapshotJob({required this.key, required this.url, this.onUpdated});
}
