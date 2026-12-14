/// Pure-Dart JSON-RPC 2.0 client for local or remote aria2c instances.
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

/// Error raised by an aria2 JSON-RPC call.
class Aria2Exception implements Exception {
  final int? code;
  final String message;

  /// Purpose: Represent an aria2 RPC protocol or transport error.
  /// Inputs: Optional JSON-RPC `code` and diagnostic `message`.
  /// Returns: Exception instance.
  /// Side effects: None.
  /// Notes: Never embeds secret RPC tokens.
  const Aria2Exception(this.message, {this.code});

  @override
  String toString() => code == null
      ? 'Aria2Exception: $message'
      : 'Aria2Exception($code): $message';
}

/// One file reported by `aria2.tellStatus`.
class Aria2File {
  final int index;
  final String path;
  final int length;
  final int completedLength;
  final bool selected;

  /// Purpose: Represent a single file entry inside an aria2 download task.
  /// Inputs: 1-based `index`, host `path`, total `length`, `completedLength` and `selected` flag.
  /// Returns: Immutable `Aria2File`.
  /// Side effects: None.
  /// Notes: None.
  const Aria2File({
    required this.index,
    required this.path,
    required this.length,
    required this.completedLength,
    required this.selected,
  });

  /// Purpose: Parse one aria2 file entry from JSON.
  /// Inputs: Raw JSON map.
  /// Returns: `Aria2File`.
  /// Side effects: None.
  /// Notes: aria2 encodes integer fields as decimal strings.
  factory Aria2File.fromJson(Map<String, dynamic> json) => Aria2File(
    index: int.tryParse('${json['index'] ?? '0'}') ?? 0,
    path: '${json['path'] ?? ''}',
    length: int.tryParse('${json['length'] ?? '0'}') ?? 0,
    completedLength: int.tryParse('${json['completedLength'] ?? '0'}') ?? 0,
    selected: '${json['selected']}' != 'false',
  );
}

/// Live status snapshot returned by aria2 for one GID.
class Aria2Status {
  final String gid;
  final String status;
  final int totalLength;
  final int completedLength;
  final int downloadSpeed;
  final int uploadSpeed;
  final int connections;
  final int numSeeders;
  final String? errorCode;
  final String? errorMessage;
  final String dir;
  final List<Aria2File> files;
  final List<String> followedBy;
  final String? following;
  final String? infoHash;
  final String? bittorrentName;

  /// Purpose: Represent the parsed result of `aria2.tellStatus` / `tellActive` / `tellWaiting` / `tellStopped`.
  /// Inputs: GID, status string, byte/speed counters, file list and BitTorrent follow-up GIDs.
  /// Returns: Immutable `Aria2Status`.
  /// Side effects: None.
  /// Notes: `followedBy` is non-empty when a magnet metadata download transitions to the real payload GID.
  const Aria2Status({
    required this.gid,
    required this.status,
    required this.totalLength,
    required this.completedLength,
    required this.downloadSpeed,
    required this.uploadSpeed,
    required this.connections,
    required this.numSeeders,
    this.errorCode,
    this.errorMessage,
    required this.dir,
    required this.files,
    required this.followedBy,
    this.following,
    this.infoHash,
    this.bittorrentName,
  });

  /// Purpose: Parse an aria2 status object from JSON.
  /// Inputs: Raw JSON map.
  /// Returns: `Aria2Status`.
  /// Side effects: None.
  /// Notes: Safely parses stringified numbers and nested `bittorrent.info.name`.
  factory Aria2Status.fromJson(Map<String, dynamic> json) {
    final rawFiles = json['files'];
    final files = <Aria2File>[
      if (rawFiles is List)
        for (final f in rawFiles)
          if (f is Map) Aria2File.fromJson(Map<String, dynamic>.from(f)),
    ];
    final rawFollowed = json['followedBy'];
    final followedBy = <String>[
      if (rawFollowed is List)
        for (final g in rawFollowed)
          if ('$g'.isNotEmpty) '$g',
    ];
    String? btName;
    final bt = json['bittorrent'];
    if (bt is Map && bt['info'] is Map) {
      final n = (bt['info'] as Map)['name'];
      if (n is String && n.trim().isNotEmpty) btName = n.trim();
    }
    return Aria2Status(
      gid: '${json['gid'] ?? ''}',
      status: '${json['status'] ?? ''}',
      totalLength: int.tryParse('${json['totalLength'] ?? '0'}') ?? 0,
      completedLength: int.tryParse('${json['completedLength'] ?? '0'}') ?? 0,
      downloadSpeed: int.tryParse('${json['downloadSpeed'] ?? '0'}') ?? 0,
      uploadSpeed: int.tryParse('${json['uploadSpeed'] ?? '0'}') ?? 0,
      connections: int.tryParse('${json['connections'] ?? '0'}') ?? 0,
      numSeeders: int.tryParse('${json['numSeeders'] ?? '0'}') ?? 0,
      errorCode: json['errorCode'] == null ? null : '${json['errorCode']}',
      errorMessage: (json['errorMessage'] as String?)?.trim().isNotEmpty == true
          ? (json['errorMessage'] as String).trim()
          : null,
      dir: '${json['dir'] ?? ''}',
      files: files,
      followedBy: followedBy,
      following: json['following'] as String?,
      infoHash: json['infoHash'] as String?,
      bittorrentName: btName,
    );
  }
}

/// Global throughput and queue counters reported by `aria2.getGlobalStat`.
class Aria2GlobalStat {
  final int downloadSpeed;
  final int uploadSpeed;
  final int numActive;
  final int numWaiting;
  final int numStopped;

  /// Purpose: Carry global aria2 speed and task counts.
  /// Inputs: Download/upload speeds in bytes/sec and queue sizes.
  /// Returns: Immutable `Aria2GlobalStat`.
  /// Side effects: None.
  /// Notes: None.
  const Aria2GlobalStat({
    required this.downloadSpeed,
    required this.uploadSpeed,
    required this.numActive,
    required this.numWaiting,
    required this.numStopped,
  });

  /// Purpose: Parse `aria2.getGlobalStat` JSON result.
  /// Inputs: Raw JSON map.
  /// Returns: `Aria2GlobalStat`.
  /// Side effects: None.
  /// Notes: None.
  factory Aria2GlobalStat.fromJson(Map<String, dynamic> json) =>
      Aria2GlobalStat(
        downloadSpeed: int.tryParse('${json['downloadSpeed'] ?? '0'}') ?? 0,
        uploadSpeed: int.tryParse('${json['uploadSpeed'] ?? '0'}') ?? 0,
        numActive: int.tryParse('${json['numActive'] ?? '0'}') ?? 0,
        numWaiting: int.tryParse('${json['numWaiting'] ?? '0'}') ?? 0,
        numStopped: int.tryParse('${json['numStopped'] ?? '0'}') ?? 0,
      );
}

/// Minimal, dependency-light JSON-RPC 2.0 client for `aria2c`.
class Aria2RpcClient {
  final Uri endpoint;
  final String? secret;
  final http.Client _http;
  final bool _ownsClient;
  final Duration timeout;
  int _nextId = 1;

  /// Purpose: Create a client talking to an aria2 JSON-RPC endpoint.
  /// Inputs: Endpoint URI (e.g. `http://127.0.0.1:6800/jsonrpc`), optional RPC `secret`, optional `http.Client` and request `timeout`.
  /// Returns: `Aria2RpcClient`.
  /// Side effects: Allocates a default `http.Client` if none is supplied.
  /// Notes: Call `close()` when discarding a client that owns its HTTP client.
  Aria2RpcClient({
    required this.endpoint,
    this.secret,
    http.Client? client,
    this.timeout = const Duration(seconds: 10),
  }) : _http = client ?? http.Client(),
       _ownsClient = client == null;

  /// Purpose: Release owned HTTP resources.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Closes the internal HTTP client when owned.
  /// Notes: Safe to call once on teardown.
  void close() {
    if (_ownsClient) _http.close();
  }

  /// Purpose: Execute one aria2 JSON-RPC 2.0 method call.
  /// Inputs: RPC `method` name and positional `params` (excluding the secret token).
  /// Returns: Decoded JSON `result` payload.
  /// Side effects: Performs an HTTP POST to `endpoint`.
  /// Notes: Automatically prepends `token:<secret>` when configured.
  Future<Object?> call(String method, [List<Object?> params = const []]) async {
    final fullParams = <Object?>[
      if (secret != null && secret!.isNotEmpty) 'token:$secret',
      ...params,
    ];
    final body = jsonEncode({
      'jsonrpc': '2.0',
      'id': 'myapps-${_nextId++}',
      'method': method,
      'params': fullParams,
    });
    final http.Response response;
    try {
      response = await _http
          .post(
            endpoint,
            headers: const {'Content-Type': 'application/json'},
            body: body,
          )
          .timeout(timeout);
    } catch (e) {
      throw Aria2Exception('RPC connection failed: $e');
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      // aria2 returns HTTP 400/500 with a JSON-RPC error object; try decoding it first.
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map && decoded['error'] is Map) {
          final err = decoded['error'] as Map;
          throw Aria2Exception(
            '${err['message'] ?? 'RPC error'}',
            code: (err['code'] as num?)?.toInt(),
          );
        }
      } catch (e) {
        if (e is Aria2Exception) rethrow;
      }
      throw Aria2Exception('HTTP ${response.statusCode} from aria2 RPC');
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! Map) {
      throw const Aria2Exception('Invalid JSON-RPC response');
    }
    if (decoded['error'] is Map) {
      final err = decoded['error'] as Map;
      throw Aria2Exception(
        '${err['message'] ?? 'RPC error'}',
        code: (err['code'] as num?)?.toInt(),
      );
    }
    return decoded['result'];
  }

  /// Purpose: Fetch the aria2 server version string.
  /// Inputs: None.
  /// Returns: Version string (e.g. `1.37.0`).
  /// Side effects: Network RPC call.
  /// Notes: Also serves as a lightweight health check.
  Future<String> getVersion() async {
    final res = await call('aria2.getVersion');
    if (res is Map && res['version'] is String) {
      return res['version'] as String;
    }
    throw const Aria2Exception('Unexpected getVersion response');
  }

  /// Purpose: Query global speed and queue statistics.
  /// Inputs: None.
  /// Returns: `Aria2GlobalStat`.
  /// Side effects: Network RPC call.
  /// Notes: None.
  Future<Aria2GlobalStat> getGlobalStat() async {
    final res = await call('aria2.getGlobalStat');
    if (res is Map) {
      return Aria2GlobalStat.fromJson(Map<String, dynamic>.from(res));
    }
    throw const Aria2Exception('Unexpected getGlobalStat response');
  }

  /// Purpose: Enqueue a magnet URI or HTTP(S) URL in aria2.
  /// Inputs: List of equivalent URIs and optional aria2 per-download options (`dir`, `out`, etc.).
  /// Returns: Assigned aria2 GID string.
  /// Side effects: Creates a download task in aria2.
  /// Notes: None.
  Future<String> addUri(
    List<String> uris, {
    Map<String, String> options = const {},
  }) async {
    final res = await call('aria2.addUri', [
      uris,
      if (options.isNotEmpty) options,
    ]);
    if (res is String && res.isNotEmpty) return res;
    throw const Aria2Exception('Unexpected addUri response');
  }

  /// Purpose: Query live status for a single GID.
  /// Inputs: aria2 `gid`.
  /// Returns: `Aria2Status`.
  /// Side effects: Network RPC call.
  /// Notes: Throws `Aria2Exception` if the GID does not exist in aria2.
  Future<Aria2Status> tellStatus(String gid) async {
    final res = await call('aria2.tellStatus', [gid]);
    if (res is Map) {
      return Aria2Status.fromJson(Map<String, dynamic>.from(res));
    }
    throw const Aria2Exception('Unexpected tellStatus response');
  }

  /// Purpose: List currently active downloads.
  /// Inputs: None.
  /// Returns: List of `Aria2Status`.
  /// Side effects: Network RPC call.
  /// Notes: None.
  Future<List<Aria2Status>> tellActive() async =>
      _parseStatusList(await call('aria2.tellActive'));

  /// Purpose: List waiting and paused downloads.
  /// Inputs: Pagination `offset` and `num`.
  /// Returns: List of `Aria2Status`.
  /// Side effects: Network RPC call.
  /// Notes: None.
  Future<List<Aria2Status>> tellWaiting({
    int offset = 0,
    int num = 100,
  }) async => _parseStatusList(await call('aria2.tellWaiting', [offset, num]));

  /// Purpose: List stopped (completed, errored, or removed) downloads.
  /// Inputs: Pagination `offset` and `num`.
  /// Returns: List of `Aria2Status`.
  /// Side effects: Network RPC call.
  /// Notes: None.
  Future<List<Aria2Status>> tellStopped({
    int offset = 0,
    int num = 100,
  }) async => _parseStatusList(await call('aria2.tellStopped', [offset, num]));

  /// Purpose: Pause a running or waiting download by GID.
  /// Inputs: aria2 `gid`.
  /// Returns: Paused GID.
  /// Side effects: Pauses download in aria2.
  /// Notes: None.
  Future<String> pause(String gid) async =>
      '${await call('aria2.forcePause', [gid])}';

  /// Purpose: Resume a paused download by GID.
  /// Inputs: aria2 `gid`.
  /// Returns: Resumed GID.
  /// Side effects: Unpauses download in aria2.
  /// Notes: None.
  Future<String> unpause(String gid) async =>
      '${await call('aria2.unpause', [gid])}';

  /// Purpose: Remove an active, waiting, or paused download by GID.
  /// Inputs: aria2 `gid`.
  /// Returns: Removed GID.
  /// Side effects: Stops and removes the download from aria2 active/waiting queues.
  /// Notes: Uses `forceRemove` to avoid hanging on unresponsive trackers.
  Future<String> remove(String gid) async =>
      '${await call('aria2.forceRemove', [gid])}';

  /// Purpose: Purge a completed/errored/removed task from aria2's stopped history.
  /// Inputs: aria2 `gid`.
  /// Returns: Completion.
  /// Side effects: Clears stopped record from aria2 memory/session.
  /// Notes: None.
  Future<void> removeDownloadResult(String gid) async {
    await call('aria2.removeDownloadResult', [gid]);
  }

  /// Purpose: Flush aria2's session file to disk immediately.
  /// Inputs: None.
  /// Returns: Completion.
  /// Side effects: Writes `--save-session` file on disk.
  /// Notes: Called after mutations and before clean shutdown.
  Future<void> saveSession() async {
    await call('aria2.saveSession');
  }

  /// Purpose: Update global aria2 runtime options (e.g. `max-concurrent-downloads`).
  /// Inputs: Key-value option map.
  /// Returns: Completion.
  /// Side effects: Mutates running aria2 instance options.
  /// Notes: None.
  Future<void> changeGlobalOption(Map<String, String> options) async {
    if (options.isEmpty) return;
    await call('aria2.changeGlobalOption', [options]);
  }

  /// Purpose: Ask a managed local aria2 daemon to exit cleanly.
  /// Inputs: None.
  /// Returns: Completion.
  /// Side effects: Terminates the aria2 process after saving session.
  /// Notes: Only invoke on app-managed local processes, never on a user's remote NAS daemon.
  Future<void> shutdown() async {
    await call('aria2.shutdown');
  }

  static List<Aria2Status> _parseStatusList(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map) Aria2Status.fromJson(Map<String, dynamic>.from(item)),
    ];
  }
}
