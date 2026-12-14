import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../models/camera_info.dart';
import '../models/site_profile.dart';
import '../services/blue_iris_client.dart';
import '../services/native_stream_bridge.dart';
import '../services/site_store.dart';
import '../widgets/live_camera_tile.dart';
import 'site_form_screen.dart';
import 'solo_camera_screen.dart';

/// Main Live Camera Wall:
/// - Default Grid View (smart 2-col in Portrait with full-width panoramic support; edge-to-edge mosaic in Landscape)
/// - 1-tap toggle to List View (full-width native-aspect cards)
/// - Multi-Site Switcher & Manager (auto-named from Blue Iris server)
/// - Strict background lifecycle (immediately releases hardware decoders on pause/lock)
class LiveWallScreen extends StatefulWidget {
  final SiteStore store;
  final List<SiteProfile> initialSites;
  final SiteProfile initialActiveSite;
  final LiveViewMode initialViewMode;

  const LiveWallScreen({
    super.key,
    required this.store,
    required this.initialSites,
    required this.initialActiveSite,
    required this.initialViewMode,
  });

  @override
  State<LiveWallScreen> createState() => _LiveWallScreenState();
}

class _LiveWallScreenState extends State<LiveWallScreen> with WidgetsBindingObserver {
  final BlueIrisClient _client = BlueIrisClient();

  late List<SiteProfile> _sites;
  late SiteProfile _activeSite;
  late LiveViewMode _viewMode;

  List<CameraInfo> _cameras = const [];
  Map<String, AiAlertInfo> _aiAlerts = const {};
  bool _connecting = true;
  String? _connectionError;
  bool _isCellular = false;
  bool _appActive = true;
  bool _biometricLockEnabled = false;
  int _streamEpoch = 0;

  Timer? _keepAliveTimer;
  Timer? _aiPollTimer;
  StreamSubscription<List<ConnectivityResult>>? _connSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WakelockPlus.enable();

    _sites = List.of(widget.initialSites);
    _activeSite = widget.initialActiveSite;
    _viewMode = widget.initialViewMode;

    _initConnectivity();
    _loadBiometricSetting();
    _connectActiveSite();

    _keepAliveTimer = Timer.periodic(const Duration(seconds: 38), (_) => _runKeepAlive());
    _aiPollTimer = Timer.periodic(const Duration(seconds: 7), (_) => _pollAiAlerts());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _keepAliveTimer?.cancel();
    _aiPollTimer?.cancel();
    _connSub?.cancel();
    NativeStreamBridge.disposeAllStreams();
    _client.dispose();
    WakelockPlus.disable();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      if (_appActive) {
        setState(() => _appActive = false);
        NativeStreamBridge.disposeAllStreams();
      }
    } else if (state == AppLifecycleState.resumed) {
      if (!_appActive) {
        setState(() {
          _appActive = true;
          _streamEpoch++;
        });
        _runKeepAlive();
      }
    }
  }

  Future<void> _initConnectivity() async {
    final initial = await Connectivity().checkConnectivity();
    _updateCellularState(initial);
    _connSub = Connectivity().onConnectivityChanged.listen((results) {
      final wasCell = _isCellular;
      _updateCellularState(results);
      if (wasCell != _isCellular && _appActive) {
        // Seamless Wi-Fi <-> 5G handoff (re-probes LAN/WAN once without triggering Blue Iris IP ban)
        _connectActiveSite();
      }
    });
  }

  void _updateCellularState(List<ConnectivityResult> results) {
    final cellOnly = results.contains(ConnectivityResult.mobile) &&
        !results.contains(ConnectivityResult.wifi) &&
        !results.contains(ConnectivityResult.ethernet);
    if (cellOnly != _isCellular && mounted) {
      setState(() => _isCellular = cellOnly);
    }
  }

  Future<void> _loadBiometricSetting() async {
    final enabled = await widget.store.loadBiometricLockEnabled();
    if (mounted) setState(() => _biometricLockEnabled = enabled);
  }

  Future<void> _connectActiveSite() async {
    if (!mounted) return;
    setState(() {
      _connecting = true;
      _connectionError = null;
    });

    final password = await widget.store.loadPassword(_activeSite.id) ?? '';
    final ok = await _client.connectToSite(_activeSite, password, preferLan: !_isCellular);
    if (!mounted) return;

    if (!ok) {
      setState(() {
        _connecting = false;
        _connectionError = _client.lastError ?? 'Unable to connect to ${_activeSite.name}.';
      });
      return;
    }

    // Auto-sync site name from Blue Iris server if it was still generic
    if (_client.systemName.isNotEmpty && _activeSite.name == _activeSite.wanHost) {
      final updated = _activeSite.copyWith(name: _client.systemName);
      final idx = _sites.indexWhere((s) => s.id == updated.id);
      if (idx >= 0) {
        _sites[idx] = updated;
        _activeSite = updated;
        await widget.store.saveSites(_sites);
      }
    }

    final cams = await _client.getCameras();
    if (!mounted) return;

    setState(() {
      _cameras = cams;
      _connecting = false;
      _connectionError = cams.isEmpty ? 'Connected, but no cameras were returned.' : null;
      _streamEpoch++;
    });
    _pollAiAlerts();
  }

  Future<void> _runKeepAlive() async {
    if (!_appActive || _connecting) return;
    final ok = await _client.keepAlive();
    if (ok && _cameras.isEmpty && mounted) {
      final cams = await _client.getCameras();
      if (mounted && cams.isNotEmpty) {
        setState(() {
          _cameras = cams;
          _connectionError = null;
          _streamEpoch++;
        });
      }
    }
  }

  Future<void> _pollAiAlerts() async {
    if (!_appActive || !_client.isAuthenticated || _cameras.isEmpty) return;
    final alerts = await _client.getRecentAiDetections();
    if (mounted) setState(() => _aiAlerts = alerts);
  }

  void _handleStreamAuthExpired() {
    if (!_connecting) {
      _runKeepAlive().then((_) {
        if (mounted && _client.isAuthenticated) {
          setState(() => _streamEpoch++);
        }
      });
    }
  }

  List<CameraInfo> get _visibleCameras {
    final hidden = _activeSite.hiddenCameraIds.map((e) => e.toLowerCase()).toSet();
    return _cameras.where((c) => !hidden.contains(c.id.toLowerCase())).toList();
  }

  Future<void> _toggleViewMode() async {
    final next = _viewMode == LiveViewMode.grid ? LiveViewMode.list : LiveViewMode.grid;
    setState(() => _viewMode = next);
    await widget.store.saveViewMode(next);
  }

  Future<void> _openSolo(List<CameraInfo> list, int index) async {
    // Pause grid decoders while in Solo so Solo gets 100% full HD/4K hardware headroom
    setState(() => _appActive = false);
    NativeStreamBridge.disposeAllStreams();

    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SoloCameraScreen(
          client: _client,
          cameras: list,
          initialIndex: index,
          isCellular: _isCellular,
          onAuthExpired: _handleStreamAuthExpired,
        ),
      ),
    );

    if (mounted) {
      setState(() {
        _appActive = true;
        _streamEpoch++;
      });
    }
  }

  Future<void> _openAddOrEditSite({SiteProfile? existing}) async {
    final existingPwd = existing != null ? await widget.store.loadPassword(existing.id) : null;
    if (!mounted) return;

    final res = await Navigator.of(context).push<SiteFormResult>(
      MaterialPageRoute(
        builder: (_) => SiteFormScreen(existing: existing, existingPassword: existingPwd),
      ),
    );
    if (res == null || !mounted) return;

    if (res.deleted) {
      _sites.removeWhere((s) => s.id == res.profile.id);
      await widget.store.deletePassword(res.profile.id);
      await widget.store.saveSites(_sites);
      if (_sites.isEmpty) {
        await widget.store.saveActiveSiteId(null);
        if (!mounted) return;
        final first = await Navigator.of(context).push<SiteFormResult>(
          MaterialPageRoute(builder: (_) => const SiteFormScreen(isFirstRun: true)),
        );
        if (first != null && mounted) {
          _sites = [first.profile];
          _activeSite = first.profile;
          await widget.store.savePassword(first.profile.id, first.password);
          await widget.store.saveSites(_sites);
          await widget.store.saveActiveSiteId(first.profile.id);
          await _connectActiveSite();
        }
        return;
      }
      if (_activeSite.id == res.profile.id) {
        _activeSite = _sites.first;
        await widget.store.saveActiveSiteId(_activeSite.id);
        await _connectActiveSite();
      } else {
        setState(() {});
      }
      return;
    }

    await widget.store.savePassword(res.profile.id, res.password);
    final idx = _sites.indexWhere((s) => s.id == res.profile.id);
    if (idx >= 0) {
      _sites[idx] = res.profile;
    } else {
      _sites.add(res.profile);
    }
    _activeSite = res.profile;
    await widget.store.saveSites(_sites);
    await widget.store.saveActiveSiteId(_activeSite.id);
    await _connectActiveSite();
  }

  void _showSiteSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF11141C),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const Text(
                      'Blue Iris Sites',
                      style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _openAddOrEditSite();
                      },
                      icon: const Icon(Icons.add, size: 18, color: Color(0xFFEF4444)),
                      label: const Text('Add Site', style: TextStyle(color: Color(0xFFEF4444), fontWeight: FontWeight.w600)),
                    ),
                  ],
                ),
                const Divider(color: Color(0xFF232836), height: 14),
                ..._sites.map((site) {
                  final active = site.id == _activeSite.id;
                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: Icon(
                      active ? Icons.radio_button_checked : Icons.radio_button_off,
                      color: active ? const Color(0xFF10B981) : const Color(0xFF6B7280),
                    ),
                    title: Text(
                      site.name,
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                    subtitle: Text(
                      active && _client.usingLanEndpoint ? '${site.lanHost}:${site.lanPort} (LAN)' : site.displayEndpoint,
                      style: const TextStyle(color: Color(0xFF9CA3AF), fontSize: 12),
                    ),
                    trailing: IconButton(
                      icon: const Icon(Icons.edit_outlined, color: Color(0xFF9CA3AF), size: 20),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _openAddOrEditSite(existing: site);
                      },
                    ),
                    onTap: () async {
                      Navigator.of(ctx).pop();
                      if (site.id != _activeSite.id) {
                        NativeStreamBridge.disposeAllStreams();
                        _activeSite = site;
                        await widget.store.saveActiveSiteId(site.id);
                        await _connectActiveSite();
                      }
                    },
                  );
                }),
                const Divider(color: Color(0xFF232836), height: 14),
                SwitchListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  title: const Text('Require Face ID / Fingerprint', style: TextStyle(color: Color(0xFFD1D5DB), fontSize: 13.5)),
                  activeThumbColor: const Color(0xFFDC2626),
                  value: _biometricLockEnabled,
                  onChanged: (v) async {
                    setState(() => _biometricLockEnabled = v);
                    await widget.store.saveBiometricLockEnabled(v);
                    if (ctx.mounted) Navigator.of(ctx).pop();
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return OrientationBuilder(
      builder: (context, orientation) {
        final isLandscape = orientation == Orientation.landscape;
        final visible = _visibleCameras;

        return Scaffold(
          backgroundColor: Colors.black,
          appBar: isLandscape
              ? null
              : AppBar(
                  backgroundColor: const Color(0xFF0E1015),
                  elevation: 0,
                  titleSpacing: 12,
                  title: GestureDetector(
                    onTap: _showSiteSheet,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(5),
                          child: Image.asset('assets/icon-1024.png', width: 24, height: 24),
                        ),
                        const SizedBox(width: 9),
                        Flexible(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: Text(
                                      _activeSite.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(color: Colors.white, fontSize: 14.5, fontWeight: FontWeight.w700),
                                    ),
                                  ),
                                  const Icon(Icons.keyboard_arrow_down, color: Color(0xFF9CA3AF), size: 18),
                                ],
                              ),
                              Text(
                                _connecting
                                    ? 'Connecting…'
                                    : '${visible.length} live${_client.usingLanEndpoint ? ' • LAN' : _isCellular ? ' • 5G/LTE' : ''}',
                                style: const TextStyle(color: Color(0xFF9CA3AF), fontSize: 10.5),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  actions: [
                    IconButton(
                      icon: Icon(
                        _viewMode == LiveViewMode.grid ? Icons.view_agenda_outlined : Icons.grid_view_rounded,
                        color: const Color(0xFFE5E7EB),
                      ),
                      tooltip: _viewMode == LiveViewMode.grid ? 'Switch to List View' : 'Switch to Grid View',
                      onPressed: _toggleViewMode,
                    ),
                    IconButton(
                      icon: const Icon(Icons.refresh, color: Color(0xFFE5E7EB)),
                      tooltip: 'Reconnect & refresh',
                      onPressed: _connectActiveSite,
                    ),
                  ],
                ),
          body: SafeArea(
            top: !isLandscape,
            bottom: !isLandscape,
            child: _buildBody(visible, isLandscape),
          ),
        );
      },
    );
  }

  Widget _buildBody(List<CameraInfo> cameras, bool isLandscape) {
    if (_connecting && cameras.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: Color(0xFFDC2626)),
            SizedBox(height: 12),
            Text('Connecting to Blue Iris…', style: TextStyle(color: Color(0xFF9CA3AF), fontSize: 13)),
          ],
        ),
      );
    }

    if (_connectionError != null && cameras.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_off_rounded, color: Color(0xFFEF4444), size: 42),
              const SizedBox(height: 12),
              Text(
                _connectionError!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Color(0xFFE5E7EB), fontSize: 13.5),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ElevatedButton(
                    onPressed: _connectActiveSite,
                    style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFDC2626), foregroundColor: Colors.white),
                    child: const Text('Retry'),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton(
                    onPressed: () => _openAddOrEditSite(existing: _activeSite),
                    style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Color(0xFF374151))),
                    child: const Text('Edit Site'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    // Landscape: Edge-to-edge zero-waste wall filling the entire screen cleanly
    if (isLandscape) {
      return _buildLandscapeWall(cameras);
    }

    // Portrait List View: crisp full-width native-aspect cards (never crops video!)
    if (_viewMode == LiveViewMode.list) {
      return ListView.separated(
        padding: const EdgeInsets.all(6),
        itemCount: cameras.length,
        separatorBuilder: (_, __) => const SizedBox(height: 6),
        itemBuilder: (context, idx) {
          final cam = cameras[idx];
          return AspectRatio(
            aspectRatio: cam.nativeAspectRatio,
            child: LiveCameraTile(
              client: _client,
              camera: cam,
              quality: VideoQuality.auto,
              isGrid: true,
              isCellular: _isCellular,
              isAppActive: _appActive,
              streamEpoch: _streamEpoch,
              aiAlert: _aiAlerts[cam.id],
              onTap: () => _openSolo(cameras, idx),
              onAuthExpired: _handleStreamAuthExpired,
            ),
          );
        },
      );
    }

    // Portrait Grid View (Default): smart 2-column rows where panoramic cameras span full width cleanly
    return _buildPortraitSmartGrid(cameras);
  }

  Widget _buildPortraitSmartGrid(List<CameraInfo> cameras) {
    final rows = <List<(int index, CameraInfo cam)>>[];
    var pending = <(int, CameraInfo)>[];

    for (int i = 0; i < cameras.length; i++) {
      final cam = cameras[i];
      if (cam.isPanoramic) {
        if (pending.isNotEmpty) {
          rows.add(pending);
          pending = [];
        }
        rows.add([(i, cam)]);
      } else {
        pending.add((i, cam));
        if (pending.length == 2) {
          rows.add(pending);
          pending = [];
        }
      }
    }
    if (pending.isNotEmpty) rows.add(pending);

    return ListView.separated(
      padding: const EdgeInsets.all(4),
      itemCount: rows.length,
      separatorBuilder: (_, __) => const SizedBox(height: 4),
      itemBuilder: (context, rIdx) {
        final row = rows[rIdx];
        if (row.length == 1) {
          final (camIdx, cam) = row[0];
          return AspectRatio(
            aspectRatio: cam.nativeAspectRatio,
            child: LiveCameraTile(
              client: _client,
              camera: cam,
              quality: VideoQuality.auto,
              isGrid: true,
              isCellular: _isCellular,
              isAppActive: _appActive,
              streamEpoch: _streamEpoch,
              aiAlert: _aiAlerts[cam.id],
              onTap: () => _openSolo(cameras, camIdx),
              onAuthExpired: _handleStreamAuthExpired,
            ),
          );
        }

        final (idxA, camA) = row[0];
        final (idxB, camB) = row[1];
        // Height-matched proportional row width so neither tile wastes vertical space or crops
        final flexA = (camA.nativeAspectRatio * 100).round().clamp(50, 220);
        final flexB = (camB.nativeAspectRatio * 100).round().clamp(50, 220);
        final rowAspect = camA.nativeAspectRatio + camB.nativeAspectRatio;

        return AspectRatio(
          aspectRatio: rowAspect,
          child: Row(
            children: [
              Expanded(
                flex: flexA,
                child: LiveCameraTile(
                  client: _client,
                  camera: camA,
                  quality: VideoQuality.auto,
                  isGrid: true,
                  isCellular: _isCellular,
                  isAppActive: _appActive,
                  streamEpoch: _streamEpoch,
                  aiAlert: _aiAlerts[camA.id],
                  onTap: () => _openSolo(cameras, idxA),
                  onAuthExpired: _handleStreamAuthExpired,
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                flex: flexB,
                child: LiveCameraTile(
                  client: _client,
                  camera: camB,
                  quality: VideoQuality.auto,
                  isGrid: true,
                  isCellular: _isCellular,
                  isAppActive: _appActive,
                  streamEpoch: _streamEpoch,
                  aiAlert: _aiAlerts[camB.id],
                  onTap: () => _openSolo(cameras, idxB),
                  onAuthExpired: _handleStreamAuthExpired,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildLandscapeWall(List<CameraInfo> cameras) {
    final cols = cameras.length <= 1
        ? 1
        : cameras.length <= 4
            ? 2
            : 3;

    return GridView.builder(
      padding: const EdgeInsets.all(2),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: cols,
        mainAxisSpacing: 2,
        crossAxisSpacing: 2,
        childAspectRatio: 16.0 / 9.0,
      ),
      itemCount: cameras.length,
      itemBuilder: (context, idx) {
        final cam = cameras[idx];
        return LiveCameraTile(
          client: _client,
          camera: cam,
          quality: VideoQuality.auto,
          isGrid: true,
          isCellular: _isCellular,
          isAppActive: _appActive,
          streamEpoch: _streamEpoch,
          aiAlert: _aiAlerts[cam.id],
          onTap: () => _openSolo(cameras, idx),
          onAuthExpired: _handleStreamAuthExpired,
        );
      },
    );
  }
}

