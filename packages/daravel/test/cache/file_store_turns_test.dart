import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/cache/file_mutex.dart';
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

void _macOS() {
  FileStore.debugDeleteFile = _asOnMacOS;
  FileStore.debugDeletesInTurn = true;
}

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

/// How often this process has a file called [name] open. On Linux.
int _open(String name) =>
    Directory('/proc/self/fd').listSync(followLinks: false).where((entry) {
      try {
        return Link(entry.path).targetSync().endsWith(name);
      } on FileSystemException {
        return false; // Closed meanwhile.
      }
    }).length;

/// One forget alone answers true, on a system that would tell several so.
void main() {
  late Directory dir;
  late FileStore store;
  final delete = FileStore.debugDeleteFile;
  final inTurn = FileStore.debugDeletesInTurn;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('file_store_turns');
    store = FileStore(dir.path, pruneInterval: null);
    _macOS();
  });
  tearDown(() {
    FileStore.debugDeleteFile = delete;
    FileStore.debugDeletesInTurn = inTurn;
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
    final held = await FileMutex.open(lock);
    addTearDown(held.close);
    expect(await held.tryLock(), isTrue);
    expect(await store.forget('nothing'), isFalse);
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
      expect(_open('turns.lock'), 1);
    }
    end.complete();
    await Future.wait([first, third, fourth]);
    expect(turns, ['first', 'third', 'fourth']);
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
    tearDown(() => OpenFileMutex.debugCommand = command);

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
    ]) {
      test('$name a forget goes on', () async {
        prepare();
        await store.put('k', 1);
        expect(await store.forget('k'), isTrue);
        expect(await store.get('k'), isNull);
        expect(await store.forget('k'), isFalse);
      });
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

  test('a forget in a read-only directory answers as without turns', () async {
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
    for (final turns in [false, true]) {
      FileStore.debugDeletesInTurn = turns;
      expect(await store.forget('k'), isFalse, reason: '$turns');
      expect(await store.get('k'), 1);
    }
  }, testOn: '!windows');

  test('many forgets at once have one lock file open', () async {
    for (var i = 0; i < 300; i++) {
      await store.put('m$i', i);
    }
    var most = 0;
    final watch = Timer.periodic(const Duration(milliseconds: 5), (_) {
      final now = _open('forget.lock');
      most = now > most ? now : most;
    });
    addTearDown(watch.cancel);
    final done = await Future.wait([
      for (var i = 0; i < 300; i++) store.forget('m$i'),
    ]);
    expect(done, everyElement(isTrue));
    expect(most, 1);
  }, testOn: 'linux');
}
