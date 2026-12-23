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

  test('many forgets at once have one lock file open', () async {
    for (var i = 0; i < 300; i++) {
      await store.put('m$i', i);
    }
    int locks() =>
        Directory('/proc/self/fd').listSync(followLinks: false).where((entry) {
          try {
            return Link(entry.path).targetSync().endsWith('forget.lock');
          } on FileSystemException {
            return false; // Closed meanwhile.
          }
        }).length;
    var most = 0;
    final watch = Timer.periodic(const Duration(milliseconds: 5), (_) {
      final now = locks();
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
