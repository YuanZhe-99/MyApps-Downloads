/// Persistent download queue, aria2 recovery, post-download media organizer,
/// manual-copy auto-matching/organization, and export/cleanup manager.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'aria2_rpc.dart';
import 'filesystem.dart';
import 'http_backend.dart';
import 'layout.dart';
import 'matcher.dart';
import 'models.dart';
import 'subtitles.dart';

const _prettyJson = JsonEncoder.withIndent('  ');

/// Request payload for starting a new download task.
class DownloadEnqueueRequest {
  final String uri;
  final DownloadTargetKind kind;
  final String title;
  final DownloadAnimeHint? anime;
  final String? releaseKey;
  final String? provider;
  final Map<String, String> httpHeaders;

  /// Purpose: Describe a new magnet, torrent or HTTP(S) download to enqueue.
  /// Inputs: Target `uri`, `kind`, display `title`, optional `anime` placement hint, `releaseKey`, `provider` and session-only `httpHeaders`.
  /// Returns: Immutable `DownloadEnqueueRequest`.
  /// Side effects: None.
  /// Notes: `httpHeaders` are kept in memory only and never written to disk.
  const DownloadEnqueueRequest({
    required this.uri,
    required this.kind,
    required this.title,
    this.anime,
    this.releaseKey,
    this.provider,
    this.httpHeaders = const {},
  });
}

/// Immutable snapshot of all download tasks, local library entries and live speeds.
class DownloadManagerState {
  final List<DownloadTask> tasks;
  final List<LocalLibraryEntry> library;
  final int globalDownloadSpeedBytes;
  final int globalUploadSpeedBytes;

  /// Purpose: Expose an immutable reactive snapshot for UI listeners.
  /// Inputs: Ordered task list, library entry list and aggregate speeds.
  /// Returns: `DownloadManagerState`.
  /// Side effects: None.
  /// Notes: None.
  const DownloadManagerState({
    this.tasks = const [],
    this.library = const [],
    this.globalDownloadSpeedBytes = 0,
    this.globalUploadSpeedBytes = 0,
  });

  /// Number of tasks currently downloading, queued or organizing.
  int get activeTaskCount => tasks.where((t) => t.isActive).length;

  /// Purpose: Look up all locally available media entries for one anime.
  /// Inputs: `animeId`.
  /// Returns: Matching `LocalLibraryEntry` list sorted by episode then filename.
  /// Side effects: None.
  /// Notes: Pure lookup.
  List<LocalLibraryEntry> entriesForAnime(String animeId) {
    final items = library.where((e) => e.animeId == animeId).toList();
    items.sort((a, b) {
      final ea = a.episode ?? (a.isExtra ? 0 : 999999);
      final eb = b.episode ?? (b.isExtra ? 0 : 999999);
      final cmp = ea.compareTo(eb);
      return cmp != 0 ? cmp : a.media.fileName.compareTo(b.media.fileName);
    });
    return items;
  }

  /// Purpose: Look up local media entries matching a specific anime episode.
  /// Inputs: `animeId` and local `episode` number (`0` selects extras).
  /// Returns: Matching `LocalLibraryEntry` list.
  /// Side effects: None.
  /// Notes: Pure lookup.
  List<LocalLibraryEntry> entriesForEpisode(String animeId, int episode) {
    if (episode == 0) {
      return library.where((e) => e.animeId == animeId && e.isExtra).toList();
    }
    return library
        .where(
          (e) => e.animeId == animeId && !e.isExtra && e.episode == episode,
        )
        .toList();
  }

  /// Purpose: Find the most recent task matching an optional `releaseKey` or `uri`.
  /// Inputs: Optional `releaseKey` and `uri`.
  /// Returns: Matching `DownloadTask` or null.
  /// Side effects: None.
  /// Notes: Useful for showing inline progress/play badges on release cards.
  DownloadTask? findTask({String? releaseKey, String? uri}) {
    final normUri = uri?.trim().toLowerCase();
    for (final t in tasks) {
      if (releaseKey != null &&
          releaseKey.isNotEmpty &&
          t.releaseKey == releaseKey) {
        return t;
      }
      if (normUri != null && t.uri.trim().toLowerCase() == normUri) {
        return t;
      }
    }
    return null;
  }
}

/// Core device-local download queue, aria2 recovery coordinator, and local media organizer.
class DownloadManager {
  final Directory stateDir;
  final Directory stagingRoot;
  DownloadFilesystem _filesystem;
  LibraryLayoutConfig _layout;
  String _targetLibraryId;
  String _targetLibraryName;
  final bool _manageInternalLibrary;
  Aria2RpcClient? _aria2;
  bool _isRemoteAria2;
  bool _autoOrganize;
  final HttpDownloadBackend _httpBackend;
  final bool _ownsHttpBackend;
  final Duration pollInterval;
  final bool persistToDisk;
  final Future<void> Function(LocalLibraryEntry entry)? onEntryOrganized;
  final String Function() _idGenerator;
  final DateTime Function() _clock;

  final List<DownloadTask> _tasks = [];
  final List<LocalLibraryEntry> _library = [];
  final Map<String, HttpDownloadHandle> _httpHandles = {};
  final Set<String> _organizingIds = {};
  final StreamController<DownloadManagerState> _controller =
      StreamController<DownloadManagerState>.broadcast();

  Timer? _pollTimer;
  bool _polling = false;
  bool _initialized = false;
  bool _disposed = false;
  Future<void> _persistChain = Future<void>.value();
  int _globalDownSpeed = 0;
  int _globalUpSpeed = 0;

  static int _idCounter = 0;
  static final Random _rng = Random();

  /// Purpose: Create a device-local download manager and media organizer.
  /// Inputs: `stateDir` (device-local JSON state), `stagingRoot` (private in-progress downloads), `filesystem` (organized library destination), `layout`, optional `targetLibraryId`/`targetLibraryName`, `manageInternalLibrary` (`false` when an external `MediaLibraryHub` owns indexes), optional `aria2` RPC client, `isRemoteAria2`, `autoOrganize`, optional `httpBackend`, `pollInterval`, `idGenerator` and `clock`.
  /// Returns: `DownloadManager`.
  /// Side effects: None until `initialize()` is called.
  /// Notes: Keep `stateDir` and `stagingRoot` outside synced/backed-up directories.
  DownloadManager({
    required this.stateDir,
    required this.stagingRoot,
    required DownloadFilesystem filesystem,
    LibraryLayoutConfig layout = const LibraryLayoutConfig(),
    String targetLibraryId = 'local_default',
    String targetLibraryName = '',
    bool manageInternalLibrary = true,
    Aria2RpcClient? aria2,
    bool isRemoteAria2 = false,
    bool autoOrganize = true,
    HttpDownloadBackend? httpBackend,
    this.pollInterval = const Duration(seconds: 1),
    this.persistToDisk = true,
    this.onEntryOrganized,
    String Function()? idGenerator,
    DateTime Function()? clock,
  }) : _filesystem = filesystem,
       _layout = layout,
       _targetLibraryId = targetLibraryId,
       _targetLibraryName = targetLibraryName,
       _manageInternalLibrary = manageInternalLibrary,
       _aria2 = aria2,
       _isRemoteAria2 = isRemoteAria2,
       _autoOrganize = autoOrganize,
       _httpBackend = httpBackend ?? HttpDownloadBackend(),
       _ownsHttpBackend = httpBackend == null,
       _idGenerator = idGenerator ?? _defaultId,
       _clock = clock ?? (() => DateTime.now().toUtc());

  static String _defaultId() {
    final ts = DateTime.now().toUtc().microsecondsSinceEpoch.toRadixString(36);
    final seq = (++_idCounter).toRadixString(36);
    final rand = _rng.nextInt(0xFFFF).toRadixString(36);
    return 'dl_${ts}_${seq}_$rand';
  }

  /// Active destination filesystem.
  DownloadFilesystem get filesystem => _filesystem;

  /// Active directory organization layout.
  LibraryLayoutConfig get layout => _layout;

  /// Active target library id paired with `filesystem`.
  String get targetLibraryId => _targetLibraryId;

  /// Active target library display name paired with `filesystem`.
  String get targetLibraryName => _targetLibraryName;

  /// Whether completed downloads are organized automatically.
  bool get autoOrganize => _autoOrganize;

  /// Whether aria2 is configured as a remote RPC daemon (files stay on remote host).
  bool get isRemoteAria2 => _isRemoteAria2;

  /// Active aria2 RPC client, if configured.
  Aria2RpcClient? get aria2 => _aria2;

  /// Broadcast stream of immutable state snapshots.
  Stream<DownloadManagerState> get updates => _controller.stream;

  /// Current synchronous snapshot.
  DownloadManagerState get snapshot => DownloadManagerState(
    tasks: List.unmodifiable(_tasks),
    library: List.unmodifiable(_library),
    globalDownloadSpeedBytes: _globalDownSpeed,
    globalUploadSpeedBytes: _globalUpSpeed,
  );

  /// Purpose: Update destination filesystem, organization layout, target library metadata, or aria2 RPC attachment at runtime.
  /// Inputs: Optional overrides for `filesystem`, `layout`, `targetLibraryId`, `targetLibraryName`, `aria2` (with `clearAria2`), `isRemoteAria2` and `autoOrganize`.
  /// Returns: None.
  /// Side effects: Rebinds runtime collaborators and adjusts polling state.
  /// Notes: Caller owns closing any previously passed `Aria2RpcClient` if replaced.
  void configure({
    DownloadFilesystem? filesystem,
    LibraryLayoutConfig? layout,
    String? targetLibraryId,
    String? targetLibraryName,
    Aria2RpcClient? aria2,
    bool clearAria2 = false,
    bool? isRemoteAria2,
    bool? autoOrganize,
  }) {
    if (filesystem != null) _filesystem = filesystem;
    if (layout != null) _layout = layout;
    if (targetLibraryId != null) _targetLibraryId = targetLibraryId;
    if (targetLibraryName != null) _targetLibraryName = targetLibraryName;
    if (clearAria2) {
      _aria2 = null;
    } else if (aria2 != null) {
      _aria2 = aria2;
    }
    if (isRemoteAria2 != null) _isRemoteAria2 = isRemoteAria2;
    if (autoOrganize != null) _autoOrganize = autoOrganize;
    _syncPollTimer();
  }

  /// Purpose: Clear legacy internal `_library` entries after migrating to an external `MediaLibraryHub`.
  /// Inputs: None.
  /// Returns: Completion.
  /// Side effects: Empties `_library`, persists `downloads_library.json`, and emits updated snapshot.
  /// Notes: Safe no-op if `_library` is already empty.
  Future<void> clearInternalLibrary() async {
    if (_library.isEmpty) return;
    _library.clear();
    await _persist();
    _emit();
  }

  /// Purpose: Load persisted local tasks/library and recover unfinished tasks across restarts.
  /// Inputs: None.
  /// Returns: Completion after state restoration and initial reconciliation.
  /// Side effects: Reads local JSON files, queries aria2 if attached, resumes or finishes interrupted work.
  /// Notes: Idempotent; safe to call on startup.
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    await stateDir.create(recursive: true);
    await stagingRoot.create(recursive: true);
    await _loadPersistedState();
    await reconcile();
    _emit();
    _syncPollTimer();
  }

  /// Purpose: Reconcile persisted tasks with live aria2 queues and recover interrupted HTTP/organizing jobs.
  /// Inputs: None.
  /// Returns: Completion.
  /// Side effects: Follows magnet `followedBy` GIDs, re-submits lost aria2 tasks into their original staging dirs, and resumes organization.
  /// Notes: Safe to invoke after reconnecting aria2 or resuming from mobile background.
  Future<void> reconcile() async {
    if (_disposed) return;

    // 1. Recover tasks stuck in `organizing` when the process exited.
    final toOrganize = _tasks
        .where((t) => t.status == DownloadTaskStatus.organizing)
        .map((t) => t.id)
        .toList();
    for (final id in toOrganize) {
      await _organizeCompletedTask(id);
    }

    // 2. Reconcile aria2 tasks if an RPC client is attached.
    final rpc = _aria2;
    if (rpc != null) {
      await _reconcileAria2Tasks(rpc);
    }

    // 3. Resume interrupted pure-Dart HTTP tasks that aren't currently running.
    for (var i = 0; i < _tasks.length; i++) {
      final task = _tasks[i];
      if (task.kind == DownloadTargetKind.http &&
          task.gid == null &&
          (task.status == DownloadTaskStatus.downloading ||
              task.status == DownloadTaskStatus.queued) &&
          !_httpHandles.containsKey(task.id)) {
        if (await _hasCompletedStagingMedia(task.stagingDir)) {
          await _organizeCompletedTask(task.id);
        } else {
          _launchHttpTask(task);
        }
      }
    }

    await _persist();
    _emit();
    _syncPollTimer();
  }

  /// Purpose: Reconcile all non-terminal aria2 tasks against live active/waiting/stopped RPC state.
  /// Inputs: Active `Aria2RpcClient`.
  /// Returns: Completion.
  /// Side effects: Updates task GIDs/status, triggers organization on completion, re-enqueues lost tasks.
  /// Notes: Handles magnet metadata -> payload `followedBy` GID transitions cleanly.
  Future<void> _reconcileAria2Tasks(Aria2RpcClient rpc) async {
    final Map<String, Aria2Status> liveByGid = {};
    try {
      final active = await rpc.tellActive();
      final waiting = await rpc.tellWaiting(num: 200);
      final stopped = await rpc.tellStopped(num: 200);
      for (final s in [...stopped, ...waiting, ...active]) {
        liveByGid[s.gid] = s;
      }
    } catch (_) {
      // aria2 unreachable right now; keep persisted tasks intact for retry on next reconnect.
      return;
    }

    for (var i = 0; i < _tasks.length; i++) {
      var task = _tasks[i];
      if (task.isTerminal || task.status == DownloadTaskStatus.organizing) {
        continue;
      }
      final usesAria2 =
          task.kind != DownloadTargetKind.http || task.gid != null;
      if (!usesAria2) continue;

      Aria2Status? status = task.gid != null ? liveByGid[task.gid!] : null;

      // Follow magnet metadata -> payload `followedBy` chain.
      while (status != null && status.followedBy.isNotEmpty) {
        final nextGid = status.followedBy.first;
        Aria2Status? nextStatus = liveByGid[nextGid];
        if (nextStatus == null) {
          try {
            nextStatus = await rpc.tellStatus(nextGid);
          } catch (_) {
            break;
          }
        }
        task = task.copyWith(gid: nextGid, updatedAt: _clock());
        _tasks[i] = task;
        status = nextStatus;
      }

      if (status != null) {
        await _applyAria2Status(i, status);
        continue;
      }

      // GID disappeared (e.g., aria2 restarted without session entry).
      if (task.status == DownloadTaskStatus.paused) {
        // Stay paused; clear stale GID so `resume()` re-submits cleanly.
        _tasks[i] = task.copyWith(clearGid: true, updatedAt: _clock());
        continue;
      }

      // Check if staging files already finished before shutdown.
      if (!_isRemoteAria2 && await _hasCompletedStagingMedia(task.stagingDir)) {
        await _organizeCompletedTask(task.id);
        continue;
      }

      // Otherwise re-enqueue into the same staging directory so partial data resumes.
      try {
        final stagingPath = await _ensureStagingDir(task);
        final newGid = await rpc.addUri(
          [task.uri],
          options: _isRemoteAria2
              ? const {}
              : {'dir': stagingPath, 'continue': 'true'},
        );
        _tasks[i] = task.copyWith(
          gid: newGid,
          stagingDir: _isRemoteAria2 ? null : stagingPath,
          status: DownloadTaskStatus.queued,
          clearError: true,
          updatedAt: _clock(),
        );
        await _bestEffortSaveSession(rpc);
      } catch (e) {
        _tasks[i] = task.copyWith(
          status: DownloadTaskStatus.failed,
          error: '$e',
          updatedAt: _clock(),
        );
      }
    }
  }

  /// Purpose: Enqueue a new magnet, torrent, or HTTP(S) download task.
  /// Inputs: `DownloadEnqueueRequest`.
  /// Returns: Created (or deduplicated existing active) `DownloadTask`.
  /// Side effects: Starts download via aria2 or HTTP backend, writes local state, starts polling.
  /// Notes: Deduplicates active/paused tasks sharing the same URI.
  Future<DownloadTask> enqueue(DownloadEnqueueRequest request) async {
    final trimmedUri = request.uri.trim();
    if (trimmedUri.isEmpty) {
      throw ArgumentError('Download URI cannot be empty');
    }

    // Deduplicate against non-terminal tasks for the same URI.
    for (final existing in _tasks) {
      if (!existing.isTerminal &&
          existing.uri.trim().toLowerCase() == trimmedUri.toLowerCase()) {
        return existing;
      }
    }

    final now = _clock();
    final id = _idGenerator();
    final stagingPath = _isRemoteAria2 ? null : p.join(stagingRoot.path, id);
    if (stagingPath != null) {
      await Directory(stagingPath).create(recursive: true);
    }

    final targetLibId = _targetLibraryId;
    final targetLibName = _targetLibraryName;
    var task = DownloadTask(
      id: id,
      uri: trimmedUri,
      kind: request.kind,
      title: request.title.trim().isEmpty ? trimmedUri : request.title.trim(),
      anime: request.anime,
      releaseKey: request.releaseKey,
      provider: request.provider,
      status: DownloadTaskStatus.queued,
      targetLibraryId: targetLibId,
      targetLibraryName: targetLibName,
      stagingDir: stagingPath,
      createdAt: now,
      updatedAt: now,
    );

    _tasks.insert(0, task);

    final rpc = _aria2;
    if (request.kind == DownloadTargetKind.http &&
        (rpc == null || request.httpHeaders.isNotEmpty)) {
      _launchHttpTask(task, headers: request.httpHeaders);
    } else if (rpc != null) {
      try {
        final options = <String, String>{
          if (!_isRemoteAria2 && stagingPath != null) 'dir': stagingPath,
          'continue': 'true',
        };
        final gid = await rpc.addUri([trimmedUri], options: options);
        task = task.copyWith(
          gid: gid,
          status: DownloadTaskStatus.downloading,
          updatedAt: _clock(),
        );
        _replaceTask(task);
        await _bestEffortSaveSession(rpc);
      } catch (e) {
        task = task.copyWith(
          status: DownloadTaskStatus.failed,
          error: '$e',
          updatedAt: _clock(),
        );
        _replaceTask(task);
      }
    } else {
      task = task.copyWith(
        status: DownloadTaskStatus.failed,
        error:
            'aria2 download engine is not available for magnet/torrent links',
        updatedAt: _clock(),
      );
      _replaceTask(task);
    }

    await _persist();
    _emit();
    _syncPollTimer();
    return task;
  }

  /// Purpose: Pause an active or queued download task while retaining partial staging files.
  /// Inputs: Task `taskId`.
  /// Returns: Completion.
  /// Side effects: Calls aria2 pause or pauses the HTTP handle and updates persisted state.
  /// Notes: Safe no-op for unknown or already-paused/terminal tasks.
  Future<void> pause(String taskId) async {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    final task = _tasks[idx];
    if (!task.isActive || task.status == DownloadTaskStatus.organizing) return;

    final httpHandle = _httpHandles.remove(taskId);
    if (httpHandle != null) {
      await httpHandle.pause();
    } else if (task.gid != null && _aria2 != null) {
      try {
        await _aria2!.pause(task.gid!);
        await _bestEffortSaveSession(_aria2!);
      } catch (_) {}
    }

    _tasks[idx] = task.copyWith(
      status: DownloadTaskStatus.paused,
      downloadSpeedBytes: 0,
      uploadSpeedBytes: 0,
      updatedAt: _clock(),
    );
    await _persist();
    _emit();
    _syncPollTimer();
  }

  /// Purpose: Resume a paused or failed download task, or re-run organization when completed staging files are already present.
  /// Inputs: Task `taskId`.
  /// Returns: Completion.
  /// Side effects: Re-organizes completed staging files without re-downloading, or unpauses/re-submits the task in aria2/HTTP backend using existing staging files.
  /// Notes: Re-enqueues transparently if aria2 restarted and forgot the old GID; avoids overwriting finished staged files after an organize/upload failure.
  Future<void> resume(String taskId) async {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    final task = _tasks[idx];
    if (task.status != DownloadTaskStatus.paused &&
        task.status != DownloadTaskStatus.failed) {
      return;
    }

    final allowNonVideo =
        task.status == DownloadTaskStatus.failed &&
        (task.error?.startsWith('Failed to organize files:') ?? false);
    if (!_isRemoteAria2 &&
        await _hasCompletedStagingMedia(
          task.stagingDir,
          allowNonVideo: allowNonVideo,
        )) {
      final currentIdx = _tasks.indexWhere((t) => t.id == taskId);
      if (currentIdx >= 0) {
        _tasks[currentIdx] = _tasks[currentIdx].copyWith(
          clearError: true,
          updatedAt: _clock(),
        );
      }
      await _organizeCompletedTask(taskId);
      return;
    }

    if (task.kind == DownloadTargetKind.http &&
        (task.gid == null || _aria2 == null)) {
      final resumed = task.copyWith(
        status: DownloadTaskStatus.downloading,
        clearError: true,
        updatedAt: _clock(),
      );
      _tasks[idx] = resumed;
      _launchHttpTask(resumed);
    } else if (_aria2 != null) {
      final rpc = _aria2!;
      try {
        if (task.gid != null && task.status == DownloadTaskStatus.paused) {
          try {
            await rpc.unpause(task.gid!);
            _tasks[idx] = task.copyWith(
              status: DownloadTaskStatus.downloading,
              clearError: true,
              updatedAt: _clock(),
            );
          } catch (_) {
            // Stale GID: re-submit into original staging folder to resume existing bytes.
            final stagingPath = await _ensureStagingDir(task);
            final newGid = await rpc.addUri(
              [task.uri],
              options: _isRemoteAria2
                  ? const {}
                  : {'dir': stagingPath, 'continue': 'true'},
            );
            _tasks[idx] = task.copyWith(
              gid: newGid,
              stagingDir: _isRemoteAria2 ? null : stagingPath,
              status: DownloadTaskStatus.downloading,
              clearError: true,
              updatedAt: _clock(),
            );
          }
        } else {
          final stagingPath = await _ensureStagingDir(task);
          final newGid = await rpc.addUri(
            [task.uri],
            options: _isRemoteAria2
                ? const {}
                : {'dir': stagingPath, 'continue': 'true'},
          );
          _tasks[idx] = task.copyWith(
            gid: newGid,
            stagingDir: _isRemoteAria2 ? null : stagingPath,
            status: DownloadTaskStatus.downloading,
            clearError: true,
            updatedAt: _clock(),
          );
        }
        await _bestEffortSaveSession(rpc);
      } catch (e) {
        _tasks[idx] = task.copyWith(
          status: DownloadTaskStatus.failed,
          error: '$e',
          updatedAt: _clock(),
        );
      }
    } else {
      _tasks[idx] = task.copyWith(
        status: DownloadTaskStatus.failed,
        error: 'aria2 download engine is not available',
        updatedAt: _clock(),
      );
    }

    await _persist();
    _emit();
    _syncPollTimer();
  }

  /// Purpose: Cancel an active or paused download task and clean up its staging files.
  /// Inputs: Task `taskId` and whether to remove staging files (default `true`).
  /// Returns: Completion.
  /// Side effects: Stops download in aria2/HTTP backend, deletes staging directory, persists state.
  /// Notes: Does not delete already-organized completed library copies.
  Future<void> cancel(String taskId, {bool deleteStagingFiles = true}) async {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    final task = _tasks[idx];

    final httpHandle = _httpHandles.remove(taskId);
    if (httpHandle != null) {
      await httpHandle.cancel();
    } else if (task.gid != null && _aria2 != null) {
      try {
        await _aria2!.remove(task.gid!);
      } catch (_) {}
      try {
        await _aria2!.removeDownloadResult(task.gid!);
      } catch (_) {}
      await _bestEffortSaveSession(_aria2!);
    }

    if (deleteStagingFiles && task.stagingDir != null) {
      await _safeDeleteDir(task.stagingDir!);
    }

    _tasks[idx] = task.copyWith(
      status: DownloadTaskStatus.canceled,
      downloadSpeedBytes: 0,
      uploadSpeedBytes: 0,
      clearGid: true,
      clearStagingDir: deleteStagingFiles,
      updatedAt: _clock(),
    );
    await _persist();
    _emit();
    _syncPollTimer();
  }

  /// Purpose: Remove a task record from the queue history (and optionally delete its managed library copies).
  /// Inputs: Task `taskId` and `deleteMediaFiles` flag.
  /// Returns: Completion.
  /// Side effects: Cancels task if active, removes task record, and optionally deletes organized copies.
  /// Notes: Never deletes unlinked/external files unless explicitly requested.
  Future<void> removeTask(
    String taskId, {
    bool deleteMediaFiles = false,
  }) async {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    final task = _tasks[idx];
    if (!task.isTerminal) {
      await cancel(taskId, deleteStagingFiles: true);
    } else if (task.gid != null && _aria2 != null) {
      try {
        await _aria2!.removeDownloadResult(task.gid!);
      } catch (_) {}
    }

    if (deleteMediaFiles) {
      final linkedIds = _library
          .where((e) => e.taskId == taskId && e.managedCopy)
          .map((e) => e.id)
          .toList();
      for (final entryId in linkedIds) {
        await deleteEntry(entryId, deleteFiles: true);
      }
    }

    _tasks.removeWhere((t) => t.id == taskId);
    await _persist();
    _emit();
    _syncPollTimer();
  }

  /// Purpose: Remove all completed tasks from the queue list in one batch without deleting any media files or library entries.
  /// Inputs: None.
  /// Returns: Number of completed task records cleared.
  /// Side effects: Clears residual aria2 results for completed GIDs, persists `downloads_state.json`, and emits state update.
  /// Notes: Preserves queued, downloading, paused, organizing, failed, and canceled tasks untouched.
  Future<int> clearCompletedTasks() async {
    final completed = _tasks
        .where((t) => t.status == DownloadTaskStatus.completed)
        .toList();
    if (completed.isEmpty) return 0;

    if (_aria2 != null) {
      for (final task in completed) {
        if (task.gid != null) {
          try {
            await _aria2!.removeDownloadResult(task.gid!);
          } catch (_) {}
        }
      }
    }

    _tasks.removeWhere((t) => t.status == DownloadTaskStatus.completed);
    await _persist();
    _emit();
    _syncPollTimer();
    return completed.length;
  }

  /// Purpose: Execute one aria2 status poll cycle immediately.
  /// Inputs: None.
  /// Returns: Completion.
  /// Side effects: Updates task progress/speeds, follows magnet `followedBy` GIDs, triggers post-download organization.
  /// Notes: Public so tests and foreground-resume hooks can drive updates deterministically.
  Future<void> pollOnce() async {
    if (_disposed || _polling) return;
    final rpc = _aria2;
    if (rpc == null) return;

    final hasAria2Work = _tasks.any(
      (t) =>
          (t.status == DownloadTaskStatus.downloading ||
              t.status == DownloadTaskStatus.queued) &&
          (t.gid != null || t.kind != DownloadTargetKind.http),
    );
    if (!hasAria2Work) {
      _globalDownSpeed = 0;
      _globalUpSpeed = 0;
      _syncPollTimer();
      return;
    }

    _polling = true;
    try {
      var dirty = false;
      var downSum = 0;
      var upSum = 0;

      for (var i = 0; i < _tasks.length; i++) {
        var task = _tasks[i];
        if (task.status != DownloadTaskStatus.downloading &&
            task.status != DownloadTaskStatus.queued) {
          continue;
        }
        final gid = task.gid;
        if (gid == null) continue;

        Aria2Status status;
        try {
          status = await rpc.tellStatus(gid);
        } catch (_) {
          continue;
        }

        // Follow magnet metadata -> payload GID transition.
        while (status.followedBy.isNotEmpty) {
          final nextGid = status.followedBy.first;
          try {
            status = await rpc.tellStatus(nextGid);
            task = task.copyWith(gid: nextGid, updatedAt: _clock());
            _tasks[i] = task;
            dirty = true;
          } catch (_) {
            break;
          }
        }

        final changed = await _applyAria2Status(i, status);
        if (changed) dirty = true;
        final updated = _tasks[i];
        downSum += updated.downloadSpeedBytes;
        upSum += updated.uploadSpeedBytes;
      }

      _globalDownSpeed = downSum;
      _globalUpSpeed = upSum;
      if (dirty) await _persist();
      _emit();
    } finally {
      _polling = false;
      _syncPollTimer();
    }
  }

  /// Purpose: Apply a live `Aria2Status` to `_tasks[index]` and kick off organization on completion.
  /// Inputs: Task list index and live `Aria2Status`.
  /// Returns: `true` if a persistent transition occurred.
  /// Side effects: Mutates `_tasks[index]` and may organize staging files into the library.
  /// Notes: Ignores empty metadata-only completions that still have `followedBy` transitions pending.
  Future<bool> _applyAria2Status(int index, Aria2Status status) async {
    final task = _tasks[index];
    final now = _clock();
    final btTitle = status.bittorrentName;
    final nextTitle =
        (task.title == task.uri && btTitle != null && btTitle.isNotEmpty)
        ? btTitle
        : task.title;

    switch (status.status) {
      case 'active':
        _tasks[index] = task.copyWith(
          title: nextTitle,
          status: DownloadTaskStatus.downloading,
          totalBytes: status.totalLength,
          completedBytes: status.completedLength,
          downloadSpeedBytes: status.downloadSpeed,
          uploadSpeedBytes: status.uploadSpeed,
          peers: status.connections,
          seeders: status.numSeeders,
          clearError: true,
          updatedAt: now,
        );
        return false;
      case 'waiting':
        _tasks[index] = task.copyWith(
          title: nextTitle,
          status: DownloadTaskStatus.queued,
          totalBytes: status.totalLength,
          completedBytes: status.completedLength,
          downloadSpeedBytes: 0,
          uploadSpeedBytes: 0,
          updatedAt: now,
        );
        return false;
      case 'paused':
        _tasks[index] = task.copyWith(
          title: nextTitle,
          status: DownloadTaskStatus.paused,
          totalBytes: status.totalLength,
          completedBytes: status.completedLength,
          downloadSpeedBytes: 0,
          uploadSpeedBytes: 0,
          updatedAt: now,
        );
        return true;
      case 'complete':
        _tasks[index] = task.copyWith(
          title: nextTitle,
          totalBytes: status.totalLength > 0
              ? status.totalLength
              : task.totalBytes,
          completedBytes: status.completedLength > 0
              ? status.completedLength
              : status.totalLength,
          downloadSpeedBytes: 0,
          uploadSpeedBytes: 0,
          updatedAt: now,
        );
        if (_isRemoteAria2) {
          _tasks[index] = _tasks[index].copyWith(
            status: DownloadTaskStatus.completed,
            completedAt: now,
            updatedAt: now,
          );
          return true;
        }
        await _organizeCompletedTask(task.id);
        return true;
      case 'error':
        _tasks[index] = task.copyWith(
          status: DownloadTaskStatus.failed,
          downloadSpeedBytes: 0,
          uploadSpeedBytes: 0,
          error: status.errorMessage ?? 'aria2 error ${status.errorCode ?? ''}',
          updatedAt: now,
        );
        return true;
      case 'removed':
        _tasks[index] = task.copyWith(
          status: DownloadTaskStatus.canceled,
          downloadSpeedBytes: 0,
          uploadSpeedBytes: 0,
          updatedAt: now,
        );
        return true;
      default:
        return false;
    }
  }

  /// Purpose: Launch or resume a pure-Dart HTTP(S) download task.
  /// Inputs: `DownloadTask` and optional in-memory HTTP headers.
  /// Returns: None.
  /// Side effects: Starts streaming into `task.stagingDir` and organizes files upon completion.
  /// Notes: Keeps `.part` files when paused for Range resume.
  void _launchHttpTask(
    DownloadTask task, {
    Map<String, String> headers = const {},
  }) {
    final uri = Uri.tryParse(task.uri);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      _replaceTask(
        task.copyWith(
          status: DownloadTaskStatus.failed,
          error: 'Invalid HTTP(S) download URL',
          updatedAt: _clock(),
        ),
      );
      unawaited(_persist());
      _emit();
      return;
    }

    final stagingPath = task.stagingDir ?? p.join(stagingRoot.path, task.id);
    _replaceTask(
      task.copyWith(
        stagingDir: stagingPath,
        status: DownloadTaskStatus.downloading,
        clearError: true,
        updatedAt: _clock(),
      ),
    );

    final handle = _httpBackend.start(
      uri: uri,
      stagingDir: Directory(stagingPath),
      suggestedFileName: _suggestHttpFileName(task.title, uri),
      headers: headers,
      onProgress: (prog) {
        final idx = _tasks.indexWhere((t) => t.id == task.id);
        if (idx < 0) return;
        _tasks[idx] = _tasks[idx].copyWith(
          completedBytes: prog.completedBytes,
          totalBytes: prog.totalBytes,
          downloadSpeedBytes: prog.speedBytesPerSec,
          updatedAt: _clock(),
        );
        _recomputeHttpGlobalSpeed();
        _emit();
      },
    );
    _httpHandles[task.id] = handle;

    handle.done
        .then((_) async {
          _httpHandles.remove(task.id);
          _recomputeHttpGlobalSpeed();
          await _organizeCompletedTask(task.id);
        })
        .catchError((Object err) async {
          _httpHandles.remove(task.id);
          _recomputeHttpGlobalSpeed();
          if (err is HttpDownloadPausedException ||
              err is HttpDownloadCanceledException) {
            return;
          }
          final idx = _tasks.indexWhere((t) => t.id == task.id);
          if (idx >= 0) {
            _tasks[idx] = _tasks[idx].copyWith(
              status: DownloadTaskStatus.failed,
              downloadSpeedBytes: 0,
              error: '$err',
              updatedAt: _clock(),
            );
            await _persist();
            _emit();
          }
        });
  }

  /// Purpose: Organize completed staging files for a task into `filesystem` and index them with sidecar subtitles.
  /// Inputs: Task `taskId`.
  /// Returns: Completion.
  /// Side effects: Copies video and subtitle files out of staging, verifies destination sizes, invokes `onEntryOrganized` / updates `_library`, deletes each entry's staged files only after publication succeeds, and removes the staging dir once all files finish.
  /// Notes: Retains unorganized staging files and preserves previously recorded `outputs` when an error interrupts a single-file or batch task.
  Future<void> _organizeCompletedTask(String taskId) async {
    if (_organizingIds.contains(taskId)) return;
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;

    _organizingIds.add(taskId);
    final outputs = List<LocalMediaFile>.of(_tasks[idx].outputs);
    try {
      final targetLibId = _targetLibraryId;
      final targetLibName = _targetLibraryName;
      var task = _tasks[idx].copyWith(
        status: DownloadTaskStatus.organizing,
        targetLibraryId: targetLibId,
        targetLibraryName: targetLibName,
        transferCompletedBytes: 0,
        transferTotalBytes: 0,
        transferSpeedBytes: 0,
        downloadSpeedBytes: 0,
        uploadSpeedBytes: 0,
        updatedAt: _clock(),
      );
      _tasks[idx] = task;
      await _persist();
      _emit();

      final stagingPath = task.stagingDir;
      if (stagingPath == null || !await Directory(stagingPath).exists()) {
        if (outputs.isEmpty) {
          final currentIdx = _tasks.indexWhere((t) => t.id == taskId);
          if (currentIdx >= 0) {
            _tasks[currentIdx] = _tasks[currentIdx].copyWith(
              status: DownloadTaskStatus.failed,
              transferSpeedBytes: 0,
              error: 'Completed download files are missing from staging',
              updatedAt: _clock(),
            );
          }
          await _persist();
          _emit();
          return;
        }
        final now = _clock();
        final currentIdx = _tasks.indexWhere((t) => t.id == taskId);
        if (currentIdx >= 0) {
          _tasks[currentIdx] = _tasks[currentIdx].copyWith(
            status: DownloadTaskStatus.completed,
            transferSpeedBytes: 0,
            outputs: outputs,
            clearStagingDir: true,
            clearError: true,
            completedAt: now,
            updatedAt: now,
          );
        }
        await _persist();
        _emit();
        return;
      }

      final stagingFs = LocalDirectoryFilesystem(Directory(stagingPath));
      final stagedEntries = await stagingFs.listFilesRecursive();
      final usablePaths = <String>[];
      final sizeByRel = <String, int>{};
      for (final entry in stagedEntries) {
        if (isIgnoredDownloadArtifact(entry.relativePath)) continue;
        usablePaths.add(entry.relativePath);
        sizeByRel[entry.relativePath] = entry.sizeBytes;
      }

      final videoPaths = usablePaths.where(isVideoFile).toList();
      final nonPromoVideos = videoPaths.where((vp) {
        final parsed = parseMediaEpisode(p.posix.basename(vp));
        return !parsed.isPromo;
      }).toList();
      final selectedVideos = nonPromoVideos.isNotEmpty
          ? nonPromoVideos
          : videoPaths;

      // Pre-compute total transfer bytes across all videos + sidecars so progress bar is smooth 0..100%.
      final sidecarsByVideo = <String, List<LocalSubtitleFile>>{};
      var totalTransferBytes = 0;
      if (selectedVideos.isNotEmpty) {
        for (final relVideo in selectedVideos) {
          totalTransferBytes += sizeByRel[relVideo] ?? 0;
          final subs = discoverSidecarSubtitles(
            relVideo,
            usablePaths,
            sizesByRelativePath: sizeByRel,
          );
          sidecarsByVideo[relVideo] = subs;
          for (final sub in subs) {
            totalTransferBytes += sub.sizeBytes;
          }
        }
      } else {
        for (final rel in usablePaths) {
          totalTransferBytes += sizeByRel[rel] ?? 0;
        }
      }

      var completedBeforeFile = 0;
      final transferSw = Stopwatch()..start();
      var lastSampleMs = 0;
      var lastSampleBytes = 0;
      var smoothedSpeed = 0;

      void reportTransferProgress(int currentFileTransferred) {
        final overall = (completedBeforeFile + currentFileTransferred).clamp(
          0,
          totalTransferBytes > 0
              ? totalTransferBytes
              : (completedBeforeFile + currentFileTransferred),
        );
        final elapsedMs = transferSw.elapsedMilliseconds;
        final dtMs = elapsedMs - lastSampleMs;
        if (dtMs >= 250) {
          final delta = overall - lastSampleBytes;
          if (delta >= 0) {
            final instant = ((delta * 1000) / dtMs).round();
            smoothedSpeed = smoothedSpeed == 0
                ? instant
                : ((smoothedSpeed * 3 + instant) ~/ 4);
          }
          lastSampleMs = elapsedMs;
          lastSampleBytes = overall;
        }
        final liveIdx = _tasks.indexWhere((t) => t.id == taskId);
        if (liveIdx < 0) return;
        _tasks[liveIdx] = _tasks[liveIdx].copyWith(
          transferTotalBytes: totalTransferBytes,
          transferCompletedBytes: overall,
          transferSpeedBytes: smoothedSpeed,
          updatedAt: _clock(),
        );
        _emit();
      }

      if (selectedVideos.isEmpty && usablePaths.isEmpty && outputs.isEmpty) {
        final currentIdx = _tasks.indexWhere((t) => t.id == taskId);
        if (currentIdx >= 0) {
          _tasks[currentIdx] = _tasks[currentIdx].copyWith(
            status: DownloadTaskStatus.failed,
            transferSpeedBytes: 0,
            error: 'Completed download files are missing from staging',
            updatedAt: _clock(),
          );
        }
        await _persist();
        _emit();
        return;
      }

      if (totalTransferBytes > 0) {
        reportTransferProgress(0);
      }

      final hint =
          task.anime ?? DownloadAnimeHint(title: task.title, episode: null);
      final isBatch = selectedVideos.length > 1;

      if (selectedVideos.isNotEmpty) {
        for (final relVideo in selectedVideos) {
          final fileName = p.posix.basename(relVideo);
          final parsed = parseMediaEpisode(fileName);
          final ep = isBatch
              ? parsed.episode
              : (hint.episode ?? parsed.episode);
          final isExtra = parsed.isExtra;
          final sidecars = sidecarsByVideo[relVideo] ?? const [];

          final targetDir = _autoOrganize
              ? planEpisodeDestination(
                  _layout,
                  hint,
                  fileName,
                  episodeOverride: ep,
                  isExtra: isExtra,
                )
              : (
                  relativeDir: '',
                  fileName: sanitizeFileName(fileName),
                  relativePath: sanitizeFileName(fileName),
                );

          final srcVideoAbs = stagingFs.resolveDirectLocalPath(relVideo)!;
          final stagedFilesForEntry = <String>[srcVideoAbs];
          final videoLen = sizeByRel[relVideo] ?? 0;
          final finalVideoRel = await _filesystem.importLocalFile(
            srcVideoAbs,
            targetDir.relativeDir,
            targetDir.fileName,
            moveSource: false,
            onProgress: (sent, _) => reportTransferProgress(sent),
          );
          completedBeforeFile += videoLen;
          reportTransferProgress(0);
          final finalVideoName = p.posix.basename(finalVideoRel);
          final finalVideoDir = p.posix.dirname(finalVideoRel);
          final finalVideoSize = await _filesystem.fileSize(finalVideoRel);
          if (videoLen > 0
              ? finalVideoSize != videoLen
              : !await _filesystem.exists(finalVideoRel)) {
            throw FileSystemException(
              'Destination video size mismatch ($finalVideoSize != $videoLen)',
              finalVideoRel,
            );
          }

          // Copy sidecar subtitles alongside the video, aligning episode prefix if `flatPrefixed`.
          final movedSubs = <LocalSubtitleFile>[];
          for (final sub in sidecars) {
            final srcSubAbs = stagingFs.resolveDirectLocalPath(
              sub.relativePath,
            );
            if (srcSubAbs == null || !await File(srcSubAbs).exists()) continue;
            final plannedSubName = _alignSubtitleFileName(
              originalVideoName: fileName,
              finalVideoName: finalVideoName,
              originalSubName: sub.fileName,
            );
            final finalSubRel = await _filesystem.importLocalFile(
              srcSubAbs,
              finalVideoDir == '.' ? '' : finalVideoDir,
              plannedSubName,
              moveSource: false,
              onProgress: (sent, _) => reportTransferProgress(sent),
            );
            final finalSubSize = await _filesystem.fileSize(finalSubRel);
            if (sub.sizeBytes > 0
                ? finalSubSize != sub.sizeBytes
                : !await _filesystem.exists(finalSubRel)) {
              throw FileSystemException(
                'Destination subtitle size mismatch ($finalSubSize != ${sub.sizeBytes})',
                finalSubRel,
              );
            }
            stagedFilesForEntry.add(srcSubAbs);
            completedBeforeFile += sub.sizeBytes;
            reportTransferProgress(0);
            final finalSubName = p.posix.basename(finalSubRel);
            final meta = inferSubtitleMeta(
              fileStem(finalVideoName),
              finalSubName,
            );
            movedSubs.add(
              LocalSubtitleFile(
                relativePath: finalSubRel,
                fileName: finalSubName,
                language: meta.language,
                label: meta.label,
                sizeBytes: sub.sizeBytes,
              ),
            );
          }

          final media = LocalMediaFile(
            relativePath: finalVideoRel,
            fileName: finalVideoName,
            sizeBytes: finalVideoSize > 0 ? finalVideoSize : videoLen,
            episode: ep,
            isExtra: isExtra,
            subtitles: movedSubs,
          );

          final entry = LocalLibraryEntry(
            id: _idGenerator(),
            libraryId: targetLibId,
            libraryName: targetLibName,
            animeId: hint.animeId,
            animeTitle: hint.title,
            episode: ep,
            isExtra: isExtra,
            media: media,
            origin: LocalMediaOrigin.downloaded,
            managedCopy: true,
            taskId: task.id,
            releaseKey: task.releaseKey,
            addedAt: _clock(),
          );
          if (onEntryOrganized != null) {
            await onEntryOrganized!(entry);
          }
          if (_manageInternalLibrary) {
            _upsertLibraryEntry(entry);
          }
          outputs.add(media);
          for (final stagedPath in stagedFilesForEntry) {
            await _safeDeleteFile(stagedPath);
          }
        }
      } else if (usablePaths.isNotEmpty) {
        // Non-video file fallback (e.g. subtitle archive or misc file).
        for (final rel in usablePaths) {
          final fileName = p.posix.basename(rel);
          final dest = _autoOrganize
              ? planEpisodeDestination(_layout, hint, fileName)
              : (
                  relativeDir: '',
                  fileName: sanitizeFileName(fileName),
                  relativePath: sanitizeFileName(fileName),
                );
          final srcAbs = stagingFs.resolveDirectLocalPath(rel)!;
          final fileLen = sizeByRel[rel] ?? 0;
          final finalRel = await _filesystem.importLocalFile(
            srcAbs,
            dest.relativeDir,
            dest.fileName,
            moveSource: false,
            onProgress: (sent, _) => reportTransferProgress(sent),
          );
          final finalSize = await _filesystem.fileSize(finalRel);
          if (fileLen > 0
              ? finalSize != fileLen
              : !await _filesystem.exists(finalRel)) {
            throw FileSystemException(
              'Destination file size mismatch ($finalSize != $fileLen)',
              finalRel,
            );
          }
          completedBeforeFile += fileLen;
          reportTransferProgress(0);
          outputs.add(
            LocalMediaFile(
              relativePath: finalRel,
              fileName: p.posix.basename(finalRel),
              sizeBytes: fileLen,
              episode: hint.episode,
            ),
          );
          await _safeDeleteFile(srcAbs);
        }
      }

      // Clean up aria2 stopped result and remove staging folder once organized.
      if (task.gid != null && _aria2 != null) {
        try {
          await _aria2!.removeDownloadResult(task.gid!);
          await _bestEffortSaveSession(_aria2!);
        } catch (_) {}
      }
      await _safeDeleteDir(stagingPath);

      final now = _clock();
      final currentIdx = _tasks.indexWhere((t) => t.id == taskId);
      if (currentIdx >= 0) {
        _tasks[currentIdx] = _tasks[currentIdx].copyWith(
          status: DownloadTaskStatus.completed,
          transferTotalBytes: totalTransferBytes,
          transferCompletedBytes: totalTransferBytes,
          transferSpeedBytes: 0,
          outputs: outputs,
          clearStagingDir: true,
          clearError: true,
          completedAt: now,
          updatedAt: now,
        );
      }
      await _persist();
      _emit();
    } catch (e) {
      final currentIdx = _tasks.indexWhere((t) => t.id == taskId);
      if (currentIdx >= 0) {
        _tasks[currentIdx] = _tasks[currentIdx].copyWith(
          status: DownloadTaskStatus.failed,
          transferSpeedBytes: 0,
          outputs: outputs,
          error: 'Failed to organize files: $e',
          updatedAt: _clock(),
        );
        await _persist();
        _emit();
      }
    } finally {
      _organizingIds.remove(taskId);
      _syncPollTimer();
    }
  }

  /// Purpose: Scan the library root (or an external source directory) for user-copied videos and propose automatic anime/episode matches.
  /// Inputs: User's anime `catalog` and optional `externalSourceFs` (defaults to this manager's `filesystem`).
  /// Returns: Sorted list of `OrganizedMatchProposal`s ready for user review.
  /// Side effects: Reads directory listings; does NOT move or modify any files.
  /// Notes: Reuses `matchLocalMediaFiles` and marks already-indexed files clearly.
  Future<List<OrganizedMatchProposal>> scanForMatches(
    List<AnimeMatchCandidate> catalog, {
    DownloadFilesystem? externalSourceFs,
  }) async {
    final source = externalSourceFs ?? _filesystem;
    final entries = await source.listFilesRecursive();
    final scanned = [
      for (final e in entries)
        if (!isIgnoredDownloadArtifact(e.relativePath))
          ScannedMediaFile(
            relativePath: e.relativePath,
            fileName: p.posix.basename(e.relativePath),
            sizeBytes: e.sizeBytes,
          ),
    ];

    final indexedPaths = externalSourceFs == null
        ? {for (final e in _library) e.media.relativePath}
        : const <String>{};

    return matchLocalMediaFiles(
      files: scanned,
      catalog: catalog,
      layout: _layout,
      indexedRelativePaths: indexedPaths,
    );
  }

  /// Purpose: Apply user-confirmed scan proposals — either organizing/moving files into the library hierarchy or linking them in place.
  /// Inputs: Confirmed `proposals`, anime `catalog`, `moveFiles` flag (`true` = move/import into organized folders, `false` = link in place), optional `externalSourceFs`.
  /// Returns: List of created/updated `LocalLibraryEntry` records.
  /// Side effects: May move/copy video and sidecar subtitle files and persists the updated library index.
  /// Notes: Sidecar subtitles always follow their paired video file so subtitle auto-discovery stays intact.
  Future<List<LocalLibraryEntry>> applyOrganizeProposals(
    List<OrganizedMatchProposal> proposals, {
    required List<AnimeMatchCandidate> catalog,
    required bool moveFiles,
    DownloadFilesystem? externalSourceFs,
  }) async {
    final byId = {for (final c in catalog) c.animeId: c};
    final created = <LocalLibraryEntry>[];

    for (final proposal in proposals) {
      final animeId = proposal.animeId;
      if (animeId == null) continue;
      final anime = byId[animeId];
      if (anime == null) continue;

      final plan = planEpisodeDestination(
        _layout,
        anime.toHint(episode: proposal.episode),
        proposal.fileName,
        episodeOverride: proposal.episode,
        isExtra: proposal.isExtra,
      );

      String finalVideoRel;
      final movedSubs = <LocalSubtitleFile>[];
      LocalMediaOrigin origin;
      bool managedCopy;

      if (externalSourceFs != null) {
        final srcAbs = externalSourceFs.resolveDirectLocalPath(
          proposal.sourceRelativePath,
        );
        if (srcAbs == null) continue;
        finalVideoRel = await _filesystem.importLocalFile(
          srcAbs,
          plan.relativeDir,
          plan.fileName,
          moveSource: moveFiles,
        );
        final finalVideoName = p.posix.basename(finalVideoRel);
        final finalVideoDir = p.posix.dirname(finalVideoRel);
        for (final sub in proposal.sidecarSubtitles) {
          final subAbs = externalSourceFs.resolveDirectLocalPath(
            sub.relativePath,
          );
          if (subAbs == null || !await File(subAbs).exists()) continue;
          final subName = _alignSubtitleFileName(
            originalVideoName: proposal.fileName,
            finalVideoName: finalVideoName,
            originalSubName: sub.fileName,
          );
          final finalSubRel = await _filesystem.importLocalFile(
            subAbs,
            finalVideoDir == '.' ? '' : finalVideoDir,
            subName,
            moveSource: moveFiles,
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
      } else if (moveFiles && !proposal.alreadyOrganized) {
        finalVideoRel = await _filesystem.moveFile(
          proposal.sourceRelativePath,
          plan.relativeDir,
          plan.fileName,
        );
        final finalVideoName = p.posix.basename(finalVideoRel);
        final finalVideoDir = p.posix.dirname(finalVideoRel);
        for (final sub in proposal.sidecarSubtitles) {
          if (!await _filesystem.exists(sub.relativePath)) continue;
          final subName = _alignSubtitleFileName(
            originalVideoName: proposal.fileName,
            finalVideoName: finalVideoName,
            originalSubName: sub.fileName,
          );
          final finalSubRel = await _filesystem.moveFile(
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
        libraryId: _targetLibraryId,
        libraryName: _targetLibraryName,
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
      if (_manageInternalLibrary) {
        _upsertLibraryEntry(entry);
      }
      if (onEntryOrganized != null) {
        await onEntryOrganized!(entry);
      }
      created.add(entry);
    }

    await _persist();
    _emit();
    return created;
  }

  /// Purpose: Import or link a single external local file directly to one anime episode.
  /// Inputs: Local POSIX `sourceFilePath`, target `anime`, optional `episode`, `isExtra` and `moveSource` flag.
  /// Returns: Created `LocalLibraryEntry`.
  /// Side effects: Imports/copies file (and sibling subtitles in the same folder) into `filesystem` and persists index.
  /// Notes: Useful for the quick "Import local episode" action on the Watch page.
  Future<LocalLibraryEntry> importSingleExternalFile({
    required String sourceFilePath,
    required AnimeMatchCandidate anime,
    int? episode,
    bool isExtra = false,
    bool moveSource = false,
  }) async {
    final srcFile = File(sourceFilePath);
    if (!await srcFile.exists()) {
      throw FileSystemException('File not found', sourceFilePath);
    }
    final parentDir = srcFile.parent;
    final srcName = p.basename(srcFile.path);
    final size = await srcFile.length();

    // Look for sibling sidecar subtitles right next to the picked video.
    final siblingPaths = <String>[];
    final siblingSizes = <String, int>{};
    await for (final entity in parentDir.list(followLinks: false)) {
      if (entity is File) {
        final name = p.basename(entity.path);
        siblingPaths.add(name);
        siblingSizes[name] = await entity.length();
      }
    }
    final subs = discoverSidecarSubtitles(
      srcName,
      siblingPaths,
      sizesByRelativePath: siblingSizes,
    );

    final plan = planEpisodeDestination(
      _layout,
      anime.toHint(episode: episode),
      srcName,
      episodeOverride: episode,
      isExtra: isExtra,
    );
    final finalVideoRel = await _filesystem.importLocalFile(
      srcFile.path,
      plan.relativeDir,
      plan.fileName,
      moveSource: moveSource,
    );
    final finalVideoName = p.posix.basename(finalVideoRel);
    final finalVideoDir = p.posix.dirname(finalVideoRel);

    final importedSubs = <LocalSubtitleFile>[];
    for (final sub in subs) {
      final subPath = p.join(parentDir.path, sub.fileName);
      if (!await File(subPath).exists()) continue;
      final alignedSubName = _alignSubtitleFileName(
        originalVideoName: srcName,
        finalVideoName: finalVideoName,
        originalSubName: sub.fileName,
      );
      final finalSubRel = await _filesystem.importLocalFile(
        subPath,
        finalVideoDir == '.' ? '' : finalVideoDir,
        alignedSubName,
        moveSource: moveSource,
      );
      final meta = inferSubtitleMeta(
        fileStem(finalVideoName),
        p.posix.basename(finalSubRel),
      );
      importedSubs.add(
        LocalSubtitleFile(
          relativePath: finalSubRel,
          fileName: p.posix.basename(finalSubRel),
          language: meta.language,
          label: meta.label,
          sizeBytes: sub.sizeBytes,
        ),
      );
    }

    final entry = LocalLibraryEntry(
      id: _idGenerator(),
      libraryId: _targetLibraryId,
      libraryName: _targetLibraryName,
      animeId: anime.animeId,
      animeTitle: anime.title,
      episode: episode,
      isExtra: isExtra,
      media: LocalMediaFile(
        relativePath: finalVideoRel,
        fileName: finalVideoName,
        sizeBytes: size,
        episode: episode,
        isExtra: isExtra,
        subtitles: importedSubs,
      ),
      origin: LocalMediaOrigin.organizedImport,
      managedCopy: true,
      addedAt: _clock(),
    );
    if (_manageInternalLibrary) {
      _upsertLibraryEntry(entry);
    }
    if (onEntryOrganized != null) {
      await onEntryOrganized!(entry);
    }
    await _persist();
    _emit();
    return entry;
  }

  /// Purpose: Re-discover sidecar subtitles next to a library entry right before playback.
  /// Inputs: Library `entryId`.
  /// Returns: Refreshed `LocalLibraryEntry` (or null if not found).
  /// Side effects: Lists the entry's parent folder and updates persisted subtitle list if changed.
  /// Notes: Picks up `.ass`/`.srt` files the user dropped into the folder after download/import.
  Future<LocalLibraryEntry?> refreshEntrySubtitles(String entryId) async {
    final idx = _library.indexWhere((e) => e.id == entryId);
    if (idx < 0) return null;
    final entry = _library[idx];
    final dir = p.posix.dirname(entry.media.relativePath);
    final under = (dir == '.' || dir.isEmpty) ? null : dir;
    final listed = await _filesystem.listFilesRecursive(
      underRelativeDir: under,
    );
    final paths = [for (final f in listed) f.relativePath];
    final sizes = {for (final f in listed) f.relativePath: f.sizeBytes};
    final subs = discoverSidecarSubtitles(
      entry.media.relativePath,
      paths,
      sizesByRelativePath: sizes,
    );
    final updated = entry.copyWith(
      media: entry.media.copyWith(subtitles: subs),
    );
    _library[idx] = updated;
    await _persist();
    _emit();
    return updated;
  }

  /// Purpose: Export a local library entry (and its sidecar subtitles) to a user-chosen destination directory.
  /// Inputs: Library `entryId` and POSIX `destinationDir`.
  /// Returns: Exported video `File`.
  /// Side effects: Copies video and matching subtitles without altering the managed library copy.
  /// Notes: None.
  Future<File> exportEntryToDirectory(
    String entryId,
    String destinationDir,
  ) async {
    final entry = _library.firstWhere(
      (e) => e.id == entryId,
      orElse: () => throw StateError('Library entry not found: $entryId'),
    );
    final destVideoPath = p.join(destinationDir, entry.media.fileName);
    await _filesystem.copyOut(entry.media.relativePath, destVideoPath);
    for (final sub in entry.media.subtitles) {
      if (await _filesystem.exists(sub.relativePath)) {
        await _filesystem.copyOut(
          sub.relativePath,
          p.join(destinationDir, sub.fileName),
        );
      }
    }
    return File(destVideoPath);
  }

  /// Purpose: Remove a local library entry and optionally delete its underlying video and sidecar subtitle files.
  /// Inputs: Library `entryId` and `deleteFiles` flag (defaults to `true` for managed copies).
  /// Returns: `true` if the entry existed and was removed.
  /// Side effects: Deletes files on disk when requested and persists updated library index.
  /// Notes: Callers may pass `deleteFiles: false` to unlink a user's external copy safely.
  Future<bool> deleteEntry(String entryId, {bool deleteFiles = true}) async {
    final idx = _library.indexWhere((e) => e.id == entryId);
    if (idx < 0) return false;
    final entry = _library[idx];

    if (deleteFiles) {
      await _filesystem.deleteFile(entry.media.relativePath);
      for (final sub in entry.media.subtitles) {
        await _filesystem.deleteFile(sub.relativePath);
      }
    }

    _library.removeAt(idx);
    await _persist();
    _emit();
    return true;
  }

  /// Purpose: Prune library index entries whose backing files were removed outside the app.
  /// Inputs: None.
  /// Returns: Number of stale entries removed.
  /// Side effects: Persists pruned library index if any entries disappeared.
  /// Notes: Safe maintenance routine on startup or scan.
  Future<int> pruneMissingEntries() async {
    var removed = 0;
    final kept = <LocalLibraryEntry>[];
    for (final entry in _library) {
      if (await _filesystem.exists(entry.media.relativePath)) {
        kept.add(entry);
      } else {
        removed++;
      }
    }
    if (removed > 0) {
      _library
        ..clear()
        ..addAll(kept);
      await _persist();
      _emit();
    }
    return removed;
  }

  /// Purpose: Delete leftover staging folders that do not belong to any active, paused, or failed task.
  /// Inputs: Optional `preserveDirectoryNames` (case-insensitive directory basenames under `stagingRoot` to keep, e.g. active library transfer scratch folders).
  /// Returns: Number of orphan staging directories removed.
  /// Side effects: Deletes orphaned directories under `stagingRoot`.
  /// Notes: Preserves active, paused, and failed task folders so resumable or unorganized downloads are never wiped before the user removes the task.
  Future<int> cleanupOrphanStaging({
    Set<String> preserveDirectoryNames = const {},
  }) async {
    if (!await stagingRoot.exists()) return 0;
    final activeDirs = {
      for (final t in _tasks)
        if ((!t.isTerminal || t.status == DownloadTaskStatus.failed) &&
            t.stagingDir != null)
          p.normalize(Directory(t.stagingDir!).absolute.path).toLowerCase(),
    };
    final preservedNames = {
      for (final name in preserveDirectoryNames) name.toLowerCase(),
    };
    var removed = 0;
    await for (final entity in stagingRoot.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final base = p.basename(entity.path).toLowerCase();
      if (preservedNames.contains(base)) continue;
      final norm = p.normalize(entity.absolute.path).toLowerCase();
      if (!activeDirs.contains(norm)) {
        try {
          await entity.delete(recursive: true);
          removed++;
        } catch (_) {}
      }
    }
    return removed;
  }

  /// Purpose: Stop timers, flush session/state and release resources cleanly.
  /// Inputs: None.
  /// Returns: Completion.
  /// Side effects: Cancels poll timer, pauses active HTTP downloads, closes broadcast stream.
  /// Notes: Safe to call on app exit.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    for (final handle in _httpHandles.values.toList()) {
      try {
        await handle.pause();
      } catch (_) {}
    }
    _httpHandles.clear();
    if (_aria2 != null) {
      await _bestEffortSaveSession(_aria2!);
    }
    await _persistChain;
    if (_ownsHttpBackend) _httpBackend.close();
    await _controller.close();
  }

  // ── Internal helpers ────────────────────────────────────────────────────────

  void _syncPollTimer() {
    if (_disposed) return;
    final needsPoll =
        _aria2 != null &&
        _tasks.any(
          (t) =>
              (t.status == DownloadTaskStatus.downloading ||
                  t.status == DownloadTaskStatus.queued) &&
              t.gid != null,
        );
    if (needsPoll && _pollTimer == null) {
      _pollTimer = Timer.periodic(pollInterval, (_) => unawaited(pollOnce()));
    } else if (!needsPoll && _pollTimer != null) {
      _pollTimer?.cancel();
      _pollTimer = null;
    }
  }

  void _recomputeHttpGlobalSpeed() {
    var down = 0;
    for (final t in _tasks) {
      if (t.status == DownloadTaskStatus.downloading) {
        down += t.downloadSpeedBytes;
      }
    }
    _globalDownSpeed = down;
  }

  void _replaceTask(DownloadTask updated) {
    final idx = _tasks.indexWhere((t) => t.id == updated.id);
    if (idx >= 0) {
      _tasks[idx] = updated;
    } else {
      _tasks.insert(0, updated);
    }
  }

  void _upsertLibraryEntry(LocalLibraryEntry entry) {
    final normPath = entry.media.relativePath.toLowerCase();
    final existingIdx = _library.indexWhere(
      (e) => e.media.relativePath.toLowerCase() == normPath,
    );
    if (existingIdx >= 0) {
      _library[existingIdx] = entry;
    } else {
      _library.insert(0, entry);
    }
  }

  void _emit() {
    if (!_disposed && !_controller.isClosed) {
      _controller.add(snapshot);
    }
  }

  Future<String> _ensureStagingDir(DownloadTask task) async {
    final path = task.stagingDir ?? p.join(stagingRoot.path, task.id);
    if (!_isRemoteAria2) {
      await Directory(path).create(recursive: true);
    }
    return path;
  }

  Future<bool> _hasCompletedStagingMedia(
    String? stagingDir, {
    bool allowNonVideo = false,
  }) async {
    if (stagingDir == null) return false;
    final dir = Directory(stagingDir);
    if (!await dir.exists()) return false;
    final fs = LocalDirectoryFilesystem(dir);
    final files = await fs.listFilesRecursive();
    if (files.isEmpty) return false;
    final hasInProgressMarker = files.any(
      (f) =>
          fileExtension(f.relativePath) == 'aria2' ||
          fileExtension(f.relativePath) == 'part',
    );
    if (hasInProgressMarker) return false;
    return allowNonVideo
        ? files.any((f) => !isIgnoredDownloadArtifact(f.relativePath))
        : files.any((f) => isVideoFile(f.relativePath));
  }

  Future<void> _bestEffortSaveSession(Aria2RpcClient rpc) async {
    try {
      await rpc.saveSession();
    } catch (_) {}
  }

  Future<void> _safeDeleteFile(String filePath) async {
    try {
      final f = File(filePath);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  Future<void> _safeDeleteDir(String dirPath) async {
    try {
      final d = Directory(dirPath);
      if (await d.exists()) await d.delete(recursive: true);
    } catch (_) {}
  }

  String _suggestHttpFileName(String title, Uri uri) {
    final uriName = uri.pathSegments.isNotEmpty
        ? Uri.decodeComponent(uri.pathSegments.last)
        : '';
    if (uriName.isNotEmpty && fileExtension(uriName).isNotEmpty) {
      return uriName;
    }
    if (fileExtension(title).isNotEmpty) return title;
    return '$title.mp4';
  }

  /// Purpose: Keep sidecar subtitle filenames stem-aligned when `EpisodeLayout.flatPrefixed` adds an episode prefix to the video.
  /// Inputs: Original video filename, final organized video filename, and original subtitle filename.
  /// Returns: Target subtitle filename.
  /// Side effects: None.
  /// Notes: Preserves language tags (`.sc.ass`, `.jp.srt`) cleanly.
  String _alignSubtitleFileName({
    required String originalVideoName,
    required String finalVideoName,
    required String originalSubName,
  }) {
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

  File get _tasksFile => File(p.join(stateDir.path, 'downloads_state.json'));
  File get _libraryFile =>
      File(p.join(stateDir.path, 'downloads_library.json'));

  Future<void> _loadPersistedState() async {
    _tasks.clear();
    _library.clear();

    if (await _tasksFile.exists()) {
      try {
        final decoded = jsonDecode(await _tasksFile.readAsString());
        if (decoded is Map && decoded['tasks'] is List) {
          for (final item in decoded['tasks'] as List) {
            final parsed = DownloadTask.fromJson(item);
            if (parsed != null) _tasks.add(parsed);
          }
        }
      } catch (_) {}
    }

    if (await _libraryFile.exists()) {
      try {
        final decoded = jsonDecode(await _libraryFile.readAsString());
        if (decoded is Map && decoded['entries'] is List) {
          for (final item in decoded['entries'] as List) {
            final parsed = LocalLibraryEntry.fromJson(item);
            if (parsed != null) _library.add(parsed);
          }
        }
      } catch (_) {}
    }
  }

  Future<void> _persist() {
    if (!persistToDisk) return Future<void>.value();
    final tasksJson = _prettyJson.convert({
      'version': 1,
      'tasks': [for (final t in _tasks) t.toJson()],
    });
    final libJson = _prettyJson.convert({
      'version': 1,
      'entries': [for (final e in _library) e.toJson()],
    });
    // The previous caller keeps its error. Let the next snapshot retry.
    _persistChain = _persistChain.catchError((Object _) {}).then((_) async {
      await _atomicWrite(_tasksFile, tasksJson);
      await _atomicWrite(_libraryFile, libJson);
    });
    return _persistChain;
  }

  Future<void> _atomicWrite(File target, String content) async {
    final bytes = utf8.encode(content);
    // Other managers can replace either file, even with the same size and mtime.
    if (await _matchesFile(target, bytes)) return;

    await target.parent.create(recursive: true);
    final tmp = File('${target.path}.$pid.${_defaultId()}.tmp');
    await tmp.create(exclusive: true);
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      // Never delete the destination on failure. It may belong to another writer.
      await tmp.rename(target.path);
    } catch (_) {
      try {
        await tmp.delete();
      } on FileSystemException {
        // Preserve the original write or rename error.
      }
      rethrow;
    }
  }

  Future<bool> _matchesFile(File target, List<int> bytes) async {
    try {
      if (await target.length() != bytes.length) return false;
      final current = await target.readAsBytes();
      if (current.length != bytes.length) return false;
      for (var i = 0; i < bytes.length; i++) {
        if (current[i] != bytes[i]) return false;
      }
      return true;
    } on FileSystemException {
      // Missing or unreadable files still need the normal write attempt.
      return false;
    }
  }
}
