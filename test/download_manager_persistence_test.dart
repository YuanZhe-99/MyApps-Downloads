import 'dart:convert';
import 'dart:io';

import 'package:myapps_downloads/myapps_downloads.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late File tasks;
  late File library;
  final old = DateTime.utc(2020);

  DownloadManager manager() {
    final instance = DownloadManager(
      stateDir: root,
      stagingRoot: Directory('${root.path}/stage'),
      filesystem: LocalDirectoryFilesystem(Directory('${root.path}/media')),
    );
    addTearDown(instance.dispose);
    return instance;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('downloads_persistence_');
    addTearDown(() => root.delete(recursive: true));
    tasks = File('${root.path}/downloads_state.json');
    library = File('${root.path}/downloads_library.json');
  });

  test('unchanged files survive restart and task-only updates', () async {
    final first = manager();
    await first.initialize();
    final empty = await tasks.readAsString();
    await tasks.setLastModified(old);
    await library.setLastModified(old);
    final second = manager();
    await second.initialize();
    expect((await tasks.lastModified()).toUtc(), old);
    await second.enqueue(
      const DownloadEnqueueRequest(
        uri: 'magnet:?xt=urn:btih:fixture',
        kind: DownloadTargetKind.magnet,
        title: '离线',
      ),
    );
    final changed = await tasks.readAsString();
    expect(jsonDecode(changed)['tasks'].single['title'], '离线');
    await tasks.setLastModified(old);
    await second.reconcile();
    expect((await tasks.lastModified()).toUtc(), old);
    expect((await library.lastModified()).toUtc(), old);

    // Each writer must compare against the other writer's latest snapshot.
    await first.reconcile();
    expect(await tasks.readAsString(), empty);
    await second.reconcile();
    expect(await tasks.readAsString(), changed);
  });

  test('repairs missing and same-size replaced files independently', () async {
    final instance = manager();
    await instance.initialize();
    for (final file in [tasks, library]) {
      final other = file == tasks ? library : tasks;
      await other.setLastModified(old);
      final original = await file.readAsBytes();
      final stamp = await file.lastModified();
      final replacement = File('${file.path}.replacement');
      await replacement.writeAsBytes([0xff, ...original.skip(1)]);
      await replacement.setLastModified(stamp);
      await replacement.rename(file.path);
      await instance.reconcile();
      expect(await file.readAsBytes(), original);
      await file.delete();
      await instance.reconcile();
      expect(await file.readAsBytes(), original);
      expect((await other.lastModified()).toUtc(), old);
    }
  });

  test('failed replacement removes only its own temp and retries', () async {
    final instance = manager();
    final blocker = await Directory(library.path).create();
    final foreign = File('${library.path}.other.tmp');
    await foreign.writeAsString('x');
    await expectLater(
      instance.initialize(),
      throwsA(isA<FileSystemException>()),
    );
    final temps = root.list().where((e) => e.path.endsWith('.tmp'));
    expect(await temps.length, 1);
    expect(await foreign.readAsString(), 'x');
    await tasks.setLastModified(old);
    await blocker.delete();
    await instance.reconcile();
    expect(jsonDecode(await library.readAsString())['entries'], isEmpty);
    expect((await tasks.lastModified()).toUtc(), old);
  });
}
