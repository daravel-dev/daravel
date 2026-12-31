import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';
import 'fixtures/file_store_isolates.dart';

/// Several isolates of one process, several processes, and both at once
/// share the directory of a `FileStore`: each read-modify-write is alone.
void main() {
  late Directory temp;
  late String cache;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('daravel_file_isolates_');
    cache = p.join(temp.path, 'cache');
    final store = FileStore(cache);
    for (var i = 0; i < contestedKeys; i++) {
      await store.put('there$i', i);
    }
  });

  tearDown(() => deleteTempDirectory(temp));

  Future<void> expectExact(Tally tally, int isolates) async {
    final store = FileStore(cache);
    expect(tally.increments, isolates * increments);
    expect(await store.get('counter'), tally.increments);
    expect(tally.added, contestedKeys, reason: 'one add of a key wins');
    expect(tally.forgotten, contestedKeys, reason: 'one forget of a key wins');
    expect(tally.locked, contestedKeys, reason: 'one owner of a lock');
    expect(tally.allowed, rateLimit, reason: 'the limit holds');
  }

  Future<String> compiled() async {
    final kernel = p.join(temp.path, 'worker.dill');
    final result = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      p.join('test', 'cache', 'fixtures', 'file_store_isolates.dart'),
      '-o',
      kernel,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return kernel;
  }

  test(
    'isolates of one process, without a coordinator',
    timeout: const Timeout(Duration(minutes: 3)),
    () async => expectExact(await exercise(cache, 4), 4),
  );

  test(
    'processes of several isolates each',
    timeout: const Timeout(Duration(minutes: 3)),
    () async {
      final kernel = await compiled();
      final results = await Future.wait([
        for (var i = 0; i < 3; i++)
          Process.run(Platform.resolvedExecutable, [kernel, cache, '2']),
      ]);
      final tallies = results.map((result) {
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final n = '${result.stdout}'.trim().split(' ').map(int.parse).toList();
        return (
          increments: n[0],
          added: n[1],
          forgotten: n[2],
          locked: n[3],
          allowed: n[4],
        );
      });
      await expectExact(tallies.reduce(add), 6);
    },
  );

  test('a replace in several isolates stores only where the key is', () async {
    final directory = cache;
    Future<List<bool>> replaceAll(String key) => Future.wait([
      for (var i = 0; i < 4; i++)
        Isolate.run(() => FileStore(directory).replace(key, 'new $i')),
    ]);
    expect(await replaceAll('there0'), everyElement(isTrue));
    expect(await FileStore(cache).get('there0'), startsWith('new '));
    expect(await replaceAll('nowhere'), everyElement(isFalse));
    expect(await FileStore(cache).get('nowhere'), isNull);
  });

  test('a read of an expired entry leaves the one written meanwhile', () async {
    final delete = FileStore.debugDeleteFile;
    addTearDown(() => FileStore.debugDeleteFile = delete);
    final reader = FileStore(cache);
    final writer = FileStore(cache);
    await writer.add('nonce', 1, ttl: const Duration(milliseconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 5));

    Future<bool>? added;
    FileStore.debugDeleteFile = (file) async {
      if (added == null) {
        // The read found it expired; another caller adds it just now.
        added = writer.add('nonce', 2);
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      await delete(file);
    };
    expect(await reader.get('nonce'), isNull);
    expect(await added, isTrue);
    expect(await reader.get('nonce'), 2);
  });

  test('waits for a process that has the file of the key locked, for that key '
      'only, and goes on when it is killed', () async {
    final store = FileStore(cache);
    await store.increment('busy');
    final mutex = Directory(p.join(cache, 'mutex'))
        .listSync()
        .singleWhere((file) => p.basename(file.path) != 'forget.lock');
    final holder = await Process.start(Platform.resolvedExecutable, [
      await compiled(),
      'hold',
      mutex.path,
    ]);
    addTearDown(holder.kill);
    expect(
      await holder.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(minutes: 3)),
      'held',
    );
    var done = false;
    final waiting = store.increment('busy').whenComplete(() => done = true);
    expect(
      await store.increment('free').timeout(const Duration(seconds: 5)),
      1,
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(done, isFalse);
    holder.kill(ProcessSignal.sigkill);
    expect(await waiting.timeout(const Duration(seconds: 5)), 2);
    // The program is compiled first, half a minute on a busy machine.
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('an isolate that never lets a key rest does not keep it', () async {
    final busy = await Isolate.spawn(_hammer, cache);
    addTearDown(() => busy.kill(priority: Isolate.immediate));
    final store = FileStore(cache);
    while (await store.get('hot') == null) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    for (var i = 0; i < 50; i++) {
      await store.increment('hot').timeout(const Duration(seconds: 5));
    }
  });
}

Future<void> _hammer(String directory) async {
  final store = FileStore(directory);
  await Future.wait([
    for (var i = 0; i < 8; i++)
      () async {
        while (true) {
          await store.increment('hot');
        }
      }(),
  ]);
}
