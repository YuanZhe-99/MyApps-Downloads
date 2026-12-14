/// Configurable directory-organization templates and cross-platform filename sanitization.
library;

import 'models.dart';

/// How broadcast year and cour/quarter are represented in the organized folder tree.
enum QuarterFormat {
  /// Nested year then quarter: `2026/Q1`.
  yearSlashQ,

  /// Single combined folder: `2026Q1`.
  yearQ,

  /// Nested year then starting broadcast month (`01`, `04`, `07`, `10`): `2026/01`.
  yearSlashMonth,

  /// Skip year/quarter folders completely (`<Anime>/...`).
  none,
}

/// How individual episodes are laid out inside an anime's folder.
enum EpisodeLayout {
  /// Per-episode subfolder: `<Anime>/E01/<originalName.ext>`.
  /// Keeps multi-subtitle packs and different fansub versions cleanly isolated.
  episodeFolder,

  /// Flat inside the anime folder with normalized episode prefix: `<Anime>/E01 - <originalName.ext>`.
  /// Friendly to Jellyfin/Plex/Infuse sequential playback.
  flatPrefixed,

  /// Flat inside the anime folder keeping the original release filename untouched.
  flatOriginal,
}

/// User-configurable rules controlling how completed and imported files are organized.
class LibraryLayoutConfig {
  final QuarterFormat quarterFormat;
  final EpisodeLayout episodeLayout;
  final bool includeSeasonSubfolder;
  final String unsortedFolder;

  /// Purpose: Configure the organized directory hierarchy (`Year/Quarter/Anime/Episode`).
  /// Inputs: `quarterFormat`, `episodeLayout`, `includeSeasonSubfolder` and fallback `unsortedFolder`.
  /// Returns: Immutable layout configuration.
  /// Side effects: None.
  /// Notes: Stored locally in device config; never synced.
  const LibraryLayoutConfig({
    this.quarterFormat = QuarterFormat.yearSlashQ,
    this.episodeLayout = EpisodeLayout.episodeFolder,
    this.includeSeasonSubfolder = true,
    this.unsortedFolder = 'Unsorted',
  });

  /// Purpose: Return an updated copy of this layout configuration.
  /// Inputs: Optional replacements for each layout dimension.
  /// Returns: Updated `LibraryLayoutConfig`.
  /// Side effects: None.
  /// Notes: None.
  LibraryLayoutConfig copyWith({
    QuarterFormat? quarterFormat,
    EpisodeLayout? episodeLayout,
    bool? includeSeasonSubfolder,
    String? unsortedFolder,
  }) => LibraryLayoutConfig(
    quarterFormat: quarterFormat ?? this.quarterFormat,
    episodeLayout: episodeLayout ?? this.episodeLayout,
    includeSeasonSubfolder:
        includeSeasonSubfolder ?? this.includeSeasonSubfolder,
    unsortedFolder: unsortedFolder ?? this.unsortedFolder,
  );

  /// Purpose: Serialize this layout config to device-local JSON.
  /// Inputs: None.
  /// Returns: JSON map.
  /// Side effects: None.
  /// Notes: None.
  Map<String, dynamic> toJson() => {
    'quarterFormat': quarterFormat.name,
    'episodeLayout': episodeLayout.name,
    'includeSeasonSubfolder': includeSeasonSubfolder,
    'unsortedFolder': unsortedFolder,
  };

  /// Purpose: Restore a `LibraryLayoutConfig` from device-local JSON.
  /// Inputs: Raw JSON value.
  /// Returns: Parsed config, falling back to safe defaults on unknown values.
  /// Side effects: None.
  /// Notes: None.
  static LibraryLayoutConfig fromJson(Object? raw) {
    if (raw is! Map) return const LibraryLayoutConfig();
    final quarterFormat = QuarterFormat.values.firstWhere(
      (q) => q.name == raw['quarterFormat'],
      orElse: () => QuarterFormat.yearSlashQ,
    );
    final episodeLayout = EpisodeLayout.values.firstWhere(
      (e) => e.name == raw['episodeLayout'],
      orElse: () => EpisodeLayout.episodeFolder,
    );
    final unsorted = (raw['unsortedFolder'] as String?)?.trim();
    return LibraryLayoutConfig(
      quarterFormat: quarterFormat,
      episodeLayout: episodeLayout,
      includeSeasonSubfolder: raw['includeSeasonSubfolder'] != false,
      unsortedFolder: (unsorted == null || unsorted.isEmpty)
          ? 'Unsorted'
          : unsorted,
    );
  }

  /// Purpose: Produce a live example relative path for settings UI previews.
  /// Inputs: Optional sample anime title, year, quarter, season ordinal, episode and file name.
  /// Returns: Forward-slash preview path string.
  /// Side effects: None.
  /// Notes: Deterministic pure helper.
  String previewPath({
    String animeTitle = 'Frieren',
    int year = 2026,
    int quarter = 1,
    int seasonOrdinal = 2,
    int episode = 3,
    String fileName = '[Sub] Frieren - 03 [1080p].mkv',
  }) {
    final plan = planEpisodeDestination(
      this,
      DownloadAnimeHint(
        title: animeTitle,
        seasonLabel: 'Season $seasonOrdinal',
        seasonOrdinal: seasonOrdinal,
        year: year,
        quarter: quarter,
        episode: episode,
      ),
      fileName,
    );
    return plan.relativePath;
  }
}

/// Planned relative folder and filename for one organized media or subtitle file.
typedef PlannedDestination = ({
  String relativeDir,
  String fileName,
  String relativePath,
});

final _illegalChars = RegExp(r'[<>:"/\\|?*\x00-\x1F]');
final _multiSpace = RegExp(r'\s+');
final _windowsReservedNames = RegExp(
  r'^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?$',
  caseSensitive: false,
);
final _alreadyPrefixedEpisode = RegExp(
  r'^E\d{2,4}\s*[-_]\s*',
  caseSensitive: false,
);

/// Purpose: Sanitize one directory or file-stem segment for Windows, macOS, and Android filesystems.
/// Inputs: Raw segment string, optional fallback and max character length.
/// Returns: Safe non-empty segment string.
/// Side effects: None.
/// Notes: Strips illegal characters, trailing dots/spaces, and avoids Windows reserved device names.
String sanitizePathSegment(
  String raw, {
  String fallback = 'Untitled',
  int maxLength = 96,
}) {
  var s = raw
      .replaceAll(_illegalChars, ' ')
      .replaceAll(_multiSpace, ' ')
      .trim();
  while (s.endsWith('.') || s.endsWith(' ')) {
    s = s.substring(0, s.length - 1);
  }
  while (s.startsWith('.')) {
    s = s.substring(1).trim();
  }
  if (s.isEmpty) s = fallback;
  if (_windowsReservedNames.hasMatch(s)) {
    s = '_$s';
  }
  if (s.length > maxLength) {
    s = s.substring(0, maxLength).trim();
    while (s.endsWith('.')) {
      s = s.substring(0, s.length - 1).trim();
    }
    if (s.isEmpty) s = fallback;
  }
  return s;
}

/// Purpose: Sanitize a full filename while preserving its file extension.
/// Inputs: Raw filename and optional max stem length.
/// Returns: Safe filename string.
/// Side effects: None.
/// Notes: Preserves multi-part subtitle extensions like `.sc.ass` by keeping everything after the last dot as the extension.
String sanitizeFileName(String raw, {int maxStemLength = 120}) {
  final trimmed = raw.trim();
  final dot = trimmed.lastIndexOf('.');
  if (dot <= 0 || dot == trimmed.length - 1) {
    return sanitizePathSegment(
      trimmed,
      fallback: 'file',
      maxLength: maxStemLength,
    );
  }
  final stem = sanitizePathSegment(
    trimmed.substring(0, dot),
    fallback: 'file',
    maxLength: maxStemLength,
  );
  final ext = trimmed.substring(dot + 1).replaceAll(_illegalChars, '').trim();
  return ext.isEmpty ? stem : '$stem.$ext';
}

/// Purpose: Format a positive episode number into a zero-padded tag (`E01`, `E12`, `E105`).
/// Inputs: Positive episode number.
/// Returns: Episode tag string.
/// Side effects: None.
/// Notes: Uses at least 2 digits so alphabetical sorting matches numerical episode order.
String formatEpisodeTag(int episode) =>
    episode < 10 ? 'E0$episode' : 'E$episode';

/// Purpose: Compute the relative directory segments up to and including the anime/season folder.
/// Inputs: Layout config and anime metadata hint.
/// Returns: Ordered list of sanitized directory segments.
/// Side effects: None.
/// Notes: Omits season subfolder when `seasonOrdinal <= 1` unless a custom non-default season label exists.
List<String> planAnimeDirSegments(
  LibraryLayoutConfig config,
  DownloadAnimeHint hint,
) {
  final segments = <String>[];
  final y = hint.year;
  final q = hint.quarter;

  if (config.quarterFormat != QuarterFormat.none) {
    if (y != null && y >= 1900 && y <= 2999 && q != null && q >= 1 && q <= 4) {
      switch (config.quarterFormat) {
        case QuarterFormat.yearSlashQ:
          segments.add('$y');
          segments.add('Q$q');
        case QuarterFormat.yearQ:
          segments.add('${y}Q$q');
        case QuarterFormat.yearSlashMonth:
          final startMonth = ((q - 1) * 3) + 1;
          final mm = startMonth < 10 ? '0$startMonth' : '$startMonth';
          segments.add('$y');
          segments.add(mm);
        case QuarterFormat.none:
          break;
      }
    } else {
      segments.add(
        sanitizePathSegment(config.unsortedFolder, fallback: 'Unsorted'),
      );
    }
  }

  final animeDir = sanitizePathSegment(hint.title, fallback: 'Anime');
  segments.add(animeDir);

  final label = hint.seasonLabel?.trim() ?? '';
  final isDefaultSeasonOne =
      hint.seasonOrdinal <= 1 &&
      (label.isEmpty ||
          label.toLowerCase() == 'season 1' ||
          label == '第1季' ||
          label == '第一季');

  if (config.includeSeasonSubfolder && !isDefaultSeasonOne) {
    final seasonDir = label.isNotEmpty
        ? sanitizePathSegment(label, fallback: 'Season ${hint.seasonOrdinal}')
        : 'Season ${hint.seasonOrdinal}';
    // Avoid duplicating when the anime title already embeds the exact season folder.
    if (!animeDir.toLowerCase().contains(seasonDir.toLowerCase())) {
      segments.add(seasonDir);
    }
  }

  return segments;
}

/// Purpose: Compute the planned relative directory and filename for one media or subtitle file.
/// Inputs: Layout config, anime metadata hint, original filename, optional episode override and extra flag.
/// Returns: `PlannedDestination` with forward-slash paths.
/// Side effects: None.
/// Notes: Sidecar subtitles should pass the same `episodeOverride` and `isExtra` as their parent video so they land in the exact same folder.
PlannedDestination planEpisodeDestination(
  LibraryLayoutConfig config,
  DownloadAnimeHint hint,
  String originalFileName, {
  int? episodeOverride,
  bool isExtra = false,
}) {
  final dirSegments = planAnimeDirSegments(config, hint);
  final cleanName = sanitizeFileName(originalFileName);
  final ep = episodeOverride ?? hint.episode;

  var finalName = cleanName;
  if (isExtra) {
    dirSegments.add('Extras');
  } else if (ep != null && ep > 0) {
    final tag = formatEpisodeTag(ep);
    switch (config.episodeLayout) {
      case EpisodeLayout.episodeFolder:
        dirSegments.add(tag);
      case EpisodeLayout.flatPrefixed:
        if (!_alreadyPrefixedEpisode.hasMatch(cleanName)) {
          finalName = sanitizeFileName('$tag - $cleanName');
        }
      case EpisodeLayout.flatOriginal:
        break;
    }
  }

  final relativeDir = dirSegments.join('/');
  final relativePath = relativeDir.isEmpty
      ? finalName
      : '$relativeDir/$finalName';
  return (
    relativeDir: relativeDir,
    fileName: finalName,
    relativePath: relativePath,
  );
}

/// Purpose: Resolve a non-colliding filename within a directory using case-insensitive matching.
/// Inputs: Desired filename and set of existing filenames in the target directory.
/// Returns: Unique filename (appending ` (2)`, ` (3)`, … when needed).
/// Side effects: None.
/// Notes: Case-insensitive to remain safe on Windows and macOS APFS/HFS+.
String resolveUniqueFileName(String desiredName, Set<String> existingNames) {
  final lowerExisting = {for (final n in existingNames) n.toLowerCase()};
  if (!lowerExisting.contains(desiredName.toLowerCase())) {
    return desiredName;
  }
  final dot = desiredName.lastIndexOf('.');
  final hasExt = dot > 0 && dot < desiredName.length - 1;
  final stem = hasExt ? desiredName.substring(0, dot) : desiredName;
  final ext = hasExt ? desiredName.substring(dot) : '';

  var index = 2;
  while (true) {
    final candidate = '$stem ($index)$ext';
    if (!lowerExisting.contains(candidate.toLowerCase())) {
      return candidate;
    }
    index++;
  }
}
