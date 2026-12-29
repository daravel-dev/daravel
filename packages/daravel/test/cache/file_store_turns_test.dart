import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/file_mutex.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Deletes as macOS does: of several deletes of one file at the same moment
/// each can succeed.
Future<void> _asOnMacOS(File file) async {
  if (!file.existsSync()) {
    throw PathNotFoundException(file.path, const OSError('gone', 2));
  }
  await Future<void>.delayed(const Duration(milliseconds: 3));
  if (file.existsSync()) {
    try {
      file.deleteSync();
    } on PathNotFoundException {
      // Another isolate did, just now.
    }
  }
}

void _macOS() => FileStore.debugDeleteFile = _asOnMacOS;

const int _keys = 100;

/// Forgets every key from [start] on; the ones this call deleted.
Future<List<String>> _forgetAll(String path, DateTime start) async {
  _macOS();
  final store = FileStore(path, pruneInterval: null);
  await Future<void>.delayed(start.difference(DateTime.now()));
  return [
    for (var i = 0; i < _keys; i++)
      if (await store.forget('k$i')) 'k$i',
  ];
}

/// The lock files below [directory] that this process has open, one as often as
/// it is. On Linux.
List<String> _openLocks(Directory directory) {
  final below = '${directory.resolveSymbolicLinksSync()}/';
  return [
    for (final entry in Directory('/proc/self/fd').listSync(followLinks: false))
      if (_target(entry.path) case final path?
          when path.startsWith(below) && path.endsWith('.lock'))
        path,
  ];
}

String? _target(String link) {
  try {
    return Link(link).targetSync();
  } on FileSystemException {
    return null; // Closed meanwhile.
  }
}

/// One forget alone answers true, on a system that would tell several so.
void main() {
  late Directory dir;
  late FileStore store;
  final delete = FileStore.debugDeleteFile;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('file_store_turns');
    store = FileStore(dir.path, pruneInterval: null);
    _macOS();
  });
  tearDown(() {
    FileStore.debugDeleteFile = delete;
    dir.deleteSync(recursive: true);
  });

  test('of several forgets at once in one isolate', () async {
    final other = FileStore(dir.path, pruneInterval: null);
    for (var i = 0; i < 20; i++) {
      await store.put('k', i);
      final done = await Future.wait([
        store.forget('k'),
        other.forget('k'),
        store.forget('k'),
      ]);
      expect(done.where((won) => won), hasLength(1), reason: '$i');
      expect(await store.get('k'), isNull);
    }
    expect(await store.forget('k'), isFalse);
  });

  test('of three isolates', () async {
    for (var i = 0; i < _keys; i++) {
      await store.put('k$i', i);
    }
    final path = dir.path;
    final start = DateTime.now().add(const Duration(seconds: 1));
    final won = await Future.wait([
      for (var i = 0; i < 3; i++) Isolate.run(() => _forgetAll(path, start)),
    ]);
    expect(
      won.expand((keys) => keys).toList()..sort(),
      [for (var i = 0; i < _keys; i++) 'k$i']..sort(),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a missing key waits for nobody', () async {
    final lock = File(p.join(dir.path, 'mutex', 'forget.lock'));
    final held = await FileMutex.open(lock, slot: FileMutex.slotOf('nothing'));
    addTearDown(held.close);
    expect(await held.tryLock(), isTrue);
    expect(await store.forget('nothing'), isFalse);
    expect(await store.replace('nothing', 1), isFalse);
  });

  test('a turn held for too long is an error, and the next one comes '
      'afterwards', () async {
    final lock = File(p.join(dir.path, 'turns.lock'));
    final held = await FileMutex.open(lock);
    expect(await held.tryLock(), isTrue);
    var ran = false;
    await expectLater(
      FileStore.oneAtATime(
        lock,
        () async => ran = true,
        timeout: const Duration(milliseconds: 100),
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(ran, isFalse);
    await held.close();
    expect(await FileStore.oneAtATime(lock, () async => 'mine'), 'mine');
  });

  test('the time to wait counts from the call, not from the turn in this '
      'isolate', () async {
    final lock = File(p.join(dir.path, 'turns.lock'));
    final held = await FileMutex.open(lock);
    addTearDown(held.close);
    expect(await held.tryLock(), isTrue);
    final waited = Stopwatch()..start();
    await Future.wait([
      for (var i = 0; i < 6; i++)
        expectLater(
          FileStore.oneAtATime(
            lock,
            () async => fail('the lock is held'),
            timeout: const Duration(milliseconds: 500),
          ),
          throwsA(isA<FileSystemException>()),
        ),
    ]);
    // One after the other they take 3 seconds.
    expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test('one that gives up in the queue does not let the next one past the '
      'one before it', () async {
    final lock = File(p.join(dir.path, 'turns.lock'));
    final began = Completer<void>();
    final end = Completer<void>();
    final turns = <String>[];
    final first = FileStore.oneAtATime<void>(lock, () async {
      began.complete();
      await end.future;
      turns.add('first');
    });
    await began.future;
    final second = FileStore.oneAtATime(
      lock,
      () async => turns.add('second'),
      timeout: const Duration(milliseconds: 50),
    );
    final third = FileStore.oneAtATime(lock, () async => turns.add('third'));
    await expectLater(second, throwsA(isA<FileSystemException>()));
    final fourth = FileStore.oneAtATime(lock, () async => turns.add('fourth'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(turns, isEmpty);
    // They wait in the queue, not at the lock file.
    if (Platform.isLinux) {
      expect(_openLocks(dir), hasLength(1));
    }
    end.complete();
    await Future.wait([first, third, fourth]);
    expect(turns, ['first', 'third', 'fourth']);
  });

  test('shared turns of a key go beside each other, one alone waits for them '
      'and is not overtaken', () async {
    final lock = File(p.join(dir.path, 'turns.lock'));
    const soon = Duration(milliseconds: 50);
    // As another isolate or process has them.
    Future<FileMutex> other(String key) =>
        FileMutex.open(lock, slot: FileMutex.slotOf(key));
    final held = await other('k');
    expect(await held.lockShared(soon), isTrue);
    Future<String> turn({bool shared = false, String key = 'k'}) =>
        FileStore.oneAtATime(
          lock,
          () async => 'mine',
          key: key,
          shared: shared,
          timeout: const Duration(seconds: 10),
        );
    expect(await turn(shared: true), 'mine');
    expect(await turn(key: 'another'), 'mine');

    var done = false;
    final alone = turn().whenComplete(() => done = true);
    await Future<void>.delayed(soon);
    expect(done, isFalse);
    final late = await other('k');
    addTearDown(late.close);
    expect(await late.lockShared(soon), isFalse);
    await held.close();
    expect(await alone, 'mine');
    expect(await late.lockShared(soon), isTrue);
  });

  test('a turn that fails gives the next one its own', () async {
    final lock = File(p.join(dir.path, 'turns.lock'));
    final turns = <String>[];
    final first = FileStore.oneAtATime<void>(lock, () async {
      turns.add('first');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      turns.add('fails');
      throw StateError('no');
    });
    final second = FileStore.oneAtATime(lock, () async => turns.add('second'));
    await expectLater(first, throwsStateError);
    await second;
    expect(turns, ['first', 'fails', 'second']);
  });

  group('without a lock file', () {
    final command = OpenFileMutex.debugCommand;
    tearDown(() {
      OpenFileMutex.debugCommand = command;
      OpenFileMutex.debugRefusal = null;
    });

    for (final (name, prepare) in [
      (
        'that can be opened',
        () =>
            Directory(p.join(dir.path, 'mutex', 'forget.lock'))
                .createSync(recursive: true),
      ),
      if (Platform.isLinux)
        (
          'that the file system can lock',
          // F_GETPIPE_SZ: EBADF for a file, which is neither a lock that is
          // held nor a command that `flock` stands in for.
          () => OpenFileMutex.debugCommand = 1032,
        ),
      if (!Platform.isWindows)
        (
          'that a policy lets be locked',
          () => OpenFileMutex.debugRefusal = (_) => 13, // EACCES
        ),
    ]) {
      test('$name a replace and a forget go on', () async {
        prepare();
        await store.put('k', 1);
        expect(await store.replace('k', 2), isTrue);
        expect(await store.get('k'), 2);
        expect(await store.forget('k'), isTrue);
        expect(await store.get('k'), isNull);
        expect(await store.forget('k'), isFalse);
      }, timeout: const Timeout(Duration(seconds: 20)));
    }

    test('an error of what runs is still one, and it runs once', () async {
      final lock = Directory(p.join(dir.path, 'turns.lock'))..createSync();
      var runs = 0;
      await expectLater(
        FileStore.oneAtATime<void>(File(lock.path), () async {
          runs++;
          throw const FileSystemException('no');
        }),
        throwsA(isA<FileSystemException>()),
      );
      expect(runs, 1);
    });
  });

  test('a forget in a read-only directory says that it could not', () async {
    await store.put('k', 1);
    Process.runSync('chmod', ['-R', 'a-w', dir.path]);
    addTearDown(() => Process.runSync('chmod', ['-R', 'u+w', dir.path]));
    try {
      File(p.join(dir.path, 'other')).writeAsStringSync('');
      markTestSkipped('root writes everywhere');
      return;
    } on FileSystemException {
      // As it should.
    }
    FileStore.debugDeleteFile = delete;
    // Of the entry, not of the lock file, without which it goes on.
    await expectLater(
      store.forget('k'),
      throwsA(
        isA<PathAccessException>().having(
          (error) => error.path,
          'path',
          endsWith('.json'),
        ),
      ),
    );
    expect(await store.get('k'), 1);
  }, testOn: '!windows');

  test('many forgets at once have few lock files open', () async {
    for (var i = 0; i < 300; i++) {
      await store.put('m$i', i);
    }
    var most = 0;
    var mutexes = 0;
    final watch = Timer.periodic(const Duration(milliseconds: 5), (_) {
      final open = _openLocks(dir);
      final turns = open.where((path) => path.endsWith('forget.lock')).length;
      most = max(most, turns);
      mutexes = max(mutexes, open.length - turns);
    });
    addTearDown(watch.cancel);
    final done = await Future.wait([
      for (var i = 0; i < 300; i++) store.forget('m$i'),
    ]);
    expect(done, everyElement(isTrue));
    expect(most, inInclusiveRange(1, 64));
    expect(mutexes, inInclusiveRange(1, 32));
  }, testOn: 'linux');
}
