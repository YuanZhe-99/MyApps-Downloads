/// Storage filesystem abstraction supporting both POSIX directories and Android SAF trees.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'layout.dart';

/// Progress callback reporting `(transferredBytes, totalBytes)` during file import/export.
typedef TransferProgressCallback =
    void Function(int transferredBytes, int totalBytes);

/// Thrown when an in-flight file transfer is explicitly canceled by the caller.
class TransferCanceledException implements Exception {
  final String message;

  /// Purpose: Signal clean user-initiated cancellation of an active file transfer.
  /// Inputs: Optional diagnostic `message`.
  /// Returns: `TransferCanceledException`.
  /// Side effects: None.
  /// Notes: Callers should clean up partial destination files when catching this.
  const TransferCanceledException([this.message = 'Transfer canceled']);

  @override
  String toString() => message;
}

/// Metadata for one file discovered under a `DownloadFilesystem`.
class FsEntry {
  final String relativePath;
  final int sizeBytes;
  final DateTime? modifiedAt;

  /// Purpose: Describe a file inside the managed download/library root.
  /// Inputs: Forward-slash `relativePath`, byte size and optional modification timestamp.
  /// Returns: Immutable `FsEntry`.
  /// Side effects: None.
  /// Notes: None.
  const FsEntry({
    required this.relativePath,
    required this.sizeBytes,
    this.modifiedAt,
  });
}

/// Platform-neutral contract for organizing, reading, exporting and deleting media files.
abstract interface class DownloadFilesystem {
  /// Purpose: List all regular files recursively under the root (or an optional relative subfolder).
  /// Inputs: Optional `underRelativeDir` (forward slashes).
  /// Returns: List of `FsEntry` items with forward-slash relative paths.
  /// Side effects: Reads directory tree.
  /// Notes: Implementations must ignore hidden dot-directories such as `.downloading`.
  Future<List<FsEntry>> listFilesRecursive({String? underRelativeDir});

  /// Purpose: Check whether a relative file path exists.
  /// Inputs: Forward-slash `relativePath`.
  /// Returns: `true` if the file exists.
  /// Side effects: Filesystem stat.
  /// Notes: Never escapes the configured root.
  Future<bool> exists(String relativePath);

  /// Purpose: Query the byte length of an existing file.
  /// Inputs: Forward-slash `relativePath`.
  /// Returns: Size in bytes, or `0` if missing.
  /// Side effects: Filesystem stat.
  /// Notes: None.
  Future<int> fileSize(String relativePath);

  /// Purpose: Import a local staging file into `targetRelativeDir/targetFileName`, resolving collisions safely.
  /// Inputs: Local POSIX `localSourcePath`, `targetRelativeDir` (forward slashes), `targetFileName`, whether to delete the source after verified copy/move, and optional `onProgress` callback.
  /// Returns: Final relative path (forward slashes) written inside the root.
  /// Side effects: Creates directories, moves or copies bytes, and optionally removes `localSourcePath`.
  /// Notes: Same-volume POSIX moves are zero-copy renames; cross-volume, Android SAF, and SMB stream bytes while reporting progress.
  Future<String> importLocalFile(
    String localSourcePath,
    String targetRelativeDir,
    String targetFileName, {
    bool moveSource = true,
    TransferProgressCallback? onProgress,
  });

  /// Purpose: Move an existing file inside this root to a new organized relative location.
  /// Inputs: Current `fromRelativePath`, `toRelativeDir` and `toFileName`.
  /// Returns: Final relative path after move.
  /// Side effects: Moves file and cleans empty parent directories.
  /// Notes: No-op returning normalized path when source and destination already match.
  Future<String> moveFile(
    String fromRelativePath,
    String toRelativeDir,
    String toFileName,
  );

  /// Purpose: Export a managed file to a local POSIX destination file path.
  /// Inputs: Source `relativePath`, destination POSIX file path, and optional `onProgress` callback.
  /// Returns: Completion.
  /// Side effects: Writes a copy to `destinationLocalPath`.
  /// Notes: Leaves the original managed file untouched.
  Future<void> copyOut(
    String relativePath,
    String destinationLocalPath, {
    TransferProgressCallback? onProgress,
  });

  /// Purpose: Delete a managed file inside this root.
  /// Inputs: Forward-slash `relativePath`.
  /// Returns: `true` if a file was deleted, `false` if already absent.
  /// Side effects: Removes the file and prunes empty parent folders up to root.
  /// Notes: Rejects path traversal attempts.
  Future<bool> deleteFile(String relativePath);

  /// Purpose: Resolve a direct POSIX path when this filesystem is local, or null for virtual trees (Android SAF / remote SMB).
  /// Inputs: Forward-slash `relativePath`.
  /// Returns: Absolute host path or null.
  /// Side effects: None.
  /// Notes: Callers use this for zero-overhead local playback on desktop/app-private storage, and fall back to stream handles when null.
  String? resolveDirectLocalPath(String relativePath);

  /// Purpose: Read a small UTF-8 sidecar metadata file (such as legacy `.myanime_index.json`) stored in the library root.
  /// Inputs: Root-level filename (must not contain path separators or `..`).
  /// Returns: File contents or null when absent or unreadable.
  /// Side effects: Reads one file from the library root.
  /// Notes: Enables automatic migration from legacy JSON sidecar files.
  Future<String?> readSidecarFile(String fileName);

  /// Purpose: Atomically write a small UTF-8 sidecar metadata file in the library root.
  /// Inputs: Root-level filename and UTF-8 `content`.
  /// Returns: `true` if written, `false` if the library is read-only or unavailable.
  /// Side effects: Writes/renames a hidden metadata file in the library root.
  /// Notes: Must never throw on read-only shares so read-only NAS libraries degrade gracefully to local mirror caches.
  Future<bool> writeSidecarFile(String fileName, String content);

  /// Purpose: Read raw bytes of a root-level sidecar file (such as `.myanime_index.db`).
  /// Inputs: Root-level filename (must not contain path separators or `..`).
  /// Returns: File bytes or null when absent or unreadable.
  /// Side effects: Reads one file from the library root.
  /// Notes: Enables portable per-library SQLite databases across POSIX, Android SAF, and SMB libraries.
  Future<Uint8List?> readSidecarBytes(String fileName);

  /// Purpose: Atomically write raw bytes of a root-level sidecar file (such as `.myanime_index.db`).
  /// Inputs: Root-level filename and binary `bytes`.
  /// Returns: `true` if written, `false` if the library is read-only or unavailable.
  /// Side effects: Writes/renames a hidden metadata file in the library root.
  /// Notes: Must never throw on read-only shares so read-only NAS libraries degrade gracefully to local mirror caches.
  Future<bool> writeSidecarBytes(String fileName, Uint8List bytes);

  /// Purpose: Delete a root-level sidecar file (such as legacy `.myanime_index.json` after verified SQLite migration).
  /// Inputs: Root-level filename (must not contain path separators or `..`).
  /// Returns: `true` if deleted, `false` if absent, read-only, or unavailable.
  /// Side effects: Removes the root-level file when writable.
  /// Notes: Must never throw on read-only shares.
  Future<bool> deleteSidecarFile(String fileName);
}

const indexLockName = '.myanime_index.lock';

/// Default lease lifetime before an abandoned `.myanime_index.lock` may be reclaimed.
const defaultIndexLockTtl = Duration(seconds: 60);

abstract interface class IndexLockFilesystem implements DownloadFilesystem {
  /// Purpose: Reserve exclusive index publication across devices.
  /// Inputs: Optional UTF-8 `payload` storing lock owner token and UTC timestamp.
  /// Returns: Whether the lock was created.
  /// Side effects: Creates a root sidecar exclusively and writes `payload` when provided.
  /// Notes: The owner releases it via deleteSidecarFile.
  Future<bool> tryLockIndex({String? payload});

  /// Purpose: Query the last-modified UTC timestamp of `.myanime_index.lock` for stale-lock recovery.
  /// Inputs: None.
  /// Returns: UTC modification time, or null when the lock is absent or unreadable.
  /// Side effects: Reads lock file metadata from the library root.
  /// Notes: Allows safe expiry of legacy empty lock files left by crashed writers.
  Future<DateTime?> indexLockModifiedAt();
}

/// POSIX implementation of `DownloadFilesystem` backed by a normal host `Directory`.
class LocalDirectoryFilesystem implements IndexLockFilesystem {
  final Directory rootDir;

  /// Purpose: Manage organized media files inside a regular host directory (Windows, macOS, or Android app-private storage).
  /// Inputs: Root `Directory`.
  /// Returns: `LocalDirectoryFilesystem`.
  /// Side effects: None until operations run.
  /// Notes: Enforces strict root containment against `..` traversal.
  const LocalDirectoryFilesystem(this.rootDir);

  /// Purpose: Acquire an exclusive root lock using create-new semantics and optional lease payload.
  /// Inputs: Optional UTF-8 `payload` written immediately after exclusive creation.
  /// Returns: False on contention.
  /// Side effects: Creates the lock file and writes `payload` when supplied; removes lock if writing fails.
  /// Notes: Never overwrite another writer's lock.
  @override
  Future<bool> tryLockIndex({String? payload}) async {
    await rootDir.create(recursive: true);
    final lockFile = _resolveSidecarFile(indexLockName);
    try {
      await lockFile.create(exclusive: true);
    } on PathExistsException {
      return false;
    }
    if (payload != null && payload.isNotEmpty) {
      try {
        await lockFile.writeAsString(payload, flush: true);
      } catch (_) {
        try {
          if (await lockFile.exists()) await lockFile.delete();
        } catch (_) {}
        rethrow;
      }
    }
    return true;
  }

  /// Purpose: Return the UTC modification time of `.myanime_index.lock` when present.
  /// Inputs: None.
  /// Returns: UTC `DateTime` or null when absent or unreadable.
  /// Side effects: Calls `File.stat()`.
  /// Notes: Enables safe stale-lock expiry for legacy empty locks.
  @override
  Future<DateTime?> indexLockModifiedAt() async {
    try {
      final stat = await _resolveSidecarFile(indexLockName).stat();
      if (stat.type == FileSystemEntityType.notFound) return null;
      return stat.modified.toUtc();
    } catch (_) {
      return null;
    }
  }

  /// Purpose: Normalize and validate a relative path so it never escapes `rootDir`.
  /// Inputs: Forward-slash relative path.
  /// Returns: Resolved absolute `File` inside `rootDir`.
  /// Side effects: None.
  /// Notes: Throws `ArgumentError` on path traversal attempts.
  File _resolveSafeFile(String relativePath) {
    final cleaned = relativePath
        .replaceAll('\\', '/')
        .split('/')
        .where((s) => s.isNotEmpty && s != '.')
        .toList();
    if (cleaned.isEmpty || cleaned.any((s) => s == '..')) {
      throw ArgumentError('Invalid relative path: $relativePath');
    }
    final rootCanonical = p.normalize(rootDir.absolute.path);
    final resolved = p.normalize(p.joinAll([rootCanonical, ...cleaned]));
    if (!p.isWithin(rootCanonical, resolved) && resolved != rootCanonical) {
      throw ArgumentError('Path escapes download root: $relativePath');
    }
    return File(resolved);
  }

  /// Purpose: Resolve and validate an optional relative directory inside `rootDir`.
  /// Inputs: Forward-slash relative directory (empty string means `rootDir`).
  /// Returns: `Directory` inside `rootDir`.
  /// Side effects: None.
  /// Notes: Rejects `..` traversal.
  Directory _resolveSafeDir(String relativeDir) {
    final cleaned = relativeDir
        .replaceAll('\\', '/')
        .split('/')
        .where((s) => s.isNotEmpty && s != '.')
        .toList();
    if (cleaned.any((s) => s == '..')) {
      throw ArgumentError('Invalid relative directory: $relativeDir');
    }
    final rootCanonical = p.normalize(rootDir.absolute.path);
    if (cleaned.isEmpty) return Directory(rootCanonical);
    final resolved = p.normalize(p.joinAll([rootCanonical, ...cleaned]));
    if (!p.isWithin(rootCanonical, resolved) && resolved != rootCanonical) {
      throw ArgumentError('Directory escapes download root: $relativeDir');
    }
    return Directory(resolved);
  }

  @override
  Future<List<FsEntry>> listFilesRecursive({String? underRelativeDir}) async {
    final startDir = (underRelativeDir == null || underRelativeDir.isEmpty)
        ? rootDir
        : _resolveSafeDir(underRelativeDir);
    if (!await startDir.exists()) return const [];

    final rootPath = p.normalize(rootDir.absolute.path);
    final entries = <FsEntry>[];

    Future<void> walk(Directory dir) async {
      await for (final entity in dir.list(followLinks: false)) {
        final name = p.basename(entity.path);
        // Skip `.downloading`, `.Trash`, etc.
        if (name.startsWith('.')) {
          continue;
        }
        if (entity is Directory) {
          await walk(entity);
        } else if (entity is File) {
          final rel = p
              .relative(p.normalize(entity.absolute.path), from: rootPath)
              .replaceAll('\\', '/');
          final stat = await entity.stat();
          entries.add(
            FsEntry(
              relativePath: rel,
              sizeBytes: stat.size,
              modifiedAt: stat.modified.toUtc(),
            ),
          );
        }
      }
    }

    await walk(startDir);
    entries.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    return entries;
  }

  @override
  Future<bool> exists(String relativePath) async {
    try {
      return await _resolveSafeFile(relativePath).exists();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<int> fileSize(String relativePath) async {
    try {
      final f = _resolveSafeFile(relativePath);
      if (!await f.exists()) return 0;
      return await f.length();
    } catch (_) {
      return 0;
    }
  }

  /// Purpose: List existing filenames in `dir` for collision-safe naming.
  /// Inputs: Target `Directory`.
  /// Returns: Set of existing basenames.
  /// Side effects: Directory listing.
  /// Notes: Creates directory if absent.
  Future<Set<String>> _existingNames(Directory dir) async {
    if (!await dir.exists()) {
      await dir.create(recursive: true);
      return const {};
    }
    final names = <String>{};
    await for (final entity in dir.list(followLinks: false)) {
      names.add(p.basename(entity.path));
    }
    return names;
  }

  /// Purpose: Stream-copy a local file in 256 KB chunks while reporting throttled byte progress.
  /// Inputs: `source`, `dest`, expected byte length, and optional `onProgress`.
  /// Returns: Total bytes copied.
  /// Side effects: Writes `dest` sequentially and flushes before closing.
  /// Notes: Propagates exceptions (including `TransferCanceledException`) after closing handles cleanly.
  Future<int> _streamCopyWithProgress(
    File source,
    File dest,
    int expectedLen,
    TransferProgressCallback? onProgress,
  ) async {
    final rafIn = await source.open(mode: FileMode.read);
    final rafOut = await dest.open(mode: FileMode.write);
    var copied = 0;
    try {
      const chunkSize = 256 * 1024;
      final sw = Stopwatch()..start();
      var lastEmitMs = -1000;
      onProgress?.call(0, expectedLen);
      while (true) {
        final chunk = await rafIn.read(chunkSize);
        if (chunk.isEmpty) break;
        await rafOut.writeFrom(chunk);
        copied += chunk.length;
        if (onProgress != null) {
          final nowMs = sw.elapsedMilliseconds;
          if (nowMs - lastEmitMs >= 100 || copied >= expectedLen) {
            lastEmitMs = nowMs;
            onProgress(copied, expectedLen);
          }
        }
      }
      await rafOut.flush();
      return copied;
    } finally {
      await rafIn.close();
      await rafOut.close();
    }
  }

  /// Purpose: Delete leftover `.importing` temp files for `cleanName` left behind by an interrupted transfer.
  /// Inputs: Target `Directory` and sanitized final filename `cleanName`.
  /// Returns: Completion.
  /// Side effects: Best-effort deletes `<cleanName>.importing` and `.<cleanName>.*.importing` (case-insensitive).
  /// Notes: Swallows I/O errors so cleanup never masks the subsequent import or original failure.
  Future<void> _cleanupStaleImportingFiles(
    Directory targetDir,
    String cleanName,
  ) async {
    try {
      if (!await targetDir.exists()) return;
      final lower = cleanName.toLowerCase();
      final legacyName = '$lower.importing';
      final dotPrefix = '.$lower.';
      await for (final entity in targetDir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path).toLowerCase();
        if (name == legacyName ||
            (name.startsWith(dotPrefix) && name.endsWith('.importing'))) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// Purpose: Copy `source` to a hidden temp file in `destFile`'s folder, verify written bytes, atomically rename, and verify final length.
  /// Inputs: `source`, `destFile`, `expectedLen`, and optional `onProgress`.
  /// Returns: Completion.
  /// Side effects: Writes and renames a hidden `.importing` file; removes partial temp or mismatched destination on failure without touching `source`.
  /// Notes: Wraps cleanup probes in try/catch so disconnected SMB mounts cannot mask the original exception.
  Future<void> _copyAndVerifyInto(
    File source,
    File destFile,
    int expectedLen,
    TransferProgressCallback? onProgress,
  ) async {
    final safeName = p.basename(destFile.path);
    final tmp = File(
      p.join(
        destFile.parent.path,
        '.$safeName.${DateTime.now().microsecondsSinceEpoch}.importing',
      ),
    );
    var renamed = false;
    try {
      final copiedLen = await _streamCopyWithProgress(
        source,
        tmp,
        expectedLen,
        onProgress,
      );
      if (copiedLen != expectedLen) {
        throw FileSystemException(
          'Copied size mismatch ($copiedLen != $expectedLen)',
          destFile.path,
        );
      }
      await tmp.rename(destFile.path);
      renamed = true;
      final actualLen = await destFile.length();
      if (actualLen != expectedLen) {
        throw FileSystemException(
          'Destination size mismatch ($actualLen != $expectedLen)',
          destFile.path,
        );
      }
    } catch (_) {
      try {
        if (!renamed && await tmp.exists()) await tmp.delete();
      } catch (_) {}
      if (renamed) {
        try {
          if (await destFile.exists()) await destFile.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  @override
  Future<String> importLocalFile(
    String localSourcePath,
    String targetRelativeDir,
    String targetFileName, {
    bool moveSource = true,
    TransferProgressCallback? onProgress,
  }) async {
    final source = File(localSourcePath);
    if (!await source.exists()) {
      throw FileSystemException('Source file does not exist', localSourcePath);
    }
    final expectedLen = await source.length();
    final targetDir = _resolveSafeDir(targetRelativeDir);
    final cleanName = sanitizeFileName(targetFileName);
    await _cleanupStaleImportingFiles(targetDir, cleanName);
    final existing = await _existingNames(targetDir);
    final safeName = resolveUniqueFileName(cleanName, existing);
    final destFile = File(p.join(targetDir.path, safeName));

    if (moveSource) {
      try {
        await source.rename(destFile.path);
        onProgress?.call(expectedLen, expectedLen);
      } on FileSystemException {
        // Cross-device move fallback (including Windows UNC / macOS NetFS SMB shares):
        // stream-copy to hidden temp with progress, verify size, rename, re-verify, then remove source.
        await _copyAndVerifyInto(source, destFile, expectedLen, onProgress);
        await source.delete();
      }
    } else {
      await _copyAndVerifyInto(source, destFile, expectedLen, onProgress);
    }

    final rootPath = p.normalize(rootDir.absolute.path);
    return p
        .relative(p.normalize(destFile.absolute.path), from: rootPath)
        .replaceAll('\\', '/');
  }

  @override
  Future<String> moveFile(
    String fromRelativePath,
    String toRelativeDir,
    String toFileName,
  ) async {
    final sourceFile = _resolveSafeFile(fromRelativePath);
    final targetDir = _resolveSafeDir(toRelativeDir);
    final cleanName = sanitizeFileName(toFileName);
    final desiredDest = File(p.join(targetDir.path, cleanName));

    if (p.normalize(sourceFile.absolute.path).toLowerCase() ==
        p.normalize(desiredDest.absolute.path).toLowerCase()) {
      final rootPath = p.normalize(rootDir.absolute.path);
      return p
          .relative(p.normalize(sourceFile.absolute.path), from: rootPath)
          .replaceAll('\\', '/');
    }

    final newRel = await importLocalFile(
      sourceFile.path,
      toRelativeDir,
      cleanName,
      moveSource: true,
    );
    await _pruneEmptyParents(sourceFile.parent);
    return newRel;
  }

  @override
  Future<void> copyOut(
    String relativePath,
    String destinationLocalPath, {
    TransferProgressCallback? onProgress,
  }) async {
    final source = _resolveSafeFile(relativePath);
    final dest = File(destinationLocalPath);
    await dest.parent.create(recursive: true);
    if (onProgress == null) {
      await source.copy(dest.path);
      return;
    }
    final expectedLen = await source.length();
    try {
      await _streamCopyWithProgress(source, dest, expectedLen, onProgress);
    } catch (_) {
      try {
        if (await dest.exists()) await dest.delete();
      } catch (_) {}
      rethrow;
    }
  }

  @override
  Future<bool> deleteFile(String relativePath) async {
    final file = _resolveSafeFile(relativePath);
    if (!await file.exists()) return false;
    final parent = file.parent;
    await file.delete();
    await _pruneEmptyParents(parent);
    return true;
  }

  /// Purpose: Remove empty subdirectories climbing up toward (but never deleting) `rootDir`.
  /// Inputs: Starting parent `Directory`.
  /// Returns: Completion.
  /// Side effects: Deletes empty directories.
  /// Notes: Stops safely at `rootDir` or any non-empty directory.
  Future<void> _pruneEmptyParents(Directory start) async {
    final rootPath = p.normalize(rootDir.absolute.path).toLowerCase();
    var current = start;
    while (p.normalize(current.absolute.path).toLowerCase() != rootPath &&
        p.isWithin(
          rootPath,
          p.normalize(current.absolute.path).toLowerCase(),
        )) {
      if (!await current.exists()) break;
      final isEmpty = await current.list(followLinks: false).isEmpty;
      if (!isEmpty) break;
      try {
        await current.delete();
      } catch (_) {
        break;
      }
      current = current.parent;
    }
  }

  @override
  String? resolveDirectLocalPath(String relativePath) {
    try {
      return _resolveSafeFile(relativePath).path;
    } catch (_) {
      return null;
    }
  }

  File _resolveSidecarFile(String fileName) {
    if (fileName.isEmpty ||
        fileName.contains('/') ||
        fileName.contains('\\') ||
        fileName == '.' ||
        fileName == '..') {
      throw ArgumentError('Invalid sidecar filename: $fileName');
    }
    return File(p.join(p.normalize(rootDir.absolute.path), fileName));
  }

  @override
  Future<String?> readSidecarFile(String fileName) async {
    final bytes = await readSidecarBytes(fileName);
    if (bytes == null) return null;
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> writeSidecarFile(String fileName, String content) =>
      writeSidecarBytes(fileName, Uint8List.fromList(utf8.encode(content)));

  @override
  Future<Uint8List?> readSidecarBytes(String fileName) async {
    try {
      final f = _resolveSidecarFile(fileName);
      return await f.readAsBytes();
    } on PathNotFoundException {
      return null;
    }
  }

  @override
  Future<bool> writeSidecarBytes(String fileName, Uint8List bytes) async {
    File? tmp;
    try {
      final f = _resolveSidecarFile(fileName);
      await f.parent.create(recursive: true);
      tmp = File(
        '${f.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
      );
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(f.path);
      return true;
    } catch (_) {
      if (tmp != null) {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
      }
      return false;
    }
  }

  @override
  Future<bool> deleteSidecarFile(String fileName) async {
    try {
      final f = _resolveSidecarFile(fileName);
      if (!await f.exists()) return false;
      await f.delete();
      return true;
    } catch (_) {
      return false;
    }
  }
}
