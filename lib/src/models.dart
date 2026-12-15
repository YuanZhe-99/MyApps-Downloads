/// Core immutable models for download tasks, local media files, and library entries.
library;

/// Transport protocol for a queued download target.
enum DownloadTargetKind {
  /// BitTorrent magnet URI (handled by aria2).
  magnet,

  /// Direct HTTP or HTTPS media download (handled by built-in HTTP backend or aria2).
  http,

  /// Local `.torrent` file URI or path (handled by aria2).
  torrent,
}

/// Lifecycle state of one managed download task.
enum DownloadTaskStatus {
  queued,
  downloading,
  paused,
  organizing,
  completed,
  failed,
  canceled,
}

/// How a local media library entry was created.
enum LocalMediaOrigin {
  /// Downloaded and organized by `DownloadManager`.
  downloaded,

  /// Imported/moved into the organized library by the local scanner.
  organizedImport,

  /// Paired in-place without moving the user's file.
  linkedInPlace,
}

/// Device-local descriptor for a sidecar subtitle paired with a video file.
class LocalSubtitleFile {
  final String relativePath;
  final String fileName;
  final String? language;
  final String label;
  final int sizeBytes;

  /// Purpose: Describe a discovered sidecar subtitle file relative to the library root.
  /// Inputs: Relative path, filename, optional ISO language, display label and byte size.
  /// Returns: Immutable subtitle descriptor.
  /// Side effects: None.
  /// Notes: Device-local only; never serialized into synced app data.
  const LocalSubtitleFile({
    required this.relativePath,
    required this.fileName,
    this.language,
    required this.label,
    this.sizeBytes = 0,
  });

  /// Purpose: Serialize this subtitle descriptor to JSON.
  /// Inputs: None.
  /// Returns: JSON map.
  /// Side effects: None.
  /// Notes: Used only in device-local download state files.
  Map<String, dynamic> toJson() => {
    'relativePath': relativePath,
    'fileName': fileName,
    if (language != null) 'language': language,
    'label': label,
    'sizeBytes': sizeBytes,
  };

  /// Purpose: Restore a subtitle descriptor from device-local JSON.
  /// Inputs: Raw JSON map.
  /// Returns: `LocalSubtitleFile` or null if invalid.
  /// Side effects: None.
  /// Notes: Tolerates missing optional fields.
  static LocalSubtitleFile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final path = raw['relativePath'] as String?;
    final name = raw['fileName'] as String?;
    if (path == null || path.isEmpty || name == null || name.isEmpty) {
      return null;
    }
    return LocalSubtitleFile(
      relativePath: path,
      fileName: name,
      language: raw['language'] as String?,
      label: (raw['label'] as String?) ?? name,
      sizeBytes: (raw['sizeBytes'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Device-local descriptor for one playable media file and its sidecar subtitles.
class LocalMediaFile {
  final String relativePath;
  final String fileName;
  final int sizeBytes;
  final int? episode;
  final bool isExtra;
  final List<LocalSubtitleFile> subtitles;

  /// Purpose: Describe an organized or linked local video file with its sidecar subtitles.
  /// Inputs: Relative path, filename, size, optional episode number, extra flag and subtitles.
  /// Returns: Immutable media file descriptor.
  /// Side effects: None.
  /// Notes: Relative paths always use forward slashes (`/`) independent of host OS.
  const LocalMediaFile({
    required this.relativePath,
    required this.fileName,
    this.sizeBytes = 0,
    this.episode,
    this.isExtra = false,
    this.subtitles = const [],
  });

  /// Purpose: Return a copy with selected fields replaced.
  /// Inputs: Optional overrides for relativePath, fileName, sizeBytes, episode, isExtra, subtitles.
  /// Returns: Updated `LocalMediaFile`.
  /// Side effects: None.
  /// Notes: Preserves existing fields when omitted.
  LocalMediaFile copyWith({
    String? relativePath,
    String? fileName,
    int? sizeBytes,
    int? episode,
    bool clearEpisode = false,
    bool? isExtra,
    List<LocalSubtitleFile>? subtitles,
  }) => LocalMediaFile(
    relativePath: relativePath ?? this.relativePath,
    fileName: fileName ?? this.fileName,
    sizeBytes: sizeBytes ?? this.sizeBytes,
    episode: clearEpisode ? null : (episode ?? this.episode),
    isExtra: isExtra ?? this.isExtra,
    subtitles: subtitles ?? this.subtitles,
  );

  /// Purpose: Serialize this media file descriptor to device-local JSON.
  /// Inputs: None.
  /// Returns: JSON map.
  /// Side effects: None.
  /// Notes: Never persisted to synced data modules.
  Map<String, dynamic> toJson() => {
    'relativePath': relativePath,
    'fileName': fileName,
    'sizeBytes': sizeBytes,
    if (episode != null) 'episode': episode,
    if (isExtra) 'isExtra': true,
    if (subtitles.isNotEmpty)
      'subtitles': [for (final s in subtitles) s.toJson()],
  };

  /// Purpose: Parse a `LocalMediaFile` from device-local JSON.
  /// Inputs: Raw JSON value.
  /// Returns: `LocalMediaFile` or null if required fields are missing.
  /// Side effects: None.
  /// Notes: Drops malformed subtitle items safely.
  static LocalMediaFile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final path = raw['relativePath'] as String?;
    final name = raw['fileName'] as String?;
    if (path == null || path.isEmpty || name == null || name.isEmpty) {
      return null;
    }
    final subs = <LocalSubtitleFile>[];
    final rawSubs = raw['subtitles'];
    if (rawSubs is List) {
      for (final item in rawSubs) {
        final parsed = LocalSubtitleFile.fromJson(item);
        if (parsed != null) subs.add(parsed);
      }
    }
    return LocalMediaFile(
      relativePath: path,
      fileName: name,
      sizeBytes: (raw['sizeBytes'] as num?)?.toInt() ?? 0,
      episode: (raw['episode'] as num?)?.toInt(),
      isExtra: raw['isExtra'] == true,
      subtitles: subs,
    );
  }
}

/// Anime metadata snapshot attached to a download task for automatic folder organization.
class DownloadAnimeHint {
  final String? animeId;
  final String title;
  final String? seasonLabel;
  final int seasonOrdinal;
  final int? year;
  final int? quarter;
  final int? episode;

  /// Purpose: Carry anime placement metadata (year, quarter, title, season, episode) for path planning.
  /// Inputs: Optional `animeId`, display `title`, optional `seasonLabel`, `seasonOrdinal`, `year`, `quarter` (`1..4`) and `episode`.
  /// Returns: Immutable metadata hint.
  /// Side effects: None.
  /// Notes: Pure snapshot; never mutates the caller's anime record.
  const DownloadAnimeHint({
    this.animeId,
    required this.title,
    this.seasonLabel,
    this.seasonOrdinal = 1,
    this.year,
    this.quarter,
    this.episode,
  });

  /// Purpose: Serialize this hint to device-local JSON.
  /// Inputs: None.
  /// Returns: JSON map.
  /// Side effects: None.
  /// Notes: None.
  Map<String, dynamic> toJson() => {
    if (animeId != null) 'animeId': animeId,
    'title': title,
    if (seasonLabel != null) 'seasonLabel': seasonLabel,
    'seasonOrdinal': seasonOrdinal,
    if (year != null) 'year': year,
    if (quarter != null) 'quarter': quarter,
    if (episode != null) 'episode': episode,
  };

  /// Purpose: Parse a `DownloadAnimeHint` from JSON.
  /// Inputs: Raw JSON value.
  /// Returns: `DownloadAnimeHint` or null when invalid.
  /// Side effects: None.
  /// Notes: Defaults `seasonOrdinal` to 1.
  static DownloadAnimeHint? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final title = raw['title'] as String?;
    if (title == null || title.trim().isEmpty) return null;
    return DownloadAnimeHint(
      animeId: raw['animeId'] as String?,
      title: title,
      seasonLabel: raw['seasonLabel'] as String?,
      seasonOrdinal: (raw['seasonOrdinal'] as num?)?.toInt() ?? 1,
      year: (raw['year'] as num?)?.toInt(),
      quarter: (raw['quarter'] as num?)?.toInt(),
      episode: (raw['episode'] as num?)?.toInt(),
    );
  }
}

/// Persistent state of a single download task across app restarts.
class DownloadTask {
  final String id;
  final String? gid;
  final String uri;
  final DownloadTargetKind kind;
  final String title;
  final DownloadAnimeHint? anime;
  final String? releaseKey;
  final String? provider;
  final DownloadTaskStatus status;
  final int totalBytes;
  final int completedBytes;
  final int downloadSpeedBytes;
  final int uploadSpeedBytes;
  final int transferTotalBytes;
  final int transferCompletedBytes;
  final int transferSpeedBytes;
  final String? targetLibraryId;
  final String? targetLibraryName;
  final int peers;
  final int seeders;
  final String? stagingDir;
  final String? error;
  final List<LocalMediaFile> outputs;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? completedAt;

  /// Purpose: Represent one managed download task with live download/transfer metrics and finalized output files.
  /// Inputs: Stable task `id`, target `uri`, `kind`, `title`, status, byte counters, transfer progress, target library metadata, and timestamps.
  /// Returns: Immutable `DownloadTask`.
  /// Side effects: None.
  /// Notes: All timestamps are stored in UTC.
  const DownloadTask({
    required this.id,
    this.gid,
    required this.uri,
    required this.kind,
    required this.title,
    this.anime,
    this.releaseKey,
    this.provider,
    required this.status,
    this.totalBytes = 0,
    this.completedBytes = 0,
    this.downloadSpeedBytes = 0,
    this.uploadSpeedBytes = 0,
    this.transferTotalBytes = 0,
    this.transferCompletedBytes = 0,
    this.transferSpeedBytes = 0,
    this.targetLibraryId,
    this.targetLibraryName,
    this.peers = 0,
    this.seeders = 0,
    this.stagingDir,
    this.error,
    this.outputs = const [],
    required this.createdAt,
    required this.updatedAt,
    this.completedAt,
  });

  /// Whether this task is actively running or waiting to run.
  bool get isActive =>
      status == DownloadTaskStatus.queued ||
      status == DownloadTaskStatus.downloading ||
      status == DownloadTaskStatus.organizing;

  /// Whether this task has reached a terminal state.
  bool get isTerminal =>
      status == DownloadTaskStatus.completed ||
      status == DownloadTaskStatus.failed ||
      status == DownloadTaskStatus.canceled;

  /// Progress fraction in `0.0..1.0`, or null when total size is still unknown.
  ///
  /// While `status == DownloadTaskStatus.organizing`, reports live staging-to-library
  /// transfer progress (`transferCompletedBytes / transferTotalBytes`) instead of a frozen `1.0`.
  double? get progress {
    if (status == DownloadTaskStatus.completed) return 1.0;
    if (status == DownloadTaskStatus.organizing) {
      if (transferTotalBytes <= 0) return null;
      return (transferCompletedBytes / transferTotalBytes).clamp(0.0, 1.0);
    }
    if (totalBytes <= 0) return null;
    return (completedBytes / totalBytes).clamp(0.0, 1.0);
  }

  /// Estimated remaining duration based on current download speed, or null if unavailable.
  Duration? get eta {
    if (status != DownloadTaskStatus.downloading) return null;
    if (totalBytes <= 0 || downloadSpeedBytes <= 0) return null;
    final remaining = totalBytes - completedBytes;
    if (remaining <= 0) return Duration.zero;
    return Duration(seconds: (remaining / downloadSpeedBytes).ceil());
  }

  /// Purpose: Return an updated copy of this task.
  /// Inputs: Selected field overrides and explicit clear flags for nullable fields.
  /// Returns: Updated `DownloadTask`.
  /// Side effects: None.
  /// Notes: Callers should supply UTC `updatedAt`.
  DownloadTask copyWith({
    String? gid,
    bool clearGid = false,
    String? title,
    DownloadAnimeHint? anime,
    DownloadTaskStatus? status,
    int? totalBytes,
    int? completedBytes,
    int? downloadSpeedBytes,
    int? uploadSpeedBytes,
    int? transferTotalBytes,
    int? transferCompletedBytes,
    int? transferSpeedBytes,
    String? targetLibraryId,
    String? targetLibraryName,
    int? peers,
    int? seeders,
    String? stagingDir,
    bool clearStagingDir = false,
    String? error,
    bool clearError = false,
    List<LocalMediaFile>? outputs,
    DateTime? updatedAt,
    DateTime? completedAt,
    bool clearCompletedAt = false,
  }) => DownloadTask(
    id: id,
    gid: clearGid ? null : (gid ?? this.gid),
    uri: uri,
    kind: kind,
    title: title ?? this.title,
    anime: anime ?? this.anime,
    releaseKey: releaseKey,
    provider: provider,
    status: status ?? this.status,
    totalBytes: totalBytes ?? this.totalBytes,
    completedBytes: completedBytes ?? this.completedBytes,
    downloadSpeedBytes: downloadSpeedBytes ?? this.downloadSpeedBytes,
    uploadSpeedBytes: uploadSpeedBytes ?? this.uploadSpeedBytes,
    transferTotalBytes: transferTotalBytes ?? this.transferTotalBytes,
    transferCompletedBytes:
        transferCompletedBytes ?? this.transferCompletedBytes,
    transferSpeedBytes: transferSpeedBytes ?? this.transferSpeedBytes,
    targetLibraryId: targetLibraryId ?? this.targetLibraryId,
    targetLibraryName: targetLibraryName ?? this.targetLibraryName,
    peers: peers ?? this.peers,
    seeders: seeders ?? this.seeders,
    stagingDir: clearStagingDir ? null : (stagingDir ?? this.stagingDir),
    error: clearError ? null : (error ?? this.error),
    outputs: outputs ?? this.outputs,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    completedAt: clearCompletedAt ? null : (completedAt ?? this.completedAt),
  );

  /// Purpose: Serialize this task to device-local JSON.
  /// Inputs: None.
  /// Returns: JSON map.
  /// Side effects: None.
  /// Notes: Persisted only in local download state, never synced.
  Map<String, dynamic> toJson() => {
    'id': id,
    if (gid != null) 'gid': gid,
    'uri': uri,
    'kind': kind.name,
    'title': title,
    if (anime != null) 'anime': anime!.toJson(),
    if (releaseKey != null) 'releaseKey': releaseKey,
    if (provider != null) 'provider': provider,
    'status': status.name,
    'totalBytes': totalBytes,
    'completedBytes': completedBytes,
    if (targetLibraryId != null) 'targetLibraryId': targetLibraryId,
    if (targetLibraryName != null && targetLibraryName!.isNotEmpty)
      'targetLibraryName': targetLibraryName,
    if (stagingDir != null) 'stagingDir': stagingDir,
    if (error != null) 'error': error,
    if (outputs.isNotEmpty) 'outputs': [for (final o in outputs) o.toJson()],
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (completedAt != null)
      'completedAt': completedAt!.toUtc().toIso8601String(),
  };

  /// Purpose: Restore a `DownloadTask` from device-local JSON.
  /// Inputs: Raw JSON value.
  /// Returns: `DownloadTask` or null if corrupted.
  /// Side effects: None.
  /// Notes: Unknown statuses fall back to `failed`.
  static DownloadTask? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'] as String?;
    final uri = raw['uri'] as String?;
    final title = raw['title'] as String?;
    if (id == null || id.isEmpty || uri == null || uri.isEmpty) return null;

    final kind = DownloadTargetKind.values.firstWhere(
      (k) => k.name == raw['kind'],
      orElse: () => uri.startsWith('magnet:')
          ? DownloadTargetKind.magnet
          : DownloadTargetKind.http,
    );
    final status = DownloadTaskStatus.values.firstWhere(
      (s) => s.name == raw['status'],
      orElse: () => DownloadTaskStatus.failed,
    );
    final outputs = <LocalMediaFile>[];
    final rawOutputs = raw['outputs'];
    if (rawOutputs is List) {
      for (final item in rawOutputs) {
        final parsed = LocalMediaFile.fromJson(item);
        if (parsed != null) outputs.add(parsed);
      }
    }
    final now = DateTime.now().toUtc();
    return DownloadTask(
      id: id,
      gid: raw['gid'] as String?,
      uri: uri,
      kind: kind,
      title: (title == null || title.isEmpty) ? id : title,
      anime: DownloadAnimeHint.fromJson(raw['anime']),
      releaseKey: raw['releaseKey'] as String?,
      provider: raw['provider'] as String?,
      status: status,
      totalBytes: (raw['totalBytes'] as num?)?.toInt() ?? 0,
      completedBytes: (raw['completedBytes'] as num?)?.toInt() ?? 0,
      targetLibraryId: raw['targetLibraryId'] as String?,
      targetLibraryName: raw['targetLibraryName'] as String?,
      stagingDir: raw['stagingDir'] as String?,
      error: raw['error'] as String?,
      outputs: outputs,
      createdAt: DateTime.tryParse('${raw['createdAt'] ?? ''}')?.toUtc() ?? now,
      updatedAt: DateTime.tryParse('${raw['updatedAt'] ?? ''}')?.toUtc() ?? now,
      completedAt: DateTime.tryParse('${raw['completedAt'] ?? ''}')?.toUtc(),
    );
  }
}

/// Device-local index record connecting an anime episode to a playable local or SMB media file.
class LocalLibraryEntry {
  final String id;
  final String libraryId;
  final String libraryName;
  final String? animeId;
  final String animeTitle;
  final int? episode;
  final bool isExtra;
  final LocalMediaFile media;
  final LocalMediaOrigin origin;
  final bool managedCopy;
  final String? taskId;
  final String? releaseKey;
  final DateTime addedAt;
  final int? lastPositionMs;
  final int? durationMs;
  final DateTime? lastPlayedAt;

  /// Purpose: Index one playable video file belonging to a specific local or SMB media library.
  /// Inputs: Entry `id`, `libraryId`, `libraryName`, optional `animeId`, `animeTitle`, optional `episode`, `media`, `origin`, `managedCopy` flag, `addedAt`, and optional portable playback resume metadata (`lastPositionMs`, `durationMs`, `lastPlayedAt`).
  /// Returns: Immutable `LocalLibraryEntry`.
  /// Side effects: None.
  /// Notes: Stored in each library's portable `.myanime_index.db` SQLite database and local mirror cache; never synced via WebDAV.
  const LocalLibraryEntry({
    required this.id,
    this.libraryId = 'local_default',
    this.libraryName = '',
    this.animeId,
    required this.animeTitle,
    this.episode,
    this.isExtra = false,
    required this.media,
    required this.origin,
    required this.managedCopy,
    this.taskId,
    this.releaseKey,
    required this.addedAt,
    this.lastPositionMs,
    this.durationMs,
    this.lastPlayedAt,
  });

  /// Whether this entry carries a valid portable playback resume point inside `.myanime_index.db`.
  bool get hasPlaybackProgress =>
      lastPositionMs != null &&
      durationMs != null &&
      lastPositionMs! > 0 &&
      durationMs! > 0;

  /// Purpose: Return an updated copy of this library entry.
  /// Inputs: Optional overrides for library tag, anime pairing, episode, media, subtitles, or portable playback progress.
  /// Returns: Updated `LocalLibraryEntry`.
  /// Side effects: None.
  /// Notes: Preserves origin and creation timestamp.
  LocalLibraryEntry copyWith({
    String? libraryId,
    String? libraryName,
    String? animeId,
    String? animeTitle,
    int? episode,
    bool clearEpisode = false,
    bool? isExtra,
    LocalMediaFile? media,
    LocalMediaOrigin? origin,
    bool? managedCopy,
    int? lastPositionMs,
    int? durationMs,
    DateTime? lastPlayedAt,
    bool clearPlaybackProgress = false,
  }) => LocalLibraryEntry(
    id: id,
    libraryId: libraryId ?? this.libraryId,
    libraryName: libraryName ?? this.libraryName,
    animeId: animeId ?? this.animeId,
    animeTitle: animeTitle ?? this.animeTitle,
    episode: clearEpisode ? null : (episode ?? this.episode),
    isExtra: isExtra ?? this.isExtra,
    media: media ?? this.media,
    origin: origin ?? this.origin,
    managedCopy: managedCopy ?? this.managedCopy,
    taskId: taskId,
    releaseKey: releaseKey,
    addedAt: addedAt,
    lastPositionMs: clearPlaybackProgress
        ? null
        : (lastPositionMs ?? this.lastPositionMs),
    durationMs: clearPlaybackProgress ? null : (durationMs ?? this.durationMs),
    lastPlayedAt: clearPlaybackProgress
        ? null
        : (lastPlayedAt ?? this.lastPlayedAt),
  );

  /// Purpose: Serialize this library index entry to JSON.
  /// Inputs: None.
  /// Returns: JSON map.
  /// Side effects: None.
  /// Notes: Never persisted in synced WebDAV modules.
  Map<String, dynamic> toJson() => {
    'id': id,
    if (libraryId != 'local_default') 'libraryId': libraryId,
    if (libraryName.isNotEmpty) 'libraryName': libraryName,
    if (animeId != null) 'animeId': animeId,
    'animeTitle': animeTitle,
    if (episode != null) 'episode': episode,
    if (isExtra) 'isExtra': true,
    'media': media.toJson(),
    'origin': origin.name,
    'managedCopy': managedCopy,
    if (taskId != null) 'taskId': taskId,
    if (releaseKey != null) 'releaseKey': releaseKey,
    'addedAt': addedAt.toUtc().toIso8601String(),
    if (lastPositionMs != null && durationMs != null && durationMs! > 0) ...{
      'lastPositionMs': lastPositionMs,
      'durationMs': durationMs,
      if (lastPlayedAt != null)
        'lastPlayedAt': lastPlayedAt!.toUtc().toIso8601String(),
    },
  };

  /// Purpose: Parse a `LocalLibraryEntry` from JSON.
  /// Inputs: Raw JSON value and optional fallback `defaultLibraryId`/`defaultLibraryName`.
  /// Returns: `LocalLibraryEntry` or null if invalid.
  /// Side effects: None.
  /// Notes: Safely drops entries missing valid media metadata.
  static LocalLibraryEntry? fromJson(
    Object? raw, {
    String defaultLibraryId = 'local_default',
    String defaultLibraryName = '',
  }) {
    if (raw is! Map) return null;
    final id = raw['id'] as String?;
    final media = LocalMediaFile.fromJson(raw['media']);
    if (id == null || id.isEmpty || media == null) return null;
    final origin = LocalMediaOrigin.values.firstWhere(
      (o) => o.name == raw['origin'],
      orElse: () => LocalMediaOrigin.downloaded,
    );
    final parsedLibId = raw['libraryId'] as String?;
    final parsedLibName = raw['libraryName'] as String?;
    final posMs = (raw['lastPositionMs'] as num?)?.toInt();
    final durMs = (raw['durationMs'] as num?)?.toInt();
    final validProg = posMs != null && durMs != null && posMs >= 0 && durMs > 0;
    return LocalLibraryEntry(
      id: id,
      libraryId: (parsedLibId != null && parsedLibId.isNotEmpty)
          ? parsedLibId
          : defaultLibraryId,
      libraryName: (parsedLibName != null && parsedLibName.isNotEmpty)
          ? parsedLibName
          : defaultLibraryName,
      animeId: raw['animeId'] as String?,
      animeTitle: (raw['animeTitle'] as String?) ?? '',
      episode: (raw['episode'] as num?)?.toInt(),
      isExtra: raw['isExtra'] == true,
      media: media,
      origin: origin,
      managedCopy: raw['managedCopy'] != false,
      taskId: raw['taskId'] as String?,
      releaseKey: raw['releaseKey'] as String?,
      addedAt:
          DateTime.tryParse('${raw['addedAt'] ?? ''}')?.toUtc() ??
          DateTime.now().toUtc(),
      lastPositionMs: validProg ? posMs : null,
      durationMs: validProg ? durMs : null,
      lastPlayedAt: validProg
          ? DateTime.tryParse('${raw['lastPlayedAt'] ?? ''}')?.toUtc()
          : null,
    );
  }
}

/// Snapshot describing the availability of the active download backend.
class DownloadEngineStatus {
  final String mode;
  final bool available;
  final String? version;
  final String? detail;

  /// Purpose: Describe runtime availability of aria2 (local/remote) or HTTP-only fallback.
  /// Inputs: `mode` label, `available` flag, optional `version` and diagnostic `detail`.
  /// Returns: Immutable status snapshot.
  /// Side effects: None.
  /// Notes: Never includes RPC secrets or credentials.
  const DownloadEngineStatus({
    required this.mode,
    required this.available,
    this.version,
    this.detail,
  });
}
