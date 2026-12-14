/// Local media file episode parser and anime auto-matcher for manual-copy organization.
library;

import 'package:path/path.dart' as p;

import 'layout.dart';
import 'models.dart';
import 'subtitles.dart';

/// Raw video file discovered during a directory scan.
class ScannedMediaFile {
  final String relativePath;
  final String fileName;
  final int sizeBytes;

  /// Purpose: Represent one file returned by a library or inbox directory scan.
  /// Inputs: Forward-slash `relativePath`, `fileName` and byte size.
  /// Returns: Immutable `ScannedMediaFile`.
  /// Side effects: None.
  /// Notes: None.
  const ScannedMediaFile({
    required this.relativePath,
    required this.fileName,
    this.sizeBytes = 0,
  });
}

/// Anime catalog record exposed to the local file auto-matcher.
class AnimeMatchCandidate {
  final String animeId;
  final String title;
  final String? titleJa;
  final List<String> aliases;
  final String? seasonLabel;
  final int seasonOrdinal;
  final int? year;
  final int? quarter;
  final int startEpisode;
  final int? endEpisode;
  final int resourceOffset;

  /// Purpose: Supply title aliases, season metadata and episode range for local file matching.
  /// Inputs: Stable `animeId`, `title`, optional `titleJa`, `aliases`, `seasonLabel`, `seasonOrdinal`, `year`, `quarter`, `startEpisode`, `endEpisode` and optional `resourceOffset`.
  /// Returns: Immutable match candidate.
  /// Side effects: None.
  /// Notes: Pure DTO decoupled from host app models.
  const AnimeMatchCandidate({
    required this.animeId,
    required this.title,
    this.titleJa,
    this.aliases = const [],
    this.seasonLabel,
    this.seasonOrdinal = 1,
    this.year,
    this.quarter,
    this.startEpisode = 1,
    this.endEpisode,
    this.resourceOffset = 0,
  });

  /// Convert into a `DownloadAnimeHint` for target path planning.
  DownloadAnimeHint toHint({int? episode}) => DownloadAnimeHint(
    animeId: animeId,
    title: title,
    seasonLabel: seasonLabel,
    seasonOrdinal: seasonOrdinal,
    year: year,
    quarter: quarter,
    episode: episode,
  );
}

/// Parsed episode result extracted from a media filename or folder context.
typedef ParsedMediaEpisode = ({
  int? episode,
  int? season,
  bool isExtra,
  bool isPromo,
});

/// Confidence level assigned to an automatic local-file match proposal.
enum MatchConfidence {
  /// Strong title + season + episode match with clear margin over rivals.
  high,

  /// Plausible match exists, but multiple seasons/animes compete or episode is missing.
  ambiguous,

  /// No catalog anime matched reliably.
  unmatched,
}

/// Ranked candidate alternative shown when a match is ambiguous.
typedef MatchAlternative = ({String animeId, String title, double score});

/// One reviewable match/organize proposal produced by scanning local files.
class OrganizedMatchProposal {
  final String sourceRelativePath;
  final String fileName;
  final int sizeBytes;
  final List<LocalSubtitleFile> sidecarSubtitles;
  final String? animeId;
  final String? animeTitle;
  final int? episode;
  final bool isExtra;
  final MatchConfidence confidence;
  final double score;
  final List<MatchAlternative> alternatives;
  final String? plannedRelativeDir;
  final String? plannedFileName;
  final String? plannedRelativePath;
  final bool alreadyOrganized;
  final bool alreadyIndexed;

  /// Purpose: Represent a scanned video file paired (or awaiting pairing) with an anime episode.
  /// Inputs: Source path/file metadata, discovered sidecar subtitles, matched anime/episode, confidence and planned destination.
  /// Returns: Immutable `OrganizedMatchProposal`.
  /// Side effects: None.
  /// Notes: UI lets users confirm, adjust anime/episode, move/organize, or link in place.
  const OrganizedMatchProposal({
    required this.sourceRelativePath,
    required this.fileName,
    required this.sizeBytes,
    this.sidecarSubtitles = const [],
    this.animeId,
    this.animeTitle,
    this.episode,
    this.isExtra = false,
    required this.confidence,
    this.score = 0.0,
    this.alternatives = const [],
    this.plannedRelativeDir,
    this.plannedFileName,
    this.plannedRelativePath,
    this.alreadyOrganized = false,
    this.alreadyIndexed = false,
  });

  /// Purpose: Produce a revised proposal after user override of anime or episode.
  /// Inputs: Optional replacement `candidate`, `episode`, `isExtra` and active `layout`.
  /// Returns: Updated `OrganizedMatchProposal` with recomputed destination path.
  /// Side effects: None.
  /// Notes: Marks overridden proposals as `MatchConfidence.high`.
  OrganizedMatchProposal withOverride({
    AnimeMatchCandidate? candidate,
    int? episode,
    bool clearEpisode = false,
    bool? isExtra,
    required LibraryLayoutConfig layout,
  }) {
    final nextEp = clearEpisode ? null : (episode ?? this.episode);
    final nextExtra = isExtra ?? this.isExtra;
    if (candidate == null) {
      return OrganizedMatchProposal(
        sourceRelativePath: sourceRelativePath,
        fileName: fileName,
        sizeBytes: sizeBytes,
        sidecarSubtitles: sidecarSubtitles,
        animeId: null,
        animeTitle: null,
        episode: nextEp,
        isExtra: nextExtra,
        confidence: MatchConfidence.unmatched,
        score: 0.0,
        alternatives: alternatives,
        alreadyIndexed: alreadyIndexed,
      );
    }
    final plan = planEpisodeDestination(
      layout,
      candidate.toHint(episode: nextEp),
      fileName,
      episodeOverride: nextEp,
      isExtra: nextExtra,
    );
    final normSrc = sourceRelativePath.replaceAll('\\', '/');
    return OrganizedMatchProposal(
      sourceRelativePath: normSrc,
      fileName: fileName,
      sizeBytes: sizeBytes,
      sidecarSubtitles: sidecarSubtitles,
      animeId: candidate.animeId,
      animeTitle: candidate.title,
      episode: nextEp,
      isExtra: nextExtra,
      confidence: MatchConfidence.high,
      score: 1.0,
      alternatives: alternatives,
      plannedRelativeDir: plan.relativeDir,
      plannedFileName: plan.fileName,
      plannedRelativePath: plan.relativePath,
      alreadyOrganized:
          normSrc.toLowerCase() == plan.relativePath.toLowerCase(),
      alreadyIndexed: alreadyIndexed,
    );
  }
}

final _promoRe = RegExp(
  r'\b(?:NCOP|NCED|PV|CM|TEASER)\d*\b',
  caseSensitive: false,
);
final _extraRe = RegExp(r'\b(?:OVA|OAD|SP|SPECIAL)\d*\b', caseSensitive: false);
final _seasonRe = RegExp(r'\bS(\d{1,2})(?=E|\b)', caseSensitive: false);
final _cjkSeasonRe = RegExp(r'第\s*([一二三四五六七八九十\d]+)\s*[季期部]');
final _enSeasonRe = RegExp(
  r'\b(?:SEASON\s*(\d{1,2})|(\d{1,2})(?:ST|ND|RD|TH)\s+SEASON)\b',
  caseSensitive: false,
);
final _sxxExxRe = RegExp(r'\bS(\d{1,2})E(\d{1,4})\b', caseSensitive: false);
final _epExplicitRe = RegExp(
  r'(?:\bEP?\s*|第\s*)(\d{1,4})(?:v\d+)?(?=\s|[\]】］話话集._\-]|$)',
  caseSensitive: false,
);
final _epBracketDashRe = RegExp(
  r'(?:[\[【［]\s*|\s[-_]\s+)(\d{1,4})(?:v\d+)?(?:END|完)?(?=\s|[\]】］._\-]|$)',
  caseSensitive: false,
);
final _bareNumberRe = RegExp(r'^E?(\d{1,4})(?:v\d+)?$', caseSensitive: false);
final _noiseTokenRe = RegExp(
  r'\b(?:2160P|1080P|720P|480P|4K|8BIT|10BIT|HEVC|AVC|AV1|AAC|FLAC|AC3|DTS|WEBRIP|WEB-DL|BDRIP|BLURAY|BD|TV|HDR|DV|X264|X265|H264|H265|H\.264|H\.265|MA10P|HI10P|CHS|CHT|BIG5|GB|JPSC|JPTC|MULTI|DUAL|SUB|RAW|FIN|END|MP4|MKV)\b',
  caseSensitive: false,
);
final _crcHexRe = RegExp(r'[\[【［(][0-9A-Fa-f]{8}[\]】］)]');
final _leadingGroupRe = RegExp(r'^(?:[\[【［〖〔][^\]】］〗〕]{1,36}[\]】］〗〕]\s*)+');
final _bracketBlockRe = RegExp(r'[\[【［〖〔(][^\]】］〗〕)]*[\]】］〗〕)]');
final _yearTokenRe = RegExp(r'\b(?:19\d{2}|20\d{2})\b');
final _punctRe = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

/// Purpose: Extract an explicit season ordinal from a media filename or folder path.
/// Inputs: Raw string.
/// Returns: Season ordinal (`1..99`) or null if unmarked.
/// Side effects: None.
/// Notes: Understands `S02`, `S02E03`, `Season 2`, `2nd Season`, `第二季`, `第2期`.
int? extractMediaSeason(String raw) {
  final s = _seasonRe.firstMatch(raw);
  if (s != null) return int.tryParse(s[1]!);
  final cjk = _cjkSeasonRe.firstMatch(raw);
  if (cjk != null) {
    final token = cjk[1]!;
    final arabic = int.tryParse(token);
    if (arabic != null) return arabic;
    const digits = '一二三四五六七八九';
    if (token == '十') return 10;
    if (token.length == 1) {
      final idx = digits.indexOf(token);
      if (idx >= 0) return idx + 1;
    }
  }
  final en = _enSeasonRe.firstMatch(raw);
  if (en != null) return int.tryParse(en[1] ?? en[2] ?? '');
  return null;
}

/// Purpose: Parse episode number, season marker, and extra/promo flags from a media filename.
/// Inputs: File name (with or without extension) and optional parent folder name.
/// Returns: `ParsedMediaEpisode`.
/// Side effects: None.
/// Notes: Filters out resolution (`1080p`), codec (`x265`), bit depth (`10bit`), CRC32 hashes, and 4-digit years.
ParsedMediaEpisode parseMediaEpisode(String fileName, {String? parentFolder}) {
  final stem = fileStem(fileName);
  final isPromo = _promoRe.hasMatch(stem);
  final isExtra = !isPromo && _extraRe.hasMatch(stem);

  // Clean CRC32 and resolution/codec tags before hunting for episode numbers.
  final cleaned = stem
      .replaceAll(_crcHexRe, ' ')
      .replaceAll(_noiseTokenRe, ' ')
      .replaceAll(_yearTokenRe, ' ');

  final season =
      extractMediaSeason(stem) ??
      (parentFolder == null ? null : extractMediaSeason(parentFolder));

  if (isPromo) {
    return (episode: null, season: season, isExtra: false, isPromo: true);
  }

  // 1. SxxExx (strongest signal)
  final sxx = _sxxExxRe.firstMatch(cleaned);
  if (sxx != null) {
    return (
      episode: int.tryParse(sxx[2]!),
      season: int.tryParse(sxx[1]!) ?? season,
      isExtra: isExtra,
      isPromo: false,
    );
  }

  // 2. Explicit EP03 / E03 / 第03话
  final exp = _epExplicitRe.firstMatch(cleaned);
  if (exp != null) {
    final ep = int.tryParse(exp[1]!);
    if (ep != null && ep > 0 && ep < 2000) {
      return (episode: ep, season: season, isExtra: isExtra, isPromo: false);
    }
  }

  // 3. Fansub `[03]` / ` - 03 `
  for (final m in _epBracketDashRe.allMatches(cleaned)) {
    final ep = int.tryParse(m[1]!);
    if (ep != null && ep > 0 && ep < 2000) {
      return (episode: ep, season: season, isExtra: isExtra, isPromo: false);
    }
  }

  // 4. Bare filename like `01.mkv`, `E01.mkv`, or folder `E01/video.mkv`
  final bare = _bareNumberRe.firstMatch(cleaned.trim());
  if (bare != null) {
    final ep = int.tryParse(bare[1]!);
    if (ep != null && ep > 0 && ep < 2000) {
      return (episode: ep, season: season, isExtra: isExtra, isPromo: false);
    }
  }

  if (parentFolder != null) {
    final folderBare = _bareNumberRe.firstMatch(parentFolder.trim());
    if (folderBare != null) {
      final ep = int.tryParse(folderBare[1]!);
      if (ep != null && ep > 0 && ep < 2000) {
        return (episode: ep, season: season, isExtra: isExtra, isPromo: false);
      }
    }
  }

  return (episode: null, season: season, isExtra: isExtra, isPromo: false);
}

/// Purpose: Normalize a title or filename fragment into a compact lowercase alphanumeric key.
/// Inputs: Raw title or filename text.
/// Returns: Compact normalized string.
/// Side effects: None.
/// Notes: Preserves CJK/Kana/Latin letters and digits while stripping punctuation and spaces.
String _normalizeTitleKey(String raw) {
  final lowered = raw
      .replaceAll(_crcHexRe, ' ')
      .replaceAll(_noiseTokenRe, ' ')
      .replaceAll(_sxxExxRe, ' ')
      .replaceAll(_epExplicitRe, ' ')
      .toLowerCase();
  return lowered.replaceAll(_punctRe, '');
}

/// Purpose: Strip leading fansub tags and trailing release metadata from a filename stem.
/// Inputs: File stem.
/// Returns: Cleaned title fragment for matching.
/// Side effects: None.
/// Notes: Keeps inner bracketed text if stripping leaves nothing (handles `[Title][01][1080p]`).
String _extractTitleFragment(String stem) {
  var s = stem.replaceAll(_crcHexRe, ' ').replaceAll(_noiseTokenRe, ' ');
  final withoutLeading = s.replaceFirst(_leadingGroupRe, '');
  final withoutBrackets = withoutLeading
      .replaceAll(_bracketBlockRe, ' ')
      .trim();
  final candidate = withoutBrackets.length >= 2
      ? withoutBrackets
      : withoutLeading;
  // Cut at ` - 01` or ` S02E01` if present.
  final dashCut = RegExp(r'\s[-_]\s+\d{1,4}\b').firstMatch(candidate);
  if (dashCut != null && dashCut.start >= 2) {
    return candidate.substring(0, dashCut.start).trim();
  }
  return candidate.trim();
}

/// Purpose: Compute character-bigram Dice similarity between two normalized title keys.
/// Inputs: Two normalized keys.
/// Returns: Similarity score in `0.0..1.0`.
/// Side effects: None.
/// Notes: Handles short CJK titles (2–4 chars) accurately.
double _bigramSimilarity(String a, String b) {
  if (a.isEmpty || b.isEmpty) return 0.0;
  if (a == b) return 1.0;
  if (a.length < 2 || b.length < 2) {
    return a.contains(b) || b.contains(a) ? 0.75 : 0.0;
  }
  final bigramsA = <String, int>{};
  for (var i = 0; i < a.length - 1; i++) {
    final bg = a.substring(i, i + 2);
    bigramsA[bg] = (bigramsA[bg] ?? 0) + 1;
  }
  var intersection = 0;
  for (var i = 0; i < b.length - 1; i++) {
    final bg = b.substring(i, i + 2);
    final count = bigramsA[bg] ?? 0;
    if (count > 0) {
      intersection++;
      bigramsA[bg] = count - 1;
    }
  }
  return (2.0 * intersection) / ((a.length - 1) + (b.length - 1));
}

/// Purpose: Score how well a file's name and parent folders match one catalog anime.
/// Inputs: Normalized filename stem, parent folder segments, parsed episode metadata and catalog anime.
/// Returns: Confidence score in `0.0..1.0`.
/// Side effects: None.
/// Notes: Combines title/alias match with explicit season and episode-range signals.
double _scoreCandidate(
  String fileStemKey,
  String fullStemKey,
  List<String> folderKeys,
  ParsedMediaEpisode parsed,
  AnimeMatchCandidate candidate,
) {
  final names = <String>[
    candidate.title,
    if (candidate.titleJa != null && candidate.titleJa!.trim().isNotEmpty)
      candidate.titleJa!,
    ...candidate.aliases,
  ];

  var bestText = 0.0;
  for (final rawName in names) {
    final key = _normalizeTitleKey(rawName);
    if (key.length < 2) continue;

    // Exact or substring match on extracted filename title or parent folders.
    if (fileStemKey == key) {
      bestText = 1.0;
      break;
    }
    if (folderKeys.contains(key)) {
      if (0.96 > bestText) bestText = 0.96;
    }
    if (fullStemKey.contains(key) && key.length >= 3) {
      final coverage = (key.length / fullStemKey.length).clamp(0.0, 1.0);
      final s = 0.80 + 0.16 * coverage;
      if (s > bestText) bestText = s;
    }
    if (fileStemKey.length >= 3 && key.contains(fileStemKey)) {
      final coverage = (fileStemKey.length / key.length).clamp(0.0, 1.0);
      if (coverage >= 0.45) {
        final s = 0.72 + 0.18 * coverage;
        if (s > bestText) bestText = s;
      }
    }
    for (final fk in folderKeys) {
      if (fk.length < 2) continue;
      if (fk.contains(key) && key.length >= 3) {
        if (0.90 > bestText) bestText = 0.90;
      } else {
        final sim = _bigramSimilarity(fk, key);
        if (sim > bestText) bestText = sim * 0.92;
      }
    }
    final sim = _bigramSimilarity(fileStemKey, key);
    if (sim > bestText) bestText = sim;
  }

  if (bestText < 0.35) return 0.0;

  var score = bestText;

  // Season disambiguation.
  final fileSeason = parsed.season;
  if (fileSeason != null) {
    if (fileSeason == candidate.seasonOrdinal) {
      score = (score + 0.14).clamp(0.0, 1.0);
    } else {
      score *= 0.62;
    }
  } else if (candidate.seasonOrdinal > 1) {
    // Slightly prefer Season 1 when no season is named in the file, unless episode range proves otherwise.
    final ep = parsed.episode;
    final inExplicitRange =
        ep != null &&
        ep >= candidate.startEpisode &&
        (candidate.endEpisode == null || ep <= candidate.endEpisode!);
    if (!inExplicitRange || candidate.startEpisode == 1) {
      score *= 0.92;
    }
  }

  // Episode range validation.
  final rawEp = parsed.episode;
  if (rawEp != null) {
    final mapped = _mapEpisodeForCandidate(rawEp, parsed.season, candidate);
    if (mapped >= candidate.startEpisode &&
        (candidate.endEpisode == null || mapped <= candidate.endEpisode!)) {
      score = (score + 0.05).clamp(0.0, 1.0);
    } else if (candidate.endEpisode != null && mapped > candidate.endEpisode!) {
      score *= 0.80;
    }
  }

  return score;
}

/// Purpose: Apply a candidate's resource offset when a continuous release number belongs to a later season.
/// Inputs: Raw parsed episode number, parsed season ordinal and catalog anime.
/// Returns: Mapped local episode number.
/// Side effects: None.
/// Notes: Respects explicit season-relative `SxxExx` markers without double-subtracting offset.
int _mapEpisodeForCandidate(
  int rawEpisode,
  int? parsedSeason,
  AnimeMatchCandidate candidate,
) {
  if (parsedSeason != null && parsedSeason == candidate.seasonOrdinal) {
    return rawEpisode;
  }
  if (candidate.resourceOffset != 0) {
    final shifted = rawEpisode + candidate.resourceOffset;
    if (shifted >= candidate.startEpisode &&
        (candidate.endEpisode == null || shifted <= candidate.endEpisode!)) {
      return shifted;
    }
  }
  return rawEpisode;
}

/// Purpose: Scan local media files, pair sidecar subtitles, match against the anime catalog and plan organized paths.
/// Inputs: All scanned files (videos + subtitles), user anime `catalog`, active `layout`, and already-indexed relative paths.
/// Returns: Sorted list of `OrganizedMatchProposal`s (one per discovered video file).
/// Side effects: None (pure computation; moves nothing on disk).
/// Notes: Promo files (`PV`/`NCOP`/`NCED`) are skipped automatically; already-organized files are marked `alreadyOrganized: true`.
List<OrganizedMatchProposal> matchLocalMediaFiles({
  required List<ScannedMediaFile> files,
  required List<AnimeMatchCandidate> catalog,
  required LibraryLayoutConfig layout,
  Set<String> indexedRelativePaths = const {},
}) {
  final allPaths = [
    for (final f in files) f.relativePath.replaceAll('\\', '/'),
  ];
  final sizes = {
    for (final f in files) f.relativePath.replaceAll('\\', '/'): f.sizeBytes,
  };
  final lowerIndexed = {
    for (final p0 in indexedRelativePaths)
      p0.replaceAll('\\', '/').toLowerCase(),
  };

  final proposals = <OrganizedMatchProposal>[];
  for (final file in files) {
    final normPath = file.relativePath.replaceAll('\\', '/');
    if (!isVideoFile(normPath)) continue;

    final segments = p.posix.split(p.posix.dirname(normPath));
    final folderSegments = segments
        .where((s) => s.isNotEmpty && s != '.' && s != '/')
        .toList();
    final parentFolder = folderSegments.isEmpty ? null : folderSegments.last;

    final parsed = parseMediaEpisode(file.fileName, parentFolder: parentFolder);
    if (parsed.isPromo) continue;

    final subtitles = discoverSidecarSubtitles(
      normPath,
      allPaths,
      sizesByRelativePath: sizes,
    );

    final stem = fileStem(file.fileName);
    final extractedTitle = _extractTitleFragment(stem);
    final fileStemKey = _normalizeTitleKey(extractedTitle);
    final fullStemKey = _normalizeTitleKey(stem);
    final folderKeys = [
      for (final seg in folderSegments) _normalizeTitleKey(seg),
    ];

    final scored = <({AnimeMatchCandidate candidate, double score})>[];
    for (final cand in catalog) {
      final s = _scoreCandidate(
        fileStemKey,
        fullStemKey,
        folderKeys,
        parsed,
        cand,
      );
      if (s >= 0.42) {
        scored.add((candidate: cand, score: s));
      }
    }
    scored.sort((a, b) => b.score.compareTo(a.score));

    final alternatives = [
      for (final item in scored.take(4))
        (
          animeId: item.candidate.animeId,
          title: item.candidate.title,
          score: item.score,
        ),
    ];

    final alreadyIndexed = lowerIndexed.contains(normPath.toLowerCase());
    if (scored.isEmpty) {
      proposals.add(
        OrganizedMatchProposal(
          sourceRelativePath: normPath,
          fileName: file.fileName,
          sizeBytes: file.sizeBytes,
          sidecarSubtitles: subtitles,
          episode: parsed.episode,
          isExtra: parsed.isExtra,
          confidence: MatchConfidence.unmatched,
          alreadyIndexed: alreadyIndexed,
        ),
      );
      continue;
    }

    final top = scored.first;
    final runnerUp = scored.length > 1 ? scored[1].score : 0.0;
    final margin = top.score - runnerUp;
    final mappedEp = parsed.episode == null
        ? null
        : _mapEpisodeForCandidate(
            parsed.episode!,
            parsed.season,
            top.candidate,
          );

    final isHigh =
        top.score >= 0.78 &&
        margin >= 0.08 &&
        (mappedEp != null || parsed.isExtra);
    final confidence = isHigh
        ? MatchConfidence.high
        : MatchConfidence.ambiguous;

    final plan = planEpisodeDestination(
      layout,
      top.candidate.toHint(episode: mappedEp),
      file.fileName,
      episodeOverride: mappedEp,
      isExtra: parsed.isExtra,
    );

    proposals.add(
      OrganizedMatchProposal(
        sourceRelativePath: normPath,
        fileName: file.fileName,
        sizeBytes: file.sizeBytes,
        sidecarSubtitles: subtitles,
        animeId: top.candidate.animeId,
        animeTitle: top.candidate.title,
        episode: mappedEp,
        isExtra: parsed.isExtra,
        confidence: confidence,
        score: top.score,
        alternatives: alternatives,
        plannedRelativeDir: plan.relativeDir,
        plannedFileName: plan.fileName,
        plannedRelativePath: plan.relativePath,
        alreadyOrganized:
            normPath.toLowerCase() == plan.relativePath.toLowerCase(),
        alreadyIndexed: alreadyIndexed,
      ),
    );
  }

  proposals.sort((a, b) {
    final confOrder = a.confidence.index.compareTo(b.confidence.index);
    if (confOrder != 0) return confOrder;
    return a.sourceRelativePath.toLowerCase().compareTo(
      b.sourceRelativePath.toLowerCase(),
    );
  });
  return proposals;
}
