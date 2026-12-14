/// Portable per-library incremental index database (`.myanime_index.json`)
/// stored alongside each media library with a device-local mirror cache.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'filesystem.dart';
import 'models.dart';
import 'subtitles.dart';

/// Standard hidden filename stored inside each media library root.
const libraryIndexFileName = '.myanime_index.json';

const _prettyJson = JsonEncoder.withIndent('  ');

/// Lightweight file fingerprint used to skip unchanged files during incremental scans.
class IndexedFileFingerprint {
  final int sizeBytes;
  final int modifiedAtMs;

  /// Purpose: Record size and modification time for one scanned file.
  /// Inputs: `sizeBytes` and UTC epoch `modifiedAtMs`.
  /// Returns: Immutable fingerprint.
  /// Side effects: None.
  /// Notes: None.
  const IndexedFileFingerprint({
    required this.sizeBytes,
    required this.modifiedAtMs,
  });

  /// Whether a fresh `FsEntry` still matches this cached fingerprint.
  bool matches(FsEntry entry) =>
      entry.sizeBytes == sizeBytes &&
      (entry.modifiedAt?.toUtc().millisecondsSinceEpoch ?? 0) == modifiedAtMs;

  Map<String, dynamic> toJson() => {
    'sizeBytes': sizeBytes,
    'modifiedAtMs': modifiedAtMs,
  };

  static IndexedFileFingerprint? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final size = (raw['sizeBytes'] as num?)?.toInt();
    final mod = (raw['modifiedAtMs'] as num?)?.toInt();
    if (size == null || mod == null) return null;
    return IndexedFileFingerprint(sizeBytes: size, modifiedAtMs: mod);
  }
}

/// Summary produced by comparing a live directory listing against `LibraryIndexDb`.
class IncrementalScanDiff {
  final List<FsEntry> unchangedIndexed;
  final List<FsEntry> newOrChangedVideos;
  final List<String> removedIndexedPaths;
  final List<FsEntry> allCurrentFiles;

  /// Purpose: Separate unchanged files from new/modified videos and removed paths.
  /// Inputs: Partitioned file lists.
  /// Returns: `IncrementalScanDiff`.
  /// Side effects: None.
  /// Notes: Unchanged indexed files require zero re-parsing or re-matching.
  const IncrementalScanDiff({
    required this.unchangedIndexed,
    required this.newOrChangedVideos,
    required this.removedIndexedPaths,
    required this.allCurrentFiles,
  });

  /// Number of files skipped because size and modification timestamp did not change.
  int get skippedCount => unchangedIndexed.length;
}

/// Portable per-library index database with O(1) anime/episode lookup maps and incremental scan fingerprints.
///
/// The database travels with the media library in `<LibraryRoot>/.myanime_index.json`
/// (atomic temp-then-rename so SMB shares never suffer SQLite lock corruption) and
/// mirrors to a device-local cache file for instant offline startup and read-only shares.
class LibraryIndexDb {
  final String libraryId;
  String libraryName;
  final File? localMirrorFile;
  final bool readOnly;

  DateTime _updatedAt = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  final Map<String, LocalLibraryEntry> _byLowerPath = {};
  final Map<String, IndexedFileFingerprint> _fingerprints = {};
  final Map<String, List<LocalLibraryEntry>> _byAnimeId = {};
  final Map<String, LocalLibraryEntry> _byId = {};
  bool _wroteToLibraryRoot = false;

  /// Purpose: Create a portable index DB bound to one media library and optional device-local mirror file.
  /// Inputs: `libraryId`, `libraryName`, optional `localMirrorFile` and `readOnly` flag.
  /// Returns: `LibraryIndexDb`.
  /// Side effects: None until `load()` / `save()`.
  /// Notes: Never enters WebDAV sync, backups, or ZIP exports.
  LibraryIndexDb({
    required this.libraryId,
    required this.libraryName,
    this.localMirrorFile,
    this.readOnly = false,
  });

  /// UTC timestamp when this library index was last updated.
  DateTime get updatedAt => _updatedAt;

  /// Whether the most recent `save()` successfully updated `<LibraryRoot>/.myanime_index.json`.
  bool get wroteToLibraryRoot => _wroteToLibraryRoot;

  /// All indexed entries in this library.
  List<LocalLibraryEntry> get entries => List.unmodifiable(_byLowerPath.values);

  /// Purpose: Return all indexed entries matching `animeId` in O(1) time.
  /// Inputs: `animeId`.
  /// Returns: Immutable list of entries.
  /// Side effects: None.
  /// Notes: None.
  List<LocalLibraryEntry> entriesForAnime(String animeId) =>
      List.unmodifiable(_byAnimeId[animeId] ?? const []);

  /// Purpose: Return indexed entries matching `(animeId, episode)` in O(1) time.
  /// Inputs: `animeId` and `episode` (`0` selects extras).
  /// Returns: List of matching entries.
  /// Side effects: None.
  /// Notes: None.
  List<LocalLibraryEntry> entriesForEpisode(String animeId, int episode) {
    final list = _byAnimeId[animeId];
    if (list == null || list.isEmpty) return const [];
    if (episode == 0) {
      return [
        for (final e in list)
          if (e.isExtra) e,
      ];
    }
    return [
      for (final e in list)
        if (!e.isExtra && e.episode == episode) e,
    ];
  }

  /// Purpose: Look up an entry by its entry `id` in O(1) time.
  /// Inputs: `entryId`.
  /// Returns: `LocalLibraryEntry` or null.
  /// Side effects: None.
  /// Notes: None.
  LocalLibraryEntry? byId(String entryId) => _byId[entryId];

  /// Purpose: Look up an entry by normalized relative path in O(1) time.
  /// Inputs: Forward-slash `relativePath`.
  /// Returns: `LocalLibraryEntry` or null.
  /// Side effects: None.
  /// Notes: Case-insensitive to match Windows/macOS/SMB filesystems.
  LocalLibraryEntry? byPath(String relativePath) =>
      _byLowerPath[relativePath.replaceAll('\\', '/').toLowerCase()];

  /// Purpose: Load the freshest index from `<LibraryRoot>/.myanime_index.json` or the device-local mirror cache.
  /// Inputs: Mounted `filesystem` (may be null when offline).
  /// Returns: `true` if loaded from the library's portable sidecar file, `false` if loaded from mirror/empty.
  /// Side effects: Populates in-memory lookup indexes and refreshes local mirror cache when library DB is newer.
  /// Notes: Enables instant multi-device recognition of organized SMB/USB libraries in a single file read.
  Future<bool> load(DownloadFilesystem? filesystem) async {
    _Snapshot? remoteSnap;
    if (filesystem != null) {
      final raw = await filesystem.readSidecarFile(libraryIndexFileName);
      if (raw != null && raw.trim().isNotEmpty) {
        remoteSnap = _parseSnapshot(raw);
      }
    }

    _Snapshot? mirrorSnap;
    final mirror = localMirrorFile;
    if (mirror != null && await mirror.exists()) {
      try {
        mirrorSnap = _parseSnapshot(await mirror.readAsString());
      } catch (_) {}
    }

    final _Snapshot? chosen;
    final bool loadedFromRoot;
    if (remoteSnap != null &&
        (mirrorSnap == null ||
            !remoteSnap.updatedAt.isBefore(mirrorSnap.updatedAt))) {
      chosen = remoteSnap;
      loadedFromRoot = true;
    } else {
      chosen = mirrorSnap;
      loadedFromRoot = false;
    }

    _applySnapshot(chosen);
    if (loadedFromRoot && chosen != null && mirror != null) {
      await _writeMirror(chosen.rawJson ?? _encodeCurrent());
    }
    return loadedFromRoot;
  }

  /// Purpose: Insert or replace an indexed entry together with its optional file fingerprint.
  /// Inputs: `entry` and optional `fingerprint`.
  /// Returns: None.
  /// Side effects: Updates in-memory O(1) indexes and advances `_updatedAt`.
  /// Notes: Tags `entry` with this DB's `libraryId` and `libraryName`.
  void upsert(LocalLibraryEntry entry, {IndexedFileFingerprint? fingerprint}) {
    final tagged = entry.copyWith(
      libraryId: libraryId,
      libraryName: libraryName,
    );
    final key = tagged.media.relativePath.replaceAll('\\', '/').toLowerCase();
    _byLowerPath[key] = tagged;
    if (fingerprint != null) {
      _fingerprints[key] = fingerprint;
    } else if (!_fingerprints.containsKey(key)) {
      _fingerprints[key] = IndexedFileFingerprint(
        sizeBytes: tagged.media.sizeBytes,
        modifiedAtMs: 0,
      );
    }
    _updatedAt = DateTime.now().toUtc();
    _rebuildIndexes();
  }

  /// Purpose: Remove an entry by its `entryId`.
  /// Inputs: `entryId`.
  /// Returns: Removed entry or null.
  /// Side effects: Updates in-memory indexes and advances `_updatedAt`.
  /// Notes: None.
  LocalLibraryEntry? removeById(String entryId) {
    final existing = _byId[entryId];
    if (existing == null) return null;
    final key = existing.media.relativePath.replaceAll('\\', '/').toLowerCase();
    _byLowerPath.remove(key);
    _fingerprints.remove(key);
    _updatedAt = DateTime.now().toUtc();
    _rebuildIndexes();
    return existing;
  }

  /// Purpose: Remove entries whose paths are no longer present on disk/SMB.
  /// Inputs: Iterable of missing relative paths.
  /// Returns: Count of entries removed.
  /// Side effects: Updates in-memory indexes if any removed.
  /// Notes: None.
  int removeByPaths(Iterable<String> relativePaths) {
    var removed = 0;
    for (final path in relativePaths) {
      final key = path.replaceAll('\\', '/').toLowerCase();
      if (_byLowerPath.remove(key) != null) removed++;
      _fingerprints.remove(key);
    }
    if (removed > 0) {
      _updatedAt = DateTime.now().toUtc();
      _rebuildIndexes();
    }
    return removed;
  }

  /// Purpose: Record fresh fingerprints for unchanged or newly indexed files from a live directory scan.
  /// Inputs: Scanned `FsEntry` list.
  /// Returns: None.
  /// Side effects: Updates `_fingerprints` for indexed paths.
  /// Notes: Call after scanning so subsequent scans skip unchanged files.
  void refreshFingerprints(Iterable<FsEntry> currentEntries) {
    for (final e in currentEntries) {
      final key = e.relativePath.replaceAll('\\', '/').toLowerCase();
      if (_byLowerPath.containsKey(key)) {
        _fingerprints[key] = IndexedFileFingerprint(
          sizeBytes: e.sizeBytes,
          modifiedAtMs: e.modifiedAt?.toUtc().millisecondsSinceEpoch ?? 0,
        );
      }
    }
  }

  /// Purpose: Compare a live directory listing against cached fingerprints to isolate only new/changed videos and deleted paths.
  /// Inputs: Live `FsEntry` list from `DownloadFilesystem.listFilesRecursive()`.
  /// Returns: `IncrementalScanDiff`.
  /// Side effects: None (pure comparison).
  /// Notes: Skips hidden/ignored artifacts automatically.
  IncrementalScanDiff computeIncrementalDiff(List<FsEntry> currentFiles) {
    final usable = [
      for (final f in currentFiles)
        if (!isIgnoredDownloadArtifact(f.relativePath)) f,
    ];
    final currentLowerPaths = {
      for (final f in usable)
        f.relativePath.replaceAll('\\', '/').toLowerCase(),
    };

    final unchanged = <FsEntry>[];
    final changedVideos = <FsEntry>[];
    for (final f in usable) {
      if (!isVideoFile(f.relativePath)) continue;
      final key = f.relativePath.replaceAll('\\', '/').toLowerCase();
      final existingEntry = _byLowerPath[key];
      final fp = _fingerprints[key];
      final unchangedByFp =
          existingEntry != null &&
          fp != null &&
          (fp.modifiedAtMs > 0 ? fp.matches(f) : fp.sizeBytes == f.sizeBytes);
      if (unchangedByFp) {
        unchanged.add(f);
      } else {
        changedVideos.add(f);
      }
    }

    final removed = <String>[];
    for (final entry in _byLowerPath.values) {
      final key = entry.media.relativePath.replaceAll('\\', '/').toLowerCase();
      if (!currentLowerPaths.contains(key)) {
        removed.add(entry.media.relativePath);
      }
    }

    return IncrementalScanDiff(
      unchangedIndexed: unchanged,
      newOrChangedVideos: changedVideos,
      removedIndexedPaths: removed,
      allCurrentFiles: usable,
    );
  }

  /// Purpose: Persist this library's index to its local mirror cache and (when writable) to `<LibraryRoot>/.myanime_index.json`.
  /// Inputs: Mounted `filesystem` (optional when offline).
  /// Returns: `true` if written to the portable sidecar file in the library root.
  /// Side effects: Atomically writes JSON to local mirror and library root.
  /// Notes: Read-only shares skip the root write silently while still updating the device mirror.
  Future<bool> save(DownloadFilesystem? filesystem) async {
    final payload = _encodeCurrent();
    if (localMirrorFile != null) {
      await _writeMirror(payload);
    }
    if (!readOnly && filesystem != null) {
      _wroteToLibraryRoot = await filesystem.writeSidecarFile(
        libraryIndexFileName,
        payload,
      );
      return _wroteToLibraryRoot;
    }
    _wroteToLibraryRoot = false;
    return false;
  }

  String _encodeCurrent() {
    final sortedKeys = _byLowerPath.keys.toList()..sort();
    final sortedFpKeys = _fingerprints.keys.toList()..sort();
    return _prettyJson.convert({
      'version': 1,
      'libraryName': libraryName,
      'updatedAt': _updatedAt.toUtc().toIso8601String(),
      'entries': [for (final k in sortedKeys) _byLowerPath[k]!.toJson()],
      'fingerprints': {
        for (final k in sortedFpKeys) k: _fingerprints[k]!.toJson(),
      },
    });
  }

  _Snapshot? _parseSnapshot(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final updatedAt =
          DateTime.tryParse('${decoded['updatedAt'] ?? ''}')?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      final entries = <LocalLibraryEntry>[];
      final rawEntries = decoded['entries'];
      if (rawEntries is List) {
        for (final item in rawEntries) {
          final parsed = LocalLibraryEntry.fromJson(
            item,
            defaultLibraryId: libraryId,
            defaultLibraryName: libraryName,
          );
          if (parsed != null) {
            entries.add(
              parsed.copyWith(libraryId: libraryId, libraryName: libraryName),
            );
          }
        }
      }
      final fps = <String, IndexedFileFingerprint>{};
      final rawFps = decoded['fingerprints'];
      if (rawFps is Map) {
        for (final e in rawFps.entries) {
          final fp = IndexedFileFingerprint.fromJson(e.value);
          if (fp != null) fps['${e.key}'.toLowerCase()] = fp;
        }
      }
      return _Snapshot(
        updatedAt: updatedAt,
        entries: entries,
        fingerprints: fps,
        rawJson: raw,
      );
    } catch (_) {
      return null;
    }
  }

  void _applySnapshot(_Snapshot? snap) {
    _byLowerPath.clear();
    _fingerprints.clear();
    if (snap == null) {
      _updatedAt = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      _rebuildIndexes();
      return;
    }
    _updatedAt = snap.updatedAt;
    for (final entry in snap.entries) {
      final key = entry.media.relativePath.replaceAll('\\', '/').toLowerCase();
      _byLowerPath[key] = entry;
    }
    _fingerprints.addAll(snap.fingerprints);
    _rebuildIndexes();
  }

  void _rebuildIndexes() {
    _byAnimeId.clear();
    _byId.clear();
    for (final entry in _byLowerPath.values) {
      _byId[entry.id] = entry;
      final aid = entry.animeId;
      if (aid != null && aid.isNotEmpty) {
        (_byAnimeId[aid] ??= []).add(entry);
      }
    }
    for (final list in _byAnimeId.values) {
      list.sort((a, b) {
        final ea = a.episode ?? (a.isExtra ? 0 : 999999);
        final eb = b.episode ?? (b.isExtra ? 0 : 999999);
        final cmp = ea.compareTo(eb);
        return cmp != 0 ? cmp : a.media.fileName.compareTo(b.media.fileName);
      });
    }
  }

  Future<void> _writeMirror(String payload) async {
    final target = localMirrorFile;
    if (target == null) return;
    await target.parent.create(recursive: true);
    final tmp = File(
      '${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await tmp.writeAsString(payload, flush: true);
    try {
      await tmp.rename(target.path);
    } on FileSystemException {
      if (await target.exists()) await target.delete();
      await tmp.rename(target.path);
    }
  }

  /// Purpose: Build a safe mirror cache file path inside `cacheDir` for `libraryId`.
  /// Inputs: Base `cacheDir` and `libraryId`.
  /// Returns: `File` handle.
  /// Side effects: None.
  /// Notes: Sanitizes `libraryId` to alphanumeric/underscore/hyphen.
  static File mirrorFileFor(Directory cacheDir, String libraryId) {
    final safe = libraryId.replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '_');
    return File(p.join(cacheDir.path, 'index_$safe.json'));
  }
}

class _Snapshot {
  final DateTime updatedAt;
  final List<LocalLibraryEntry> entries;
  final Map<String, IndexedFileFingerprint> fingerprints;
  final String? rawJson;

  const _Snapshot({
    required this.updatedAt,
    required this.entries,
    required this.fingerprints,
    this.rawJson,
  });
}
