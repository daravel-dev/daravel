import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// What a lock of the `file` store answers when the disk fails it: never that
/// it is free, held or given back when it is not.
void main() {
  late Directory temp;
  late FileStore a;
  late FileStore b;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('daravel_lock_failures_');
    a = FileStore(p.join(temp.path, 'cache'), pruneInterval: null);
    b = FileStore(p.join(temp.path, 'cache'), pruneInterval: null);
  });

  tearDown(() => deleteTempDirectory(temp));

  String lockPath(String name) => p.join(
    a.directory,
    'locks',
    '${crypto.sha1.convert(utf8.encode(name))}.lock',
  );

  const minute = Duration(minutes: 1);

  test(
    'a lock file that cannot be read is an error, not a free lock',
    () async {
      expect(await a.acquireLock('billing', 'A', minute), isTrue);
      // A loop of one link: opening it is an error, for root too.
      final path = lockPath('billing');
      File(path).renameSync('$path.kept');
      Link(path).createSync(path);

      final failure = throwsA(
        isA<FileSystemException>().having(
          (error) => error,
          'type',
          isNot(isA<PathNotFoundException>()),
        ),
      );
      await expectLater(b.acquireLock('billing', 'B', minute), failure);
      await expectLater(b.refreshLock('billing', 'A', minute), failure);
      await expectLater(b.releaseLock('billing', 'A'), failure);
      await expectLater(b.lockOwner('billing'), failure);
      expect(await b.pruneExpired(), 0);

      Link(path).deleteSync();
      File('$path.kept').renameSync(path);
      expect(await b.lockOwner('billing'), 'A');
      expect(await b.releaseLock('billing', 'A'), isTrue);
      expect(await b.acquireLock('billing', 'B', minute), isTrue);
    },
  );

  group('a write that takes longer than the lock lasts', () {
    const short = Duration(milliseconds: 100);

    void slowRenames() {
      final rename = FileStore.debugRenameFile;
      addTearDown(() => FileStore.debugRenameFile = rename);
      FileStore.debugRenameFile = (file, path) async {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        await rename(file, path);
      };
    }

    test('does not take it', () async {
      slowRenames();
      expect(await a.acquireLock('job', 'A', short), isFalse);
      expect(await b.acquireLock('job', 'B', minute), isTrue);
      expect(await b.lockOwner('job'), 'B');
    });

    test('does not refresh it', () async {
      expect(await a.acquireLock('job', 'A', minute), isTrue);
      slowRenames();
      expect(await a.refreshLock('job', 'A', short), isFalse);
      expect(await b.acquireLock('job', 'B', minute), isTrue);
    });

    test('takes one that is asked for no time, as ever', () async {
      slowRenames();
      expect(await a.acquireLock('job', 'A', Duration.zero), isTrue);
    });
  });
}
