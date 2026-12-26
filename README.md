# MyApps-Downloads

## 1.2.4

The download manager checks task and library snapshots independently, keeping unchanged files in place. It restores missing files and detects same-size replacements, even when the modification time matches. Failed saves leave the previous destination intact, clean up their own temporary files and allow the next save to retry. Changed snapshots still flush before publication.

## 1.2.3

Added lease-based stale-lock recovery for `.myanime_index.lock` (`defaultIndexLockTtl = 60s`): `IndexLockFilesystem.tryLockIndex` writes JSON lease metadata (`token` + UTC `createdAt`), `indexLockModifiedAt` allows safe expiry of legacy empty locks left by pre-1.2.3 writers (while ignoring future-skewed NAS timestamps when a JSON `createdAt` is present), `_locked()` re-verifies stale locks after a short jitter before reclaiming them, `save()` confirms lock ownership before publishing `.myanime_index.db`, and `_releaseLock()` checks the owner token and retries transient deletion errors up to 3 times. `LibraryIndexDb.lastSaveError` records the exact cause of any failed root save and is surfaced in `MediaLibraryHub.recordEntry`. `MediaLibraryHub.deleteEntry()` now persists `.myanime_index.db` before deleting backing video/subtitle files on writable online libraries and rolls back in-memory removal via `restoreRemoved()` if root persistence fails. `LocalDirectoryFilesystem.writeSidecarBytes` also cleans up temporary `.tmp` files if writing or renaming fails.

## 1.2.2

`DownloadManager._organizeCompletedTask` copies staged videos and sidecar subtitles with `moveSource: false`, verifies destination byte lengths, and awaits `onEntryOrganized` before deleting each entry's staged files (preserving partial batch `outputs` and refusing to mark an empty staging directory `completed` with no outputs). `DownloadManager.resume` and HTTP `reconcile` re-run organization when completed staging media is already present instead of re-downloading and overwriting it. `cleanupOrphanStaging` preserves failed tasks' staging directories and accepts `preserveDirectoryNames` for active transfer scratch folders. `LocalDirectoryFilesystem.importLocalFile` cleans stale `.importing` temp files for the target name, writes to a hidden `.<name>.<ts>.importing` file, re-verifies final length after rename (deleting a mismatched destination), and ignores `.importing` artifacts in `ignoredArtifactExtensions`.

## 1.2.1

Portable SQLite metadata includes a library UUID and revision. Writers rebase changed paths on the latest root under an exclusive `.myanime_index.lock` on local and SMB roots. A busy lock fails safely after bounded retries. After an interrupted process, remove a leftover lock only when all writers have stopped. SAF uses in-process serialization. Writable saves verify the published bytes and report failure before source cleanup. HTTP resumes validate ranges and use available strong ETags or Last-Modified dates with If-Range.

Independent pure-Dart package for download queues, aria2 JSON-RPC 2.0 control (including magnet `followedBy` GID chaining and restart recovery), resumable HTTP(S) downloads, configurable directory organization (`Year/Quarter/Anime/Episode`), automatic sidecar subtitle discovery, manual-copy auto-matching, portable per-library incremental SQLite index databases (`.myanime_index.db`, with automatic migration from legacy `.myanime_index.json`), and multi-library coordination (local folders, Android SAF, and SMB shares).

This package contains **no Flutter dependencies and no app-specific binaries**. Applications supply platform `aria2c` lifecycle management, SAF/SMB filesystem adapters, and store-flavor exclusion.
