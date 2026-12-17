import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../models/camera_info.dart';
import '../models/site_profile.dart';
import '../models/timeline_models.dart';
import '../services/blue_iris_client.dart';
import '../services/live_stream_pool.dart';
import '../services/native_stream_bridge.dart';
import '../services/site_store.dart';
import '../widgets/alerts_tab_view.dart';
import '../widgets/live_camera_tile.dart';
import 'day_timeline_screen.dart';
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
  bool _connecting = true;
  String? _connectionError;
  bool _isCellular = false;
  bool _appActive = true;
  bool _inSolo = false;
  bool _biometricLockEnabled = false;
  bool _switchingProfile = false;
  bool _supports2xGrid = false;
  int _activeTab = 0; // 0 = Live, 1 = Alerts, 2 = Settings
  int _streamEpoch = 0;
  int _connectGeneration = 0;

  Timer? _keepAliveTimer;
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
    _loadHardwareCapability();
    _loadBiometricSetting();
    _connectActiveSite();

    _keepAliveTimer = Timer.periodic(const Duration(seconds: 38), (_) => _runKeepAlive());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _keepAliveTimer?.cancel();
    _connSub?.cancel();
    LiveStreamPool.instance.disposeAll();
    _client.dispose();
    WakelockPlus.disable();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Only release hardware decoders on `paused` (actual background/lock), NOT `inactive`
    // (which fires for system permission dialogs like Microphone access and would black-screen Solo!).
    if (state == AppLifecycleState.paused) {
      if (_appActive) {
        setState(() => _appActive = false);
        LiveStreamPool.instance.disposeAll();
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

  Future<void> _loadHardwareCapability() async {
    final maxDecoders = await NativeStreamBridge.getMaxHardwareDecoders();
    final capable = maxDecoders >= 10;
    if (!mounted) return;
    setState(() {
      _supports2xGrid = capable;
      if (!capable && _viewMode == LiveViewMode.grid2x) {
        _viewMode = LiveViewMode.feed;
      }
    });
  }

  Future<void> _loadBiometricSetting() async {
    final enabled = await widget.store.loadBiometricLockEnabled();
    if (mounted) setState(() => _biometricLockEnabled = enabled);
  }

  Future<void> _connectActiveSite({bool clearExistingCameras = false}) async {
    if (!mounted) return;
    final gen = ++_connectGeneration;
    final targetSite = _activeSite;

    if (clearExistingCameras) {
      setState(() {
        _cameras = const [];
        _connecting = true;
        _connectionError = null;
      });
      await LiveStreamPool.instance.disposeAll();
    } else {
      setState(() {
        _connecting = true;
        _connectionError = null;
      });
    }

    final password = await widget.store.loadPassword(targetSite.id) ?? '';
    final ok = await _client.connectToSite(targetSite, password, preferLan: !_isCellular);
    if (!mounted || gen != _connectGeneration) return;

    if (!ok) {
      setState(() {
        _connecting = false;
        _connectionError = _client.lastError ?? 'Unable to connect to ${targetSite.name}.';
      });
      return;
    }

    // Auto-sync site name from Blue Iris server if it was still generic
    if (_client.systemName.isNotEmpty && targetSite.name == targetSite.wanHost) {
      final updated = targetSite.copyWith(name: _client.systemName);
      final idx = _sites.indexWhere((s) => s.id == updated.id);
      if (idx >= 0) {
        _sites[idx] = updated;
        if (_activeSite.id == updated.id) _activeSite = updated;
        await widget.store.saveSites(_sites);
      }
    }

    final cams = await _client.getCameras();
    await _client.refreshProfileStatus();
    if (!mounted || gen != _connectGeneration) return;

    setState(() {
      _cameras = cams;
      _connecting = false;
      _connectionError = cams.isEmpty ? 'Connected, but no cameras were returned.' : null;
      _streamEpoch++;
    });
  }

  Future<void> _runKeepAlive() async {
    if (!_appActive || _connecting) return;
    final ok = await _client.keepAlive();
    if (ok && mounted) {
      setState(() {});
      if (_cameras.isEmpty) {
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

  Future<void> _setViewMode(LiveViewMode mode) async {
    if (mode == _viewMode) return;
    HapticFeedback.selectionClick();
    setState(() => _viewMode = mode);
    await widget.store.saveViewMode(mode);
  }

  IconData _viewModeIcon(LiveViewMode mode, bool isIos) {
    return switch (mode) {
      LiveViewMode.feed => isIos ? CupertinoIcons.rectangle_stack : Icons.view_stream_rounded,
      LiveViewMode.list => isIos ? CupertinoIcons.list_bullet : Icons.view_agenda_outlined,
      LiveViewMode.grid2x => isIos ? CupertinoIcons.square_grid_2x2 : Icons.grid_view_rounded,
    };
  }

  Future<void> _openSolo(List<CameraInfo> list, int index) async {
    // Keep grid streams warm in LiveStreamPool so Grid <-> Full Screen is 0ms instant (no "Connecting...")!
    setState(() => _inSolo = true);

    final needsFullRefresh = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => SoloCameraScreen(
          siteId: _activeSite.id,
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
        _inSolo = false;
        // Only bump streamEpoch if Timeline Playback disposed the entire pool;
        // normal Solo -> Grid returns keep {prev, current, next} warm at 0ms!
        if (needsFullRefresh == true) {
          _streamEpoch++;
        }
      });
    }
  }

  Future<void> _openAlertTimeline(AlertFeedItem alert, CameraInfo camera) async {
    HapticFeedback.selectionClick();
    await LiveStreamPool.instance.disposeAll();
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DayTimelineScreen(
          client: _client,
          camera: camera,
          isCellular: _isCellular,
          initialUtcMs: alert.utcMs,
        ),
      ),
    );
    if (mounted) {
      setState(() => _streamEpoch++);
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
        await _connectActiveSite(clearExistingCameras: true);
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
    await _connectActiveSite(clearExistingCameras: true);
  }

  List<(int, String)> _buildProfileChoices() {
    final choices = <(int, String)>[];
    final maxCount = _client.profileNames.length > 8 ? _client.profileNames.length : 8;
    for (int i = 0; i < maxCount; i++) {
      final raw = i < _client.profileNames.length ? _client.profileNames[i].trim() : '';
      if (raw.isEmpty) {
        if (i == 0) {
          choices.add((0, 'Inactive'));
        }
        continue;
      }
      choices.add((i, raw));
    }
    return choices;
  }

  Future<void> _applyProfileChange(int profileIndex, {int lockMode = 2}) async {
    if (_switchingProfile) return;
    HapticFeedback.selectionClick();
    setState(() => _switchingProfile = true);
    try {
      final err = await _client.setProfile(profileIndex, lockMode: lockMode);
      if (err != null && mounted) {
        final msg = err.toLowerCase().contains('admin')
            ? 'Blue Iris requires Administrator permission on this user to change profiles (Settings → Users).'
            : 'Could not change profile: $err';
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
        );
      }
    } finally {
      if (mounted) setState(() => _switchingProfile = false);
    }
  }

  void _showProfilePicker() {
    if (!_client.isAuthenticated || _connecting || !_client.canChangeProfile) return;
    final choices = _buildProfileChoices();
    final activeIdx = _client.activeProfileIndex;
    final activeLock = _client.activeProfileLock;
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;

    if (isIos) {
      showCupertinoModalPopup<void>(
        context: context,
        builder: (ctx) => CupertinoActionSheet(
          title: const Text('Blue Iris Profile'),
          message: Text(
            'Active: ${_client.activeProfileName} (${activeLock == 2 ? 'Hold' : activeLock == 1 ? 'Temp' : 'Auto Schedule'})',
          ),
          actions: [
            for (final (idx, name) in choices)
              CupertinoActionSheetAction(
                onPressed: () {
                  Navigator.of(ctx).pop();
                  _applyProfileChange(idx, lockMode: 2);
                },
                child: Text(
                  idx == activeIdx ? '✓ $name' : name,
                  style: TextStyle(
                    fontWeight: idx == activeIdx ? FontWeight.w700 : FontWeight.w400,
                    color: idx == activeIdx ? const Color(0xFF10B981) : null,
                  ),
                ),
              ),
            CupertinoActionSheetAction(
              onPressed: () {
                Navigator.of(ctx).pop();
                _applyProfileChange(activeIdx >= 0 ? activeIdx : 1, lockMode: 0);
              },
              child: Text(
                activeLock == 0 ? '✓ Resume Auto Schedule' : 'Resume Auto Schedule',
                style: const TextStyle(color: Color(0xFF0284C7)),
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

    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final sheetBg = isDark ? const Color(0xFF11141C) : Colors.white;
    final dividerColor = isDark ? const Color(0xFF232836) : const Color(0xFFE5E7EB);
    final primaryText = theme.colorScheme.onSurface;
    final secondaryText = theme.colorScheme.onSurfaceVariant;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: sheetBg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.82),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
              Row(
                children: [
                  Text('Blue Iris Profile', style: TextStyle(color: primaryText, fontSize: 16, fontWeight: FontWeight.w700)),
                  const Spacer(),
                  Text(
                    activeLock == 2 ? 'Hold' : activeLock == 1 ? 'Temp' : 'Auto',
                    style: TextStyle(color: secondaryText, fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
              Divider(color: dividerColor, height: 14),
              for (final (idx, name) in choices)
                ListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  leading: Icon(
                    idx == activeIdx ? Icons.check_circle : Icons.radio_button_unchecked,
                    color: idx == activeIdx ? const Color(0xFF10B981) : secondaryText,
                    size: 20,
                  ),
                  title: Text(
                    name,
                    style: TextStyle(
                      color: primaryText,
                      fontWeight: idx == activeIdx ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                  subtitle: Text('Profile $idx', style: TextStyle(color: secondaryText, fontSize: 11.5)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _applyProfileChange(idx, lockMode: 2);
                  },
                ),
              Divider(color: dividerColor, height: 12),
              ListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                leading: const Icon(Icons.schedule_rounded, color: Color(0xFF0284C7), size: 20),
                title: const Text('Resume Auto Schedule', style: TextStyle(color: Color(0xFF0284C7), fontWeight: FontWeight.w600)),
                trailing: activeLock == 0 ? const Icon(Icons.check, color: Color(0xFF0284C7), size: 18) : null,
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _applyProfileChange(activeIdx >= 0 ? activeIdx : 1, lockMode: 0);
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showSiteSheet() {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final sheetBg = isDark ? const Color(0xFF11141C) : Colors.white;
    final dividerColor = isDark ? const Color(0xFF232836) : const Color(0xFFE5E7EB);
    final primaryText = theme.colorScheme.onSurface;
    final secondaryText = theme.colorScheme.onSurfaceVariant;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: sheetBg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.82),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                Row(
                  children: [
                    Text(
                      'Blue Iris Sites',
                      style: TextStyle(color: primaryText, fontSize: 16, fontWeight: FontWeight.w700),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _openAddOrEditSite();
                      },
                      icon: const Icon(Icons.add, size: 18, color: Color(0xFFDC2626)),
                      label: const Text('Add Site', style: TextStyle(color: Color(0xFFDC2626), fontWeight: FontWeight.w600)),
                    ),
                  ],
                ),
                Divider(color: dividerColor, height: 14),
                ..._sites.map((site) {
                  final active = site.id == _activeSite.id;
                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: Icon(
                      active ? Icons.radio_button_checked : Icons.radio_button_off,
                      color: active ? const Color(0xFF10B981) : secondaryText,
                    ),
                    title: Text(
                      site.name,
                      style: TextStyle(
                        color: primaryText,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                    subtitle: Text(
                      active && _client.usingLanEndpoint ? '${site.lanHost}:${site.lanPort} (LAN)' : site.displayEndpoint,
                      style: TextStyle(color: secondaryText, fontSize: 12),
                    ),
                    trailing: IconButton(
                      icon: Icon(Icons.edit_outlined, color: secondaryText, size: 20),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _openAddOrEditSite(existing: site);
                      },
                    ),
                    onTap: () async {
                      Navigator.of(ctx).pop();
                      if (site.id != _activeSite.id) {
                        _activeSite = site;
                        await widget.store.saveActiveSiteId(site.id);
                        await _connectActiveSite(clearExistingCameras: true);
                      }
                    },
                  );
                }),
                Divider(color: dividerColor, height: 14),
                SwitchListTile.adaptive(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  title: Text('Require Face ID / Fingerprint', style: TextStyle(color: primaryText, fontSize: 13.5)),
                  activeColor: const Color(0xFFDC2626),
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
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    final onSurface = theme.colorScheme.onSurface;
    final onSurfaceVariant = theme.colorScheme.onSurfaceVariant;

    return OrientationBuilder(
      builder: (context, orientation) {
        final isLandscape = orientation == Orientation.landscape;
        final visible = _visibleCameras;

        return Scaffold(
          backgroundColor: isLandscape ? Colors.black : theme.scaffoldBackgroundColor,
          appBar: isLandscape
              ? null
              : AppBar(
                  toolbarHeight: 46,
                  backgroundColor: theme.appBarTheme.backgroundColor,
                  elevation: 0,
                  bottom: PreferredSize(
                    preferredSize: const Size.fromHeight(0.8),
                    child: Container(
                      height: 0.8,
                      color: isDark ? const Color(0xFF1F2430) : const Color(0xFFE5E7EB),
                    ),
                  ),
                  titleSpacing: 10,
                  title: GestureDetector(
                    onTap: _showSiteSheet,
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
                                style: TextStyle(color: onSurface, fontSize: 13.5, fontWeight: FontWeight.w700),
                              ),
                            ),
                            Icon(
                              isIos ? CupertinoIcons.chevron_down : Icons.keyboard_arrow_down,
                              color: onSurfaceVariant,
                              size: isIos ? 13 : 16,
                            ),
                          ],
                        ),
                        Text(
                          _connecting
                              ? 'Connecting…'
                              : '${visible.length} live${_client.usingLanEndpoint ? ' • LAN' : _isCellular ? ' • 5G/LTE' : ''}',
                          style: TextStyle(color: onSurfaceVariant, fontSize: 9.5),
                        ),
                      ],
                    ),
                  ),
                  actions: [
                    // Blue Iris Profile pill at top (shows dropdown chevron ONLY when user has permission to change profiles)
                    if (_client.isAuthenticated && _client.activeProfileIndex >= 0)
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: Center(
                          child: GestureDetector(
                            onTap: _client.canChangeProfile ? _showProfilePicker : null,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              decoration: BoxDecoration(
                                color: isDark ? const Color(0xFF171B24) : const Color(0xFFF1F5F9),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: isDark ? const Color(0xFF2B3242) : const Color(0xFFCBD5E1),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (_switchingProfile)
                                    SizedBox(
                                      width: 9,
                                      height: 9,
                                      child: isIos
                                          ? const CupertinoActivityIndicator(radius: 4.5)
                                          : const CircularProgressIndicator(strokeWidth: 1.5, color: Color(0xFF10B981)),
                                    )
                                  else
                                    Container(
                                      width: 6.5,
                                      height: 6.5,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: _client.activeProfileIndex == 0
                                            ? const Color(0xFF6B7280)
                                            : const Color(0xFF10B981),
                                      ),
                                    ),
                                  const SizedBox(width: 4),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(maxWidth: 78),
                                    child: Text(
                                      _client.activeProfileName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: onSurface,
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  if (_client.canChangeProfile) ...[
                                    const SizedBox(width: 1),
                                    Icon(
                                      isIos ? CupertinoIcons.chevron_down : Icons.arrow_drop_down,
                                      color: onSurfaceVariant,
                                      size: isIos ? 11 : 15,
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (_activeTab == 0)
                      if (_supports2xGrid)
                        PopupMenuButton<LiveViewMode>(
                          tooltip: 'Change layout',
                          onSelected: _setViewMode,
                          color: isDark ? const Color(0xFF151922) : Colors.white,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                            side: BorderSide(
                              color: isDark ? const Color(0xFF262D3D) : const Color(0xFFE5E7EB),
                            ),
                          ),
                          icon: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _viewModeIcon(_viewMode, isIos),
                                color: onSurface,
                                size: isIos ? 18 : 20,
                              ),
                              Icon(
                                isIos ? CupertinoIcons.chevron_down : Icons.arrow_drop_down,
                                color: onSurfaceVariant,
                                size: isIos ? 11 : 15,
                              ),
                            ],
                          ),
                          itemBuilder: (ctx) => [
                            _buildLayoutMenuItem(
                              mode: LiveViewMode.feed,
                              label: '1×N Feed',
                              icon: _viewModeIcon(LiveViewMode.feed, isIos),
                              onSurface: onSurface,
                            ),
                            _buildLayoutMenuItem(
                              mode: LiveViewMode.list,
                              label: 'List View',
                              icon: _viewModeIcon(LiveViewMode.list, isIos),
                              onSurface: onSurface,
                            ),
                            _buildLayoutMenuItem(
                              mode: LiveViewMode.grid2x,
                              label: '2×N Grid',
                              icon: _viewModeIcon(LiveViewMode.grid2x, isIos),
                              onSurface: onSurface,
                            ),
                          ],
                        )
                      else
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            _viewMode == LiveViewMode.feed
                                ? (isIos ? CupertinoIcons.list_bullet : Icons.view_agenda_outlined)
                                : (isIos ? CupertinoIcons.rectangle_stack : Icons.view_stream_rounded),
                            color: onSurface,
                            size: isIos ? 19 : 21,
                          ),
                          tooltip: _viewMode == LiveViewMode.feed ? 'Switch to List View' : 'Switch to 1×N Feed',
                          onPressed: () => _setViewMode(
                            _viewMode == LiveViewMode.feed ? LiveViewMode.list : LiveViewMode.feed,
                          ),
                        ),
                  ],
                ),
          body: SafeArea(
            top: !isLandscape,
            bottom: false,
            child: (isLandscape || _activeTab == 0)
                ? _buildBody(visible, isLandscape)
                : _activeTab == 1
                    ? AlertsTabView(
                        client: _client,
                        cameras: visible,
                        onOpenAlert: _openAlertTimeline,
                      )
                    : _buildSettingsPlaceholder(theme, isDark, isIos),
          ),
          bottomNavigationBar: isLandscape
              ? null
              : _buildCompactBottomBar(theme, isDark, isIos),
        );
      },
    );
  }

  PopupMenuItem<LiveViewMode> _buildLayoutMenuItem({
    required LiveViewMode mode,
    required String label,
    required IconData icon,
    required Color onSurface,
  }) {
    final selected = _viewMode == mode;
    const accent = Color(0xFFDC2626);
    return PopupMenuItem<LiveViewMode>(
      value: mode,
      height: 40,
      child: Row(
        children: [
          Icon(icon, size: 18, color: selected ? accent : onSurface),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: selected ? accent : onSurface,
                fontSize: 13.5,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
          if (selected) Icon(Icons.check_rounded, size: 17, color: accent),
        ],
      ),
    );
  }

  Widget _buildBody(List<CameraInfo> cameras, bool isLandscape) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final onSurface = theme.colorScheme.onSurface;
    final onSurfaceVariant = theme.colorScheme.onSurfaceVariant;

    if (_connecting && cameras.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            defaultTargetPlatform == TargetPlatform.iOS
                ? const CupertinoActivityIndicator(radius: 13)
                : const CircularProgressIndicator(color: Color(0xFFDC2626)),
            const SizedBox(height: 12),
            Text('Connecting to Blue Iris…', style: TextStyle(color: onSurfaceVariant, fontSize: 13)),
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
                style: TextStyle(color: onSurface, fontSize: 13.5),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ElevatedButton(
                    onPressed: () => _connectActiveSite(clearExistingCameras: true),
                    style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFDC2626), foregroundColor: Colors.white),
                    child: const Text('Retry'),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton(
                    onPressed: () => _openAddOrEditSite(existing: _activeSite),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: onSurface,
                      side: BorderSide(color: theme.colorScheme.outlineVariant),
                    ),
                    child: const Text('Edit Site'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    // List View: Live camera feed on the LEFT (never cropped), camera location & details on the RIGHT
    if (_viewMode == LiveViewMode.list && !isLandscape) {
      final cardBg = isDark ? const Color(0xFF10131A) : Colors.white;
      final cardBorder = isDark ? const Color(0xFF1F2430) : const Color(0xFFE2E8F0);
      final ptzBg = isDark ? const Color(0xFF17253B) : const Color(0xFFE0F2FE);
      final ptzFg = isDark ? const Color(0xFF38BDF8) : const Color(0xFF0284C7);

      return _wrapPullToRefresh(
        ListView.separated(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        itemCount: cameras.length,
        separatorBuilder: (_, __) => const SizedBox(height: 8),
        itemBuilder: (context, idx) {
          final cam = cameras[idx];
          final resText = (cam.width > 0 && cam.height > 0) ? '${cam.width}×${cam.height}' : cam.id;
          return GestureDetector(
            onTap: () => _openSolo(cameras, idx),
            child: Container(
              height: 102,
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: cardBorder),
              ),
              clipBehavior: Clip.antiAlias,
              child: Row(
                children: [
                  // Left: Live camera feed (BoxFit.contain — never cropped!)
                  SizedBox(
                    width: 164,
                    height: 102,
                    child: LiveCameraTile(
                      key: ValueKey('list_${_activeSite.id}_${cam.id}'),
                      siteId: _activeSite.id,
                      client: _client,
                      camera: cam,
                      quality: VideoQuality.auto,
                      isGrid: true,
                      isCellular: _isCellular,
                      isAppActive: _appActive,
                      streamEpoch: _streamEpoch,
                      showNameOverlay: false,
                      suppressUrlUpdates: _inSolo,
                      onTap: () => _openSolo(cameras, idx),
                      onAuthExpired: _handleStreamAuthExpired,
                    ),
                  ),

                  // Right: Camera location, site name, status, resolution & PTZ badge
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            cam.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: onSurface,
                              fontSize: 14.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '${_activeSite.name}  •  $resText',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: onSurfaceVariant, fontSize: 11.5),
                          ),
                          const SizedBox(height: 7),
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 7,
                                    height: 7,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: cam.isNoSignal || !cam.isOnline
                                          ? const Color(0xFFD97706)
                                          : const Color(0xFF10B981),
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    cam.isNoSignal ? 'No Signal' : (cam.isOnline ? 'Live' : 'Status'),
                                    style: TextStyle(
                                      color: cam.isNoSignal || !cam.isOnline
                                          ? const Color(0xFFD97706)
                                          : const Color(0xFF059669),
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                              if (cam.isPtzSupported)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                  decoration: BoxDecoration(
                                    color: ptzBg,
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(color: ptzFg, width: 0.7),
                                  ),
                                  child: Text(
                                    'PTZ',
                                    style: TextStyle(color: ptzFg, fontSize: 9.5, fontWeight: FontWeight.w700),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),

                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Icon(Icons.chevron_right, color: onSurfaceVariant, size: 20),
                  ),
                ],
              ),
            ),
          );
        },
        ),
      );
    }

    // Portrait 1×N Full-Width Feed (default on all phones: crisp 480p hardware decode, loads strictly on scroll)
    if (_viewMode == LiveViewMode.feed && !isLandscape) {
      return _wrapPullToRefresh(
        ListView.separated(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          itemCount: cameras.length,
          separatorBuilder: (_, __) => const SizedBox(height: 6),
          itemBuilder: (context, idx) {
            final cam = cameras[idx];
            return AspectRatio(
              aspectRatio: 16.0 / 9.8,
              child: LiveCameraTile(
                key: ValueKey('feed_${_activeSite.id}_${cam.id}'),
                siteId: _activeSite.id,
                client: _client,
                camera: cam,
                quality: VideoQuality.q480p,
                isGrid: true,
                isCellular: _isCellular,
                isAppActive: _appActive,
                streamEpoch: _streamEpoch,
                suppressUrlUpdates: _inSolo,
                onTap: () => _openSolo(cameras, idx),
                onAuthExpired: _handleStreamAuthExpired,
              ),
            );
          },
        ),
      );
    }

    // 2×N Grid View (capable flagship phones in Portrait, and 2-3 columns in Landscape; BoxFit.contain never crops video!)
    final cols = isLandscape
        ? (cameras.length <= 1 ? 1 : cameras.length <= 4 ? 2 : 3)
        : 2;

    final grid = GridView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.all(isLandscape ? 2 : 4),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: cols,
        mainAxisSpacing: isLandscape ? 2 : 4,
        crossAxisSpacing: isLandscape ? 2 : 4,
        childAspectRatio: isLandscape ? (16.0 / 10.2) : (16.0 / 10.4),
      ),
      itemCount: cameras.length,
      itemBuilder: (context, idx) {
        final cam = cameras[idx];
        return LiveCameraTile(
          key: ValueKey('grid_${_activeSite.id}_${cam.id}'),
          siteId: _activeSite.id,
          client: _client,
          camera: cam,
          quality: VideoQuality.auto,
          isGrid: true,
          isCellular: _isCellular,
          isAppActive: _appActive,
          streamEpoch: _streamEpoch,
          suppressUrlUpdates: _inSolo,
          onTap: () => _openSolo(cameras, idx),
          onAuthExpired: _handleStreamAuthExpired,
        );
      },
    );
    return isLandscape ? grid : _wrapPullToRefresh(grid);
  }

  /// Deliberate pull-to-refresh from the very top edge (`displacement: 76`, `onEdge`)
  /// so normal scrolling never triggers a reconnect by mistake.
  Widget _wrapPullToRefresh(Widget child) {
    return RefreshIndicator(
      color: const Color(0xFFDC2626),
      displacement: 76,
      edgeOffset: 4,
      triggerMode: RefreshIndicatorTriggerMode.onEdge,
      onRefresh: () => _connectActiveSite(clearExistingCameras: true),
      child: child,
    );
  }

  Widget _buildCompactBottomBar(ThemeData theme, bool isDark, bool isIos) {
    final bg = isDark ? const Color(0xFF0E1015) : Colors.white;
    final border = isDark ? const Color(0xFF1F2430) : const Color(0xFFE5E7EB);
    const activeColor = Color(0xFFDC2626);
    final inactiveColor = theme.colorScheme.onSurfaceVariant;

    Widget tabItem(int idx, String label, IconData icon, IconData activeIcon) {
      final selected = _activeTab == idx;
      final color = selected ? activeColor : inactiveColor;
      return Expanded(
        child: InkWell(
          onTap: () {
            if (_activeTab != idx) {
              HapticFeedback.selectionClick();
              setState(() => _activeTab = idx);
            }
          },
          child: SizedBox(
            height: 46,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(selected ? activeIcon : icon, color: color, size: 19),
                const SizedBox(height: 2),
                Text(
                  label,
                  style: TextStyle(
                    color: color,
                    fontSize: 10,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: bg,
        border: Border(top: BorderSide(color: border, width: 0.8)),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            tabItem(
              0,
              'Live',
              isIos ? CupertinoIcons.videocam : Icons.videocam_outlined,
              isIos ? CupertinoIcons.videocam_fill : Icons.videocam_rounded,
            ),
            tabItem(
              1,
              'Alerts',
              isIos ? CupertinoIcons.bell : Icons.notifications_none_rounded,
              isIos ? CupertinoIcons.bell_fill : Icons.notifications_rounded,
            ),
            tabItem(
              2,
              'Settings',
              isIos ? CupertinoIcons.gear : Icons.settings_outlined,
              isIos ? CupertinoIcons.gear_solid : Icons.settings_rounded,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSettingsPlaceholder(ThemeData theme, bool isDark, bool isIos) {
    final onSurface = theme.colorScheme.onSurface;
    final onSurfaceVariant = theme.colorScheme.onSurfaceVariant;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isIos ? CupertinoIcons.gear : Icons.settings_outlined,
              color: onSurfaceVariant,
              size: 40,
            ),
            const SizedBox(height: 12),
            Text(
              'Settings',
              style: TextStyle(color: onSurface, fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'App preferences and advanced options coming soon.',
              textAlign: TextAlign.center,
              style: TextStyle(color: onSurfaceVariant, fontSize: 12.5),
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: _showSiteSheet,
              icon: const Icon(Icons.dns_outlined, size: 17),
              label: const Text('Manage Blue Iris Sites'),
              style: OutlinedButton.styleFrom(
                foregroundColor: onSurface,
                side: BorderSide(color: theme.colorScheme.outlineVariant),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

