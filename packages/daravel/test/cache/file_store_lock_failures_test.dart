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

  test('an entry the system does not let anybody look for is no missing '
      'one', () async {
    await a.put('session', 'active');
    final hash = '${crypto.sha1.convert(utf8.encode('session'))}';
    final folder = p.join(a.directory, hash.substring(0, 2));
    // A loop of one link: to look behind it is an error, for root too.
    Directory(folder).renameSync('$folder.kept');
    Link(folder).createSync(folder);
    await expectLater(a.forget('session'), throwsA(isA<FileSystemException>()));
    await expectLater(
      a.replace('session', 'ended'),
      throwsA(isA<FileSystemException>()),
    );
    Link(folder).deleteSync();
    expect(await a.forget('session'), isFalse, reason: 'no such folder');
    File(folder).writeAsStringSync('');
    expect(await a.forget('session'), isFalse, reason: 'not a folder');
    expect(await a.replace('session', 'ended'), isFalse);
    File(folder).deleteSync();
    Directory('$folder.kept').renameSync(folder);
    expect(await a.get('session'), 'active');
    expect(await a.forget('session'), isTrue);
  });

  test('nor is one that can be looked for a moment later', () async {
    for (final call in [
      () => a.replace('session', 'extended'),
      () => a.forget('session'),
    ]) {
      await a.put('session', 'active');
      var looks = 0;
      // As when the permission comes back between the look and the question why.
      final there = IOOverrides.runZoned(
        call,
        fseGetType: (path, followLinks) async => looks++ == 0
            ? FileSystemEntityType.notFound
            : FileSystemEntityType.file,
      );
      expect(await there, isTrue);
    }
    expect(await a.get('session'), isNull);
  });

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

    test('by the clock alone does not take or refresh it either', () async {
      Clock.freeze();
      addTearDown(Clock.restore);
      final rename = FileStore.debugRenameFile;
      addTearDown(() => FileStore.debugRenameFile = rename);
      void jump() => FileStore.debugRenameFile = (file, path) async {
        FileStore.debugRenameFile = rename;
        await rename(file, path);
        Clock.travel(const Duration(minutes: 2));
      };
      jump();
      expect(await a.acquireLock('job', 'A', minute), isFalse);
      expect(await a.acquireLock('job', 'A', minute), isTrue);
      jump();
      expect(await a.refreshLock('job', 'A', minute), isFalse);
      expect(await b.acquireLock('job', 'B', minute), isTrue);
    });

    test('takes one that is asked for no time, as ever', () async {
      slowRenames();
      expect(await a.acquireLock('job', 'A', Duration.zero), isTrue);
    });
  });

  group('a file the system does not delete', () {
    setUp(() {
      final delete = FileStore.debugDeleteFile;
      addTearDown(() => FileStore.debugDeleteFile = delete);
      FileStore.debugDeleteFile = (file) async => throw FileSystemException(
        'Cannot delete file',
        file.path,
        const OSError('Input/output error', 1117),
      );
    });
    final failure = throwsA(isA<FileSystemException>());

    test('is a lock that was not released', () async {
      await a.acquireLock('import', 'A', minute);
      await expectLater(a.releaseLock('import', 'A'), failure);
      await expectLater(a.forceReleaseLock('import'), failure);
      expect(await b.lockOwner('import'), 'A');
    });

    test('is a value that was not forgotten', () async {
      await a.put('session', 'active');
      await expectLater(a.forget('session'), failure);
      expect(await b.get('session'), 'active');
    });

    test('is an application still down', () async {
      final mode = CacheBasedMaintenanceMode(CacheRepository(a));
      await mode.activate({'status': 503});
      await expectLater(mode.deactivate(), failure);
      expect(await mode.active(), isTrue);
    });

    test('is not counted by a prune', () async {
      await a.put('old', 1, ttl: Duration.zero);
      await a.acquireLock('old', 'A', Duration.zero);
      expect(await a.pruneExpired(), 0);
      expect(await a.get('old'), isNull);
    });
  });
}
