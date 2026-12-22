/// Portable per-library incremental SQLite index database (`.myanime_index.db`)
/// stored alongside each media library with a device-local SQLite working mirror
/// and automatic migration from legacy `.myanime_index.json` files.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'filesystem.dart';
import 'models.dart';
import 'subtitles.dart';

/// Standard hidden SQLite database filename stored inside each media library root.
const libraryIndexDbFileName = '.myanime_index.db';

/// Legacy JSON index filename automatically migrated into [libraryIndexDbFileName].
const libraryIndexFileName = '.myanime_index.json';

/// Current SQLite `PRAGMA user_version` schema revision for `.myanime_index.db`.
const libraryIndexSchemaVersion = 1;

final Uint8List _sqliteMagicHeader = Uint8List.fromList(
  utf8.encode('SQLite format 3\x00'),
);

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

/// Portable per-library SQLite index database with O(1) anime/episode lookup maps,
/// incremental scan fingerprints, and automatic migration from legacy `.myanime_index.json`.
///
/// Live SQLite transactions always execute on the device-local working mirror file
/// (`index_<safeId>.db`, `PRAGMA journal_mode = DELETE`, closed between commits) and
/// atomically synchronize single-file snapshots to `<LibraryRoot>/.myanime_index.db`
/// via `DownloadFilesystem.writeSidecarBytes` so SMB shares and Android SAF trees never
/// suffer SQLite lock or WAL/SHM corruption.
class LibraryIndexDb {
  final String libraryId;
  String libraryName;
  final File? localMirrorFile;
  final File? legacyJsonMirrorFile;
  final bool readOnly;
  final DateTime Function() _clock;
  final Duration _lockTtl;
  static final Random _staleReclaimRng = Random();
  static const _maxFutureClockSkew = Duration(minutes: 5);

  DateTime _updatedAt = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  final Map<String, LocalLibraryEntry> _byLowerPath = {};
  final Map<String, IndexedFileFingerprint> _fingerprints = {};
  final Map<String, List<LocalLibraryEntry>> _byAnimeId = {};
  final Map<String, LocalLibraryEntry> _byId = {};

  final Set<String> _dirtyEntryPaths = {};
  final Set<String> _removedEntryPaths = {};
  final Set<String> _dirtyFingerprintPaths = {};
  bool _syncedWithMirrorDb = false;
  String? _uuid;
  int _revision = 0;
  bool _hadRoot = false;
  Map<String, LocalLibraryEntry> _base = {};
  String? _lastSaveError;
  static Future<void> _queue = Future.value();

  /// Purpose: Serialize mirror operations, including remounts and SAF writes.
  /// Inputs: An asynchronous database operation.
  /// Returns: Its result or error.
  /// Side effects: Advances the queue even after errors.
  /// Notes: Cross-device exclusion requires the separate root lock.
  Future<bool> _serialized(Future<bool> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Purpose: Assign a persistent random UUID to a new or legacy library.
  /// Inputs: None.
  /// Returns: RFC 4122 version 4 UUID.
  /// Side effects: Reads secure randomness.
  /// Notes: Never derived from private folder paths.
  static String _newUuid() {
    final rng = Random.secure();
    final bytes = List.generate(16, (_) => rng.nextInt(256));
    bytes[6] = bytes[6] & 15 | 64;
    bytes[8] = bytes[8] & 63 | 128;
    return [
      for (var i = 0; i < 16; i++)
        '${const {4, 6, 8, 10}.contains(i) ? '-' : ''}${bytes[i].toRadixString(16).padLeft(2, '0')}',
    ].join();
  }

  bool _wroteToLibraryRoot = false;
  bool _migratedFromLegacyJson = false;

  /// Purpose: Create a portable SQLite index DB bound to one media library and optional local mirror file.
  /// Inputs: `libraryId`, `libraryName`, optional `localMirrorFile` (`.db`), optional `legacyJsonMirrorFile` (`.json`), `readOnly` flag, optional UTC `clock`, and optional `lockTtl`.
  /// Returns: `LibraryIndexDb`.
  /// Side effects: None until `load()` / `save()`.
  /// Notes: Never enters WebDAV sync, backups, or ZIP exports.
  LibraryIndexDb({
    required this.libraryId,
    required this.libraryName,
    this.localMirrorFile,
    File? legacyJsonMirrorFile,
    this.readOnly = false,
    DateTime Function()? clock,
    Duration lockTtl = defaultIndexLockTtl,
  }) : legacyJsonMirrorFile =
           legacyJsonMirrorFile ?? _defaultLegacyMirrorFor(localMirrorFile),
       _clock = clock ?? (() => DateTime.now().toUtc()),
       _lockTtl = lockTtl;

  static File? _defaultLegacyMirrorFor(File? mirror) {
    if (mirror == null) return null;
    if (mirror.path.toLowerCase().endsWith('.db')) {
      return File('${mirror.path.substring(0, mirror.path.length - 3)}.json');
    }
    return null;
  }

  /// UTC timestamp when this library index was last updated.
  DateTime get updatedAt => _updatedAt;

  /// Whether the most recent `save()` or migration wrote `<LibraryRoot>/.myanime_index.db`.
  bool get wroteToLibraryRoot => _wroteToLibraryRoot;

  /// Diagnostic reason for the most recent unsuccessful `save()`, or null if the last save succeeded.
  String? get lastSaveError => _lastSaveError;

  /// Whether `load()` automatically migrated legacy `.myanime_index.json` / `index_*.json` data into SQLite.
  bool get migratedFromLegacyJson => _migratedFromLegacyJson;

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

  /// Purpose: Load the freshest SQLite index from `<LibraryRoot>/.myanime_index.db` or local mirror, automatically converting legacy `.myanime_index.json`.
  /// Inputs: Mounted `filesystem` (may be null when offline).
  /// Returns: `true` if loaded from the library's portable sidecar file, `false` if loaded from local mirror or empty.
  /// Side effects: Populates in-memory lookup maps, writes local SQLite mirror `.db`, migrates legacy `.json` → `.db`, and cleans up obsolete `.json` after verified `.db` persistence.
  /// Notes: Enables instant multi-device recognition of organized SMB/USB libraries in a single file read without folder scanning.
  Future<bool> load(DownloadFilesystem? filesystem) =>
      _serialized(() => _load(filesystem));

  /// Purpose: Select a root snapshot or a compatible offline mirror.
  /// Inputs: Optional mounted filesystem.
  /// Returns: Whether the root supplied the snapshot.
  /// Side effects: Refreshes local state and migrates legacy indexes.
  /// Notes: An empty writable root must not inherit a previous disk's SQLite mirror.
  Future<bool> _load(DownloadFilesystem? filesystem) async {
    _migratedFromLegacyJson = false;

    _Snapshot? remoteDbSnap;
    _Snapshot? remoteJsonSnap;
    Uint8List? dbBytes;
    if (filesystem != null) {
      dbBytes = await filesystem.readSidecarBytes(libraryIndexDbFileName);
      if (dbBytes != null && dbBytes.isNotEmpty) {
        remoteDbSnap = await _parseSqliteBytes(dbBytes);
      }
      final legacyRaw = await filesystem.readSidecarFile(libraryIndexFileName);
      if (legacyRaw != null && legacyRaw.trim().isNotEmpty) {
        remoteJsonSnap = _parseLegacyJsonSnapshot(legacyRaw);
      }
    }

    _Snapshot? mirrorDbSnap;
    final mirror = localMirrorFile;
    if (mirror != null && await mirror.exists()) {
      try {
        mirrorDbSnap = _readSqliteFile(mirror);
      } catch (_) {}
    }

    _Snapshot? mirrorJsonSnap;
    final legacyMirror = legacyJsonMirrorFile;
    if (legacyMirror != null && await legacyMirror.exists()) {
      try {
        mirrorJsonSnap = _parseLegacyJsonSnapshot(
          await legacyMirror.readAsString(),
        );
      } catch (_) {}
    }

    final bestRemote = _pickNewerSnapshot(remoteDbSnap, remoteJsonSnap);
    final bestMirror = _pickNewerSnapshot(mirrorDbSnap, mirrorJsonSnap);

    final _Snapshot? chosen;
    final bool loadedFromRoot;
    if (bestRemote != null &&
        (!readOnly ||
            bestMirror == null ||
            bestRemote.uuid != bestMirror.uuid ||
            !bestRemote.updatedAt.isBefore(bestMirror.updatedAt))) {
      chosen = bestRemote;
      loadedFromRoot = true;
    } else {
      chosen =
          filesystem != null &&
              !readOnly &&
              remoteDbSnap == null &&
              mirrorJsonSnap == null &&
              dbBytes == null
          ? null
          : bestMirror;
      loadedFromRoot = false;
    }

    _applySnapshot(chosen);
    _uuid = remoteDbSnap?.uuid ?? chosen?.uuid;
    _revision = remoteDbSnap?.revision ?? chosen?.revision ?? 0;
    if (chosen != null && !chosen.fromSqlite) _revision++;
    _hadRoot = remoteDbSnap != null;
    _base = Map.of(_byLowerPath);
    if (chosen != null && !chosen.fromSqlite) _uuid ??= _newUuid();

    final hadLegacyRemoteJson = remoteJsonSnap != null;
    final hadLegacyMirrorJson = mirrorJsonSnap != null;
    final mirrorExists = mirror != null && await mirror.exists();

    final needsLocalDbWrite =
        mirror != null &&
        chosen != null &&
        (loadedFromRoot || !chosen.fromSqlite || !mirrorExists);

    Uint8List? materializedDbBytes;
    if (needsLocalDbWrite) {
      if (loadedFromRoot && chosen.fromSqlite && chosen.rawBytes != null) {
        await _writeMirrorBytes(mirror, chosen.rawBytes!);
        materializedDbBytes = chosen.rawBytes;
        _syncedWithMirrorDb = true;
      } else {
        materializedDbBytes = await _writeFullSqliteFile(mirror);
        _syncedWithMirrorDb = true;
      }
    } else if (mirror != null &&
        chosen != null &&
        mirrorDbSnap != null &&
        !loadedFromRoot) {
      _syncedWithMirrorDb = true;
    } else {
      _syncedWithMirrorDb = false;
    }

    if (hadLegacyMirrorJson &&
        legacyMirror != null &&
        mirror != null &&
        await mirror.exists()) {
      try {
        await legacyMirror.delete();
      } catch (_) {}
      _migratedFromLegacyJson = true;
    }

    final needsRemoteDbMigration =
        !readOnly &&
        filesystem != null &&
        chosen != null &&
        (!chosen.fromSqlite &&
            (remoteDbSnap == null ||
                (remoteJsonSnap != null &&
                    remoteJsonSnap.updatedAt.isAfter(remoteDbSnap.updatedAt))));

    if (needsRemoteDbMigration) {
      final bytes =
          materializedDbBytes ?? await _materializeCurrentSqliteBytes();
      final wrote = await _locked(filesystem, (lockToken) async {
        final current = await filesystem.readSidecarBytes(
          libraryIndexDbFileName,
        );
        if (!_sameBytes(current, remoteDbSnap?.rawBytes)) return false;
        if (!await _ownsLock(filesystem, lockToken)) return false;
        return _publish(filesystem, bytes);
      });
      _hadRoot = _hadRoot || wrote;
      _wroteToLibraryRoot = wrote;
      if (wrote && hadLegacyRemoteJson) {
        await filesystem.deleteSidecarFile(libraryIndexFileName);
        _migratedFromLegacyJson = true;
      }
    } else if (!readOnly &&
        filesystem != null &&
        remoteDbSnap != null &&
        hadLegacyRemoteJson) {
      // Authoritative `.myanime_index.db` is already up to date; remove stale legacy `.json`.
      await filesystem.deleteSidecarFile(libraryIndexFileName);
      _migratedFromLegacyJson = true;
    }

    return loadedFromRoot;
  }

  /// Pick the newer snapshot, preferring SQLite over legacy JSON when timestamps tie.
  static _Snapshot? _pickNewerSnapshot(
    _Snapshot? sqliteSnap,
    _Snapshot? jsonSnap,
  ) {
    if (sqliteSnap == null) return jsonSnap;
    if (jsonSnap == null) return sqliteSnap;
    return jsonSnap.updatedAt.isAfter(sqliteSnap.updatedAt)
        ? jsonSnap
        : sqliteSnap;
  }

  /// Purpose: Insert or replace an indexed entry together with its optional file fingerprint.
  /// Inputs: `entry` and optional `fingerprint`.
  /// Returns: None.
  /// Side effects: Updates in-memory O(1) indexes, marks path dirty for SQLite commit, and advances `_updatedAt`.
  /// Notes: Tags `entry` with this DB's `libraryId` and `libraryName`.
  void upsert(LocalLibraryEntry entry, {IndexedFileFingerprint? fingerprint}) {
    final tagged = entry.copyWith(
      libraryId: libraryId,
      libraryName: libraryName,
    );
    final key = tagged.media.relativePath.replaceAll('\\', '/').toLowerCase();
    // If an entry with the same id previously lived at another path, retire the old path too.
    final prevById = _byId[tagged.id];
    if (prevById != null) {
      final prevKey = prevById.media.relativePath
          .replaceAll('\\', '/')
          .toLowerCase();
      if (prevKey != key) {
        _byLowerPath.remove(prevKey);
        _fingerprints.remove(prevKey);
        _removedEntryPaths.add(prevKey);
        _dirtyEntryPaths.remove(prevKey);
        _dirtyFingerprintPaths.remove(prevKey);
      }
    }
    _byLowerPath[key] = tagged;
    _removedEntryPaths.remove(key);
    _dirtyEntryPaths.add(key);

    if (fingerprint != null) {
      _fingerprints[key] = fingerprint;
      _dirtyFingerprintPaths.add(key);
    } else if (!_fingerprints.containsKey(key)) {
      _fingerprints[key] = IndexedFileFingerprint(
        sizeBytes: tagged.media.sizeBytes,
        modifiedAtMs: 0,
      );
      _dirtyFingerprintPaths.add(key);
    }
    _updatedAt = DateTime.now().toUtc();
    _rebuildIndexes();
  }

  /// Purpose: Return the cached file fingerprint for `relativePath`, if present.
  /// Inputs: Forward-slash `relativePath`.
  /// Returns: `IndexedFileFingerprint` or null.
  /// Side effects: None.
  /// Notes: Used when rolling back an unsaved removal.
  IndexedFileFingerprint? fingerprintFor(String relativePath) =>
      _fingerprints[relativePath.replaceAll('\\', '/').toLowerCase()];

  /// Purpose: Restore a previously removed entry in memory when persisting the deletion failed.
  /// Inputs: Original `entry` and optional previous `fingerprint`.
  /// Returns: None.
  /// Side effects: Reinserts `entry` into in-memory indexes, clears its pending removal marker, and marks local mirror for full refresh.
  /// Notes: Preserves exact object identity with `_base` so later rebases treat the entry as unchanged.
  void restoreRemoved(
    LocalLibraryEntry entry, {
    IndexedFileFingerprint? fingerprint,
  }) {
    final key = entry.media.relativePath.replaceAll('\\', '/').toLowerCase();
    _byLowerPath[key] = entry;
    _removedEntryPaths.remove(key);
    _dirtyEntryPaths.remove(key);
    _dirtyFingerprintPaths.remove(key);
    if (fingerprint != null) {
      _fingerprints[key] = fingerprint;
    }
    _syncedWithMirrorDb = false;
    _rebuildIndexes();
  }

  /// Purpose: Remove an entry by its `entryId`.
  /// Inputs: `entryId`.
  /// Returns: Removed entry or null.
  /// Side effects: Updates in-memory indexes, marks path removed for SQLite commit, and advances `_updatedAt`.
  /// Notes: None.
  LocalLibraryEntry? removeById(String entryId) {
    final existing = _byId[entryId];
    if (existing == null) return null;
    final key = existing.media.relativePath.replaceAll('\\', '/').toLowerCase();
    _byLowerPath.remove(key);
    _fingerprints.remove(key);
    _dirtyEntryPaths.remove(key);
    _dirtyFingerprintPaths.remove(key);
    _removedEntryPaths.add(key);
    _updatedAt = DateTime.now().toUtc();
    _rebuildIndexes();
    return existing;
  }

  /// Purpose: Remove entries whose paths are no longer present on disk/SMB.
  /// Inputs: Iterable of missing relative paths.
  /// Returns: Count of entries removed.
  /// Side effects: Updates in-memory indexes and marks paths removed if any existed.
  /// Notes: None.
  int removeByPaths(Iterable<String> relativePaths) {
    var removed = 0;
    for (final path in relativePaths) {
      final key = path.replaceAll('\\', '/').toLowerCase();
      if (_byLowerPath.remove(key) != null) removed++;
      _fingerprints.remove(key);
      _dirtyEntryPaths.remove(key);
      _dirtyFingerprintPaths.remove(key);
      _removedEntryPaths.add(key);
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
        _dirtyFingerprintPaths.add(key);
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

  /// Purpose: Commit pending changes to the local SQLite mirror DB and (when writable) push `<LibraryRoot>/.myanime_index.db`.
  /// Inputs: Mounted `filesystem` (optional when offline).
  /// Returns: `true` if written to the portable SQLite sidecar in the library root.
  /// Side effects: Runs an ACID SQLite transaction on local mirror `.db`, acquires/reclaims `.myanime_index.lock`, atomically writes `.myanime_index.db`, and records `lastSaveError` on failure.
  /// Notes: Publish only after reconciling the latest root and confirming lock ownership.
  Future<bool> save(DownloadFilesystem? filesystem) => _serialized(() async {
    _wroteToLibraryRoot = false;
    _lastSaveError = null;
    if (readOnly || filesystem == null) {
      await _commitToLocalSqliteAndReadBytes();
      _lastSaveError = readOnly
          ? 'Library is read-only.'
          : 'Library is offline.';
      return false;
    }
    return _wroteToLibraryRoot = await _locked(filesystem, (lockToken) async {
      final bytes = await filesystem.readSidecarBytes(libraryIndexDbFileName);
      final latest = bytes == null ? null : await _parseSqliteBytes(bytes);
      if (latest == null && (bytes != null || _hadRoot)) {
        _lastSaveError = bytes != null
            ? 'Remote $libraryIndexDbFileName is unreadable or corrupted.'
            : 'Remote $libraryIndexDbFileName is missing unexpectedly.';
        return false;
      }
      if (latest != null) {
        if (_hadRoot && _uuid != null && latest.uuid != _uuid) {
          _lastSaveError =
              'Remote library index identity changed. Refresh the library and retry.';
          return false;
        }
        if (latest.revision != _revision ||
            latest.uuid != _uuid ||
            latest.uuid == null) {
          _rebase(latest);
        }
        _uuid = latest.uuid;
        _revision = latest.revision;
      }
      _uuid ??= _newUuid();
      _revision++;
      final committed = Map.of(_byLowerPath);
      final output = await _commitToLocalSqliteAndReadBytes();
      if (!await _ownsLock(filesystem, lockToken)) {
        _revision--;
        _lastSaveError =
            'Library index lock was lost before saving. Retry.';
        return false;
      }
      if (!await _publish(filesystem, output)) {
        _revision--;
        _lastSaveError =
            'Failed to write or verify $libraryIndexDbFileName. Check access and retry.';
        return false;
      }
      _base = committed;
      _hadRoot = true;
      _lastSaveError = null;
      return true;
    });
  });

  /// Purpose: Apply local edits over a newer root without resurrecting deleted entries.
  /// Inputs: Latest root snapshot.
  /// Returns: None.
  /// Side effects: Rebuilds the working set and forces a full mirror refresh.
  /// Notes: Reject concurrent replacements at the same path.
  void _rebase(_Snapshot latest) {
    final remote = {
      for (final e in latest.entries)
        e.media.relativePath.replaceAll('\\', '/').toLowerCase(): e,
    };
    final fps = Map.of(latest.fingerprints);
    for (final key in {..._base.keys, ..._byLowerPath.keys}) {
      final old = _base[key];
      final local = _byLowerPath[key];
      final other = remote[key];
      if (identical(old, local)) continue;
      if (other == null && old != null && local?.id == old.id) continue;
      if (other != null && other.id != old?.id && other.id != local?.id) {
        throw StateError(
          'Library entry changed on another device. Refresh and retry.',
        );
      }
      if (local == null) {
        remote.remove(key);
        fps.remove(key);
      } else {
        var merged = local;
        if (other != null && old != null && local.id == other.id) {
          if (jsonEncode(local.media.toJson()) ==
              jsonEncode(old.media.toJson())) {
            merged = merged.copyWith(media: other.media);
          }
          if (local.lastPlayedAt == old.lastPlayedAt &&
                  local.lastPositionMs == old.lastPositionMs ||
              (local.lastPlayedAt != null &&
                  other.lastPlayedAt?.isAfter(local.lastPlayedAt!) == true)) {
            merged = merged.copyWith(
              clearPlaybackProgress: other.lastPositionMs == null,
              lastPositionMs: other.lastPositionMs,
              durationMs: other.durationMs,
              lastPlayedAt: other.lastPlayedAt,
            );
          }
        }
        remote[key] = merged;
        if (_fingerprints[key] != null) fps[key] = _fingerprints[key]!;
      }
    }
    _base = {
      for (final e in latest.entries)
        e.media.relativePath.replaceAll('\\', '/').toLowerCase(): e,
    };
    _byLowerPath
      ..clear()
      ..addAll(remote);
    _fingerprints
      ..clear()
      ..addAll(fps);
    _syncedWithMirrorDb = false;
    _rebuildIndexes();
  }

  /// Purpose: Parse optional JSON lease metadata from `.myanime_index.lock` raw bytes.
  /// Inputs: Raw UTF-8 lock file bytes (may be empty for legacy locks).
  /// Returns: Parsed `(token, createdAt)` record with null fields when absent or legacy.
  /// Side effects: None.
  /// Notes: Legacy 0-byte locks yield `(token: null, createdAt: null)` and expire via file mtime.
  static ({String? token, DateTime? createdAt}) _parseLockPayloadBytes(
    Uint8List? bytes,
  ) {
    if (bytes == null || bytes.isEmpty) {
      return (token: null, createdAt: null);
    }
    try {
      final raw = utf8.decode(bytes);
      if (raw.trim().isEmpty) return (token: null, createdAt: null);
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return (token: null, createdAt: null);
      final rawToken = decoded['token'];
      final token = rawToken is String && rawToken.isNotEmpty ? rawToken : null;
      final rawCreated = decoded['createdAt'];
      final createdAt = rawCreated is String
          ? DateTime.tryParse(rawCreated)?.toUtc()
          : null;
      return (token: token, createdAt: createdAt);
    } catch (_) {
      return (token: null, createdAt: null);
    }
  }

  /// Purpose: Determine the effective UTC timestamp of an existing index lock while defending against NAS clock skew.
  /// Inputs: Current UTC `now`, optional JSON `payloadCreatedAt`, and optional filesystem `fileModifiedAt`.
  /// Returns: Effective UTC timestamp or null if neither timestamp is available.
  /// Side effects: None.
  /// Notes: Ignores timestamps far in the future (`> now + 5m`) so a misconfigured NAS clock cannot block expiry.
  static DateTime? _effectiveLockTimestamp({
    required DateTime now,
    required DateTime? payloadCreatedAt,
    required DateTime? fileModifiedAt,
  }) {
    if (payloadCreatedAt != null && fileModifiedAt != null) {
      final futureCutoff = now.add(_maxFutureClockSkew);
      final validCreated = !payloadCreatedAt.isAfter(futureCutoff);
      final validMtime = !fileModifiedAt.isAfter(futureCutoff);
      if (validCreated && validMtime) {
        return payloadCreatedAt.isAfter(fileModifiedAt)
            ? payloadCreatedAt
            : fileModifiedAt;
      }
      if (validCreated) return payloadCreatedAt;
      if (validMtime) return fileModifiedAt;
      return payloadCreatedAt;
    }
    return payloadCreatedAt ?? fileModifiedAt;
  }

  /// Purpose: Check whether an existing `.myanime_index.lock` has exceeded `_lockTtl`.
  /// Inputs: Existing lock bytes and filesystem modification time.
  /// Returns: `true` if the lock's effective age is at least `_lockTtl`.
  /// Side effects: Reads `_clock()`.
  /// Notes: Returns `false` if no trustworthy timestamp exists.
  bool _isLockStale(Uint8List? bytes, DateTime? fileModifiedAt) {
    final now = _clock().toUtc();
    final parsed = _parseLockPayloadBytes(bytes);
    final ts = _effectiveLockTimestamp(
      now: now,
      payloadCreatedAt: parsed.createdAt,
      fileModifiedAt: fileModifiedAt,
    );
    if (ts == null) return false;
    return now.difference(ts) >= _lockTtl;
  }

  /// Purpose: Confirm this writer still owns `.myanime_index.lock` right before publishing `.myanime_index.db`.
  /// Inputs: Mounted `fs` and this writer's `lockToken` (null when lockless).
  /// Returns: `true` when lockless or when the root lock still carries `lockToken`.
  /// Side effects: Reads `.myanime_index.lock` from `fs`.
  /// Notes: Prevents a stalled writer from overwriting the index after another device reclaimed an expired lock.
  Future<bool> _ownsLock(DownloadFilesystem fs, String? lockToken) async {
    if (lockToken == null || fs is! IndexLockFilesystem) return true;
    final rawBytes = await fs.readSidecarBytes(indexLockName);
    if (rawBytes == null) return false;
    return _parseLockPayloadBytes(rawBytes).token == lockToken;
  }

  /// Purpose: Release `.myanime_index.lock` only if it still belongs to `token`, retrying transient deletion errors.
  /// Inputs: `fs` and owned lock `token`.
  /// Returns: Completion.
  /// Side effects: Deletes `.myanime_index.lock` up to 3 attempts when still owned by `token`.
  /// Notes: Uses `readSidecarBytes` so transient I/O errors trigger retries instead of exiting prematurely.
  Future<void> _releaseLock(IndexLockFilesystem fs, String token) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final rawBytes = await fs.readSidecarBytes(indexLockName);
        if (rawBytes == null) return;
        final currentToken = _parseLockPayloadBytes(rawBytes).token;
        if (currentToken != null && currentToken != token) {
          return;
        }
        if (await fs.deleteSidecarFile(indexLockName)) return;
      } catch (_) {}
      if (attempt < 2) {
        await Future<void>.delayed(Duration(milliseconds: 100 * (attempt + 1)));
      }
    }
  }

  /// Purpose: Exclude competing writers for a bounded time and safely reclaim expired `.myanime_index.lock` files.
  /// Inputs: Root filesystem and critical section receiving the held lock token (null when lockless).
  /// Returns: False if busy, otherwise the operation result.
  /// Side effects: Creates `.myanime_index.lock` with lease metadata, removes stale locks after re-verification, and releases with retries.
  /// Notes: SAF has only the process queue; legacy empty locks expire by modification timestamp.
  Future<bool> _locked(
    DownloadFilesystem fs,
    Future<bool> Function(String? lockToken) action,
  ) async {
    if (fs is! IndexLockFilesystem) return action(null);
    final token = _newUuid();
    var reclaimedStale = false;
    for (var attempt = 0; attempt < 20; attempt++) {
      final payload = jsonEncode({
        'token': token,
        'createdAt': _clock().toUtc().toIso8601String(),
      });
      if (await fs.tryLockIndex(payload: payload)) {
        try {
          return await action(token);
        } finally {
          await _releaseLock(fs, token);
        }
      }

      if (!reclaimedStale) {
        Uint8List? existingBytes;
        DateTime? existingMtime;
        var inspected = false;
        try {
          existingBytes = await fs.readSidecarBytes(indexLockName);
          existingMtime = await fs.indexLockModifiedAt();
          inspected = true;
        } catch (_) {}
        if (inspected) {
          if (existingBytes == null && existingMtime == null) {
            continue;
          }
          if (_isLockStale(existingBytes, existingMtime)) {
            await Future<void>.delayed(
              Duration(milliseconds: 15 + _staleReclaimRng.nextInt(35)),
            );
            try {
              final confirmBytes = await fs.readSidecarBytes(indexLockName);
              final confirmMtime = await fs.indexLockModifiedAt();
              if (confirmBytes == null && confirmMtime == null) {
                continue;
              }
              if (_sameBytes(existingBytes, confirmBytes) &&
                  existingMtime == confirmMtime &&
                  _isLockStale(confirmBytes, confirmMtime)) {
                if (await fs.deleteSidecarFile(indexLockName)) {
                  reclaimedStale = true;
                  continue;
                }
              }
            } catch (_) {}
          }
        }
      }

      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    _lastSaveError =
        'Library index lock ($indexLockName) is held by another writer. Retry shortly.';
    return false;
  }

  /// Purpose: Compare portable snapshots exactly.
  /// Inputs: Nullable byte buffers.
  /// Returns: True for equal buffers or two absent files.
  /// Side effects: None.
  /// Notes: None.
  static bool _sameBytes(Uint8List? a, Uint8List? b) {
    if (a == null || b == null) return a == b;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Purpose: Verify that a complete SQLite snapshot reached the destination.
  /// Inputs: Mounted filesystem and committed bytes.
  /// Returns: True after successful readback.
  /// Side effects: Writes and reads the root database.
  /// Notes: Caller owns the lock.
  Future<bool> _publish(DownloadFilesystem fs, Uint8List bytes) async =>
      await fs.writeSidecarBytes(libraryIndexDbFileName, bytes) &&
      _sameBytes(bytes, await fs.readSidecarBytes(libraryIndexDbFileName));

  /// Purpose: Return whether `bytes` starts with the standard 16-byte SQLite 3 file header.
  /// Inputs: Raw byte buffer.
  /// Returns: `true` if valid SQLite 3 header length and magic bytes match.
  /// Side effects: None.
  /// Notes: Used before opening untrusted remote sidecar bytes.
  static bool isSqliteHeader(Uint8List bytes) {
    if (bytes.length < 100) return false;
    for (var i = 0; i < _sqliteMagicHeader.length; i++) {
      if (bytes[i] != _sqliteMagicHeader[i]) return false;
    }
    return true;
  }

  Future<Uint8List> _commitToLocalSqliteAndReadBytes() async {
    final mirror = localMirrorFile;
    if (mirror == null) {
      return _materializeCurrentSqliteBytes();
    }
    if (_syncedWithMirrorDb && await mirror.exists()) {
      try {
        _applyIncrementalCommitToSqlite(mirror);
        return await mirror.readAsBytes();
      } catch (_) {
        // Fall through to full atomic rebuild if the existing local mirror was tampered with.
      }
    }
    final bytes = await _writeFullSqliteFile(mirror);
    _syncedWithMirrorDb = true;
    return bytes;
  }

  Future<Uint8List> _materializeCurrentSqliteBytes() async {
    final mirror = localMirrorFile;
    if (mirror != null && _syncedWithMirrorDb && await mirror.exists()) {
      return mirror.readAsBytes();
    }
    final tmpDir = mirror?.parent ?? Directory.systemTemp;
    await tmpDir.create(recursive: true);
    final tmp = File(
      p.join(
        tmpDir.path,
        '.myanime_db_export_${DateTime.now().microsecondsSinceEpoch}.db',
      ),
    );
    try {
      _buildSqliteDatabaseAt(tmp.path);
      return await tmp.readAsBytes();
    } finally {
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
    }
  }

  Future<Uint8List> _writeFullSqliteFile(File target) async {
    await target.parent.create(recursive: true);
    final tmp = File(
      '${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      _buildSqliteDatabaseAt(tmp.path);
      _dirtyEntryPaths.clear();
      _removedEntryPaths.clear();
      _dirtyFingerprintPaths.clear();
      final bytes = await tmp.readAsBytes();
      await tmp.rename(target.path);
      return bytes;
    } catch (_) {
      _syncedWithMirrorDb = false;
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  void _ensureSchema(Database db) {
    db.execute('PRAGMA foreign_keys = ON;');
    db.execute('PRAGMA journal_mode = DELETE;');
    db.execute('PRAGMA synchronous = NORMAL;');
    db.execute('''
      CREATE TABLE IF NOT EXISTS library_meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS media_entries (
        id TEXT PRIMARY KEY,
        lower_relative_path TEXT NOT NULL UNIQUE,
        relative_path TEXT NOT NULL,
        file_name TEXT NOT NULL,
        size_bytes INTEGER NOT NULL DEFAULT 0,
        anime_id TEXT,
        anime_title TEXT NOT NULL DEFAULT '',
        episode INTEGER,
        is_extra INTEGER NOT NULL DEFAULT 0,
        origin TEXT NOT NULL DEFAULT 'downloaded',
        managed_copy INTEGER NOT NULL DEFAULT 1,
        task_id TEXT,
        release_key TEXT,
        added_at TEXT NOT NULL,
        last_position_ms INTEGER,
        duration_ms INTEGER,
        last_played_at TEXT
      );
    ''');
    db.execute('''
      CREATE INDEX IF NOT EXISTS idx_media_entries_anime_ep
        ON media_entries (anime_id, is_extra, episode);
    ''');
    db.execute('''
      CREATE INDEX IF NOT EXISTS idx_media_entries_release_key
        ON media_entries (release_key);
    ''');
    db.execute('''
      CREATE INDEX IF NOT EXISTS idx_media_entries_task_id
        ON media_entries (task_id);
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS media_subtitles (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        entry_id TEXT NOT NULL REFERENCES media_entries(id) ON DELETE CASCADE,
        relative_path TEXT NOT NULL,
        file_name TEXT NOT NULL,
        language TEXT,
        label TEXT,
        size_bytes INTEGER NOT NULL DEFAULT 0
      );
    ''');
    db.execute('''
      CREATE INDEX IF NOT EXISTS idx_media_subtitles_entry
        ON media_subtitles (entry_id);
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS file_fingerprints (
        lower_relative_path TEXT PRIMARY KEY,
        size_bytes INTEGER NOT NULL,
        modified_at_ms INTEGER NOT NULL
      );
    ''');
    db.execute('PRAGMA user_version = $libraryIndexSchemaVersion;');
  }

  void _buildSqliteDatabaseAt(String path) {
    final db = sqlite3.open(path);
    try {
      _ensureSchema(db);
      final metaStmt = db.prepare(
        'INSERT OR REPLACE INTO library_meta (key, value) VALUES (?, ?)',
      );
      final entryStmt = db.prepare('''
        INSERT INTO media_entries (
          id, lower_relative_path, relative_path, file_name, size_bytes,
          anime_id, anime_title, episode, is_extra, origin, managed_copy,
          task_id, release_key, added_at, last_position_ms, duration_ms, last_played_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''');
      final subStmt = db.prepare('''
        INSERT INTO media_subtitles (
          entry_id, relative_path, file_name, language, label, size_bytes
        ) VALUES (?, ?, ?, ?, ?, ?)
      ''');
      final fpStmt = db.prepare('''
        INSERT OR REPLACE INTO file_fingerprints (
          lower_relative_path, size_bytes, modified_at_ms
        ) VALUES (?, ?, ?)
      ''');

      db.execute('BEGIN IMMEDIATE;');
      try {
        metaStmt.execute(['schemaVersion', '$libraryIndexSchemaVersion']);
        metaStmt.execute(['libraryName', libraryName]);
        if (_uuid != null) metaStmt.execute(['uuid', _uuid]);
        metaStmt.execute(['revision', '$_revision']);
        metaStmt.execute(['updatedAt', _updatedAt.toUtc().toIso8601String()]);

        final sortedKeys = _byLowerPath.keys.toList()..sort();
        for (final key in sortedKeys) {
          final entry = _byLowerPath[key]!;
          final hasValidProg =
              entry.lastPositionMs != null &&
              entry.durationMs != null &&
              entry.durationMs! > 0;
          entryStmt.execute([
            entry.id,
            key,
            entry.media.relativePath,
            entry.media.fileName,
            entry.media.sizeBytes,
            entry.animeId,
            entry.animeTitle,
            entry.episode,
            entry.isExtra ? 1 : 0,
            entry.origin.name,
            entry.managedCopy ? 1 : 0,
            entry.taskId,
            entry.releaseKey,
            entry.addedAt.toUtc().toIso8601String(),
            hasValidProg ? entry.lastPositionMs : null,
            hasValidProg ? entry.durationMs : null,
            hasValidProg ? entry.lastPlayedAt?.toUtc().toIso8601String() : null,
          ]);
          for (final sub in entry.media.subtitles) {
            subStmt.execute([
              entry.id,
              sub.relativePath,
              sub.fileName,
              sub.language,
              sub.label,
              sub.sizeBytes,
            ]);
          }
        }

        final sortedFpKeys = _fingerprints.keys.toList()..sort();
        for (final key in sortedFpKeys) {
          final fp = _fingerprints[key]!;
          fpStmt.execute([key, fp.sizeBytes, fp.modifiedAtMs]);
        }

        db.execute('COMMIT;');
      } catch (_) {
        db.execute('ROLLBACK;');
        rethrow;
      } finally {
        metaStmt.close();
        entryStmt.close();
        subStmt.close();
        fpStmt.close();
      }
    } finally {
      db.close();
    }
  }

  void _applyIncrementalCommitToSqlite(File target) {
    final db = sqlite3.open(target.path);
    try {
      _ensureSchema(db);
      final metaStmt = db.prepare(
        'INSERT OR REPLACE INTO library_meta (key, value) VALUES (?, ?)',
      );
      final deleteEntryByPathStmt = db.prepare(
        'DELETE FROM media_entries WHERE lower_relative_path = ?',
      );
      final deleteEntryByIdOrPathStmt = db.prepare(
        'DELETE FROM media_entries WHERE id = ? OR lower_relative_path = ?',
      );
      final deleteFpStmt = db.prepare(
        'DELETE FROM file_fingerprints WHERE lower_relative_path = ?',
      );
      final entryStmt = db.prepare('''
        INSERT INTO media_entries (
          id, lower_relative_path, relative_path, file_name, size_bytes,
          anime_id, anime_title, episode, is_extra, origin, managed_copy,
          task_id, release_key, added_at, last_position_ms, duration_ms, last_played_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''');
      final subStmt = db.prepare('''
        INSERT INTO media_subtitles (
          entry_id, relative_path, file_name, language, label, size_bytes
        ) VALUES (?, ?, ?, ?, ?, ?)
      ''');
      final fpStmt = db.prepare('''
        INSERT OR REPLACE INTO file_fingerprints (
          lower_relative_path, size_bytes, modified_at_ms
        ) VALUES (?, ?, ?)
      ''');

      db.execute('BEGIN IMMEDIATE;');
      try {
        metaStmt.execute(['schemaVersion', '$libraryIndexSchemaVersion']);
        metaStmt.execute(['libraryName', libraryName]);
        if (_uuid != null) metaStmt.execute(['uuid', _uuid]);
        metaStmt.execute(['revision', '$_revision']);
        metaStmt.execute(['updatedAt', _updatedAt.toUtc().toIso8601String()]);

        for (final removedKey in _removedEntryPaths) {
          deleteEntryByPathStmt.execute([removedKey]);
          deleteFpStmt.execute([removedKey]);
        }

        for (final dirtyKey in _dirtyEntryPaths) {
          final entry = _byLowerPath[dirtyKey];
          if (entry == null) continue;
          deleteEntryByIdOrPathStmt.execute([entry.id, dirtyKey]);
          final hasValidProg =
              entry.lastPositionMs != null &&
              entry.durationMs != null &&
              entry.durationMs! > 0;
          entryStmt.execute([
            entry.id,
            dirtyKey,
            entry.media.relativePath,
            entry.media.fileName,
            entry.media.sizeBytes,
            entry.animeId,
            entry.animeTitle,
            entry.episode,
            entry.isExtra ? 1 : 0,
            entry.origin.name,
            entry.managedCopy ? 1 : 0,
            entry.taskId,
            entry.releaseKey,
            entry.addedAt.toUtc().toIso8601String(),
            hasValidProg ? entry.lastPositionMs : null,
            hasValidProg ? entry.durationMs : null,
            hasValidProg ? entry.lastPlayedAt?.toUtc().toIso8601String() : null,
          ]);
          for (final sub in entry.media.subtitles) {
            subStmt.execute([
              entry.id,
              sub.relativePath,
              sub.fileName,
              sub.language,
              sub.label,
              sub.sizeBytes,
            ]);
          }
        }

        for (final fpKey in _dirtyFingerprintPaths) {
          final fp = _fingerprints[fpKey];
          if (fp == null) {
            deleteFpStmt.execute([fpKey]);
          } else {
            fpStmt.execute([fpKey, fp.sizeBytes, fp.modifiedAtMs]);
          }
        }

        db.execute('COMMIT;');
        _dirtyEntryPaths.clear();
        _removedEntryPaths.clear();
        _dirtyFingerprintPaths.clear();
      } catch (_) {
        db.execute('ROLLBACK;');
        rethrow;
      } finally {
        metaStmt.close();
        deleteEntryByPathStmt.close();
        deleteEntryByIdOrPathStmt.close();
        deleteFpStmt.close();
        entryStmt.close();
        subStmt.close();
        fpStmt.close();
      }
    } finally {
      db.close();
    }
  }

  Future<_Snapshot?> _parseSqliteBytes(Uint8List bytes) async {
    if (!isSqliteHeader(bytes)) return null;
    final tmpDir = localMirrorFile?.parent ?? Directory.systemTemp;
    await tmpDir.create(recursive: true);
    final tmp = File(
      p.join(
        tmpDir.path,
        '.myanime_db_read_${DateTime.now().microsecondsSinceEpoch}.db',
      ),
    );
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      final parsed = _readSqliteFile(tmp);
      if (parsed == null) return null;
      return _Snapshot(
        updatedAt: parsed.updatedAt,
        uuid: parsed.uuid,
        revision: parsed.revision,
        entries: parsed.entries,
        fingerprints: parsed.fingerprints,
        fromSqlite: true,
        rawBytes: bytes,
      );
    } catch (_) {
      return null;
    } finally {
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
    }
  }

  _Snapshot? _readSqliteFile(File dbFile) {
    Database? db;
    try {
      db = sqlite3.open(dbFile.path, mode: OpenMode.readOnly);
      final metaRows = db.select('SELECT key, value FROM library_meta');
      final meta = <String, String>{
        for (final r in metaRows) '${r['key']}': '${r['value']}',
      };
      final updatedAt =
          DateTime.tryParse(meta['updatedAt'] ?? '')?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

      final subsByEntryId = <String, List<LocalSubtitleFile>>{};
      final subRows = db.select('''
        SELECT entry_id, relative_path, file_name, language, label, size_bytes
        FROM media_subtitles
        ORDER BY id ASC
      ''');
      for (final r in subRows) {
        final eid = r['entry_id'] as String?;
        final rel = r['relative_path'] as String?;
        final name = r['file_name'] as String?;
        if (eid == null || rel == null || name == null) continue;
        (subsByEntryId[eid] ??= []).add(
          LocalSubtitleFile(
            relativePath: rel,
            fileName: name,
            language: r['language'] as String?,
            label: (r['label'] as String?) ?? '',
            sizeBytes: (r['size_bytes'] as int?) ?? 0,
          ),
        );
      }

      final entries = <LocalLibraryEntry>[];
      final entryRows = db.select('''
        SELECT id, relative_path, file_name, size_bytes,
               anime_id, anime_title, episode, is_extra, origin, managed_copy,
               task_id, release_key, added_at, last_position_ms, duration_ms, last_played_at
        FROM media_entries
        ORDER BY lower_relative_path ASC
      ''');
      for (final r in entryRows) {
        final id = r['id'] as String?;
        final rel = r['relative_path'] as String?;
        final name = r['file_name'] as String?;
        if (id == null || id.isEmpty || rel == null || rel.isEmpty) continue;
        final originName = r['origin'] as String?;
        final origin = LocalMediaOrigin.values.firstWhere(
          (o) => o.name == originName,
          orElse: () => LocalMediaOrigin.downloaded,
        );
        final ep = r['episode'] as int?;
        final isExtra = (r['is_extra'] as int?) == 1;
        final posMs = r['last_position_ms'] as int?;
        final durMs = r['duration_ms'] as int?;
        final validProg =
            posMs != null && durMs != null && posMs >= 0 && durMs > 0;
        entries.add(
          LocalLibraryEntry(
            id: id,
            libraryId: libraryId,
            libraryName: libraryName,
            animeId: r['anime_id'] as String?,
            animeTitle: (r['anime_title'] as String?) ?? '',
            episode: ep,
            isExtra: isExtra,
            media: LocalMediaFile(
              relativePath: rel,
              fileName: (name != null && name.isNotEmpty)
                  ? name
                  : p.posix.basename(rel),
              sizeBytes: (r['size_bytes'] as int?) ?? 0,
              episode: ep,
              isExtra: isExtra,
              subtitles: subsByEntryId[id] ?? const [],
            ),
            origin: origin,
            managedCopy: (r['managed_copy'] as int?) != 0,
            taskId: r['task_id'] as String?,
            releaseKey: r['release_key'] as String?,
            addedAt:
                DateTime.tryParse('${r['added_at'] ?? ''}')?.toUtc() ??
                DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
            lastPositionMs: validProg ? posMs : null,
            durationMs: validProg ? durMs : null,
            lastPlayedAt: validProg
                ? DateTime.tryParse('${r['last_played_at'] ?? ''}')?.toUtc()
                : null,
          ),
        );
      }

      final fps = <String, IndexedFileFingerprint>{};
      final fpRows = db.select('''
        SELECT lower_relative_path, size_bytes, modified_at_ms
        FROM file_fingerprints
      ''');
      for (final r in fpRows) {
        final key = (r['lower_relative_path'] as String?)?.toLowerCase();
        if (key == null || key.isEmpty) continue;
        fps[key] = IndexedFileFingerprint(
          sizeBytes: (r['size_bytes'] as int?) ?? 0,
          modifiedAtMs: (r['modified_at_ms'] as int?) ?? 0,
        );
      }

      return _Snapshot(
        updatedAt: updatedAt,
        uuid: meta['uuid'],
        revision: int.tryParse(meta['revision'] ?? '') ?? 0,
        entries: entries,
        fingerprints: fps,
        fromSqlite: true,
      );
    } catch (_) {
      return null;
    } finally {
      db?.close();
    }
  }

  _Snapshot? _parseLegacyJsonSnapshot(String raw) {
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
        fromSqlite: false,
      );
    } catch (_) {
      return null;
    }
  }

  void _applySnapshot(_Snapshot? snap) {
    _byLowerPath.clear();
    _fingerprints.clear();
    _dirtyEntryPaths.clear();
    _removedEntryPaths.clear();
    _dirtyFingerprintPaths.clear();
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

  Future<void> _writeMirrorBytes(File target, Uint8List bytes) async {
    await target.parent.create(recursive: true);
    final tmp = File(
      '${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(target.path);
  }

  /// Purpose: Build a safe SQLite mirror cache file path inside `cacheDir` for `libraryId`.
  /// Inputs: Base `cacheDir` and `libraryId`.
  /// Returns: `File` handle ending in `.db`.
  /// Side effects: None.
  /// Notes: Sanitizes `libraryId` to alphanumeric/underscore/hyphen.
  static File mirrorFileFor(Directory cacheDir, String libraryId) {
    final safe = libraryId.replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '_');
    return File(p.join(cacheDir.path, 'index_$safe.db'));
  }

  /// Purpose: Build the legacy JSON mirror cache file path inside `cacheDir` for automatic migration.
  /// Inputs: Base `cacheDir` and `libraryId`.
  /// Returns: `File` handle ending in `.json`.
  /// Side effects: None.
  /// Notes: Checked automatically during `load()` and deleted once migrated to `.db`.
  static File legacyMirrorFileFor(Directory cacheDir, String libraryId) {
    final safe = libraryId.replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '_');
    return File(p.join(cacheDir.path, 'index_$safe.json'));
  }
}

class _Snapshot {
  final String? uuid;
  final int revision;
  final DateTime updatedAt;
  final List<LocalLibraryEntry> entries;
  final Map<String, IndexedFileFingerprint> fingerprints;
  final bool fromSqlite;
  final Uint8List? rawBytes;

  const _Snapshot({
    this.uuid,
    this.revision = 0,
    required this.updatedAt,
    required this.entries,
    required this.fingerprints,
    required this.fromSqlite,
    this.rawBytes,
  });
}
