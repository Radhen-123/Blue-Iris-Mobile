import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';
import 'models/site_profile.dart';
import 'screens/live_wall_screen.dart';
import 'screens/site_form_screen.dart';
import 'services/site_store.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  runApp(const SignalDirectApp());
}

class SignalDirectApp extends StatelessWidget {
  const SignalDirectApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Signal Direct',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: Colors.black,
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFDC2626),
          secondary: Color(0xFF38BDF8),
          surface: Color(0xFF0E1015),
        ),
      ),
      home: const _BootstrapGate(),
    );
  }
}

/// Sign-in-once boot router:
/// - If any Blue Iris site is saved, goes straight into `LiveWallScreen` (never shows login page again!).
/// - Only opens `SiteFormScreen` on first-ever launch when zero sites exist.
class _BootstrapGate extends StatefulWidget {
  const _BootstrapGate();

  @override
  State<_BootstrapGate> createState() => _BootstrapGateState();
}

class _BootstrapGateState extends State<_BootstrapGate> {
  final SiteStore _store = SiteStore();
  bool _loading = true;
  bool _biometricLocked = false;
  List<SiteProfile> _sites = const [];
  SiteProfile? _activeSite;
  LiveViewMode _viewMode = LiveViewMode.grid;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    final sites = await _store.loadSites();
    final activeId = await _store.loadActiveSiteId();
    final viewMode = await _store.loadViewMode();
    final requireBio = await _store.loadBiometricLockEnabled();

    if (requireBio && sites.isNotEmpty) {
      final unlocked = await _authenticateBiometric();
      if (!unlocked) {
        if (mounted) {
          setState(() {
            _loading = false;
            _biometricLocked = true;
          });
        }
        return;
      }
    }

    if (!mounted) return;
    if (sites.isEmpty) {
      setState(() => _loading = false);
      _promptFirstSite();
      return;
    }

    final active = sites.firstWhere(
      (s) => s.id == activeId,
      orElse: () => sites.first,
    );
    setState(() {
      _sites = sites;
      _activeSite = active;
      _viewMode = viewMode;
      _loading = false;
      _biometricLocked = false;
    });
  }

  Future<bool> _authenticateBiometric() async {
    try {
      final auth = LocalAuthentication();
      final supported = await auth.isDeviceSupported();
      if (!supported) return true;
      return await auth.authenticate(
        localizedReason: 'Unlock Signal Direct Camera Viewer',
        options: const AuthenticationOptions(biometricOnly: false, stickyAuth: true),
      );
    } catch (_) {
      return true;
    }
  }

  Future<void> _promptFirstSite() async {
    final res = await Navigator.of(context).push<SiteFormResult>(
      MaterialPageRoute(builder: (_) => const SiteFormScreen(isFirstRun: true)),
    );
    if (res == null || !mounted) return;

    await _store.savePassword(res.profile.id, res.password);
    final sites = [res.profile];
    await _store.saveSites(sites);
    await _store.saveActiveSiteId(res.profile.id);

    if (!mounted) return;
    setState(() {
      _sites = sites;
      _activeSite = res.profile;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(
        backgroundColor: Color(0xFF090A0E),
        body: Center(child: CircularProgressIndicator(color: Color(0xFFDC2626))),
      );
    }

    if (_biometricLocked) {
      return Scaffold(
        backgroundColor: const Color(0xFF090A0E),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.asset('assets/logo-dark.png', height: 42),
              const SizedBox(height: 18),
              ElevatedButton.icon(
                onPressed: _bootstrap,
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFDC2626),
                  foregroundColor: Colors.white,
                ),
                icon: const Icon(Icons.fingerprint),
                label: const Text('Unlock Signal Direct'),
              ),
            ],
          ),
        ),
      );
    }

    if (_activeSite == null) {
      return Scaffold(
        backgroundColor: const Color(0xFF090A0E),
        body: Center(
          child: ElevatedButton(
            onPressed: _promptFirstSite,
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFDC2626), foregroundColor: Colors.white),
            child: const Text('Add Blue Iris Server'),
          ),
        ),
      );
    }

    return LiveWallScreen(
      store: _store,
      initialSites: _sites,
      initialActiveSite: _activeSite!,
      initialViewMode: _viewMode,
    );
  }
}

