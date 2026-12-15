import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:myapps_downloads/myapps_downloads.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  group('LibraryLayoutConfig & sanitization', () {
    const hint = DownloadAnimeHint(
      animeId: 'frieren-s2',
      title: 'Frieren: Beyond/Journey?*',
      seasonLabel: 'Season 2',
      seasonOrdinal: 2,
      year: 2026,
      quarter: 1,
      episode: 3,
    );

    test('supports all QuarterFormat and EpisodeLayout combinations', () {
      final styleA = planEpisodeDestination(
        const LibraryLayoutConfig(
          quarterFormat: QuarterFormat.yearSlashQ,
          episodeLayout: EpisodeLayout.episodeFolder,
          includeSeasonSubfolder: true,
        ),
        hint,
        '[Sub] Frieren - 03 [1080p].mkv',
      );
      expect(
        styleA.relativePath,
        '2026/Q1/Frieren Beyond Journey/Season 2/E03/[Sub] Frieren - 03 [1080p].mkv',
      );

      final styleB = planEpisodeDestination(
        const LibraryLayoutConfig(
          quarterFormat: QuarterFormat.yearQ,
          episodeLayout: EpisodeLayout.flatPrefixed,
          includeSeasonSubfolder: false,
        ),
        hint,
        '[Sub] Frieren - 03 [1080p].mkv',
      );
      expect(
        styleB.relativePath,
        '2026Q1/Frieren Beyond Journey/E03 - [Sub] Frieren - 03 [1080p].mkv',
      );

      final styleMonth = planEpisodeDestination(
        const LibraryLayoutConfig(
          quarterFormat: QuarterFormat.yearSlashMonth,
          episodeLayout: EpisodeLayout.flatOriginal,
          includeSeasonSubfolder: false,
        ),
        hint,
        '[Sub] Frieren - 03 [1080p].mkv',
      );
      expect(
        styleMonth.relativePath,
        '2026/01/Frieren Beyond Journey/[Sub] Frieren - 03 [1080p].mkv',
      );

      final styleNone = planEpisodeDestination(
        const LibraryLayoutConfig(
          quarterFormat: QuarterFormat.none,
          episodeLayout: EpisodeLayout.episodeFolder,
          includeSeasonSubfolder: false,
        ),
        hint,
        '03.mkv',
      );
      expect(styleNone.relativePath, 'Frieren Beyond Journey/E03/03.mkv');
    });

    test(
      'places undated anime in Unsorted and guards Windows reserved names',
      () {
        final undated = planEpisodeDestination(
          const LibraryLayoutConfig(),
          const DownloadAnimeHint(title: 'CON', episode: 1),
          'NUL.mkv',
        );
        expect(undated.relativePath, 'Unsorted/_CON/E01/_NUL.mkv');
      },
    );

    test('resolves collisions case-insensitively', () {
      final unique = resolveUniqueFileName('Ep01.mkv', {
        'ep01.mkv',
        'EP01 (2).mkv',
      });
      expect(unique, 'Ep01 (3).mkv');
    });
  });

  group('Sidecar subtitle discovery', () {
    test('discovers stem-matched subtitles and infers language labels', () {
      const files = [
        '2026/Q1/Frieren/E01 - Frieren.mkv',
        '2026/Q1/Frieren/E01 - Frieren.sc.ass',
        '2026/Q1/Frieren/E01 - Frieren.jptc.ass',
        '2026/Q1/Frieren/Subs/E01 - Frieren.eng.srt',
        '2026/Q1/Frieren/E02 - Frieren.mkv',
        '2026/Q1/Frieren/E02 - Frieren.sc.ass',
      ];
      final subs = discoverSidecarSubtitles(files.first, files);
      expect(subs.map((s) => s.fileName), [
        'E01 - Frieren.eng.srt',
        'E01 - Frieren.jptc.ass',
        'E01 - Frieren.sc.ass',
      ]);
      expect(subs[0].language, 'en');
      expect(subs[1].language, 'zh-Hant');
      expect(subs[2].language, 'zh-Hans');
    });

    test('pairs all subtitles in a dedicated single-video episode folder', () {
      const files = [
        '2026/Q1/Frieren/E01/[Sub] Video.mkv',
        '2026/Q1/Frieren/E01/chs.ass',
        '2026/Q1/Frieren/E01/jpn.vtt',
      ];
      final subs = discoverSidecarSubtitles(files.first, files);
      expect(subs.length, 2);
      expect(subs.map((s) => s.language), ['zh-Hans', 'ja']);
    });
  });

  group('Manual-copy auto-matching & organizing', () {
    final catalog = [
      const AnimeMatchCandidate(
        animeId: 'frieren-s1',
        title: '葬送的芙莉莲',
        titleJa: '葬送のフリーレン',
        aliases: ['Sousou no Frieren', 'Frieren: Beyond Journey\'s End'],
        seasonLabel: 'Season 1',
        seasonOrdinal: 1,
        year: 2023,
        quarter: 4,
        startEpisode: 1,
        endEpisode: 28,
      ),
      const AnimeMatchCandidate(
        animeId: 'frieren-s2',
        title: '葬送的芙莉莲',
        titleJa: '葬送のフリーレン 第2期',
        aliases: ['Sousou no Frieren Season 2', 'Frieren S2'],
        seasonLabel: 'Season 2',
        seasonOrdinal: 2,
        year: 2026,
        quarter: 1,
        startEpisode: 1,
        endEpisode: 12,
        resourceOffset: -28,
      ),
      const AnimeMatchCandidate(
        animeId: 'bocchi',
        title: '孤独摇滚！',
        titleJa: 'ぼっち・ざ・ろっく！',
        aliases: ['Bocchi the Rock'],
        year: 2022,
        quarter: 4,
        startEpisode: 1,
        endEpisode: 12,
      ),
    ];

    test('matches fansub filenames, seasons, parent folders, and skips PVs', () {
      final proposals = matchLocalMediaFiles(
        files: const [
          ScannedMediaFile(
            relativePath:
                'Inbox/[LoliHouse] Sousou no Frieren S02E04 [1080p][HEVC].mkv',
            fileName: '[LoliHouse] Sousou no Frieren S02E04 [1080p][HEVC].mkv',
            sizeBytes: 500000000,
          ),
          ScannedMediaFile(
            relativePath:
                'Inbox/[LoliHouse] Sousou no Frieren S02E04 [1080p][HEVC].sc.ass',
            fileName:
                '[LoliHouse] Sousou no Frieren S02E04 [1080p][HEVC].sc.ass',
            sizeBytes: 85000,
          ),
          ScannedMediaFile(
            relativePath: '孤独摇滚！/07.mkv',
            fileName: '07.mkv',
            sizeBytes: 400000000,
          ),
          ScannedMediaFile(
            relativePath: 'Inbox/[Sub] Bocchi the Rock NCOP1 [1080p].mkv',
            fileName: '[Sub] Bocchi the Rock NCOP1 [1080p].mkv',
            sizeBytes: 50000000,
          ),
          ScannedMediaFile(
            relativePath: 'Inbox/Completely Unknown Show - 01.mkv',
            fileName: 'Completely Unknown Show - 01.mkv',
            sizeBytes: 100000000,
          ),
        ],
        catalog: catalog,
        layout: const LibraryLayoutConfig(
          quarterFormat: QuarterFormat.yearSlashQ,
          episodeLayout: EpisodeLayout.episodeFolder,
        ),
      );

      // NCOP1 promo skipped; 3 real videos remain.
      expect(proposals.length, 3);

      final frierenS2 = proposals.firstWhere(
        (p0) => p0.fileName.contains('S02E04'),
      );
      expect(frierenS2.confidence, MatchConfidence.high);
      expect(frierenS2.animeId, 'frieren-s2');
      expect(frierenS2.episode, 4);
      expect(frierenS2.sidecarSubtitles.length, 1);
      expect(
        frierenS2.plannedRelativePath,
        '2026/Q1/葬送的芙莉莲/Season 2/E04/[LoliHouse] Sousou no Frieren S02E04 [1080p][HEVC].mkv',
      );

      final bocchi = proposals.firstWhere((p0) => p0.fileName == '07.mkv');
      expect(bocchi.confidence, MatchConfidence.high);
      expect(bocchi.animeId, 'bocchi');
      expect(bocchi.episode, 7);
      expect(bocchi.plannedRelativePath, '2022/Q4/孤独摇滚！/E07/07.mkv');

      final unknown = proposals.firstWhere(
        (p0) => p0.fileName.contains('Unknown'),
      );
      expect(unknown.confidence, MatchConfidence.unmatched);
      expect(unknown.animeId, isNull);
    });

    test('moves manually copied files + subtitles or links in place', () async {
      final tmp = await Directory.systemTemp.createTemp('myapps_dl_scan_');
      addTearDown(() => tmp.delete(recursive: true));

      final stateDir = Directory(p.join(tmp.path, 'state'));
      final stagingDir = Directory(p.join(tmp.path, 'staging'));
      final libDir = Directory(p.join(tmp.path, 'library'));
      await Directory(p.join(libDir.path, 'Drop')).create(recursive: true);

      final vid = File(
        p.join(libDir.path, 'Drop', '[Sub] Bocchi the Rock - 02 [1080p].mkv'),
      );
      final sub = File(
        p.join(
          libDir.path,
          'Drop',
          '[Sub] Bocchi the Rock - 02 [1080p].sc.ass',
        ),
      );
      await vid.writeAsString('video-bytes');
      await sub.writeAsString('ass-bytes');

      final fs = LocalDirectoryFilesystem(libDir);
      final manager = DownloadManager(
        stateDir: stateDir,
        stagingRoot: stagingDir,
        filesystem: fs,
        layout: const LibraryLayoutConfig(
          quarterFormat: QuarterFormat.yearQ,
          episodeLayout: EpisodeLayout.flatPrefixed,
        ),
      );
      await manager.initialize();
      addTearDown(manager.dispose);

      final proposals = await manager.scanForMatches(catalog);
      expect(proposals.length, 1);
      expect(proposals.single.confidence, MatchConfidence.high);

      // Organize & move (with flatPrefixed subtitle alignment).
      final entries = await manager.applyOrganizeProposals(
        proposals,
        catalog: catalog,
        moveFiles: true,
      );
      expect(entries.length, 1);
      final entry = entries.single;
      expect(
        entry.media.relativePath,
        '2022Q4/孤独摇滚！/E02 - [Sub] Bocchi the Rock - 02 [1080p].mkv',
      );
      expect(entry.media.subtitles.length, 1);
      expect(
        entry.media.subtitles.single.relativePath,
        '2022Q4/孤独摇滚！/E02 - [Sub] Bocchi the Rock - 02 [1080p].sc.ass',
      );
      expect(await vid.exists(), isFalse);
      expect(await sub.exists(), isFalse);
      expect(await fs.exists(entry.media.relativePath), isTrue);
      expect(
        await fs.exists(entry.media.subtitles.single.relativePath),
        isTrue,
      );

      // Re-scanning now sees alreadyOrganized & alreadyIndexed.
      final rescan = await manager.scanForMatches(catalog);
      expect(rescan.single.alreadyOrganized, isTrue);
      expect(rescan.single.alreadyIndexed, isTrue);

      // Link-in-place test: drop another file and link without moving.
      final keepFile = File(p.join(libDir.path, 'Keep', '孤独摇滚！', '03.mkv'));
      await keepFile.parent.create(recursive: true);
      await keepFile.writeAsString('ep3-bytes');
      final proposals2 = (await manager.scanForMatches(
        catalog,
      )).where((p0) => !p0.alreadyIndexed).toList();
      expect(proposals2.length, 1);
      final linked = await manager.applyOrganizeProposals(
        proposals2,
        catalog: catalog,
        moveFiles: false,
      );
      expect(linked.single.origin, LocalMediaOrigin.linkedInPlace);
      expect(linked.single.managedCopy, isFalse);
      expect(await keepFile.exists(), isTrue);

      // Unlinking with deleteFiles: false leaves user's file intact.
      await manager.deleteEntry(linked.single.id, deleteFiles: false);
      expect(await keepFile.exists(), isTrue);
    });
  });

  group('Aria2 RPC magnet followedBy, organization & crash recovery', () {
    test(
      'follows magnet metadata GID -> payload GID, organizes, exports, cleans up, and recovers after restart',
      () async {
        final tmp = await Directory.systemTemp.createTemp('myapps_dl_aria2_');
        addTearDown(() => tmp.delete(recursive: true));

        final stateDir = Directory(p.join(tmp.path, 'state'));
        final stagingDir = Directory(p.join(tmp.path, 'staging'));
        final libDir = Directory(p.join(tmp.path, 'library'));
        final exportDir = Directory(p.join(tmp.path, 'export'));

        const secret = 'test-secret-token';
        final fakeAria2 = _FakeAria2Server(secret: secret);
        final port = await fakeAria2.start();
        addTearDown(fakeAria2.close);

        final rpc = Aria2RpcClient(
          endpoint: Uri.parse('http://127.0.0.1:$port/jsonrpc'),
          secret: secret,
        );
        addTearDown(rpc.close);
        expect(await rpc.getVersion(), '1.37.0');

        final fs = LocalDirectoryFilesystem(libDir);
        final manager = DownloadManager(
          stateDir: stateDir,
          stagingRoot: stagingDir,
          filesystem: fs,
          aria2: rpc,
          pollInterval: const Duration(hours: 1), // Driven via pollOnce().
        );
        await manager.initialize();

        final task = await manager.enqueue(
          const DownloadEnqueueRequest(
            uri: 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567',
            kind: DownloadTargetKind.magnet,
            title: '[Sub] Frieren - 01 [1080p]',
            releaseKey: 'rel-1',
            anime: DownloadAnimeHint(
              animeId: 'frieren',
              title: 'Frieren',
              year: 2026,
              quarter: 1,
              episode: 1,
            ),
          ),
        );
        expect(task.gid, 'gid-1');

        // Duplicate magnet returns the exact same task.
        final dup = await manager.enqueue(
          const DownloadEnqueueRequest(
            uri: 'magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567',
            kind: DownloadTargetKind.magnet,
            title: 'dup',
          ),
        );
        expect(dup.id, task.id);

        // Transition GID #1 (metadata) -> GID #2 (payload downloading).
        fakeAria2.setStatus('gid-1', {
          'gid': 'gid-1',
          'status': 'complete',
          'followedBy': ['gid-2'],
          'totalLength': '1000',
          'completedLength': '1000',
        });
        fakeAria2.setStatus('gid-2', {
          'gid': 'gid-2',
          'status': 'active',
          'totalLength': '1000000',
          'completedLength': '500000',
          'downloadSpeed': '125000',
          'connections': '8',
          'numSeeders': '3',
        });

        await manager.pollOnce();
        final mid = manager.snapshot.tasks.first;
        expect(mid.gid, 'gid-2');
        expect(mid.status, DownloadTaskStatus.downloading);
        expect(mid.progress, closeTo(0.5, 1e-6));

        // Write real files into staging and complete GID #2.
        final stagedVid = File(
          p.join(task.stagingDir!, '[Sub] Frieren - 01 [1080p].mkv'),
        );
        final stagedSub = File(
          p.join(task.stagingDir!, '[Sub] Frieren - 01 [1080p].chs.ass'),
        );
        await stagedVid.writeAsString('mkv-content');
        await stagedSub.writeAsString('subtitle-content');
        fakeAria2.setStatus('gid-2', {
          'gid': 'gid-2',
          'status': 'complete',
          'totalLength': '1000000',
          'completedLength': '1000000',
        });

        await manager.pollOnce();
        final done = manager.snapshot.tasks.first;
        expect(done.status, DownloadTaskStatus.completed);
        expect(done.outputs.length, 1);
        expect(
          done.outputs.single.relativePath,
          '2026/Q1/Frieren/E01/[Sub] Frieren - 01 [1080p].mkv',
        );
        expect(done.outputs.single.subtitles.length, 1);
        expect(done.outputs.single.subtitles.single.language, 'zh-Hans');
        expect(await Directory(task.stagingDir!).exists(), isFalse);

        // Export managed copy + subtitles cleanly.
        final libEntry = manager.snapshot
            .entriesForEpisode('frieren', 1)
            .single;
        final exported = await manager.exportEntryToDirectory(
          libEntry.id,
          exportDir.path,
        );
        expect(await exported.exists(), isTrue);
        expect(
          await File(
            p.join(exportDir.path, '[Sub] Frieren - 01 [1080p].chs.ass'),
          ).exists(),
          isTrue,
        );

        // Enqueue a second magnet, simulate daemon wipe/restart, and verify recovery.
        final task2 = await manager.enqueue(
          const DownloadEnqueueRequest(
            uri: 'magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            kind: DownloadTargetKind.magnet,
            title: '[Sub] Frieren - 02',
            anime: DownloadAnimeHint(
              animeId: 'frieren',
              title: 'Frieren',
              year: 2026,
              quarter: 1,
              episode: 2,
            ),
          ),
        );
        await manager.dispose();

        // Simulate aria2 daemon restart with empty memory (lost GID!).
        fakeAria2.clearAll();

        // Create an orphan staging directory to test cleanupOrphanStaging.
        final orphanDir = Directory(p.join(stagingDir.path, 'stale_orphan'));
        await orphanDir.create(recursive: true);

        final recovered = DownloadManager(
          stateDir: stateDir,
          stagingRoot: stagingDir,
          filesystem: fs,
          aria2: rpc,
          pollInterval: const Duration(hours: 1),
        );
        await recovered.initialize();
        addTearDown(recovered.dispose);

        // Library entry survived restart; task2 was automatically re-submitted with a fresh GID.
        expect(recovered.snapshot.entriesForEpisode('frieren', 1).length, 1);
        final recTask2 = recovered.snapshot.tasks.firstWhere(
          (t) => t.id == task2.id,
        );
        expect(recTask2.status, DownloadTaskStatus.queued);
        expect(recTask2.gid, isNotNull);
        expect(recTask2.gid, isNot(task2.gid));

        // Cleanup deletes orphan staging but spares task2's active staging dir.
        expect(await recovered.cleanupOrphanStaging(), 1);
        expect(await orphanDir.exists(), isFalse);
        expect(await Directory(recTask2.stagingDir!).exists(), isTrue);

        // Deleting managed entry cleans both video and subtitle + empty parents.
        expect(
          await recovered.deleteEntry(libEntry.id, deleteFiles: true),
          isTrue,
        );
        expect(await fs.exists(libEntry.media.relativePath), isFalse);
        expect(
          await fs.exists(libEntry.media.subtitles.single.relativePath),
          isFalse,
        );
      },
    );
  });

  group('Pure-Dart HTTP resumable download & traversal safety', () {
    test(
      'downloads direct HTTP media with Range resume and blocks path traversal',
      () async {
        final tmp = await Directory.systemTemp.createTemp('myapps_dl_http_');
        addTearDown(() => tmp.delete(recursive: true));

        final payload = List<int>.generate(128 * 1024, (i) => i % 251);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        var rangeSeen = false;
        server.listen((req) async {
          final range = req.headers.value(HttpHeaders.rangeHeader);
          if (range != null && range.startsWith('bytes=')) {
            final start = int.parse(range.substring(6).split('-').first);
            rangeSeen = true;
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.contentLength = payload.length - start;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-${payload.length - 1}/${payload.length}',
            );
            req.response.add(payload.sublist(start));
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentLength = payload.length;
          req.response.add(payload);
          await req.response.close();
        });

        final libDir = Directory(p.join(tmp.path, 'lib'));
        final stagingDir = Directory(p.join(tmp.path, 'staging'));
        final stateDir = Directory(p.join(tmp.path, 'state'));
        final fs = LocalDirectoryFilesystem(libDir);

        // Pre-seed a half-downloaded `.part` file to verify Range resume cleanly.
        final manager = DownloadManager(
          stateDir: stateDir,
          stagingRoot: stagingDir,
          filesystem: fs,
          idGenerator: () => 'http-task-1',
        );
        await manager.initialize();
        addTearDown(manager.dispose);

        final prePart = File(
          p.join(stagingDir.path, 'http-task-1', 'episode05.mp4.part'),
        );
        await prePart.parent.create(recursive: true);
        await prePart.writeAsBytes(payload.sublist(0, 4096));

        final doneCompleter = Completer<DownloadManagerState>();
        final sub = manager.updates.listen((s) {
          final t = s.tasks.where((x) => x.id == 'http-task-1').firstOrNull;
          if (t != null &&
              t.status == DownloadTaskStatus.completed &&
              !doneCompleter.isCompleted) {
            doneCompleter.complete(s);
          }
        });
        addTearDown(sub.cancel);

        await manager.enqueue(
          DownloadEnqueueRequest(
            uri: 'http://127.0.0.1:${server.port}/episode05.mp4',
            kind: DownloadTargetKind.http,
            title: 'Episode 5',
            anime: const DownloadAnimeHint(
              animeId: 'test-anime',
              title: 'Test Anime',
              year: 2026,
              quarter: 2,
              episode: 5,
            ),
          ),
        );

        final finalState = await doneCompleter.future.timeout(
          const Duration(seconds: 5),
        );
        expect(rangeSeen, isTrue);
        final entry = finalState.entriesForEpisode('test-anime', 5).single;
        final localPath = fs.resolveDirectLocalPath(entry.media.relativePath)!;
        expect(await File(localPath).readAsBytes(), payload);

        // Path traversal safety check.
        expect(await fs.exists('../escape.mkv'), isFalse);
        expect(fs.resolveDirectLocalPath('../../etc/passwd'), isNull);
      },
    );
  });

  group('Batch torrents, subtitle refresh, pause/resume & pruning', () {
    test(
      'organizes a multi-episode batch download into individual episode folders and picks up late subtitles',
      () async {
        final tmp = await Directory.systemTemp.createTemp('myapps_dl_batch_');
        addTearDown(() => tmp.delete(recursive: true));

        final stateDir = Directory(p.join(tmp.path, 'state'));
        final stagingDir = Directory(p.join(tmp.path, 'staging'));
        final libDir = Directory(p.join(tmp.path, 'library'));

        final fakeAria2 = _FakeAria2Server(secret: 'sec');
        final port = await fakeAria2.start();
        addTearDown(fakeAria2.close);

        final rpc = Aria2RpcClient(
          endpoint: Uri.parse('http://127.0.0.1:$port/jsonrpc'),
          secret: 'sec',
        );
        addTearDown(rpc.close);

        final fs = LocalDirectoryFilesystem(libDir);
        final manager = DownloadManager(
          stateDir: stateDir,
          stagingRoot: stagingDir,
          filesystem: fs,
          aria2: rpc,
          pollInterval: const Duration(hours: 1),
        );
        await manager.initialize();
        addTearDown(manager.dispose);

        final task = await manager.enqueue(
          const DownloadEnqueueRequest(
            uri: 'magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
            kind: DownloadTargetKind.magnet,
            title: '[Batch] Frieren 01-02',
            anime: DownloadAnimeHint(
              animeId: 'frieren',
              title: 'Frieren',
              year: 2026,
              quarter: 1,
            ),
          ),
        );

        // Pause and resume after aria2 forgets GID.
        await manager.pause(task.id);
        expect(manager.snapshot.tasks.first.status, DownloadTaskStatus.paused);
        fakeAria2.clearAll();
        await manager.resume(task.id);
        final resumed = manager.snapshot.tasks.first;
        expect(resumed.status, DownloadTaskStatus.downloading);
        expect(resumed.gid, isNotNull);

        // Write 2 episodes + 1 subtitle inside a nested batch subfolder in staging.
        final packDir = Directory(p.join(resumed.stagingDir!, 'Pack'));
        await packDir.create(recursive: true);
        await File(
          p.join(packDir.path, 'Frieren - 01 [1080p].mkv'),
        ).writeAsString('ep1');
        await File(
          p.join(packDir.path, 'Frieren - 01 [1080p].sc.ass'),
        ).writeAsString('sub1');
        await File(
          p.join(packDir.path, 'Frieren - 02 [1080p].mkv'),
        ).writeAsString('ep2');

        fakeAria2.setStatus(resumed.gid!, {
          'gid': resumed.gid!,
          'status': 'complete',
          'totalLength': '2000',
          'completedLength': '2000',
        });
        await manager.pollOnce();

        final ep1 = manager.snapshot.entriesForEpisode('frieren', 1).single;
        final ep2 = manager.snapshot.entriesForEpisode('frieren', 2).single;
        expect(
          ep1.media.relativePath,
          '2026/Q1/Frieren/E01/Frieren - 01 [1080p].mkv',
        );
        expect(ep1.media.subtitles.length, 1);
        expect(
          ep2.media.relativePath,
          '2026/Q1/Frieren/E02/Frieren - 02 [1080p].mkv',
        );
        expect(ep2.media.subtitles, isEmpty);

        // User drops a subtitle next to ep2 later; refreshEntrySubtitles discovers it!
        final ep2Path = fs.resolveDirectLocalPath(ep2.media.relativePath)!;
        await File(
          p.join(p.dirname(ep2Path), 'Frieren - 02 [1080p].jp.srt'),
        ).writeAsString('late-sub');
        final refreshed = await manager.refreshEntrySubtitles(ep2.id);
        expect(refreshed?.media.subtitles.length, 1);
        expect(refreshed?.media.subtitles.single.language, 'ja');

        // Externally deleting ep1 causes pruneMissingEntries to drop it cleanly.
        await File(fs.resolveDirectLocalPath(ep1.media.relativePath)!).delete();
        expect(await manager.pruneMissingEntries(), 1);
        expect(manager.snapshot.entriesForEpisode('frieren', 1), isEmpty);
        expect(manager.snapshot.entriesForEpisode('frieren', 2).length, 1);
      },
    );
  });

  group('Portable per-library DB, incremental scan & multi-library hub', () {
    test(
      'writes .myanime_index.json inside each library root, enables zero-scan pickup on another device, and runs incremental diffs',
      () async {
        final tmp = await Directory.systemTemp.createTemp('myapps_dl_hub_');
        addTearDown(() => tmp.delete(recursive: true));

        final localRoot = Directory(p.join(tmp.path, 'local_lib'));
        final smbRoot = Directory(p.join(tmp.path, 'simulated_nas'));
        final deviceACache = Directory(p.join(tmp.path, 'cache_a'));
        final deviceBCache = Directory(p.join(tmp.path, 'cache_b'));

        await Directory(p.join(localRoot.path, 'Drop')).create(recursive: true);
        await Directory(p.join(smbRoot.path, 'Inbox')).create(recursive: true);

        await File(
          p.join(localRoot.path, 'Drop', '[Sub] Frieren - 01 [1080p].mkv'),
        ).writeAsString('local-ep1');
        await File(
          p.join(smbRoot.path, 'Inbox', '[Sub] Frieren - 02 [1080p].mkv'),
        ).writeAsString('nas-ep2');
        await File(
          p.join(smbRoot.path, 'Inbox', '[Sub] Frieren - 02 [1080p].sc.ass'),
        ).writeAsString('nas-ep2-sub');

        final catalog = [
          const AnimeMatchCandidate(
            animeId: 'frieren',
            title: 'Frieren',
            year: 2026,
            quarter: 1,
            startEpisode: 1,
            endEpisode: 12,
          ),
        ];

        final localProfile = MediaLibraryProfile(
          id: 'local_1',
          name: 'Local',
          kind: MediaLibraryKind.local,
          localPath: localRoot.path,
          updatedAt: DateTime.utc(2026, 1, 1),
        );
        final smbProfile = MediaLibraryProfile(
          id: 'smb_nas_1',
          name: 'Living Room NAS',
          kind: MediaLibraryKind.smb,
          smb: const SmbSourceConfig(host: '192.168.1.10', share: 'Anime'),
          updatedAt: DateTime.utc(2026, 1, 1),
        );

        // Device A mounts both local + SMB library, scans & organizes both.
        final hubA = MediaLibraryHub(mirrorCacheDir: deviceACache);
        await hubA.mount(
          profile: localProfile,
          filesystem: LocalDirectoryFilesystem(localRoot),
        );
        await hubA.mount(
          profile: smbProfile,
          filesystem: LocalDirectoryFilesystem(smbRoot),
        );

        final scanLocal = await hubA.scanLibraryIncremental(
          libraryId: 'local_1',
          catalog: catalog,
        );
        expect(scanLocal.proposals.length, 1);
        expect(scanLocal.skippedUnchangedCount, 0);
        await hubA.applyProposals(
          libraryId: 'local_1',
          proposals: scanLocal.proposals,
          catalog: catalog,
          moveFiles: true,
        );

        final scanSmb = await hubA.scanLibraryIncremental(
          libraryId: 'smb_nas_1',
          catalog: catalog,
        );
        expect(scanSmb.proposals.length, 1);
        await hubA.applyProposals(
          libraryId: 'smb_nas_1',
          proposals: scanSmb.proposals,
          catalog: catalog,
          moveFiles: true,
        );

        // Verify portable `.myanime_index.db` (real SQLite 3) lives inside the NAS root itself!
        final nasIndexFile = File(p.join(smbRoot.path, libraryIndexDbFileName));
        expect(await nasIndexFile.exists(), isTrue);
        expect(
          LibraryIndexDb.isSqliteHeader(await nasIndexFile.readAsBytes()),
          isTrue,
        );
        final inspectDb = sqlite3.open(nasIndexFile.path, mode: OpenMode.readOnly);
        try {
          expect(
            inspectDb.select('SELECT COUNT(*) AS c FROM media_entries').single['c'],
            1,
          );
          expect(
            inspectDb.select('SELECT COUNT(*) AS c FROM media_subtitles').single['c'],
            1,
          );
          expect(
            inspectDb.select('PRAGMA user_version').single.values.first,
            libraryIndexSchemaVersion,
          );
        } finally {
          inspectDb.close();
        }

        // Aggregated O(1) query returns local ep1 first, then NAS ep2.
        final allFrieren = hubA.entriesForAnime('frieren');
        expect(allFrieren.length, 2);
        expect(allFrieren[0].libraryId, 'local_1');
        expect(allFrieren[0].episode, 1);
        expect(allFrieren[1].libraryId, 'smb_nas_1');
        expect(allFrieren[1].episode, 2);
        expect(allFrieren[1].media.subtitles.length, 1);

        // Device B mounts the SAME NAS share with an empty mirror cache:
        // picks up ep2 + sidecar subtitle in 1 file read with ZERO folder scanning!
        final hubB = MediaLibraryHub(mirrorCacheDir: deviceBCache);
        await hubB.mount(
          profile: smbProfile,
          filesystem: LocalDirectoryFilesystem(smbRoot),
        );
        expect(hubB.entriesForEpisode('frieren', 2).length, 1);
        expect(
          hubB.entriesForEpisode('frieren', 2).single.media.subtitles.length,
          1,
        );

        // Second incremental scan on NAS skips unchanged ep2 and only matches newly dropped ep3!
        await Directory(p.join(smbRoot.path, 'Inbox')).create(recursive: true);
        await File(
          p.join(smbRoot.path, 'Inbox', '[Sub] Frieren - 03 [1080p].mkv'),
        ).writeAsString('nas-ep3');
        final incScan = await hubB.scanLibraryIncremental(
          libraryId: 'smb_nas_1',
          catalog: catalog,
        );
        expect(incScan.skippedUnchangedCount, 1);
        expect(incScan.proposals.length, 1);
        expect(incScan.proposals.single.episode, 3);

        // Portable playback progress travels with `.myanime_index.json` to other devices.
        final ep2OnA = hubA.entriesForEpisode('frieren', 2).single;
        await hubA.updateEntryPlaybackProgress(
          ep2OnA,
          positionMs: 420000,
          durationMs: 1440000,
          playedAt: DateTime.utc(2026, 2, 1, 10, 0),
        );
        await hubB.refreshAllPortableIndexes();
        final ep2OnB = hubB.entriesForEpisode('frieren', 2).single;
        expect(ep2OnB.hasPlaybackProgress, isTrue);
        expect(ep2OnB.lastPositionMs, 420000);
        expect(ep2OnB.durationMs, 1440000);

        await hubA.updateEntryPlaybackProgress(ep2OnA, clear: true);
        await hubB.refreshAllPortableIndexes();
        expect(
          hubB.entriesForEpisode('frieren', 2).single.hasPlaybackProgress,
          isFalse,
        );

        // Removing backing file makes `pruneMissingEntries` prune only missing entries.
        final ep1OnA = hubA.entriesForEpisode('frieren', 1).single;
        await File(
          p.join(localRoot.path, ep1OnA.media.relativePath),
        ).delete();
        expect(await hubA.pruneMissingEntries(libraryId: 'local_1'), 1);
        expect(hubA.entriesForEpisode('frieren', 1), isEmpty);
        expect(hubA.entriesForEpisode('frieren', 2).length, 1);
      },
    );

    test(
      'manageInternalLibrary=false keeps DownloadManager._library empty and reports live transfer progress during organizing',
      () async {
        final tmp = await Directory.systemTemp.createTemp('myapps_dl_xfer_');
        addTearDown(() => tmp.delete(recursive: true));

        final stateDir = Directory(p.join(tmp.path, 'state'));
        final stagingDir = Directory(p.join(tmp.path, 'staging'));
        final smbRoot = Directory(p.join(tmp.path, 'smb_root'));
        final cacheDir = Directory(p.join(tmp.path, 'cache'));

        final fakeAria2 = _FakeAria2Server(secret: 'sec');
        final port = await fakeAria2.start();
        addTearDown(fakeAria2.close);

        final rpc = Aria2RpcClient(
          endpoint: Uri.parse('http://127.0.0.1:$port/jsonrpc'),
          secret: 'sec',
        );
        addTearDown(rpc.close);

        final smbFs = LocalDirectoryFilesystem(smbRoot);
        final hub = MediaLibraryHub(mirrorCacheDir: cacheDir);
        await hub.mount(
          profile: MediaLibraryProfile(
            id: 'smb_mac',
            name: 'Mac mini (2024)',
            kind: MediaLibraryKind.smb,
            smb: const SmbSourceConfig(host: '192.168.1.2', share: 'Anime'),
            updatedAt: DateTime.utc(2026, 1, 1),
          ),
          filesystem: smbFs,
        );

        final progressFs = _ProgressTrackingFilesystem(smbFs);
        final observedOrganizingProgress = <double?>[];
        final manager = DownloadManager(
          stateDir: stateDir,
          stagingRoot: stagingDir,
          filesystem: progressFs,
          targetLibraryId: 'smb_mac',
          targetLibraryName: 'Mac mini (2024)',
          manageInternalLibrary: false,
          aria2: rpc,
          pollInterval: const Duration(hours: 1),
          onEntryOrganized: (entry) async {
            await hub.recordEntry(entry.libraryId, entry);
          },
        );
        await manager.initialize();
        addTearDown(manager.dispose);

        final sub = manager.updates.listen((snap) {
          for (final t in snap.tasks) {
            if (t.status == DownloadTaskStatus.organizing) {
              observedOrganizingProgress.add(t.progress);
            }
          }
        });
        addTearDown(sub.cancel);

        final task = await manager.enqueue(
          const DownloadEnqueueRequest(
            uri: 'magnet:?xt=urn:btih:cccccccccccccccccccccccccccccccccccccccc',
            kind: DownloadTargetKind.magnet,
            title: '[Sub] Show - 09',
            anime: DownloadAnimeHint(
              animeId: 'show_1',
              title: 'Show',
              year: 2026,
              quarter: 2,
              episode: 9,
            ),
          ),
        );

        final payload = List<int>.filled(600 * 1024, 42);
        await File(
          p.join(task.stagingDir!, '[Sub] Show - 09.mkv'),
        ).writeAsBytes(payload);
        fakeAria2.setStatus(task.gid!, {
          'gid': task.gid!,
          'status': 'complete',
          'totalLength': '${payload.length}',
          'completedLength': '${payload.length}',
        });

        await manager.pollOnce();

        // Zero phantom entries inside DownloadManager._library; 1 properly tagged entry in SMB hub!
        expect(manager.snapshot.library, isEmpty);
        expect(hub.allEntries().length, 1);
        final smbEntry = hub.allEntries().single;
        expect(smbEntry.libraryId, 'smb_mac');
        expect(smbEntry.libraryName, 'Mac mini (2024)');
        expect(observedOrganizingProgress.whereType<double>(), isNotEmpty);
        expect(
          observedOrganizingProgress.whereType<double>().any((v) => v > 0 && v < 1),
          isTrue,
        );
        expect(manager.snapshot.tasks.single.targetLibraryId, 'smb_mac');
        expect(
          manager.snapshot.tasks.single.targetLibraryName,
          'Mac mini (2024)',
        );
        expect(
          manager.snapshot.tasks.single.transferTotalBytes,
          payload.length,
        );
        expect(
          manager.snapshot.tasks.single.transferCompletedBytes,
          payload.length,
        );

        // Verify LocalDirectoryFilesystem.copyOut reports progress too.
        final copyProgress = <int>[];
        final outPath = p.join(tmp.path, 'copied_out.mkv');
        await smbFs.copyOut(
          smbEntry.media.relativePath,
          outPath,
          onProgress: (done, total) => copyProgress.add(done),
        );
        expect(copyProgress, isNotEmpty);
        expect(copyProgress.last, payload.length);

        // Enqueue a second still-active task, then verify `clearCompletedTasks()`
        // clears only completed tasks without touching active tasks or library media files.
        final activeTask = await manager.enqueue(
          const DownloadEnqueueRequest(
            uri: 'magnet:?xt=urn:btih:dddddddddddddddddddddddddddddddddddddddd',
            kind: DownloadTargetKind.magnet,
            title: '[Sub] Show - 10',
          ),
        );
        expect(manager.snapshot.tasks.length, 2);
        final cleared = await manager.clearCompletedTasks();
        expect(cleared, 1);
        expect(manager.snapshot.tasks.map((t) => t.id).toList(), [
          activeTask.id,
        ]);
        // Library entry and backing file remain completely untouched.
        expect(hub.allEntries().length, 1);
        expect(await smbFs.exists(smbEntry.media.relativePath), isTrue);
        expect(await manager.clearCompletedTasks(), 0);
      },
    );

    test(
      'auto-migrates legacy .myanime_index.json and local mirror JSON into real SQLite .db on writable, read-only, and mixed-device libraries',
      () async {
        final tmp = await Directory.systemTemp.createTemp('myapps_dl_mig_');
        addTearDown(() => tmp.delete(recursive: true));

        final libRoot = Directory(p.join(tmp.path, 'writable_lib'))
          ..createSync(recursive: true);
        final roRoot = Directory(p.join(tmp.path, 'readonly_lib'))
          ..createSync(recursive: true);
        final cacheDir = Directory(p.join(tmp.path, 'cache'))
          ..createSync(recursive: true);

        final legacyEntry = LocalLibraryEntry(
          id: 'legacy_1',
          libraryId: 'local_1',
          libraryName: 'Local',
          animeId: 'frieren',
          animeTitle: '葬送的芙莉莲',
          episode: 4,
          media: const LocalMediaFile(
            relativePath: '2026/Q1/葬送的芙莉莲/E04/ep04.mkv',
            fileName: 'ep04.mkv',
            sizeBytes: 512000,
            episode: 4,
            subtitles: [
              LocalSubtitleFile(
                relativePath: '2026/Q1/葬送的芙莉莲/E04/ep04.sc.ass',
                fileName: 'ep04.sc.ass',
                language: 'zh-Hans',
                label: '简体中文 (ASS)',
                sizeBytes: 32000,
              ),
            ],
          ),
          origin: LocalMediaOrigin.downloaded,
          managedCopy: true,
          taskId: 't_old',
          releaseKey: 'rk_4',
          addedAt: DateTime.utc(2026, 3, 1, 12, 0),
          lastPositionMs: 360000,
          durationMs: 1440000,
          lastPlayedAt: DateTime.utc(2026, 3, 2, 8, 30),
        );

        final legacyJsonPayload = jsonEncode({
          'version': 1,
          'libraryName': 'Local',
          'updatedAt': '2026-03-02T08:30:00.000Z',
          'entries': [legacyEntry.toJson()],
          'fingerprints': {
            '2026/q1/葬送的芙莉莲/e04/ep04.mkv': {
              'sizeBytes': 512000,
              'modifiedAtMs': 1772400000000,
            },
          },
        });

        // 1. Writable library has legacy `.myanime_index.json` + legacy local mirror `.json`.
        final legacyRootJson = File(p.join(libRoot.path, libraryIndexFileName));
        await legacyRootJson.writeAsString(legacyJsonPayload);
        final legacyMirrorJson = LibraryIndexDb.legacyMirrorFileFor(
          cacheDir,
          'local_1',
        );
        await legacyMirrorJson.writeAsString(legacyJsonPayload);

        final hub = MediaLibraryHub(mirrorCacheDir: cacheDir);
        final mounted = await hub.mount(
          profile: MediaLibraryProfile(
            id: 'local_1',
            name: 'Local',
            kind: MediaLibraryKind.local,
            localPath: libRoot.path,
            updatedAt: DateTime.utc(2026, 3, 2),
          ),
          filesystem: LocalDirectoryFilesystem(libRoot),
        );

        // Migration converted root + mirror JSON to SQLite `.db` and cleaned up both legacy JSON files!
        expect(mounted.indexDb.migratedFromLegacyJson, isTrue);
        final rootDbFile = File(p.join(libRoot.path, libraryIndexDbFileName));
        final mirrorDbFile = LibraryIndexDb.mirrorFileFor(cacheDir, 'local_1');
        expect(await rootDbFile.exists(), isTrue);
        expect(await mirrorDbFile.exists(), isTrue);
        expect(await legacyRootJson.exists(), isFalse);
        expect(await legacyMirrorJson.exists(), isFalse);
        expect(
          LibraryIndexDb.isSqliteHeader(await rootDbFile.readAsBytes()),
          isTrue,
        );

        final restored = hub.entriesForEpisode('frieren', 4).single;
        expect(restored.id, 'legacy_1');
        expect(restored.releaseKey, 'rk_4');
        expect(restored.media.subtitles.length, 1);
        expect(restored.media.subtitles.single.language, 'zh-Hans');
        expect(restored.lastPositionMs, 360000);
        expect(restored.durationMs, 1440000);

        // 2. Mixed-device rolling upgrade: older build writes a newer `.myanime_index.json`.
        final newerEntry = legacyEntry.copyWith(
          lastPositionMs: 720000,
          lastPlayedAt: DateTime.utc(2026, 3, 5, 9, 0),
        );
        await legacyRootJson.writeAsString(
          jsonEncode({
            'version': 1,
            'libraryName': 'Local',
            'updatedAt': '2026-03-05T09:00:00.000Z',
            'entries': [newerEntry.toJson()],
            'fingerprints': {},
          }),
        );
        await hub.refreshAllPortableIndexes();
        expect(hub.entriesForEpisode('frieren', 4).single.lastPositionMs, 720000);
        expect(await legacyRootJson.exists(), isFalse);

        // 3. Corrupted remote `.myanime_index.db` falls back cleanly to local SQLite mirror.
        await rootDbFile.writeAsString('not-a-valid-sqlite-database');
        await hub.refreshAllPortableIndexes();
        expect(hub.entriesForEpisode('frieren', 4).single.lastPositionMs, 720000);

        // 4. Read-only library with legacy `.myanime_index.json`: migrates local mirror, never modifies root.
        final roLegacyJson = File(p.join(roRoot.path, libraryIndexFileName));
        await roLegacyJson.writeAsString(legacyJsonPayload);
        await hub.mount(
          profile: MediaLibraryProfile(
            id: 'ro_nas',
            name: 'RO NAS',
            kind: MediaLibraryKind.smb,
            smb: const SmbSourceConfig(host: '192.168.1.99', share: 'Archive'),
            readOnly: true,
            updatedAt: DateTime.utc(2026, 3, 2),
          ),
          filesystem: LocalDirectoryFilesystem(roRoot),
        );
        expect(hub.allEntries(libraryId: 'ro_nas').length, 1);
        expect(await roLegacyJson.exists(), isTrue);
        expect(
          await File(p.join(roRoot.path, libraryIndexDbFileName)).exists(),
          isFalse,
        );
        expect(
          await LibraryIndexDb.mirrorFileFor(cacheDir, 'ro_nas').exists(),
          isTrue,
        );
      },
    );
  });
}

class _ProgressTrackingFilesystem implements DownloadFilesystem {
  final LocalDirectoryFilesystem inner;
  _ProgressTrackingFilesystem(this.inner);

  @override
  Future<void> copyOut(
    String relativePath,
    String destinationLocalPath, {
    TransferProgressCallback? onProgress,
  }) => inner.copyOut(relativePath, destinationLocalPath, onProgress: onProgress);

  @override
  Future<bool> deleteFile(String relativePath) => inner.deleteFile(relativePath);

  @override
  Future<bool> exists(String relativePath) => inner.exists(relativePath);

  @override
  Future<int> fileSize(String relativePath) => inner.fileSize(relativePath);

  @override
  Future<String> importLocalFile(
    String localSourcePath,
    String targetRelativeDir,
    String targetFileName, {
    bool moveSource = true,
    TransferProgressCallback? onProgress,
  }) async {
    final len = await File(localSourcePath).length();
    onProgress?.call(len ~/ 2, len);
    return inner.importLocalFile(
      localSourcePath,
      targetRelativeDir,
      targetFileName,
      moveSource: moveSource,
      onProgress: onProgress,
    );
  }

  @override
  Future<List<FsEntry>> listFilesRecursive({String? underRelativeDir}) =>
      inner.listFilesRecursive(underRelativeDir: underRelativeDir);

  @override
  Future<String> moveFile(
    String fromRelativePath,
    String toRelativeDir,
    String toFileName,
  ) => inner.moveFile(fromRelativePath, toRelativeDir, toFileName);

  @override
  Future<String?> readSidecarFile(String fileName) =>
      inner.readSidecarFile(fileName);

  @override
  String? resolveDirectLocalPath(String relativePath) =>
      inner.resolveDirectLocalPath(relativePath);

  @override
  Future<bool> writeSidecarFile(String fileName, String content) =>
      inner.writeSidecarFile(fileName, content);

  @override
  Future<Uint8List?> readSidecarBytes(String fileName) =>
      inner.readSidecarBytes(fileName);

  @override
  Future<bool> writeSidecarBytes(String fileName, Uint8List bytes) =>
      inner.writeSidecarBytes(fileName, bytes);

  @override
  Future<bool> deleteSidecarFile(String fileName) =>
      inner.deleteSidecarFile(fileName);
}

class _FakeAria2Server {
  final String secret;
  HttpServer? _server;
  final Map<String, Map<String, dynamic>> _tasks = {};
  int _seq = 0;

  _FakeAria2Server({required this.secret});

  Future<int> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle);
    return _server!.port;
  }

  void setStatus(String gid, Map<String, dynamic> status) {
    _tasks[gid] = status;
  }

  void clearAll() => _tasks.clear();

  Future<void> close() async => _server?.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final body = await utf8.decoder.bind(req).join();
    final json = jsonDecode(body) as Map<String, dynamic>;
    final id = json['id'];
    final method = json['method'] as String;
    final params = (json['params'] as List?) ?? const [];

    if (params.isEmpty || params.first != 'token:$secret') {
      req.response.statusCode = 400;
      req.response.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': 1, 'message': 'Unauthorized'},
        }),
      );
      await req.response.close();
      return;
    }

    final args = params.sublist(1);
    Object? result;
    switch (method) {
      case 'aria2.getVersion':
        result = {'version': '1.37.0'};
      case 'aria2.addUri':
        final gid = 'gid-${++_seq}';
        final opts = args.length > 1 ? args[1] as Map : const {};
        _tasks[gid] = {
          'gid': gid,
          'status': 'active',
          'dir': opts['dir'] ?? '',
          'totalLength': '0',
          'completedLength': '0',
          'downloadSpeed': '0',
        };
        result = gid;
      case 'aria2.tellStatus':
        final gid = args.first as String;
        final st = _tasks[gid];
        if (st == null) {
          req.response.statusCode = 400;
          req.response.write(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'error': {'code': 1, 'message': 'GID $gid is not found'},
            }),
          );
          await req.response.close();
          return;
        }
        result = st;
      case 'aria2.tellActive':
        result = _tasks.values.where((t) => t['status'] == 'active').toList();
      case 'aria2.tellWaiting':
        result = _tasks.values
            .where((t) => t['status'] == 'waiting' || t['status'] == 'paused')
            .toList();
      case 'aria2.tellStopped':
        result = _tasks.values
            .where(
              (t) =>
                  t['status'] == 'complete' ||
                  t['status'] == 'error' ||
                  t['status'] == 'removed',
            )
            .toList();
      case 'aria2.forcePause':
        final gid = args.first as String;
        _tasks[gid]?['status'] = 'paused';
        result = gid;
      case 'aria2.unpause':
        final gid = args.first as String;
        _tasks[gid]?['status'] = 'active';
        result = gid;
      case 'aria2.forceRemove':
        final gid = args.first as String;
        _tasks[gid]?['status'] = 'removed';
        result = gid;
      case 'aria2.removeDownloadResult':
        _tasks.remove(args.first);
        result = 'OK';
      case 'aria2.saveSession':
        result = 'OK';
      default:
        result = 'OK';
    }

    req.response.statusCode = 200;
    req.response.headers.contentType = ContentType.json;
    req.response.write(
      jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
    );
    await req.response.close();
  }
}
