/// Multi-library source definitions supporting local folders, Android SAF trees, and SMB shares.
library;

import 'layout.dart';

/// Storage backend kind for one configured media library.
enum MediaLibraryKind {
  /// Direct POSIX host directory (Windows, macOS, or Android app-private storage).
  local,

  /// Persisted Android SAF `content://` directory tree (e.g. `Movies/MyAnime`).
  androidSaf,

  /// Network SMB2/SMB3 share (NAS / home PC).
  smb,
}

/// Non-secret SMB share connection parameters safe for cross-device sync.
class SmbSourceConfig {
  final String host;
  final int port;
  final String share;
  final String basePath;
  final String? username;
  final String? domain;

  /// Purpose: Describe an SMB2/SMB3 share location without storing any password.
  /// Inputs: `host`, optional `port` (default `445`), `share`, optional subfolder `basePath`, optional `username` and `domain`.
  /// Returns: Immutable `SmbSourceConfig`.
  /// Side effects: None.
  /// Notes: Passwords live strictly in device-local credential storage and are never serialized here.
  const SmbSourceConfig({
    required this.host,
    this.port = 445,
    required this.share,
    this.basePath = '',
    this.username,
    this.domain,
  });

  /// Normalized forward-slash base path without leading or trailing slashes.
  String get normalizedBasePath => basePath
      .replaceAll('\\', '/')
      .split('/')
      .where((s) => s.isNotEmpty && s != '.' && s != '..')
      .join('/');

  /// Human-readable SMB URI preview (password-free).
  String get displayAddress {
    final portSuffix = port == 445 ? '' : ':$port';
    final sub = normalizedBasePath.isEmpty ? '' : '/$normalizedBasePath';
    return 'smb://$host$portSuffix/$share$sub';
  }

  /// Purpose: Return an updated copy of this SMB config.
  /// Inputs: Optional field replacements.
  /// Returns: Updated `SmbSourceConfig`.
  /// Side effects: None.
  /// Notes: None.
  SmbSourceConfig copyWith({
    String? host,
    int? port,
    String? share,
    String? basePath,
    String? username,
    bool clearUsername = false,
    String? domain,
    bool clearDomain = false,
  }) => SmbSourceConfig(
    host: host ?? this.host,
    port: port ?? this.port,
    share: share ?? this.share,
    basePath: basePath ?? this.basePath,
    username: clearUsername ? null : (username ?? this.username),
    domain: clearDomain ? null : (domain ?? this.domain),
  );

  /// Purpose: Serialize non-secret SMB connection settings to JSON.
  /// Inputs: None.
  /// Returns: JSON map containing zero passwords.
  /// Side effects: None.
  /// Notes: Safe for optional cross-device sync.
  Map<String, dynamic> toJson() => {
    'host': host,
    if (port != 445) 'port': port,
    'share': share,
    if (normalizedBasePath.isNotEmpty) 'basePath': normalizedBasePath,
    if (username != null && username!.isNotEmpty) 'username': username,
    if (domain != null && domain!.isNotEmpty) 'domain': domain,
  };

  /// Purpose: Parse an `SmbSourceConfig` from JSON.
  /// Inputs: Raw JSON value.
  /// Returns: `SmbSourceConfig` or null if host or share is missing.
  /// Side effects: None.
  /// Notes: Ignores any unexpected password key defensively.
  static SmbSourceConfig? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final host = (raw['host'] as String?)?.trim() ?? '';
    final share = (raw['share'] as String?)?.trim() ?? '';
    if (host.isEmpty || share.isEmpty) return null;
    final port = ((raw['port'] as num?)?.toInt() ?? 445).clamp(1, 65535);
    final username = (raw['username'] as String?)?.trim();
    final domain = (raw['domain'] as String?)?.trim();
    return SmbSourceConfig(
      host: host,
      port: port,
      share: share,
      basePath: (raw['basePath'] as String?)?.trim() ?? '',
      username: (username == null || username.isEmpty) ? null : username,
      domain: (domain == null || domain.isEmpty) ? null : domain,
    );
  }
}

/// Configuration for one local, Android SAF, or SMB media library.
class MediaLibraryProfile {
  final String id;
  final String name;
  final MediaLibraryKind kind;
  final String? localPath;
  final String? localLabel;
  final String? macBookmark;
  final SmbSourceConfig? smb;
  final LibraryLayoutConfig layout;
  final bool readOnly;
  final bool enabled;
  final DateTime updatedAt;
  final bool deleted;

  /// Purpose: Define one mountable local or SMB media library carrying its own portable index DB.
  /// Inputs: Stable `id`, display `name`, `kind`, optional local/SAF/bookmark/SMB fields, `layout`, `readOnly`, `enabled`, `updatedAt` and `deleted`.
  /// Returns: Immutable `MediaLibraryProfile`.
  /// Side effects: None.
  /// Notes: Local libraries stay strictly device-local; SMB profiles may sync without passwords.
  const MediaLibraryProfile({
    required this.id,
    required this.name,
    required this.kind,
    this.localPath,
    this.localLabel,
    this.macBookmark,
    this.smb,
    this.layout = const LibraryLayoutConfig(),
    this.readOnly = false,
    this.enabled = true,
    required this.updatedAt,
    this.deleted = false,
  });

  /// Human-readable location summary for UI subtitles.
  String get displayLocation {
    if (kind == MediaLibraryKind.smb) {
      return smb?.displayAddress ?? 'smb://';
    }
    if (localLabel != null && localLabel!.isNotEmpty) return localLabel!;
    if (localPath != null && localPath!.isNotEmpty) return localPath!;
    return '';
  }

  /// Purpose: Return an updated copy of this library profile.
  /// Inputs: Optional field overrides.
  /// Returns: Updated `MediaLibraryProfile`.
  /// Side effects: None.
  /// Notes: None.
  MediaLibraryProfile copyWith({
    String? name,
    MediaLibraryKind? kind,
    String? localPath,
    bool clearLocalPath = false,
    String? localLabel,
    bool clearLocalLabel = false,
    String? macBookmark,
    bool clearMacBookmark = false,
    SmbSourceConfig? smb,
    LibraryLayoutConfig? layout,
    bool? readOnly,
    bool? enabled,
    DateTime? updatedAt,
    bool? deleted,
  }) => MediaLibraryProfile(
    id: id,
    name: name ?? this.name,
    kind: kind ?? this.kind,
    localPath: clearLocalPath ? null : (localPath ?? this.localPath),
    localLabel: clearLocalLabel ? null : (localLabel ?? this.localLabel),
    macBookmark: clearMacBookmark ? null : (macBookmark ?? this.macBookmark),
    smb: smb ?? this.smb,
    layout: layout ?? this.layout,
    readOnly: readOnly ?? this.readOnly,
    enabled: enabled ?? this.enabled,
    updatedAt: updatedAt ?? this.updatedAt,
    deleted: deleted ?? this.deleted,
  );

  /// Purpose: Serialize this library profile for device-local config persistence.
  /// Inputs: None.
  /// Returns: JSON map.
  /// Side effects: None.
  /// Notes: Local paths/bookmarks are never included in synced SMB profiles.
  Map<String, dynamic> toLocalJson() => {
    'id': id,
    'name': name,
    'kind': kind.name,
    if (localPath != null) 'localPath': localPath,
    if (localLabel != null) 'localLabel': localLabel,
    if (macBookmark != null) 'macBookmark': macBookmark,
    if (smb != null) 'smb': smb!.toJson(),
    'layout': layout.toJson(),
    'readOnly': readOnly,
    'enabled': enabled,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (deleted) 'deleted': true,
  };

  /// Purpose: Restore a `MediaLibraryProfile` from device-local JSON.
  /// Inputs: Raw JSON value.
  /// Returns: `MediaLibraryProfile` or null if malformed.
  /// Side effects: None.
  /// Notes: None.
  static MediaLibraryProfile? fromLocalJson(Object? raw) {
    if (raw is! Map) return null;
    final id = (raw['id'] as String?)?.trim() ?? '';
    final name = (raw['name'] as String?)?.trim() ?? '';
    if (id.isEmpty || name.isEmpty) return null;
    final kind = MediaLibraryKind.values.firstWhere(
      (k) => k.name == raw['kind'],
      orElse: () => MediaLibraryKind.local,
    );
    final smb = kind == MediaLibraryKind.smb
        ? SmbSourceConfig.fromJson(raw['smb'])
        : null;
    if (kind == MediaLibraryKind.smb && smb == null) return null;
    return MediaLibraryProfile(
      id: id,
      name: name,
      kind: kind,
      localPath: (raw['localPath'] as String?)?.trim().isNotEmpty == true
          ? (raw['localPath'] as String).trim()
          : null,
      localLabel: (raw['localLabel'] as String?)?.trim().isNotEmpty == true
          ? (raw['localLabel'] as String).trim()
          : null,
      macBookmark: raw['macBookmark'] as String?,
      smb: smb,
      layout: LibraryLayoutConfig.fromJson(raw['layout']),
      readOnly: raw['readOnly'] == true,
      enabled: raw['enabled'] != false,
      updatedAt:
          DateTime.tryParse('${raw['updatedAt'] ?? ''}')?.toUtc() ??
          DateTime.now().toUtc(),
      deleted: raw['deleted'] == true,
    );
  }
}
