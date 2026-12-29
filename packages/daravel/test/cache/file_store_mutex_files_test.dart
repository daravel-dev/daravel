import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/file_mutex.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

Future<void> count(String directory, int times) async {
  final store = FileStore(directory, pruneInterval: null);
  for (var i = 0; i < times; i++) {
    await store.increment('n');
  }
}

/// The mutex files of the `file` store, one for each key that was ever
/// counted, added or locked, do not stay for ever.
void main() {
  late Directory temp;
  late FileStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('daravel_mutex_files_');
    store = FileStore(p.join(temp.path, 'cache'), pruneInterval: null);
  });

  tearDown(() => deleteTempDirectory(temp));

  List<File> mutexes() => [
    for (final file in Directory(p.join(store.directory, 'mutex')).listSync())
      if (file is File && p.basename(file.path) != 'forget.lock') file,
  ];

  void age(Iterable<File> files) {
    for (final file in files) {
      file.setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 2)),
      );
    }
  }

  test('a prune deletes those of an hour ago that nobody uses', () async {
    final cache = CacheRepository(store);
    for (var i = 0; i < 20; i++) {
      await cache.remember('user:$i', null, () => i);
    }
    expect(mutexes(), hasLength(20));
    await store.forget('user:19');
    final turns = File(p.join(store.directory, 'mutex', 'forget.lock'));
    age([...mutexes(), turns]);
    await store.increment('new');
    expect(await store.pruneExpired(), 0, reason: 'no value and no lock went');
    expect(mutexes(), hasLength(1));
    expect(turns.existsSync(), isTrue, reason: 'that of all keys');
    expect(await cache.get<int>('user:7'), 7);
    expect(await store.increment('new'), 2);
  });

  test('one in use stays, and what waits for it is not let in', () async {
    final rename = FileStore.debugRenameFile;
    addTearDown(() => FileStore.debugRenameFile = rename);
    await store.increment('n');
    age(mutexes());
    late final Future<int> second;
    FileStore.debugRenameFile = (file, path) async {
      FileStore.debugRenameFile = rename;
      second = FileStore(store.directory).increment('n');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await store.pruneExpired();
      await rename(file, path);
    };
    expect(await store.increment('n'), 2);
    expect(await second, 3);
  });

  test(
    'who opened it before a prune and locks it after takes the new one',
    () async {
      await store.increment('n');
      final file = mutexes().single;
      final rename = FileStore.debugRenameFile;
      addTearDown(() {
        OpenFileMutex.debugRefusal = null;
        FileStore.debugRenameFile = rename;
      });
      // The first has the file open and is told that others hold every lock.
      var removing = false;
      OpenFileMutex.debugRefusal = (_) =>
          removing ? null : (Platform.isMacOS ? 35 : 11);
      final first = store.increment('n');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      removing = true;
      expect(await FileMutex.remove(file), isTrue);
      // Now it gets them, beside a second one that finds no file.
      OpenFileMutex.debugRefusal = null;
      FileStore.debugRenameFile = (file, path) async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await rename(file, path);
      };
      final second = FileStore(store.directory).increment('n');
      expect({await first, await second}, {2, 3});
      expect(await store.get('n'), 3);
    },
    testOn: '!windows',
  );

  test('nobody removes one that is held, or that another removed', () async {
    await store.increment('n');
    final file = mutexes().single;
    final holder = await FileMutex.open(file);
    expect(await holder.tryLock(), isTrue);
    expect(await FileMutex.remove(file), isFalse);
    expect(holder.isRemoved, isFalse);
    await holder.close();
    expect(await FileMutex.remove(file), isTrue);
    expect(await FileMutex.remove(file), isFalse);
    expect(file.existsSync(), isFalse);
  });

  test('no count is lost to a prune at the same time', () async {
    await store.increment('n');
    const isolates = 3;
    const times = 120;
    var running = true;
    final directory = store.directory;
    final done = Future.wait([
      for (var i = 0; i < isolates; i++)
        Isolate.run(() => count(directory, times)),
    ]).whenComplete(() => running = false);
    var deleted = 0;
    while (running) {
      try {
        age(mutexes());
      } on FileSystemException {
        // Gone or busy.
      }
      final before = mutexes().length;
      await store.pruneExpired();
      deleted += before - mutexes().length;
    }
    await done;
    expect(await store.get('n'), 1 + isolates * times);
    expect(deleted, greaterThan(0), reason: 'else this shows nothing');
  }, timeout: const Timeout(Duration(minutes: 1)));
}
