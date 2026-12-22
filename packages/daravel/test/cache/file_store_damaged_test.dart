import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A file that is there and does not hold an entry (a power loss leaves an
/// empty or a cut one) is not a missing entry (#1041): a strict read says
/// so, and the file goes away by a write, a `forget`, a `flush`, or with
/// the entry's own time to live where that can be read.
void main() {
  late Directory base;
  late FileStore store;

  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_file_damaged');
    store = FileStore(base.path, pruneInterval: null);
  });
  tearDown(() {
    Clock.restore();
    base.deleteSync(recursive: true);
  });

  File fileOf(String key) {
    final hash = crypto.sha1.convert(utf8.encode(key)).toString();
    return File(p.join(base.path, hash.substring(0, 2), '$hash.json'));
  }

  final damaged = throwsA(isA<DamagedCacheEntryException>());
  final unavailable = throwsA(
    isA<ServiceUnavailableHttpException>()
        .having((e) => e.status, 'status', 503)
        .having((e) => e.cause, 'cause', isNotNull),
  );

  // What each does to the whole file of a live entry.
  final contents = <String, List<int> Function(Uint8List whole)>{
    'an empty file': (_) => const [],
    'a file of zeros': (whole) => Uint8List(whole.length),
    'a file cut in the value': (whole) => whole.sublist(0, whole.length - 2),
    'a file cut in the end time': (_) => utf8.encode('{"e":17'),
    'a file that is not UTF-8': (whole) =>
        [...whole]..[whole.length - 2] = 0xff,
    'JSON that is not an entry': (_) => utf8.encode('[1]'),
    'an entry without a value': (_) => utf8.encode('{"e":null}'),
    'an entry whose end is a text': (_) => utf8.encode('{"e":"soon","v":true}'),
  };

  for (final MapEntry(key: name, value: damage) in contents.entries) {
    group(name, () {
      const key = 'jwt_denylist:a';
      late CacheJwtDenylist denylist;
      late File file;

      setUp(() async {
        denylist = CacheJwtDenylist(() => store);
        await denylist.add('a', Clock.now().add(const Duration(hours: 1)));
        await store.put('good', 1);
        file = fileOf(key);
        file.writeAsBytesSync(damage(file.readAsBytesSync()));
      });

      test('is a miss for get and many, an error for the strict reads and '
          'still a revocation for the denylist', () async {
        expect(await store.get(key), isNull);
        expect(await store.many([key, 'good']), {key: null, 'good': 1});
        await expectLater(store.getStrict(key), damaged);
        await expectLater(store.manyStrict(['good', key]), damaged);
        expect(await denylist.contains('a'), isTrue);
        // Reading it does not change what the next one is told.
        expect(await denylist.contains('a'), isTrue);
        expect(await denylist.contains('b'), isFalse);
      });

      test('a put replaces it', () async {
        await denylist.add('a', Clock.now().add(const Duration(hours: 1)));
        expect(await denylist.contains('a'), isTrue);
      });

      test('a forget removes it', () async {
        expect(await store.forget(key), isTrue);
        expect(file.existsSync(), isFalse);
        expect(await store.getStrict(key), isNull);
      });

      test('a flush removes it', () async {
        await store.flush();
        expect(await store.getStrict(key), isNull);
      });

      test('remember computes and stores it again', () async {
        final cache = CacheRepository(store);
        expect(await cache.remember(key, null, () async => 7), 7);
        expect(await store.getStrict(key), 7);
      });
    });
  }

  test('the error names the file, not the key', () async {
    await store.put('secret-id', 1);
    fileOf('secret-id').writeAsStringSync('');
    await expectLater(
      store.getStrict('secret-id'),
      throwsA(
        isA<DamagedCacheEntryException>().having(
          (e) => '$e',
          'text',
          allOf(
            contains(fileOf('secret-id').path),
            isNot(contains('secret-id')),
          ),
        ),
      ),
    );
  });

  group('its own time to live', () {
    /// The entry of [key], without its last byte.
    void cut(String key) {
      final bytes = fileOf(key).readAsBytesSync();
      fileOf(key).writeAsBytesSync(bytes.sublist(0, bytes.length - 1));
    }

    test('ends a cut entry whose end can be read', () async {
      Clock.freeze();
      await store.put('a', true, ttl: const Duration(minutes: 1));
      cut('a');
      await expectLater(store.getStrict('a'), damaged);
      Clock.travel(const Duration(minutes: 2));
      expect(await store.getStrict('a'), isNull);
      expect(fileOf('a').existsSync(), isFalse);
    });

    test('is taken by the prune, which leaves the others', () async {
      Clock.freeze();
      await store.put('a', true, ttl: const Duration(minutes: 1));
      await store.put('forever', true);
      await store.put('empty', true, ttl: const Duration(minutes: 1));
      cut('a');
      cut('forever');
      fileOf('empty').writeAsStringSync('');
      expect(await store.pruneExpired(), 0);
      Clock.travel(const Duration(minutes: 2));
      expect(await store.pruneExpired(), 1);
      expect(fileOf('a').existsSync(), isFalse);
      // When they ended, nobody can tell.
      await expectLater(store.getStrict('forever'), damaged);
      await expectLater(store.getStrict('empty'), damaged);
    });
  });

  group('add', () {
    test('does not take a damaged entry for a key never seen', () async {
      const day = Duration(days: 1);
      expect(await store.add('nonce', 1, ttl: day), isTrue);
      fileOf('nonce').writeAsStringSync('');
      expect(await store.add('nonce', 1, ttl: day), isFalse);
      expect(await store.add('nonce', 1), isFalse);
    });

    test('replaces it once it is older than the time to live asked for, '
        'the one it was written with', () async {
      const minute = Duration(minutes: 1);
      expect(await store.add('daily', 1, ttl: minute), isTrue);
      fileOf('daily')
        ..writeAsStringSync('')
        ..setLastModifiedSync(
          DateTime.now().subtract(const Duration(minutes: 2)),
        );
      expect(await store.add('daily', 1), isFalse, reason: 'kept for good');
      expect(await store.add('daily', 1, ttl: minute), isTrue);
      expect(await store.getStrict('daily'), 1);
    });
  });

  test('a counter starts over, a touch says that there is none', () async {
    await store.put('hits', 5);
    fileOf('hits').writeAsStringSync('');
    expect(await store.touch('hits', const Duration(minutes: 1)), isFalse);
    expect(await store.increment('hits'), 1);
    expect(await store.getStrict('hits'), 1);
  });

  test('a rate limit counts on, over a damaged count and a damaged '
      'window', () async {
    const minute = Duration(minutes: 1);
    final errors = <Object>[];
    final limits = CacheRateLimitStore(() => store, onError: errors.add);
    for (final (key, part) in [('a', 'a'), ('b', 'b:timer')]) {
      await limits.attempt(key, 2, minute);
      fileOf('rate_limiter:$part').writeAsStringSync('');
      expect(await limits.attempts(key, minute), lessThan(2));
      for (var i = 0; i < 2; i++) {
        final hit = await limits.attempt(key, 2, minute);
        expect(hit.degraded, isFalse, reason: part);
      }
      final over = await limits.attempt(key, 2, minute);
      expect(over.allowed, isFalse, reason: part);
      expect(
        await limits.availableIn(key, 2, minute),
        allOf(greaterThan(Duration.zero), lessThanOrEqualTo(minute)),
        reason: part,
      );
    }
    // Asked before any attempt finds the damage.
    fileOf('rate_limiter:a:timer').writeAsStringSync('');
    expect(
      await limits.availableIn('a', 2, minute),
      greaterThan(Duration.zero),
    );
    expect(errors, isEmpty);
  });

  group('maintenance mode', () {
    test('stays on over a damaged payload, and up ends it', () async {
      final mode = CacheBasedMaintenanceMode(CacheRepository(store));
      await mode.activate({'secret': 's'});
      fileOf(CacheBasedMaintenanceMode.laravelKey).writeAsStringSync('');
      expect(await mode.active(), isTrue);
      expect(await mode.read(), isEmpty);
      expect(await mode.deactivate(), isTrue);
      expect(await mode.active(), isFalse);
    });
  });

  test('values under tags: a damaged id is a miss for get, an error for '
      'the strict reads, and a flush gives a new one', () async {
    final tagged = TagSetCacheStore(store, const ['posts']);
    await tagged.put('a', 1);
    fileOf('tag:posts:key').writeAsStringSync('');
    expect(await tagged.get('a'), isNull);
    expect(await tagged.many(['a']), {'a': null});
    await expectLater(tagged.getStrict('a'), damaged);
    await expectLater(tagged.manyStrict(['a']), damaged);
    // Not a revocation of every token.
    await expectLater(
      CacheJwtDenylist(() => tagged).contains('a'),
      unavailable,
    );
    await tagged.flush();
    await tagged.put('a', 2);
    expect(await tagged.getStrict('a'), 2);
  });

  test('a revocation is flushed to the disk, before the rename and after, '
      'also when it waits behind other writes of its key; a put is '
      'not', () async {
    final disk = _Disk();
    await IOOverrides.runWithIOOverrides(() async {
      await store.put('jwt_denylist:a', 1);
      expect(disk.writes, [false]);
      expect(disk.flushed, 0);
      final running = store.put('jwt_denylist:a', 2);
      final denylist = CacheJwtDenylist(() => store);
      await Future.wait([
        running,
        denylist.add('a', Clock.now().add(const Duration(hours: 1))),
        store.put('jwt_denylist:a', 3),
      ]);
      expect(disk.writes, [false, false, true]);
      expect(disk.flushed, 1);
      await denylist.add('b', DateTime.utc(9999)); // A token without `exp`.
      expect(disk.writes.last, isTrue);
      expect(await denylist.contains('b'), isTrue);
    }, disk);
  }, onPlatform: const {'windows': Skip('no flush after the rename there')});

  // On every platform: Windows reports the directory as a file in use.
  test('a directory in the place of an entry is replaced by put and removed '
      'by forget, with nothing left', () async {
    for (final end in [
      () => store.put('a', 1),
      () async => expect(await store.forget('a'), isTrue),
    ]) {
      File(p.join(fileOf('a').path, 'inside')).createSync(recursive: true);
      await end();
      expect(Directory(fileOf('a').path).existsSync(), isFalse);
      expect(fileOf('a').parent.listSync().whereType<Directory>(), isEmpty);
      await store.forget('a');
    }
  });

  // What is there and cannot be read: each makes it in place of the file.
  final unreadable = <String, void Function(File file)>{
    'a file without permission': (file) =>
        Process.runSync('chmod', ['000', file.path]),
    'a directory': (file) {
      file.deleteSync();
      File(p.join(file.path, 'inside'))
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
    },
    'a link to itself': (file) {
      file.deleteSync();
      Link(file.path).createSync(file.path);
    },
    'a link to a directory': (file) {
      file.deleteSync();
      Link(file.path).createSync(Directory(p.join(base.path, 'locks')).path);
      Directory(p.join(base.path, 'locks')).createSync();
      File(p.join(base.path, 'locks', 'kept')).createSync();
    },
  };
  for (final MapEntry(key: name, value: make) in unreadable.entries) {
    test(
      '$name in its place is a miss for get and an error for the strict '
      'reads; put, forget and flush end it',
      () async {
        const key = 'jwt_denylist:a';
        final denylist = CacheJwtDenylist(() => store);
        final file = fileOf(key);
        final ends = <String, Future<void> Function()>{
          'put': () =>
              denylist.add('a', Clock.now().add(const Duration(hours: 1))),
          'forget': () async => expect(await store.forget(key), isTrue),
          'flush': store.flush,
        };
        for (final MapEntry(key: how, value: end) in ends.entries) {
          await store.put(key, true);
          make(file);
          if (file.statSync().type == FileSystemEntityType.file &&
              _canRead(file)) {
            return markTestSkipped('this user (root) reads files of mode 000');
          }
          expect(await store.get(key), isNull);
          await expectLater(
            store.getStrict(key),
            throwsA(isA<FileSystemException>()),
          );
          await expectLater(
            store.manyStrict([key]),
            throwsA(isA<FileSystemException>()),
          );
          await expectLater(denylist.contains('a'), unavailable);
          await end();
          expect(await denylist.contains('a'), how == 'put', reason: how);
          if (name == 'a link to a directory') {
            expect(
              File(p.join(base.path, 'locks', 'kept')).existsSync(),
              isTrue,
              reason: 'what the link points to is not ours',
            );
            Directory(p.join(base.path, 'locks')).deleteSync(recursive: true);
          }
          await store.forget(key);
        }
      },
      onPlatform: const {
        'windows': Skip('modes and links need rights on Windows'),
      },
    );
  }
}

bool _canRead(File file) {
  try {
    file.readAsBytesSync();
    return true;
  } on FileSystemException {
    return false;
  }
}

/// Notes how the files of a [FileStore] are written.
final class _Disk extends IOOverrides {
  /// Per write, whether it was flushed.
  final List<bool> writes = [];

  /// Files flushed by themselves, as after a rename.
  int flushed = 0;

  @override
  File createFile(String path) => _File(super.createFile(path), this);
}

final class _File implements File {
  _File(this._file, this._disk);

  final File _file;
  final _Disk _disk;

  @override
  String get path => _file.path;

  @override
  Directory get parent => _file.parent;

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<Uint8List> readAsBytes() => _file.readAsBytes();

  @override
  Future<File> rename(String newPath) => _file.rename(newPath);

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _Handle(await _file.open(mode: mode), _disk);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) {
    _disk.writes.add(flush);
    return _file.writeAsString(contents, flush: flush);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Handle implements RandomAccessFile {
  _Handle(this._handle, this._disk);

  final RandomAccessFile _handle;
  final _Disk _disk;

  @override
  Future<RandomAccessFile> flush() {
    _disk.flushed++;
    return _handle.flush();
  }

  @override
  Future<void> close() => _handle.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
