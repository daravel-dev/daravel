import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Forgets the 200 keys from [start] on; the ones this call deleted.
Future<List<String>> _forgetAll(String path, DateTime start) async {
  final cache = CacheRepository(FileStore(path));
  await Future<void>.delayed(start.difference(DateTime.now()));
  return [
    for (var i = 0; i < 200; i++)
      if (await cache.forget('k$i')) 'k$i',
  ];
}

/// `Cache.replace`: a value only where one still is, in every store, so that
/// what was forgotten meanwhile is not written back.
void main() {
  for (final name in ['memory', 'process', 'file', 'database', 'tagged']) {
    test('$name: replaces what is there and nothing else', () async {
      final base = Directory.systemTemp.createTempSync('daravel_replace');
      addTearDown(() => base.deleteSync(recursive: true));
      final app = Application.configure(basePath: base.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withMigrations(const [CreateCacheTable()])
          .withLogLevel(LogLevel.emergency)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        await App.make<Migrator>().run();
        final cache = name == 'tagged'
            ? Cache.store('memory').tags(['a'])
            : Cache.store(name);
        const minute = Duration(minutes: 1);

        expect(await cache.replace('k', 'new', ttl: minute), isFalse);
        expect(await cache.get<String>('k'), isNull);

        await cache.put('k', 'old', ttl: minute);
        expect(await cache.replace('k', 'new', ttl: minute), isTrue);
        // The same value in the same second counts as replaced too.
        expect(await cache.replace('k', 'new', ttl: minute), isTrue);
        expect(await cache.get<String>('k'), 'new');

        await cache.forget('k');
        expect(await cache.replace('k', 'late', ttl: minute), isFalse);
        expect(await cache.get<String>('k'), isNull);
      });
    });
  }

  test('a stored null counts as a value, through tags too', () async {
    for (final cache in [
      CacheRepository(MemoryStore()),
      CacheRepository(MemoryStore()).tags(['posts']),
    ]) {
      expect(await cache.replace('k', 1), isFalse);
      await cache.put('k', null);
      expect(await cache.add('k', 1), isFalse);
      expect(await cache.replace('k', 1), isTrue);
      expect(await cache.get<int>('k'), 1);
      await cache.flush();
      expect(await cache.replace('k', 2), isFalse);
    }
  });

  test('the file store leaves nothing behind for a replaced key', () async {
    final base = Directory.systemTemp.createTempSync('daravel_replace');
    addTearDown(() => base.deleteSync(recursive: true));
    final cache = CacheRepository(FileStore(base.path));
    // Windows has one file for the order of all forgets.
    int files() => base
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => p.basename(file.path) != 'forget.lock')
        .length;
    for (var i = 0; i < 20; i++) {
      await cache.put('session-$i', 'a');
      expect(await cache.replace('session-$i', 'b'), isTrue);
      expect(await cache.get<String>('session-$i'), 'b');
      await cache.forget('session-$i');
    }
    expect(files(), 0);
  });

  test(
    'of two forgets at once in the file store one alone is true',
    () async {
      final base = Directory.systemTemp.createTempSync('daravel_forget');
      addTearDown(() => base.deleteSync(recursive: true));
      final [one, two] = [
        for (var i = 0; i < 2; i++) CacheRepository(FileStore(base.path)),
      ];
      for (var i = 0; i < 300; i++) {
        await one.put('k', i);
        final done = await Future.wait([one.forget('k'), two.forget('k')]);
        expect(done..sort((a, b) => a ? -1 : 1), [true, false], reason: '$i');
      }
      expect(await one.forget('k'), isFalse);
    },
    skip: Platform.isMacOS
        ? 'macOS can delete one file twice at the same moment'
        : false,
  );

  test(
    'of three isolates one alone forgets an entry of the file store',
    () async {
      final base = Directory.systemTemp.createTempSync('daravel_forget');
      addTearDown(() => base.deleteSync(recursive: true));
      final path = base.path;
      final cache = CacheRepository(FileStore(path));
      for (var i = 0; i < 200; i++) {
        await cache.put('k$i', i);
      }
      final start = DateTime.now().add(const Duration(seconds: 1));
      final won = await Future.wait([
        for (var i = 0; i < 3; i++) Isolate.run(() => _forgetAll(path, start)),
      ]);
      expect(
        won.expand((keys) => keys).toList()..sort(),
        [for (var i = 0; i < 200; i++) 'k$i']..sort(),
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.isMacOS
        ? 'macOS can delete one file twice at the same moment'
        : false,
  );

  test(
    'a file store entry that is being read is forgotten all the same',
    () async {
      final base = Directory.systemTemp.createTempSync('daravel_forget');
      addTearDown(() => base.deleteSync(recursive: true));
      final cache = CacheRepository(FileStore(base.path));
      await cache.put('k', 1);
      final entry = base.listSync(recursive: true).whereType<File>().single;
      final reader = entry.openSync();
      final forgotten = cache.forget('k');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      reader.closeSync();
      expect(await forgotten, isTrue);
      expect(await cache.get<int>('k'), isNull);
    },
  );

  test('the ttl is the new one, and an expired value is not there', () async {
    Clock.fake(DateTime.utc(2026, 11, 1, 8));
    addTearDown(Clock.restore);
    final cache = CacheRepository(MemoryStore(clock: Clock.now));
    await cache.put('k', 1, ttl: const Duration(minutes: 1));
    expect(await cache.replace('k', 2, ttl: const Duration(hours: 1)), isTrue);
    Clock.travel(const Duration(minutes: 30));
    expect(await cache.get<int>('k'), 2);
    Clock.travel(const Duration(minutes: 31));
    expect(await cache.replace('k', 3), isFalse);
  });

  test(
    'nor does the file store take a file it cannot read for a missing one',
    () async {
      final dir = Directory.systemTemp.createTempSync('cache_replace_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = FileStore(dir.path, pruneInterval: null);
      await store.put('k', 1);
      // A directory in its place: there, and not readable, for root too.
      final file = dir
          .listSync(recursive: true)
          .whereType<File>()
          .singleWhere((f) => f.path.endsWith('.json'));
      file.deleteSync();
      Directory(file.path).createSync();
      await expectLater(
        store.replace('k', 2),
        throwsA(isA<FileSystemException>()),
      );
      expect(await store.replace('none', 2), isFalse);
    },
  );

  test('a store that cannot be read has not lost the key', () async {
    await expectLater(
      CacheRepository(_Gone()).replace('k', 1),
      throwsA(isA<SocketException>()),
    );
  });
}

final class _Gone implements StrictReadCacheStore {
  @override
  Future<Object?> get(String key) async => null;

  @override
  Future<Object?> getStrict(String key) async =>
      throw const SocketException('gone');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
