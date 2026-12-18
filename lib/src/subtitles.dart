/// Media file classification and automatic sidecar subtitle discovery.
library;

import 'package:path/path.dart' as p;

import 'models.dart';

/// Recognized playable video file extensions (lowercase, without leading dot).
const videoExtensions = <String>{
  'mkv',
  'mp4',
  'webm',
  'm4v',
  'avi',
  'ts',
  'mov',
  'flv',
};

/// Recognized external subtitle extensions supported by `AnimeNativePlayer`.
const subtitleExtensions = <String>{'ass', 'ssa', 'srt', 'vtt', 'sub'};

/// Download-engine metadata or junk extensions ignored during organization and scanning.
const ignoredArtifactExtensions = <String>{
  'aria2',
  'part',
  'tmp',
  'importing',
  'crdownload',
  'torrent',
  'nfo',
  'txt',
  'url',
  'lnk',
  'ds_store',
};

/// Purpose: Extract lowercase file extension without leading dot.
/// Inputs: File name or relative path.
/// Returns: Lowercase extension or empty string.
/// Side effects: None.
/// Notes: None.
String fileExtension(String pathOrName) {
  final base = p.posix.basename(pathOrName.replaceAll('\\', '/'));
  final dot = base.lastIndexOf('.');
  if (dot <= 0 || dot == base.length - 1) return '';
  return base.substring(dot + 1).toLowerCase();
}

/// Purpose: Return filename stem before its last dot.
/// Inputs: File name or relative path.
/// Returns: Stem string.
/// Side effects: None.
/// Notes: None.
String fileStem(String pathOrName) {
  final base = p.posix.basename(pathOrName.replaceAll('\\', '/'));
  final dot = base.lastIndexOf('.');
  return dot <= 0 ? base : base.substring(0, dot);
}

/// Purpose: Check whether a file path refers to a playable video container.
/// Inputs: File name or path.
/// Returns: `true` for supported video extensions.
/// Side effects: None.
/// Notes: Excludes hidden macOS AppleDouble files (`._*`).
bool isVideoFile(String pathOrName) {
  final base = p.posix.basename(pathOrName.replaceAll('\\', '/'));
  if (base.startsWith('._') || base.startsWith('.')) return false;
  return videoExtensions.contains(fileExtension(base));
}

/// Purpose: Check whether a file path refers to a supported external subtitle track.
/// Inputs: File name or path.
/// Returns: `true` for `.ass`/`.ssa`/`.srt`/`.vtt`/`.sub`.
/// Side effects: None.
/// Notes: Excludes hidden macOS AppleDouble files (`._*`).
bool isSubtitleFile(String pathOrName) {
  final base = p.posix.basename(pathOrName.replaceAll('\\', '/'));
  if (base.startsWith('._') || base.startsWith('.')) return false;
  return subtitleExtensions.contains(fileExtension(base));
}

/// Purpose: Check whether a file is a download control/temp artifact to ignore.
/// Inputs: File name or path.
/// Returns: `true` for `.aria2`, `.part`, `.torrent`, hidden files, etc.
/// Side effects: None.
/// Notes: None.
bool isIgnoredDownloadArtifact(String pathOrName) {
  final base = p.posix.basename(pathOrName.replaceAll('\\', '/'));
  if (base.startsWith('.')) return true;
  return ignoredArtifactExtensions.contains(fileExtension(base));
}

/// Purpose: Infer a user-friendly label and ISO language tag for a sidecar subtitle.
/// Inputs: Parent video stem and subtitle filename.
/// Returns: Record with optional ISO `language` and display `label`.
/// Side effects: None.
/// Notes: Recognizes common fansub suffixes (`.sc`, `.tc`, `.chs`, `.cht`, `.jpsc`, `.jptc`, `.jpn`, `.eng`, `简`, `繁`, `日`).
({String? language, String label}) inferSubtitleMeta(
  String videoStem,
  String subFileName,
) {
  final subStem = fileStem(subFileName);
  final ext = fileExtension(subFileName).toUpperCase();
  var suffix = subStem;
  if (subStem.toLowerCase().startsWith(videoStem.toLowerCase())) {
    suffix = subStem.substring(videoStem.length);
  }
  final normalized = suffix.replaceAll(RegExp(r'^[\s._\-]+'), '').toLowerCase();
  final upper = subFileName.toUpperCase();

  if (RegExp(r'\b(jpsc|scjp|chsjp|jpchs)\b').hasMatch(normalized) ||
      upper.contains('简日') ||
      upper.contains('簡日')) {
    return (language: 'zh-Hans', label: '简日双语 ($ext)');
  }
  if (RegExp(r'\b(jptc|tcjp|chtjp|jpcht)\b').hasMatch(normalized) ||
      upper.contains('繁日')) {
    return (language: 'zh-Hant', label: '繁日双语 ($ext)');
  }
  if (RegExp(
        r'\b(sc|chs|gb|zh[-_]?hans|zh[-_]?cn|hans|simp)\b',
      ).hasMatch(normalized) ||
      upper.contains('简体') ||
      upper.contains('简中')) {
    return (language: 'zh-Hans', label: '简体中文 ($ext)');
  }
  if (RegExp(
        r'\b(tc|cht|big5|zh[-_]?hant|zh[-_]?tw|zh[-_]?hk|hant|trad)\b',
      ).hasMatch(normalized) ||
      upper.contains('繁体') ||
      upper.contains('繁體') ||
      upper.contains('繁中')) {
    return (language: 'zh-Hant', label: '繁體中文 ($ext)');
  }
  if (RegExp(r'\b(jp|jpn|ja|japanese)\b').hasMatch(normalized) ||
      upper.contains('日语') ||
      upper.contains('日語') ||
      upper.contains('日本語')) {
    return (language: 'ja', label: '日本語 ($ext)');
  }
  if (RegExp(r'\b(en|eng|english)\b').hasMatch(normalized)) {
    return (language: 'en', label: 'English ($ext)');
  }
  if (RegExp(r'\b(zh|chi|zho)\b').hasMatch(normalized)) {
    return (language: 'zh', label: '中文 ($ext)');
  }

  final fallback = normalized.isNotEmpty ? '$normalized ($ext)' : subFileName;
  return (language: null, label: fallback);
}

/// Purpose: Discover all sidecar subtitle files belonging to one video file.
/// Inputs: Video relative path (forward slashes), all candidate relative paths in the tree, optional size map.
/// Returns: Sorted list of `LocalSubtitleFile` descriptors.
/// Side effects: None.
/// Notes: Matches exact/prefixed stems in the same folder or `Subs/`/`Subtitles/` subfolder; when the directory contains only a single video (e.g. `E01/`), pairs all subtitle files in that episode folder.
List<LocalSubtitleFile> discoverSidecarSubtitles(
  String videoRelativePath,
  Iterable<String> allRelativePaths, {
  Map<String, int> sizesByRelativePath = const {},
}) {
  final normVideo = videoRelativePath.replaceAll('\\', '/');
  final videoDir = p.posix.dirname(normVideo);
  final videoStemLower = fileStem(normVideo).toLowerCase();
  final allNorm = [for (final f in allRelativePaths) f.replaceAll('\\', '/')];

  final videosInSameDir = allNorm
      .where((f) => p.posix.dirname(f) == videoDir && isVideoFile(f))
      .length;

  final results = <LocalSubtitleFile>[];
  for (final candidate in allNorm) {
    if (!isSubtitleFile(candidate)) continue;
    final candDir = p.posix.dirname(candidate);
    final isSameDir = candDir == videoDir;
    final isSubFolder =
        p.posix.dirname(candDir) == videoDir &&
        const {
          'subs',
          'subtitles',
          'sub',
        }.contains(p.posix.basename(candDir).toLowerCase());
    if (!isSameDir && !isSubFolder) continue;

    final candName = p.posix.basename(candidate);
    final candStemLower = fileStem(candName).toLowerCase();
    final stemMatches =
        candStemLower == videoStemLower ||
        candStemLower.startsWith('$videoStemLower.') ||
        candStemLower.startsWith('$videoStemLower ') ||
        candStemLower.startsWith('${videoStemLower}_') ||
        candStemLower.startsWith('$videoStemLower-');

    if (stemMatches || (videosInSameDir <= 1 && (isSameDir || isSubFolder))) {
      final meta = inferSubtitleMeta(fileStem(normVideo), candName);
      results.add(
        LocalSubtitleFile(
          relativePath: candidate,
          fileName: candName,
          language: meta.language,
          label: meta.label,
          sizeBytes: sizesByRelativePath[candidate] ?? 0,
        ),
      );
    }
  }

  results.sort(
    (a, b) => a.fileName.toLowerCase().compareTo(b.fileName.toLowerCase()),
  );
  return results;
}
