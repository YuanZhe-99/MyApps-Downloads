/// Multi-library hub coordinating local folders, Android SAF trees, and SMB shares,
/// each carrying its own portable `.myanime_index.db` SQLite database (auto-migrating legacy `.myanime_index.json`).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'filesystem.dart';
import 'layout.dart';
import 'library_index_db.dart';
import 'matcher.dart';
import 'media_library.dart';
import 'models.dart';
import 'subtitles.dart';

/// Result of running an incremental scan on one mounted media library.
class IncrementalScanReport {
  final String libraryId;
  final String libraryName;
  final int skippedUnchangedCount;
  final int removedMissingCount;
  final List<OrganizedMatchProposal> proposals;

  /// Purpose: Summarize an incremental library scan for UI feedback and user confirmation.
  /// Inputs: Library identity, skipped unchanged file count, pruned missing count and new/changed proposals.
  /// Returns: `IncrementalScanReport`.
  /// Side effects: None.
  /// Notes: None.
  const IncrementalScanReport({
    required this.libraryId,
    required this.libraryName,
    required this.skippedUnchangedCount,
    required this.removedMissingCount,
    required this.proposals,
  });
}

/// Live mounted state for one configured media library.
class MountedMediaLibrary {
  final MediaLibraryProfile profile;
  final DownloadFilesystem? filesystem;
  final LibraryIndexDb indexDb;
  final bool online;
  final String? statusMessage;

  /// Purpose: Pair a `MediaLibraryProfile` with its active `DownloadFilesystem` and portable `LibraryIndexDb`.
  /// Inputs: `profile`, optional `filesystem` (null when offline/unmounted), `indexDb`, `online` flag and optional `statusMessage`.
  /// Returns: `MountedMediaLibrary`.
  /// Side effects: None.
  /// Notes: Even when `online == false` (e.g. away from home NAS), `indexDb` retains cached mirror entries read-only.
  const MountedMediaLibrary({
    required this.profile,
    required this.filesystem,
    required this.indexDb,
    required this.online,
    this.statusMessage,
  });
}

/// Coordinates multiple local and SMB media libraries with portable per-library indexes.
class MediaLibraryHub {
  final Directory mirrorCacheDir;
  final String Function() _idGenerator;
  final DateTime Function() _clock;
  final Duration _lockTtl;
  final Map<String, MountedMediaLibrary> _libraries = {};

  static int _seq = 0;
  static final Random _rng = Random();

  /// Purpose: Create a multi-library hub storing local mirror caches under `mirrorCacheDir`.
  /// Inputs: Device-local `mirrorCacheDir` plus optional `idGenerator`, `clock`, and `lockTtl`.
  /// Returns: `MediaLibraryHub`.
  /// Side effects: None until libraries are mounted.
  /// Notes: Each mounted library persists its authoritative SQLite DB in `<LibraryRoot>/.myanime_index.db` (auto-migrating legacy `.myanime_index.json`).
  MediaLibraryHub({
    required this.mirrorCacheDir,
    String Function()? idGenerator,
    DateTime Function()? clock,
    Duration lockTtl = defaultIndexLockTtl,
  }) : _idGenerator = idGenerator ?? _defaultId,
       _clock = clock ?? (() => DateTime.now().toUtc()),
       _lockTtl = lockTtl;

  static String _defaultId() {
    final ts = DateTime.now().toUtc().microsecondsSinceEpoch.toRadixString(36);
    final s = (++_seq).toRadixString(36);
    final r = _rng.nextInt(0xFFFF).toRadixString(36);
    return 'lib_${ts}_${s}_$r';
  }

  /// All currently mounted libraries in registration order.
  List<MountedMediaLibrary> get libraries =>
      List.unmodifiable(_libraries.values);

  /// Look up a mounted library by id.
  MountedMediaLibrary? libraryById(String libraryId) => _libraries[libraryId];

  /// Purpose: Mount (or remount) a media library and load its portable `.myanime_index.db` without scanning folders.
  /// Inputs: `profile`, optional mounted `filesystem`, `online` flag and optional `statusMessage`.
  /// Returns: Mounted `MountedMediaLibrary`.
  /// Side effects: Reads `.myanime_index.db` (or auto-migrates legacy `.myanime_index.json`), falling back to local SQLite mirror cache.
  /// Notes: Scope the reusable primary profile to its effective folder, including permission fallbacks.
  Future<MountedMediaLibrary> mount({
    required MediaLibraryProfile profile,
    required DownloadFilesystem? filesystem,
    bool online = true,
    String? statusMessage,
  }) async {
    final root = filesystem is LocalDirectoryFilesystem
        ? p.normalize(filesystem.rootDir.absolute.path)
        : profile.localPath;
    final cacheId = profile.id == 'local_default' && root != null
        ? '${profile.id}_${sha256.convert(utf8.encode(root))}'
        : profile.id;
    final db = LibraryIndexDb(
      libraryId: profile.id,
      libraryName: profile.name,
      localMirrorFile: LibraryIndexDb.mirrorFileFor(mirrorCacheDir, cacheId),
      readOnly: profile.readOnly,
      clock: _clock,
      lockTtl: _lockTtl,
    );
    await db.load(online ? filesystem : null);
    final mounted = MountedMediaLibrary(
      profile: profile,
      filesystem: filesystem,
      indexDb: db,
      online: online && filesystem != null,
      statusMessage: statusMessage,
    );
    _libraries[profile.id] = mounted;
    return mounted;
  }

  /// Purpose: Unmount a removed or disabled library from memory.
  /// Inputs: `libraryId`.
  /// Returns: None.
  /// Side effects: Removes the library from `_libraries`.
  /// Notes: Leaves the portable `.myanime_index.db` untouched in the library root.
  void unmount(String libraryId) {
    _libraries.remove(libraryId);
  }

  /// Purpose: Clear all mounted libraries before a full reload.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Empties `_libraries`.
  /// Notes: None.
  void clear() => _libraries.clear();

  /// Purpose: Reload `.myanime_index.db` for every enabled online library (fast 1-file sync per library).
  /// Inputs: None.
  /// Returns: Count of libraries refreshed from their portable sidecar DB.
  /// Side effects: Reads `.myanime_index.db` (or auto-migrates legacy `.myanime_index.json`) from each online library root.
  /// Notes: Picks up episodes organized by other devices sharing the same SMB share instantly.
  Future<int> refreshAllPortableIndexes() async {
    var refreshed = 0;
    for (final lib in _libraries.values) {
      if (!lib.profile.enabled || !lib.online || lib.filesystem == null) {
        continue;
      }
      if (await lib.indexDb.load(lib.filesystem)) {
        refreshed++;
      }
    }
    return refreshed;
  }

  /// Purpose: Aggregate all entries across enabled libraries, sorted with local libraries before SMB shares.
  /// Inputs: Optional `libraryId` filter.
  /// Returns: Combined list of `LocalLibraryEntry` items.
  /// Side effects: None.
  /// Notes: O(N) over cached memory; zero disk/network I/O.
  List<LocalLibraryEntry> allEntries({String? libraryId}) {
    if (libraryId != null) {
      return _libraries[libraryId]?.indexDb.entries ?? const [];
    }
    final result = <LocalLibraryEntry>[];
    for (final lib in _orderedEnabledLibraries()) {
      result.addAll(lib.indexDb.entries);
    }
    return result;
  }

  /// Purpose: Query all indexed episodes for `animeId` across enabled libraries in O(k) time.
  /// Inputs: `animeId`.
  /// Returns: Entries sorted with local offline copies first, then SMB shares.
  /// Side effects: None.
  /// Notes: Zero disk/network I/O.
  List<LocalLibraryEntry> entriesForAnime(String animeId) {
    final result = <LocalLibraryEntry>[];
    for (final lib in _orderedEnabledLibraries()) {
      result.addAll(lib.indexDb.entriesForAnime(animeId));
    }
    return result;
  }

  /// Purpose: Query all indexed copies of `(animeId, episode)` across enabled libraries.
  /// Inputs: `animeId` and local `episode` (`0` for extras).
  /// Returns: Entries with local copies ordered ahead of SMB copies.
  /// Side effects: None.
  /// Notes: Zero disk/network I/O.
  List<LocalLibraryEntry> entriesForEpisode(String animeId, int episode) {
    final result = <LocalLibraryEntry>[];
    for (final lib in _orderedEnabledLibraries()) {
      result.addAll(lib.indexDb.entriesForEpisode(animeId, episode));
    }
    return result;
  }

  /// Purpose: Record a newly organized entry into `libraryId`'s portable SQLite DB and persist `.myanime_index.db`.
  /// Inputs: `libraryId`, `entry` and optional `fingerprint`.
  /// Returns: Completion.
  /// Side effects: Updates library's in-memory DB, mirror cache, and portable sidecar file.
  /// Notes: Abort source cleanup if the destination disappeared or publication failed.
  Future<void> recordEntry(
    String libraryId,
    LocalLibraryEntry entry, {
    IndexedFileFingerprint? fingerprint,
  }) async {
    final lib = _libraries[libraryId];
    if (lib == null || !lib.online || lib.profile.readOnly) {
      throw StateError('Destination library unavailable: $libraryId');
    }
    lib.indexDb.upsert(entry, fingerprint: fingerprint);
    if (!await lib.indexDb.save(lib.filesystem) ||
        !identical(lib, _libraries[libraryId]) ||
        lib.indexDb.byPath(entry.media.relativePath)?.id != entry.id) {
      final detail = lib.indexDb.lastSaveError;
      throw StateError(
        detail != null && detail.isNotEmpty
            ? 'Library index was not saved ($detail)'
            : 'Library index was not saved. Check access and retry.',
      );
    }
  }

  /// Purpose: Run an incremental scan on one mounted library, skipping unchanged already-indexed files.
  /// Inputs: Target `libraryId`, anime `catalog`, and optional `fullRescan` flag to include already-indexed files.
  /// Returns: `IncrementalScanReport` with skipped count, pruned missing count, and new/changed proposals.
  /// Side effects: Prunes missing files from `libraryId`'s portable DB and refreshes cached fingerprints.
  /// Notes: Unchanged indexed files never get re-parsed, making SMB/NAS refreshes dramatically faster.
  Future<IncrementalScanReport> scanLibraryIncremental({
    required String libraryId,
    required List<AnimeMatchCandidate> catalog,
    bool fullRescan = false,
  }) async {
    final lib = _libraries[libraryId];
    if (lib == null || !lib.online || lib.filesystem == null) {
      throw StateError('Library is offline or not mounted: $libraryId');
    }

    // First pull any fresh `.myanime_index.db` (or migrate legacy `.myanime_index.json`) written by another device!
    await lib.indexDb.load(lib.filesystem);

    final liveFiles = await lib.filesystem!.listFilesRecursive();
    final diff = lib.indexDb.computeIncrementalDiff(liveFiles);

    var removedCount = 0;
    if (diff.removedIndexedPaths.isNotEmpty) {
      removedCount = lib.indexDb.removeByPaths(diff.removedIndexedPaths);
    }
    lib.indexDb.refreshFingerprints(diff.allCurrentFiles);
    if (removedCount > 0) {
      await lib.indexDb.save(lib.filesystem);
    }

    // Match only new/changed videos (or all files if fullRescan requested), while passing ALL
    // sibling files so sidecar subtitles are discovered accurately.
    final filesToMatch = fullRescan
        ? diff.allCurrentFiles
        : <FsEntry>[
            ...diff.newOrChangedVideos,
            for (final f in diff.allCurrentFiles)
              if (isSubtitleFile(f.relativePath)) f,
          ];

    final scanned = [
      for (final f in filesToMatch)
        ScannedMediaFile(
          relativePath: f.relativePath,
          fileName: p.posix.basename(f.relativePath),
          sizeBytes: f.sizeBytes,
        ),
    ];

    final indexedPaths = {
      for (final e in lib.indexDb.entries) e.media.relativePath,
    };
    final proposals = matchLocalMediaFiles(
      files: scanned,
      catalog: catalog,
      layout: lib.profile.layout,
      indexedRelativePaths: indexedPaths,
    );

    return IncrementalScanReport(
      libraryId: lib.profile.id,
      libraryName: lib.profile.name,
      skippedUnchangedCount: fullRescan ? 0 : diff.skippedCount,
      removedMissingCount: removedCount,
      proposals: proposals,
    );
  }

  /// Purpose: Apply confirmed proposals inside one library (moving files when writable, or linking in place) and update its portable DB.
  /// Inputs: `libraryId`, confirmed `proposals`, `catalog` and `moveFiles` flag.
  /// Returns: Created/updated `LocalLibraryEntry` list.
  /// Side effects: Moves files (unless `readOnly` or `!moveFiles`) and writes `<LibraryRoot>/.myanime_index.db` + local SQLite mirror cache.
  /// Notes: Read-only libraries automatically stay link-in-place without failing.
  Future<List<LocalLibraryEntry>> applyProposals({
    required String libraryId,
    required List<OrganizedMatchProposal> proposals,
    required List<AnimeMatchCandidate> catalog,
    required bool moveFiles,
  }) async {
    final lib = _libraries[libraryId];
    if (lib == null || !lib.online || lib.filesystem == null) {
      throw StateError('Library is offline or not mounted: $libraryId');
    }
    final fs = lib.filesystem!;
    final effectiveMove = moveFiles && !lib.profile.readOnly;
    final byId = {for (final c in catalog) c.animeId: c};
    final created = <LocalLibraryEntry>[];

    for (final proposal in proposals) {
      final animeId = proposal.animeId;
      if (animeId == null) continue;
      final anime = byId[animeId];
      if (anime == null) continue;

      final plan = planEpisodeDestination(
        lib.profile.layout,
        anime.toHint(episode: proposal.episode),
        proposal.fileName,
        episodeOverride: proposal.episode,
        isExtra: proposal.isExtra,
      );

      String finalVideoRel;
      final movedSubs = <LocalSubtitleFile>[];
      LocalMediaOrigin origin;
      bool managedCopy;

      if (effectiveMove && !proposal.alreadyOrganized) {
        finalVideoRel = await fs.moveFile(
          proposal.sourceRelativePath,
          plan.relativeDir,
          plan.fileName,
        );
        final finalVideoName = p.posix.basename(finalVideoRel);
        final finalVideoDir = p.posix.dirname(finalVideoRel);
        for (final sub in proposal.sidecarSubtitles) {
          if (!await fs.exists(sub.relativePath)) continue;
          final subName = _alignSubtitleName(
            proposal.fileName,
            finalVideoName,
            sub.fileName,
          );
          final finalSubRel = await fs.moveFile(
            sub.relativePath,
            finalVideoDir == '.' ? '' : finalVideoDir,
            subName,
          );
          final meta = inferSubtitleMeta(
            fileStem(finalVideoName),
            p.posix.basename(finalSubRel),
          );
          movedSubs.add(
            LocalSubtitleFile(
              relativePath: finalSubRel,
              fileName: p.posix.basename(finalSubRel),
              language: meta.language,
              label: meta.label,
              sizeBytes: sub.sizeBytes,
            ),
          );
        }
        origin = LocalMediaOrigin.organizedImport;
        managedCopy = true;
      } else {
        finalVideoRel = proposal.sourceRelativePath;
        movedSubs.addAll(proposal.sidecarSubtitles);
        origin = LocalMediaOrigin.linkedInPlace;
        managedCopy = false;
      }

      final entry = LocalLibraryEntry(
        id: _idGenerator(),
        libraryId: lib.profile.id,
        libraryName: lib.profile.name,
        animeId: anime.animeId,
        animeTitle: anime.title,
        episode: proposal.episode,
        isExtra: proposal.isExtra,
        media: LocalMediaFile(
          relativePath: finalVideoRel,
          fileName: p.posix.basename(finalVideoRel),
          sizeBytes: proposal.sizeBytes,
          episode: proposal.episode,
          isExtra: proposal.isExtra,
          subtitles: movedSubs,
        ),
        origin: origin,
        managedCopy: managedCopy,
        addedAt: _clock(),
      );
      lib.indexDb.upsert(
        entry,
        fingerprint: IndexedFileFingerprint(
          sizeBytes: proposal.sizeBytes,
          modifiedAtMs: 0,
        ),
      );
      created.add(entry);
    }

    if (created.isNotEmpty) {
      await lib.indexDb.save(fs);
    }
    return created;
  }

  /// Purpose: Refresh sidecar subtitles for one entry right before playback.
  /// Inputs: `entry`.
  /// Returns: Updated `LocalLibraryEntry` (or original if library is offline).
  /// Side effects: Lists siblings and publishes only changed subtitles, retaining current resume data.
  /// Notes: Works identically for local, Android SAF, and SMB libraries.
  Future<LocalLibraryEntry> refreshEntrySubtitles(
    LocalLibraryEntry entry,
  ) async {
    final lib = _libraries[entry.libraryId];
    if (lib == null || !lib.online || lib.filesystem == null) return entry;
    final dir = p.posix.dirname(entry.media.relativePath);
    final under = (dir == '.' || dir.isEmpty) ? null : dir;
    final listed = await lib.filesystem!.listFilesRecursive(
      underRelativeDir: under,
    );
    final paths = [for (final f in listed) f.relativePath];
    final sizes = {for (final f in listed) f.relativePath: f.sizeBytes};
    final subs = discoverSidecarSubtitles(
      entry.media.relativePath,
      paths,
      sizesByRelativePath: sizes,
    );
    final current = lib.indexDb.byId(entry.id);
    if (current == null) return entry;
    final media = current.media.copyWith(subtitles: subs);
    if (jsonEncode(current.media.toJson()) == jsonEncode(media.toJson())) {
      return current;
    }
    final updated = current.copyWith(media: media);
    lib.indexDb.upsert(updated);
    await lib.indexDb.save(lib.filesystem);
    return updated;
  }

  /// Purpose: Update or clear portable playback resume metadata on one entry and persist its `.myanime_index.db`.
  /// Inputs: `entry`, optional `positionMs`/`durationMs`/`playedAt`, or `clear = true` when finished.
  /// Returns: Updated `LocalLibraryEntry`, or null if the library/entry is not mounted.
  /// Side effects: Updates library's in-memory DB, mirror cache, and portable sidecar file (when online & writable).
  /// Notes: Enables playback resume points to travel with shared SMB/USB libraries even without WebDAV sync.
  Future<LocalLibraryEntry?> updateEntryPlaybackProgress(
    LocalLibraryEntry entry, {
    int? positionMs,
    int? durationMs,
    DateTime? playedAt,
    bool clear = false,
    bool persistToRoot = true,
  }) async {
    final lib = _libraries[entry.libraryId];
    if (lib == null) return null;
    final current =
        lib.indexDb.byId(entry.id) ??
        lib.indexDb.byPath(entry.media.relativePath);
    if (current == null) return null;
    final updated = clear
        ? current.copyWith(clearPlaybackProgress: true)
        : current.copyWith(
            lastPositionMs: positionMs,
            durationMs: durationMs,
            lastPlayedAt: (playedAt ?? _clock()).toUtc(),
          );
    lib.indexDb.upsert(updated);
    await lib.indexDb.save(persistToRoot && lib.online ? lib.filesystem : null);
    return updated;
  }

  /// Purpose: Prune index entries whose backing files no longer exist in one or all online mounted libraries.
  /// Inputs: Optional `libraryId` filter.
  /// Returns: Total count of stale entries removed.
  /// Side effects: Checks `filesystem.exists(...)` per entry and persists updated `.myanime_index.db` + SQLite mirror cache.
  /// Notes: Skips entries if `exists()` throws so transient network/SMB glitches never prune live entries.
  Future<int> pruneMissingEntries({String? libraryId}) async {
    var totalRemoved = 0;
    final targets = libraryId != null
        ? [if (_libraries[libraryId] != null) _libraries[libraryId]!]
        : _libraries.values.toList();
    for (final lib in targets) {
      if (!lib.online || lib.filesystem == null) continue;
      final missingPaths = <String>[];
      for (final entry in lib.indexDb.entries) {
        try {
          if (!await lib.filesystem!.exists(entry.media.relativePath)) {
            missingPaths.add(entry.media.relativePath);
          }
        } catch (_) {
          // Transient I/O error: keep entry intact.
        }
      }
      if (missingPaths.isNotEmpty) {
        final removed = lib.indexDb.removeByPaths(missingPaths);
        if (removed > 0) {
          totalRemoved += removed;
          await lib.indexDb.save(lib.filesystem);
        }
      }
    }
    return totalRemoved;
  }

  /// Purpose: Remove an entry from its library's portable DB and optionally delete its backing files after index persistence succeeds.
  /// Inputs: `entry` and `deleteFiles` flag.
  /// Returns: `true` if removed (and saved to the root index on writable online libraries); `false` if absent or root index save failed.
  /// Side effects: Updates `.myanime_index.db` + SQLite mirror first on writable online libraries, rolls back in-memory removal if root save fails, and deletes backing files only after verified save.
  /// Notes: Never deletes files on `readOnly` shares or when `.myanime_index.db` cannot be updated.
  Future<bool> deleteEntry(
    LocalLibraryEntry entry, {
    bool deleteFiles = true,
  }) async {
    final lib = _libraries[entry.libraryId];
    if (lib == null) return false;
    final existing = lib.indexDb.byId(entry.id);
    if (existing == null) return false;
    final savedFp = lib.indexDb.fingerprintFor(existing.media.relativePath);
    if (lib.indexDb.removeById(entry.id) == null) return false;
    final mustPersistRoot =
        lib.online && !lib.profile.readOnly && lib.filesystem != null;
    final savedToRoot = await lib.indexDb.save(
      lib.online ? lib.filesystem : null,
    );
    if (mustPersistRoot && !savedToRoot) {
      lib.indexDb.restoreRemoved(existing, fingerprint: savedFp);
      return false;
    }
    if (deleteFiles && mustPersistRoot) {
      await lib.filesystem!.deleteFile(existing.media.relativePath);
      for (final sub in existing.media.subtitles) {
        await lib.filesystem!.deleteFile(sub.relativePath);
      }
    }
    return true;
  }

  /// Order enabled libraries with local/SAF before SMB so offline local copies appear first.
  List<MountedMediaLibrary> _orderedEnabledLibraries() {
    final list = _libraries.values.where((l) => l.profile.enabled).toList();
    list.sort((a, b) {
      final ka = a.profile.kind == MediaLibraryKind.smb ? 1 : 0;
      final kb = b.profile.kind == MediaLibraryKind.smb ? 1 : 0;
      if (ka != kb) return ka.compareTo(kb);
      return a.profile.name.compareTo(b.profile.name);
    });
    return list;
  }

  String _alignSubtitleName(
    String originalVideoName,
    String finalVideoName,
    String originalSubName,
  ) {
    final origVideoStem = fileStem(originalVideoName);
    final finalVideoStem = fileStem(finalVideoName);
    final subStem = fileStem(originalSubName);
    final subExt = fileExtension(originalSubName);
    if (origVideoStem.toLowerCase() == finalVideoStem.toLowerCase()) {
      return sanitizeFileName(originalSubName);
    }
    if (subStem.toLowerCase().startsWith(origVideoStem.toLowerCase())) {
      final suffix = subStem.substring(origVideoStem.length);
      return sanitizeFileName(
        subExt.isEmpty
            ? '$finalVideoStem$suffix'
            : '$finalVideoStem$suffix.$subExt',
      );
    }
    final prefixMatch = RegExp(
      r'^(E\d{2,4}\s*-\s*)',
    ).firstMatch(finalVideoName);
    if (prefixMatch != null &&
        !RegExp(r'^E\d{2,4}\s*[-_]\s*').hasMatch(originalSubName)) {
      return sanitizeFileName('${prefixMatch[1]}$originalSubName');
    }
    return sanitizeFileName(originalSubName);
  }
}
