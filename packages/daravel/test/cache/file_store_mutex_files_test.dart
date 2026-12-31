import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// The mutex files of the `file` store are a fixed set that all keys and
/// locks share, and nobody ever deletes one.
void main() {
  late Directory temp;
  late FileStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('daravel_mutex_files_');
    store = FileStore(p.join(temp.path, 'cache'), pruneInterval: null);
  });

  tearDown(() => deleteTempDirectory(temp));

  Map<String, File> mutexes() => {
    for (final file in Directory(p.join(store.directory, 'mutex')).listSync())
      if (file is File) p.basename(file.path): file,
  };

  test('their names are 1,024, whatever is counted, added or locked', () async {
    final cache = CacheRepository(store);
    for (var i = 0; i < 40; i++) {
      await store.increment('count:$i');
      await store.put('put:$i', i);
      await store.forget('put:$i');
      await cache.remember('user:$i', null, () => i);
    }
    expect(
      mutexes().keys,
      everyElement(
        anyOf('forget.lock', matches(RegExp(r'^[0-3][0-9a-f]{2}\.lock$'))),
      ),
    );
  });

  test('a prune deletes none, however old', () async {
    await store.increment('n');
    await store.acquireLock('n', 'me', const Duration(minutes: 1));
    final before = mutexes();
    for (final file in before.values) {
      file.setLastModifiedSync(
        DateTime.now().subtract(const Duration(days: 9)),
      );
    }
    expect(await store.pruneExpired(), 0);
    expect(mutexes().keys, unorderedEquals(before.keys));
    expect(await store.increment('n'), 2);
  });

  test('a prune leaves files alone that are not of the store', () async {
    await store.put('k', 1, ttl: Duration.zero);
    final folder = Directory(p.join(store.directory, 'aa'))..createSync();
    final long = DateTime.now().subtract(const Duration(days: 9));
    final others = [
      for (final name in [
        'old.json',
        'settings-of-mine.json',
        'export.tmp',
        '${'a' * 40}.json.backup.tmp',
      ])
        File(p.join(folder.path, name))
          ..writeAsStringSync('{"e":1,"v":"old"}')
          ..setLastModifiedSync(long),
    ];
    expect(await store.pruneExpired(), 1);
    expect(others.where((file) => file.existsSync()), hasLength(4));
  });

  test('one that is not empty is a mutex all the same', () async {
    await store.increment('n');
    for (final file in mutexes().values) {
      file.writeAsStringSync('restored from a backup');
    }
    expect(await store.increment('n').timeout(const Duration(seconds: 5)), 2);
  });

  test('two keys of one file do not wait for each other', () async {
    // The holder of one key takes that of every other one of 1,100: some have
    // its file, and with one lock for a file each of those would wait for ever.
    final rename = FileStore.debugRenameFile;
    addTearDown(() => FileStore.debugRenameFile = rename);
    final other = FileStore(store.directory, pruneInterval: null);
    FileStore.debugRenameFile = (file, path) async {
      FileStore.debugRenameFile = rename;
      for (var from = 0; from < 1100; from += 50) {
        await Future.wait([
          for (var i = from; i < from + 50; i++)
            other.releaseLock('$i', 'nobody'),
        ]);
      }
      await rename(file, path);
    };
    expect(await store.increment('n').timeout(const Duration(seconds: 25)), 1);
  });
}
