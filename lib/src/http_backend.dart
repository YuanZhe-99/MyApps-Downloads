/// Pure-Dart resumable HTTP(S) direct downloader for non-magnet media targets.
library;

import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'layout.dart';

/// Live progress snapshot emitted by `HttpDownloadBackend`.
typedef HttpDownloadProgress = ({
  int completedBytes,
  int totalBytes,
  int speedBytesPerSec,
});

/// Running direct HTTP(S) download handle supporting pause and cancellation.
class HttpDownloadHandle {
  final Future<File> done;
  final Future<void> Function() pause;
  final Future<void> Function() cancel;

  /// Purpose: Expose control and completion hooks for one active HTTP download.
  /// Inputs: Completion `done` future, `pause` callback and `cancel` callback.
  /// Returns: `HttpDownloadHandle`.
  /// Side effects: None.
  /// Notes: `pause` keeps the `.part` file for Range resume; `cancel` deletes it.
  const HttpDownloadHandle({
    required this.done,
    required this.pause,
    required this.cancel,
  });
}

/// Sentinel thrown internally when an HTTP download is paused by the user.
class HttpDownloadPausedException implements Exception {
  const HttpDownloadPausedException();
}

/// Sentinel thrown internally when an HTTP download is canceled by the user.
class HttpDownloadCanceledException implements Exception {
  const HttpDownloadCanceledException();
}

/// Pure-Dart resumable HTTP(S) downloader using `.part` staging files and HTTP `Range`.
class HttpDownloadBackend {
  final http.Client _client;
  final bool _ownsClient;

  /// Purpose: Create a resumable HTTP(S) downloader requiring no external binaries.
  /// Inputs: Optional injectable `http.Client`.
  /// Returns: `HttpDownloadBackend`.
  /// Side effects: Allocates an HTTP client if omitted.
  /// Notes: Used for `DownloadTargetKind.http` when aria2 is unavailable or bypassed.
  HttpDownloadBackend({http.Client? client})
    : _client = client ?? http.Client(),
      _ownsClient = client == null;

  /// Purpose: Dispose owned HTTP client resources.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Closes internal client when owned.
  /// Notes: None.
  void close() {
    if (_ownsClient) _client.close();
  }

  /// Purpose: Start or resume downloading an HTTP(S) URI into a staging directory.
  /// Inputs: Target `uri`, `stagingDir`, optional `suggestedFileName`, optional `headers` and `onProgress` callback.
  /// Returns: `HttpDownloadHandle` whose `done` future resolves to the completed staged `File`.
  /// Side effects: Performs HTTP GET (with `Range` when resuming), writes `.part` file, renames atomically on completion.
  /// Notes: Validate every partial range, use If-Range when possible and publish only complete media.
  HttpDownloadHandle start({
    required Uri uri,
    required Directory stagingDir,
    String? suggestedFileName,
    Map<String, String> headers = const {},
    void Function(HttpDownloadProgress progress)? onProgress,
  }) {
    var paused = false;
    var canceled = false;
    StreamSubscription<List<int>>? sub;
    IOSink? sink;
    final completer = Completer<File>();

    Future<void> run() async {
      await stagingDir.create(recursive: true);
      final rawName =
          (suggestedFileName != null && suggestedFileName.trim().isNotEmpty)
          ? suggestedFileName
          : (uri.pathSegments.isNotEmpty && uri.pathSegments.last.isNotEmpty
                ? Uri.decodeComponent(uri.pathSegments.last)
                : 'download.bin');
      final finalName = sanitizeFileName(rawName);
      final finalFile = File(p.join(stagingDir.path, finalName));
      final partFile = File('${finalFile.path}.part');

      final validatorFile = File('${partFile.path}.validator.part');
      int? expectedTotal;
      var restarted = false;
      while (true) {
        if (paused) throw const HttpDownloadPausedException();
        if (canceled) throw const HttpDownloadCanceledException();
        var existingBytes = 0;
        if (await partFile.exists()) {
          existingBytes = await partFile.length();
        }

        final request = http.Request('GET', uri);
        request.headers.addAll(headers);
        request.headers['Accept-Encoding'] = 'identity';
        String? validator;
        if (existingBytes > 0) {
          request.headers['Range'] = 'bytes=$existingBytes-';
          if (await validatorFile.exists()) {
            validator = await validatorFile.readAsString();
            request.headers['If-Range'] = validator;
          }
        }

        final response = await _client.send(request);
        if (canceled) {
          throw const HttpDownloadCanceledException();
        }
        if (paused) {
          throw const HttpDownloadPausedException();
        }

        if (response.statusCode == 416 && existingBytes > 0 && !restarted) {
          await response.stream.listen(null).cancel();
          await partFile.delete();
          expectedTotal = null;
          restarted = true;
          continue;
        }
        if (response.statusCode != 200 && response.statusCode != 206) {
          await response.stream.listen(null).cancel();
          throw HttpException(
            'HTTP ${response.statusCode} while downloading',
            uri: uri,
          );
        }

        final resuming = response.statusCode == 206 && existingBytes > 0;
        var received = resuming ? existingBytes : 0;
        final contentLen = response.contentLength ?? -1;
        final tag = response.headers['etag'];
        final fresh = tag != null && !tag.startsWith('W/')
            ? tag
            : response.headers['last-modified'];
        var endExclusive = contentLen;
        if (response.statusCode == 206) {
          final range = RegExp(
            r'^bytes (\d+)-(\d+)/(\d+)$',
            caseSensitive: false,
          ).firstMatch(response.headers['content-range'] ?? '');
          final start = int.tryParse(range?[1] ?? '') ?? -1;
          endExclusive = (int.tryParse(range?[2] ?? '') ?? -1) + 1;
          final length = int.tryParse(range?[3] ?? '') ?? -1;
          if (start != existingBytes ||
              endExclusive <= start ||
              endExclusive > length ||
              (expectedTotal != null && expectedTotal != length) ||
              (contentLen >= 0 && contentLen != endExclusive - start) ||
              (validator != null && fresh != null && validator != fresh)) {
            await response.stream.listen(null).cancel();
            throw HttpException('Invalid or changed HTTP range', uri: uri);
          }
          expectedTotal = length;
        } else {
          expectedTotal = contentLen;
          if (existingBytes > 0) await partFile.delete();
        }
        if (fresh != null) {
          await validatorFile.writeAsString(fresh, flush: true);
        } else if (!resuming && await validatorFile.exists()) {
          await validatorFile.delete();
        }
        final totalBytes = expectedTotal > 0 ? expectedTotal : 0;

        sink = partFile.openWrite(
          mode: resuming ? FileMode.append : FileMode.write,
        );

        var lastTick = DateTime.now();
        var bytesSinceTick = 0;
        var lastSpeed = 0;

        final streamDone = Completer<void>();
        sub = response.stream.listen(
          (chunk) {
            if (paused || canceled) return;
            sink?.add(chunk);
            received += chunk.length;
            bytesSinceTick += chunk.length;
            final now = DateTime.now();
            final elapsedMs = now.difference(lastTick).inMilliseconds;
            if (elapsedMs >= 400) {
              lastSpeed = ((bytesSinceTick * 1000) / elapsedMs).round();
              bytesSinceTick = 0;
              lastTick = now;
              onProgress?.call((
                completedBytes: received,
                totalBytes: totalBytes,
                speedBytesPerSec: lastSpeed,
              ));
            }
          },
          onError: (Object err, StackTrace st) {
            if (!streamDone.isCompleted) streamDone.completeError(err, st);
          },
          onDone: () {
            if (!streamDone.isCompleted) streamDone.complete();
          },
          cancelOnError: true,
        );

        await streamDone.future;
        await sink?.flush();
        await sink?.close();
        sink = null;

        if (canceled) {
          if (await partFile.exists()) await partFile.delete();
          throw const HttpDownloadCanceledException();
        }
        if (paused) {
          throw const HttpDownloadPausedException();
        }

        if (received == 0 ||
            (endExclusive >= 0 && received != endExclusive) ||
            await partFile.length() != received) {
          if (received > endExclusive && endExclusive >= 0) {
            await partFile.delete();
          }
          throw HttpException('Incomplete HTTP response', uri: uri);
        }
        if (received < totalBytes) continue;
        if (await validatorFile.exists()) await validatorFile.delete();
        onProgress?.call((
          completedBytes: received,
          totalBytes: totalBytes > 0 ? totalBytes : received,
          speedBytesPerSec: 0,
        ));

        if (await finalFile.exists()) await finalFile.delete();
        await partFile.rename(finalFile.path);
        if (!completer.isCompleted) completer.complete(finalFile);
        return;
      }
    }

    run().catchError((Object err, StackTrace st) async {
      try {
        await sub?.cancel();
        await sink?.close();
      } catch (_) {}
      if (!completer.isCompleted) completer.completeError(err, st);
    });

    return HttpDownloadHandle(
      done: completer.future,
      pause: () async {
        paused = true;
        await sub?.cancel();
        try {
          await sink?.flush();
          await sink?.close();
        } catch (_) {}
        sink = null;
        if (!completer.isCompleted) {
          completer.completeError(const HttpDownloadPausedException());
        }
      },
      cancel: () async {
        canceled = true;
        await sub?.cancel();
        try {
          await sink?.close();
        } catch (_) {}
        sink = null;
        if (!completer.isCompleted) {
          completer.completeError(const HttpDownloadCanceledException());
        }
      },
    );
  }
}
