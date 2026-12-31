import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// Two calls of the `file` store for one key that overlap, made to by a pause
/// in the middle of the first: what the second one answered stays true.
void main() {
  late Directory temp;
  late FileStore a;
  late FileStore b;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('daravel_overlap_');
    a = FileStore(p.join(temp.path, 'cache'), pruneInterval: null);
    b = FileStore(p.join(temp.path, 'cache'), pruneInterval: null);
    final delete = FileStore.debugDeleteFile;
    final rename = FileStore.debugRenameFile;
    addTearDown(() {
      FileStore.debugDeleteFile = delete;
      FileStore.debugRenameFile = rename;
    });
  });

  tearDown(() => deleteTempDirectory(temp));

  /// Starts [first], and [then] once the first is about to delete a file, or
  /// to rename one; lets the first go on 100 ms later.
  Future<(A, B)> overlap<A, B>(
    Future<A> Function() first,
    Future<B> Function() then, {
    required bool delete,
  }) async {
    final reached = Completer<void>();
    final go = Completer<void>();
    Future<void> pause() async {
      if (!reached.isCompleted) {
        reached.complete();
        await go.future;
      }
    }

    if (delete) {
      final original = FileStore.debugDeleteFile;
      FileStore.debugDeleteFile = (file) async {
        await pause();
        await original(file);
      };
    } else {
      final original = FileStore.debugRenameFile;
      FileStore.debugRenameFile = (file, path) async {
        await pause();
        await original(file, path);
      };
    }
    final one = first();
    await reached.future;
    final two = then();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    go.complete();
    return (await one, await two);
  }

  const minute = Duration(minutes: 1);

  group('a value put while the expired one before it is deleted stays', () {
    setUp(() => a.put('k', 'old', ttl: Duration.zero));

    test('by a prune', () async {
      await overlap(a.pruneExpired, () => b.put('k', 'new'), delete: true);
      expect(await a.get('k'), 'new');
    });

    test('by a read', () async {
      final (read, _) = await overlap(
        () => a.get('k'),
        () => b.put('k', 'new', ttl: minute),
        delete: true,
      );
      expect(read, isNull);
      expect(await a.get('k'), 'new');
    });

    test('and one that was added, or counted', () async {
      await overlap(a.pruneExpired, () => b.add('k', 'new'), delete: true);
      expect(await a.get('k'), 'new');
      await a.put('n', 5, ttl: Duration.zero);
      await overlap(a.pruneExpired, () => b.increment('n'), delete: true);
      expect(await a.get('n'), 1);
    });
  });

  group('what was forgotten stays so, whoever was about to write it again', () {
    setUp(() => a.put('k', 7, ttl: minute));

    for (final MapEntry(key: name, value: write) in {
      'touch': () => a.touch('k', minute),
      'increment': () => a.increment('k'),
      'hitWindow': () => a.hitWindow('k', 10, minute),
      'replace': () => a.replace('k', 8),
    }.entries) {
      test(name, () async {
        final (_, forgotten) = await overlap<Object?, bool>(
          write,
          () => b.forget('k'),
          delete: false,
        );
        expect(forgotten, isTrue);
        expect(await b.get('k'), isNull);
      });
    }
  });

  group('an entry that goes before its next value is written stays away', () {
    for (final MapEntry(key: name, value: write) in {
      'touch': () => a.touch('k', minute),
      'increment': () => a.increment('k'),
      'hitWindow': () => a.hitWindow('k', 10, minute),
    }.entries) {
      test(name, () async {
        await a.put('k', 7, ttl: minute);
        final hash = '${crypto.sha1.convert(utf8.encode('k'))}';
        final entry = File(
          p.join(a.directory, hash.substring(0, 2), '$hash.json'),
        );
        late final Future<Object?> written;
        await FileStore.oneAtATime(
          File(p.join(a.directory, 'mutex', 'forget.lock')),
          () async {
            // Long enough for a look at the entry before the turn.
            written = write();
            await Future<void>.delayed(const Duration(milliseconds: 200));
            // The prune of another process, whose turn this is.
            entry.deleteSync();
            expect(await b.forget('k'), isFalse, reason: 'it is gone');
          },
          slot: int.parse(hash.substring(0, 8), radix: 16),
        );
        final answer = await written;
        switch (name) {
          case 'touch':
            expect(answer, isFalse);
            expect(await b.get('k'), isNull);
          case 'increment':
            expect(answer, 1);
          default:
            expect(
              (answer! as ({bool allowed, int hits, DateTime resetAt})).hits,
              1,
            );
        }
      });
    }
  });

  test('a forget does not take what was added after it', () async {
    await a.put('k', 'old', ttl: minute);
    final delete = FileStore.debugDeleteFile;
    late final Future<bool> added;
    FileStore.debugDeleteFile = (file) async {
      FileStore.debugDeleteFile = delete;
      await delete(file);
      added = b.add('k', 'new', ttl: minute);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    };
    expect(await a.forget('k'), isTrue);
    expect(await added, isTrue);
    expect(await b.get('k'), 'new');
  });

  test('nor does a prune take a put that began without an entry', () async {
    final delete = FileStore.debugDeleteFile;
    final rename = FileStore.debugRenameFile;
    late final Future<int> pruned;
    // The put finds nothing, and is about to rename its file.
    FileStore.debugRenameFile = (file, path) async {
      FileStore.debugRenameFile = rename;
      // That of another process, which ended as soon as it was there.
      File(path).writeAsStringSync('{"e":1,"v":"old"}');
      // The prune has read that one when it waits to delete it.
      FileStore.debugDeleteFile = (file) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await delete(file);
      };
      pruned = b.pruneExpired();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await rename(file, path);
    };
    await a.put('k', 'new');
    await pruned;
    expect(await b.get('k'), 'new');
  });

  test('all of them at once come to an end', () async {
    for (var round = 0; round < 15; round++) {
      await Future.wait<Object?>([
        for (final store in [a, b, a, b]) ...[
          store.put('k', 1, ttl: minute),
          store.touch('k', minute),
          store.replace('k', 2, ttl: minute),
          store.increment('k'),
          store.put('k', 3, ttl: Duration.zero),
          store.forget('k'),
          store.get('k'),
          store.add('k', 4, ttl: Duration.zero),
          store.hitWindow('k', 1000, minute),
          store.pruneExpired(),
        ],
      ]);
      await a.forget('k');
      expect(await b.get('k'), isNull);
    }
  }, timeout: const Timeout(Duration(seconds: 50)));
}
