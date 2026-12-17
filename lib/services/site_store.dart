import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/site_profile.dart';

/// Persists multi-site Blue Iris server profiles (SharedPreferences) and passwords
/// securely in iOS Keychain / Android Keystore (FlutterSecureStorage).
class SiteStore {
  static const _keySites = 'sd_sites_v1';
  static const _keyActiveSiteId = 'sd_active_site_id_v1';
  static const _keyViewMode = 'sd_live_view_mode_v1';
  static const _keyBiometricLock = 'sd_biometric_lock_v1';
  static const _pwdPrefix = 'sd_site_pwd_';

  final FlutterSecureStorage _secure = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );

  Future<List<SiteProfile>> loadSites() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_keySites);
    if (raw == null || raw.isEmpty) return const [];
    try {
      return SiteProfile.decodeList(raw);
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveSites(List<SiteProfile> sites) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keySites, SiteProfile.encodeList(sites));
  }

  Future<String?> loadActiveSiteId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_keyActiveSiteId);
  }

  Future<void> saveActiveSiteId(String? siteId) async {
    final prefs = await SharedPreferences.getInstance();
    if (siteId == null || siteId.isEmpty) {
      await prefs.remove(_keyActiveSiteId);
    } else {
      await prefs.setString(_keyActiveSiteId, siteId);
    }
  }

  Future<void> savePassword(String siteId, String password) =>
      _secure.write(key: '$_pwdPrefix$siteId', value: password);

  Future<String?> loadPassword(String siteId) =>
      _secure.read(key: '$_pwdPrefix$siteId');

  Future<void> deletePassword(String siteId) =>
      _secure.delete(key: '$_pwdPrefix$siteId');

  Future<LiveViewMode> loadViewMode() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getString(_keyViewMode);
    return switch (v) {
      'list' => LiveViewMode.list,
      'grid2x' => LiveViewMode.grid2x,
      _ => LiveViewMode.feed,
    };
  }

  Future<void> saveViewMode(LiveViewMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = switch (mode) {
      LiveViewMode.feed => 'feed',
      LiveViewMode.list => 'list',
      LiveViewMode.grid2x => 'grid2x',
    };
    await prefs.setString(_keyViewMode, raw);
  }

  Future<bool> loadBiometricLockEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_keyBiometricLock) ?? false;
  }

  Future<void> saveBiometricLockEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keyBiometricLock, enabled);
  }
}

