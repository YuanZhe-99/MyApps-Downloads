import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:myapps_downloads/myapps_downloads.dart';
import 'package:test/test.dart';

class _UnreliableRoot extends LocalDirectoryFilesystem {
  bool? pretendSuccess;
  DateTime? lockModifiedOverride;
  int failLockDeleteCount = 0;
  Future<void> Function()? onBeforeIndexWrite;

  /// Purpose: Inject publication and lock failures into a real local library.
  /// Inputs: Temporary directory.
  /// Returns: Test filesystem.
  /// Side effects: None.
  /// Notes: None.
  _UnreliableRoot(super.rootDir);

  /// Purpose: Simulate a failed write or a false acknowledgement, or run a hook before writing `.myanime_index.db`.
  /// Inputs: Destination and bytes.
  /// Returns: Configured result or actual success.
  /// Side effects: Writes only in normal mode.
  /// Notes: None.
  @override
  Future<bool> writeSidecarBytes(String fileName, Uint8List bytes) async {
    if (fileName == libraryIndexDbFileName && onBeforeIndexWrite != null) {
      await onBeforeIndexWrite!();
    }
    return pretendSuccess ?? await super.writeSidecarBytes(fileName, bytes);
  }

  /// Purpose: Return overridden lock timestamp when configured by stale-lock tests.
  /// Inputs: None.
  /// Returns: Overridden or real UTC modification time.
  /// Side effects: Reads real file stat when not overridden.
  /// Notes: Returns null if the lock file is actually absent.
  @override
  Future<DateTime?> indexLockModifiedAt() async {
    final real = await super.indexLockModifiedAt();
    if (real == null) return null;
    return lockModifiedOverride ?? real;
  }

  /// Purpose: Inject transient lock-release failures to verify release retries.
  /// Inputs: Root sidecar filename.
  /// Returns: `false` while `failLockDeleteCount > 0`, otherwise real deletion result.
  /// Side effects: Decrements `failLockDeleteCount` or deletes the file.
  /// Notes: Only affects `.myanime_index.lock`.
  @override
  Future<bool> deleteSidecarFile(String fileName) async {
    if (fileName == indexLockName && failLockDeleteCount > 0) {
      failLockDeleteCount--;
      return false;
    }
    return super.deleteSidecarFile(fileName);
  }
}

/// Purpose: Exercise shared roots, failed publication and segmented HTTP.
/// Inputs: None.
/// Returns: None.
/// Side effects: Uses isolated temporary folders.
/// Notes: Independent hubs represent separate devices.
void main() {
  late Directory tmp;
  late _UnreliableRoot root;
  const id = 'local_default';
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('download_test');
    root = _UnreliableRoot(Directory('${tmp.path}/root')..createSync());
  });
  tearDown(() => tmp.delete(recursive: true));

  /// Purpose: Open a root with a device-specific mirror.
  /// Inputs: Cache name and optional folder.
  /// Returns: Mounted hub.
  /// Side effects: Reads the root.
  /// Notes: None.
  Future<MediaLibraryHub> mount(
    String device, [
    LocalDirectoryFilesystem? fs,
  ]) async {
    final hub = MediaLibraryHub(
      mirrorCacheDir: Directory('${tmp.path}/$device'),
    );
    await hub.mount(
      profile: MediaLibraryProfile(
        id: id,
        name: 'Library',
        kind: MediaLibraryKind.local,
        updatedAt: DateTime.now().toUtc(),
      ),
      filesystem: fs ?? root,
    );
    return hub;
  }

  /// Purpose: Build a distinct episode for the shared library.
  /// Inputs: Episode number.
  /// Returns: Index entry.
  /// Side effects: None.
  /// Notes: None.
  LocalLibraryEntry episode(int n) => LocalLibraryEntry(
    id: 'e$n',
    animeId: 'a',
    animeTitle: 'Show',
    episode: n,
    isExtra: false,
    media: LocalMediaFile(
      relativePath: '$n.mkv',
      fileName: '$n.mkv',
      sizeBytes: 1,
      episode: n,
      isExtra: false,
    ),
    origin: LocalMediaOrigin.downloaded,
    managedCopy: true,
    addedAt: DateTime.utc(2026),
  );

  test(
    'stale progress preserves additions and cannot resurrect a deleted episode',
    () async {
      final a = await mount('a');
      await a.recordEntry(id, episode(1));
      final b = await mount('b');
      await a.recordEntry(id, episode(2));
      await b.updateEntryPlaybackProgress(
        b.allEntries().single,
        positionMs: 1000,
        durationMs: 10000,
      );
      final c = await mount('c');
      expect(c.allEntries(), hasLength(2));
      expect(c.entriesForEpisode('a', 1).single.lastPositionMs, 1000);
      await a.deleteEntry(
        a.entriesForEpisode('a', 1).single,
        deleteFiles: false,
      );
      await b.updateEntryPlaybackProgress(
        b.entriesForEpisode('a', 1).single,
        positionMs: 2000,
      );
      expect((await mount('d')).allEntries().single.episode, 2);
    },
  );
  test(
    'competing devices serialize independent additions and release lock',
    () async {
      final a = await mount('a');
      final b = await mount('b');
      await Future.wait([
        a.recordEntry(id, episode(1)),
        b.recordEntry(id, episode(2)),
      ]);
      expect((await mount('c')).allEntries(), hasLength(2));
      expect(await root.tryLockIndex(), isTrue);
      expect(await root.tryLockIndex(), isFalse);
    },
  );
  test('reusing primary profile does not seed an empty folder', () async {
    await (await mount('a')).recordEntry(id, episode(1));
    final empty = LocalDirectoryFilesystem(
      Directory('${tmp.path}/empty')..createSync(),
    );
    expect((await mount('a', empty)).allEntries(), isEmpty);
    expect(await empty.readSidecarBytes(libraryIndexDbFileName), isNull);
    expect((await mount('a')).allEntries().single.episode, 1);
  });
  test('reject failed and unverified writes, allow retry', () async {
    final hub = await mount('a');
    for (final result in [false, true]) {
      root.pretendSuccess = result;
      await expectLater(hub.recordEntry(id, episode(1)), throwsStateError);
    }
    root.pretendSuccess = null;
    await hub.recordEntry(id, episode(1));
    expect((await mount('b')).allEntries().single.episode, 1);
  });
  final uri = Uri.parse('https://example.org/file.mkv');
  test(
    'partial 206 requests the remainder with If-Range before completion',
    () async {
      await File('${tmp.path}/file.mkv.part').writeAsString('abcd');
      final backend = HttpDownloadBackend(
        client: MockClient((r) async {
          if (r.headers['range'] == 'bytes=4-') {
            return http.Response(
              'ef',
              206,
              headers: {'content-range': 'bytes 4-5/10', 'etag': '"v1"'},
            );
          }
          expect(r.headers['range'], 'bytes=6-');
          expect(r.headers['if-range'], '"v1"');
          return http.Response(
            'ghij',
            206,
            headers: {'content-range': 'bytes 6-9/10'},
          );
        }),
      );
      expect(
        await (await backend.start(uri: uri, stagingDir: tmp).done)
            .readAsString(),
        'abcdefghij',
      );
    },
  );
  test(
    'invalid ranges or changed entities never promote partial files',
    () async {
      for (final range in [
        'bytes 1-2/6',
        'bytes 2-4/6',
        'bytes 2-3/3',
        'bytes 2-3/6',
      ]) {
        await File('${tmp.path}/file.mkv.part').writeAsString('ab');
        await File(
          '${tmp.path}/file.mkv.part.validator.part',
        ).writeAsString('"old"');
        final backend = HttpDownloadBackend(
          client: MockClient(
            (r) async => http.Response(
              'cd',
              206,
              headers: {
                'content-range': range,
                if (range == 'bytes 2-3/6') 'etag': '"new"',
              },
            ),
          ),
        );
        await expectLater(
          backend.start(uri: uri, stagingDir: tmp).done,
          throwsA(isA<HttpException>()),
        );
        expect(File('${tmp.path}/file.mkv').existsSync(), isFalse);
      }
    },
  );

  test(
    'failed organize retains staging files, cleanup spares failed tasks, and resume reorganizes without redownloading',
    () async {
      final stateDir = Directory('${tmp.path}/dl_state')..createSync();
      final stagingRoot = Directory('${tmp.path}/dl_stage')..createSync();
      final libDir = Directory('${tmp.path}/dl_lib')..createSync();
      final taskStage = Directory('${stagingRoot.path}/t1')..createSync();
      final stagedVideo = File('${taskStage.path}/Show - 01.mkv')
        ..writeAsStringSync('video-payload');
      final stagedSub = File('${taskStage.path}/Show - 01.sc.ass')
        ..writeAsStringSync('[Script Info]');

      final now = DateTime.utc(2026, 12, 18);
      File('${stateDir.path}/downloads_state.json').writeAsStringSync(
        jsonEncode({
          'version': 1,
          'tasks': [
            DownloadTask(
              id: 't1',
              uri: 'https://example.invalid/Show - 01.mkv',
              kind: DownloadTargetKind.http,
              title: 'Show - 01.mkv',
              anime: const DownloadAnimeHint(
                animeId: 'a1',
                title: 'Show',
                episode: 1,
              ),
              status: DownloadTaskStatus.organizing,
              stagingDir: taskStage.path,
              createdAt: now,
              updatedAt: now,
            ).toJson(),
          ],
        }),
      );

      var httpCalls = 0;
      var failPublish = true;
      final recorded = <LocalLibraryEntry>[];
      final mgr = DownloadManager(
        stateDir: stateDir,
        stagingRoot: stagingRoot,
        filesystem: LocalDirectoryFilesystem(libDir),
        manageInternalLibrary: false,
        httpBackend: HttpDownloadBackend(
          client: MockClient((_) async {
            httpCalls++;
            return http.Response('unexpected', 500);
          }),
        ),
        onEntryOrganized: (entry) async {
          if (failPublish) throw StateError('SMB index locked');
          recorded.add(entry);
        },
      );
      addTearDown(mgr.dispose);
      await mgr.initialize();

      expect(mgr.snapshot.tasks.single.status, DownloadTaskStatus.failed);
      expect(stagedVideo.existsSync(), isTrue);
      expect(stagedSub.existsSync(), isTrue);
      expect(recorded, isEmpty);

      // Maintenance cleanup must preserve failed task staging and active transfer scratch dirs.
      final orphan = Directory('${stagingRoot.path}/orphan')..createSync();
      final transferScratch = Directory('${stagingRoot.path}/transfer_ltx1')
        ..createSync();
      final removed = await mgr.cleanupOrphanStaging(
        preserveDirectoryNames: {'transfer_ltx1'},
      );
      expect(removed, 1);
      expect(orphan.existsSync(), isFalse);
      expect(transferScratch.existsSync(), isTrue);
      expect(stagedVideo.existsSync(), isTrue);

      // Resume reorganizes directly from staging without invoking HTTP again.
      failPublish = false;
      await mgr.resume('t1');
      expect(httpCalls, 0);
      expect(mgr.snapshot.tasks.single.status, DownloadTaskStatus.completed);
      expect(recorded, hasLength(1));
      expect(recorded.single.media.subtitles, hasLength(1));
      expect(taskStage.existsSync(), isFalse);
    },
  );

  test(
    'empty staging directory fails instead of completing silently',
    () async {
      final stateDir = Directory('${tmp.path}/empty_state')..createSync();
      final stagingRoot = Directory('${tmp.path}/empty_stage')..createSync();
      final libDir = Directory('${tmp.path}/empty_lib')..createSync();
      final taskStage = Directory('${stagingRoot.path}/t_empty')..createSync();
      final now = DateTime.utc(2026, 12, 18);
      File('${stateDir.path}/downloads_state.json').writeAsStringSync(
        jsonEncode({
          'version': 1,
          'tasks': [
            DownloadTask(
              id: 't_empty',
              uri: 'https://example.invalid/missing.mkv',
              kind: DownloadTargetKind.http,
              title: 'missing.mkv',
              status: DownloadTaskStatus.organizing,
              stagingDir: taskStage.path,
              createdAt: now,
              updatedAt: now,
            ).toJson(),
          ],
        }),
      );
      final mgr = DownloadManager(
        stateDir: stateDir,
        stagingRoot: stagingRoot,
        filesystem: LocalDirectoryFilesystem(libDir),
      );
      addTearDown(mgr.dispose);
      await mgr.initialize();
      expect(mgr.snapshot.tasks.single.status, DownloadTaskStatus.failed);
    },
  );

  test(
    'LocalDirectoryFilesystem cleans stale .importing remnants before copying',
    () async {
      final src = File('${tmp.path}/ep01.mkv')..writeAsStringSync('0123456789');
      final destDir = Directory('${tmp.path}/dest_import')..createSync();
      final legacyTmp = File('${destDir.path}/ep01.mkv.importing')
        ..writeAsStringSync('stale1');
      final dotTmp = File('${destDir.path}/.ep01.mkv.123456.importing')
        ..writeAsStringSync('stale2');
      final otherTmp = File('${destDir.path}/.ep02.mkv.123456.importing')
        ..writeAsStringSync('keep');

      final fs = LocalDirectoryFilesystem(destDir);
      final rel = await fs.importLocalFile(
        src.path,
        '',
        'ep01.mkv',
        moveSource: false,
      );
      expect(rel, 'ep01.mkv');
      expect(legacyTmp.existsSync(), isFalse);
      expect(dotTmp.existsSync(), isFalse);
      expect(otherTmp.existsSync(), isTrue);
      expect(File('${destDir.path}/ep01.mkv').readAsStringSync(), '0123456789');
      expect(isIgnoredDownloadArtifact('ep01.mkv.importing'), isTrue);
    },
  );

  test(
    'reclaims expired legacy empty .myanime_index.lock and preserves fresh active locks',
    () async {
      var now = DateTime.utc(2026, 12, 22, 12, 0, 0);
      final lockFile = File('${root.rootDir.path}/$indexLockName');
      await lockFile.writeAsBytes(const []);

      // Fresh 10s-old legacy 0-byte lock must NOT be reclaimed while active.
      root.lockModifiedOverride = now.subtract(const Duration(seconds: 10));
      final hubActive = MediaLibraryHub(
        mirrorCacheDir: Directory('${tmp.path}/active_lock_cache'),
        clock: () => now,
      );
      await hubActive.mount(
        profile: MediaLibraryProfile(
          id: id,
          name: 'Library',
          kind: MediaLibraryKind.local,
          updatedAt: now,
        ),
        filesystem: root,
      );
      await expectLater(
        hubActive.recordEntry(id, episode(1)),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains(indexLockName),
          ),
        ),
      );
      expect(lockFile.existsSync(), isTrue);

      // Once the legacy 0-byte lock ages past 60s TTL, it is safely reclaimed and cleaned up.
      now = now.add(const Duration(seconds: 65));
      await hubActive.recordEntry(id, episode(1));
      expect(lockFile.existsSync(), isFalse);
      expect((await mount('verify_legacy_reclaim')).allEntries().single.episode, 1);
    },
  );

  test(
    'reclaims expired JSON lock even when NAS file mtime is hours in the future',
    () async {
      final now = DateTime.utc(2026, 12, 22, 12, 0, 0);
      final lockFile = File('${root.rootDir.path}/$indexLockName');
      await lockFile.writeAsString(
        jsonEncode({
          'token': 'dead-writer-token',
          'createdAt': now.subtract(const Duration(minutes: 5)).toIso8601String(),
        }),
      );
      // Simulate broken NAS timezone reporting mtime +8h in the future.
      root.lockModifiedOverride = now.add(const Duration(hours: 8));

      final hub = MediaLibraryHub(
        mirrorCacheDir: Directory('${tmp.path}/skew_cache'),
        clock: () => now,
      );
      await hub.mount(
        profile: MediaLibraryProfile(
          id: id,
          name: 'Library',
          kind: MediaLibraryKind.local,
          updatedAt: now,
        ),
        filesystem: root,
      );
      await hub.recordEntry(id, episode(1));
      expect(lockFile.existsSync(), isFalse);
      expect((await mount('verify_skew')).allEntries().single.episode, 1);
    },
  );

  test(
    'retries transient lock deletion failure and never deletes another writer lock on loss',
    () async {
      // Transient delete failure on first attempt must retry and leave no leftover lock.
      root.failLockDeleteCount = 2;
      final a = await mount('retry_unlock');
      await a.recordEntry(id, episode(1));
      expect(File('${root.rootDir.path}/$indexLockName').existsSync(), isFalse);

      // If another writer replaces the lock before publish, stalled writer aborts and leaves newer lock intact.
      final lockFile = File('${root.rootDir.path}/$indexLockName');
      final newerPayload = jsonEncode({
        'token': 'newer-writer-token',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
      });
      final b = await mount('lost_lock');
      // Use a custom hook on local mirror write via readSidecarBytes replacement before _ownsLock:
      // replace the lock right as recordEntry runs its first readSidecarBytes for `.myanime_index.db`.
      final stealFs = _LockStealingRoot(root.rootDir, newerPayload);
      final hubSteal = MediaLibraryHub(
        mirrorCacheDir: Directory('${tmp.path}/steal_cache'),
      );
      await hubSteal.mount(
        profile: MediaLibraryProfile(
          id: id,
          name: 'Library',
          kind: MediaLibraryKind.local,
          updatedAt: DateTime.now().toUtc(),
        ),
        filesystem: stealFs,
      );
      stealFs.armed = true;
      await expectLater(
        hubSteal.recordEntry(id, episode(2)),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('lock was lost'),
          ),
        ),
      );
      expect(lockFile.existsSync(), isTrue);
      expect(lockFile.readAsStringSync(), newerPayload);
      expect(b.allEntries(), hasLength(1));
    },
  );

  test(
    'deleteEntry persists index before deleting files and rolls back on save failure',
    () async {
      final hub = await mount('del_safe');
      final video = File('${root.rootDir.path}/1.mkv')..writeAsStringSync('vid');
      await hub.recordEntry(id, episode(1));
      expect(video.existsSync(), isTrue);

      // Simulate active lock held by another writer: deleteEntry must fail WITHOUT deleting 1.mkv
      // and must keep the entry intact in memory.
      final lockFile = File('${root.rootDir.path}/$indexLockName');
      await lockFile.writeAsString(
        jsonEncode({
          'token': 'other-active-writer',
          'createdAt': DateTime.now().toUtc().toIso8601String(),
        }),
      );
      final deletedWhileLocked = await hub.deleteEntry(
        hub.allEntries().single,
        deleteFiles: true,
      );
      expect(deletedWhileLocked, isFalse);
      expect(video.existsSync(), isTrue);
      expect(hub.allEntries(), hasLength(1));
      expect(hub.libraryById(id)!.indexDb.lastSaveError, contains(indexLockName));

      // Once the lock is gone, deleteEntry updates the DB and deletes 1.mkv cleanly.
      await lockFile.delete();
      final deletedNow = await hub.deleteEntry(
        hub.allEntries().single,
        deleteFiles: true,
      );
      expect(deletedNow, isTrue);
      expect(video.existsSync(), isFalse);
      expect(hub.allEntries(), isEmpty);
      expect((await mount('del_verify')).allEntries(), isEmpty);
    },
  );
}

class _LockStealingRoot extends LocalDirectoryFilesystem {
  final String replacementPayload;
  bool armed = false;

  /// Purpose: Simulate another writer reclaiming an expired lock mid-save.
  /// Inputs: Root directory and replacement JSON lock payload.
  /// Returns: Test filesystem.
  /// Side effects: Overwrites `.myanime_index.lock` once when `.myanime_index.db` is read while armed.
  /// Notes: Used to verify `_ownsLock` and token-checked `_releaseLock`.
  _LockStealingRoot(super.rootDir, this.replacementPayload);

  @override
  Future<Uint8List?> readSidecarBytes(String fileName) async {
    final res = await super.readSidecarBytes(fileName);
    if (armed && fileName == libraryIndexDbFileName) {
      armed = false;
      await File('${rootDir.path}/$indexLockName').writeAsString(
        replacementPayload,
        flush: true,
      );
    }
    return res;
  }
}
