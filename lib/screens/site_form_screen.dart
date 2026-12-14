import 'package:flutter/material.dart';
import '../models/site_profile.dart';
import '../services/blue_iris_client.dart';

class SiteFormResult {
  final SiteProfile profile;
  final String password;
  final bool deleted;

  const SiteFormResult({
    required this.profile,
    required this.password,
    this.deleted = false,
  });
}

/// Clean sign-in / Add Site screen.
/// Only shown on first-ever launch (or when user explicitly adds/edits a site).
/// Site name is automatically fetched from the Blue Iris server's `system name` if left blank.
class SiteFormScreen extends StatefulWidget {
  final SiteProfile? existing;
  final String? existingPassword;
  final bool isFirstRun;

  const SiteFormScreen({
    super.key,
    this.existing,
    this.existingPassword,
    this.isFirstRun = false,
  });

  @override
  State<SiteFormScreen> createState() => _SiteFormScreenState();
}

class _SiteFormScreenState extends State<SiteFormScreen> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _wanHostCtrl;
  late final TextEditingController _wanPortCtrl;
  late final TextEditingController _lanHostCtrl;
  late final TextEditingController _lanPortCtrl;
  late final TextEditingController _userCtrl;
  late final TextEditingController _passCtrl;
  late final TextEditingController _nameCtrl;

  bool _useHttps = false;
  bool _obscurePass = true;
  bool _showAdvanced = false;
  bool _connecting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _wanHostCtrl = TextEditingController(text: e?.wanHost ?? '');
    _wanPortCtrl = TextEditingController(text: (e?.wanPort ?? 81).toString());
    _lanHostCtrl = TextEditingController(text: e?.lanHost ?? '');
    _lanPortCtrl = TextEditingController(text: (e?.lanPort ?? 81).toString());
    _userCtrl = TextEditingController(text: e?.username ?? '');
    _passCtrl = TextEditingController(text: widget.existingPassword ?? '');
    _nameCtrl = TextEditingController(text: e?.name ?? '');
    _useHttps = e?.useHttps ?? false;
    _showAdvanced = e?.hasLanFallback ?? false;
  }

  @override
  void dispose() {
    _wanHostCtrl.dispose();
    _wanPortCtrl.dispose();
    _lanHostCtrl.dispose();
    _lanPortCtrl.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _connectAndSave() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _connecting = true;
      _error = null;
    });

    final wanHost = _cleanHost(_wanHostCtrl.text);
    final wanPort = int.tryParse(_wanPortCtrl.text.trim()) ?? 81;
    final lanHost = _cleanHost(_lanHostCtrl.text);
    final lanPort = int.tryParse(_lanPortCtrl.text.trim()) ?? 81;
    final username = _userCtrl.text.trim();
    final password = _passCtrl.text;

    final tempId = widget.existing?.id ?? 'site_${DateTime.now().millisecondsSinceEpoch}';
    final draft = SiteProfile(
      id: tempId,
      name: _nameCtrl.text.trim(),
      wanHost: wanHost,
      wanPort: wanPort,
      lanHost: lanHost,
      lanPort: lanPort,
      useHttps: _useHttps,
      username: username,
      hiddenCameraIds: widget.existing?.hiddenCameraIds ?? const [],
    );

    final testClient = BlueIrisClient();
    try {
      final ok = await testClient.connectToSite(draft, password);
      if (!mounted) return;
      if (!ok) {
        setState(() {
          _error = testClient.lastError ?? 'Could not connect to Blue Iris server.';
          _connecting = false;
        });
        return;
      }

      // Automatically use Blue Iris server's `system name` when the user leaves Site Name blank
      final finalName = draft.name.isNotEmpty
          ? draft.name
          : (testClient.systemName.isNotEmpty ? testClient.systemName : wanHost);

      Navigator.of(context).pop(SiteFormResult(
        profile: draft.copyWith(name: finalName),
        password: password,
      ));
    } finally {
      testClient.dispose();
    }
  }

  String _cleanHost(String raw) {
    var h = raw.trim();
    h = h.replaceFirst(RegExp(r'^https?://', caseSensitive: false), '');
    h = h.replaceAll(RegExp(r'/+$'), '');
    return h;
  }

  @override
  Widget build(BuildContext context) {
    final isEdit = widget.existing != null;
    return Scaffold(
      backgroundColor: const Color(0xFF090A0E),
      appBar: widget.isFirstRun
          ? null
          : AppBar(
              backgroundColor: const Color(0xFF0E1015),
              title: Text(isEdit ? 'Edit Site' : 'Add Blue Iris Site'),
              actions: [
                if (isEdit)
                  IconButton(
                    icon: const Icon(Icons.delete_outline, color: Color(0xFFF87171)),
                    tooltip: 'Delete site',
                    onPressed: _connecting
                        ? null
                        : () {
                            Navigator.of(context).pop(SiteFormResult(
                              profile: widget.existing!,
                              password: '',
                              deleted: true,
                            ));
                          },
                  ),
              ],
            ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.isFirstRun) ...[
                      Image.asset('assets/logo-dark.png', height: 46),
                      const SizedBox(height: 16),
                      const Text(
                        'Connect to Blue Iris',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: Colors.white),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'Sign in once — your server is saved securely on this device.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12.5, color: Color(0xFF9CA3AF)),
                      ),
                      const SizedBox(height: 22),
                    ],

                    Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: _field(
                            controller: _wanHostCtrl,
                            label: 'Server IP or Hostname',
                            hint: '203.0.113.10',
                            keyboardType: TextInputType.url,
                            validator: (v) => (v == null || v.trim().isEmpty) ? 'Required' : null,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          flex: 1,
                          child: _field(
                            controller: _wanPortCtrl,
                            label: 'Port',
                            hint: '81',
                            keyboardType: TextInputType.number,
                            validator: (v) {
                              final p = int.tryParse(v?.trim() ?? '');
                              return (p == null || p < 1 || p > 65535) ? 'Invalid' : null;
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    _field(
                      controller: _userCtrl,
                      label: 'Username',
                      hint: 'Blue Iris username',
                      validator: (v) => (v == null || v.trim().isEmpty) ? 'Required' : null,
                    ),
                    const SizedBox(height: 12),

                    TextFormField(
                      controller: _passCtrl,
                      obscureText: _obscurePass,
                      style: const TextStyle(color: Colors.white),
                      decoration: _inputDecoration('Password', 'Blue Iris password').copyWith(
                        suffixIcon: IconButton(
                          icon: Icon(
                            _obscurePass ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                            color: const Color(0xFF9CA3AF),
                            size: 20,
                          ),
                          onPressed: () => setState(() => _obscurePass = !_obscurePass),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),

                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Use HTTPS', style: TextStyle(color: Color(0xFFD1D5DB), fontSize: 13.5)),
                      activeThumbColor: const Color(0xFFDC2626),
                      value: _useHttps,
                      onChanged: (v) => setState(() => _useHttps = v),
                    ),

                    // Optional Local LAN IP + Custom Site Name (defaults to Blue Iris server name)
                    InkWell(
                      onTap: () => setState(() => _showAdvanced = !_showAdvanced),
                      borderRadius: BorderRadius.circular(6),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Row(
                          children: [
                            Icon(
                              _showAdvanced ? Icons.expand_less : Icons.expand_more,
                              color: const Color(0xFF9CA3AF),
                              size: 20,
                            ),
                            const SizedBox(width: 6),
                            const Text(
                              'Optional: Local Wi-Fi LAN IP & Custom Name',
                              style: TextStyle(color: Color(0xFF9CA3AF), fontSize: 12.5, fontWeight: FontWeight.w500),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_showAdvanced) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: _field(
                              controller: _lanHostCtrl,
                              label: 'Local LAN IP (Optional)',
                              hint: '192.168.1.5',
                              keyboardType: TextInputType.url,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            flex: 1,
                            child: _field(
                              controller: _lanPortCtrl,
                              label: 'LAN Port',
                              hint: '81',
                              keyboardType: TextInputType.number,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      _field(
                        controller: _nameCtrl,
                        label: 'Site Name (Optional)',
                        hint: 'Auto-filled from Blue Iris server',
                      ),
                    ],

                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF2B1215),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: const Color(0xFF7F1D1D)),
                        ),
                        child: Text(
                          _error!,
                          style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 12.5),
                        ),
                      ),
                    ],

                    const SizedBox(height: 18),
                    SizedBox(
                      height: 46,
                      child: ElevatedButton(
                        onPressed: _connecting ? null : _connectAndSave,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFFDC2626),
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        child: _connecting
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                              )
                            : Text(
                                isEdit ? 'Save & Reconnect' : 'Connect',
                                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                              ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    required String hint,
    TextInputType? keyboardType,
    String? Function(String?)? validator,
  }) {
    return TextFormField(
      controller: controller,
      keyboardType: keyboardType,
      validator: validator,
      style: const TextStyle(color: Colors.white, fontSize: 14),
      decoration: _inputDecoration(label, hint),
    );
  }

  InputDecoration _inputDecoration(String label, String hint) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      labelStyle: const TextStyle(color: Color(0xFF9CA3AF), fontSize: 13),
      hintStyle: const TextStyle(color: Color(0xFF4B5563), fontSize: 13),
      filled: true,
      fillColor: const Color(0xFF14171F),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: Color(0xFF2A303E)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: Color(0xFF2A303E)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: Color(0xFFEF4444)),
      ),
    );
  }
}

