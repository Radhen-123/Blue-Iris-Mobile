import 'dart:convert';

enum LiveViewMode { feed, list, grid2x }

class SiteProfile {
  final String id;
  final String name;
  final String wanHost;
  final int wanPort;
  final String lanHost;
  final int lanPort;
  final bool useHttps;
  final String username;
  final List<String> hiddenCameraIds;

  const SiteProfile({
    required this.id,
    required this.name,
    required this.wanHost,
    required this.wanPort,
    this.lanHost = '',
    this.lanPort = 81,
    this.useHttps = false,
    required this.username,
    this.hiddenCameraIds = const [],
  });

  bool get hasLanFallback => lanHost.trim().isNotEmpty && lanPort > 0;

  String get displayEndpoint => '$wanHost:$wanPort';

  SiteProfile copyWith({
    String? name,
    String? wanHost,
    int? wanPort,
    String? lanHost,
    int? lanPort,
    bool? useHttps,
    String? username,
    List<String>? hiddenCameraIds,
  }) {
    return SiteProfile(
      id: id,
      name: name ?? this.name,
      wanHost: wanHost ?? this.wanHost,
      wanPort: wanPort ?? this.wanPort,
      lanHost: lanHost ?? this.lanHost,
      lanPort: lanPort ?? this.lanPort,
      useHttps: useHttps ?? this.useHttps,
      username: username ?? this.username,
      hiddenCameraIds: hiddenCameraIds ?? this.hiddenCameraIds,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'wanHost': wanHost,
        'wanPort': wanPort,
        'lanHost': lanHost,
        'lanPort': lanPort,
        'useHttps': useHttps,
        'username': username,
        'hiddenCameraIds': hiddenCameraIds,
      };

  factory SiteProfile.fromJson(Map<String, dynamic> json) {
    return SiteProfile(
      id: (json['id'] as String?) ?? '',
      name: (json['name'] as String?) ?? 'Blue Iris Site',
      wanHost: (json['wanHost'] as String?) ?? '',
      wanPort: (json['wanPort'] as num?)?.toInt() ?? 81,
      lanHost: (json['lanHost'] as String?) ?? '',
      lanPort: (json['lanPort'] as num?)?.toInt() ?? 81,
      useHttps: (json['useHttps'] as bool?) ?? false,
      username: (json['username'] as String?) ?? '',
      hiddenCameraIds: ((json['hiddenCameraIds'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList(),
    );
  }

  static String encodeList(List<SiteProfile> sites) =>
      jsonEncode(sites.map((s) => s.toJson()).toList());

  static List<SiteProfile> decodeList(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    return decoded
        .whereType<Map<String, dynamic>>()
        .map(SiteProfile.fromJson)
        .where((s) => s.id.isNotEmpty && s.wanHost.isNotEmpty)
        .toList();
  }
}

