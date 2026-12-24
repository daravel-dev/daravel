import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_session/src/session_file.dart';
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

void _macOS() => debugDelete = _asOnMacOS;

const Duration _day = Duration(days: 1);
const int _sessions = 100;

/// Removes every session from [start] on; the ones this call ended.
Future<List<String>> _removeAll(String path, DateTime start) async {
  _macOS();
  final handler = FileSessionHandler(path, lifetime: _day);
  await Future<void>.delayed(start.difference(DateTime.now()));
  return [
    for (var i = 0; i < _sessions; i++)
      if (await handler.remove('session$i')) 'session$i',
  ];
}

/// One remove alone ends a session, on a system that would tell several so.
void main() {
  late Directory dir;
  late FileSessionHandler handler;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('session_turns');
    handler = FileSessionHandler(dir.path, lifetime: _day);
    _macOS();
  });
  tearDown(() {
    debugDelete = deleteNow;
    dir.deleteSync(recursive: true);
  });

  test('of several removes at once in one isolate', () async {
    final other = FileSessionHandler(dir.path, lifetime: _day);
    for (var i = 0; i < 20; i++) {
      await handler.write('session', 'a:0:{}');
      final done = await Future.wait([
        handler.remove('session'),
        other.remove('session'),
        handler.remove('session'),
      ]);
      expect(done.where((won) => won), hasLength(1), reason: '$i');
      expect(await handler.read('session'), isNull);
    }
    // The lock file is a dotfile, which no sweep takes for a session.
    expect(
      dir.listSync().map((file) => p.basename(file.path)),
      everyElement(startsWith('.')),
    );
  });

  test('of three isolates', () async {
    for (var i = 0; i < _sessions; i++) {
      await handler.write('session$i', 'a:0:{}');
    }
    final path = dir.path;
    final start = DateTime.now().add(const Duration(seconds: 1));
    final won = await Future.wait([
      for (var i = 0; i < 3; i++) Isolate.run(() => _removeAll(path, start)),
    ]);
    expect(
      won.expand((ids) => ids).toList()..sort(),
      [for (var i = 0; i < _sessions; i++) 'session$i']..sort(),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('without a lock file that can be opened a session still ends', () async {
    // As one that belongs to another user.
    final lock = p.join(dir.path, '.daravel-remove.lock');
    Directory(lock).createSync();
    final log = MemoryHandler();
    Container.setRoot(Container()..instance<Logger>(Logger(handlers: [log])));
    addTearDown(() => Container.setRoot(null));
    await handler.write('session', 'a:0:{}');
    expect(await handler.replace('session', 'a:1:{i:0;i:0;}'), isTrue);
    expect(await handler.remove('session'), isTrue);
    expect(await handler.read('session'), isNull);
    expect(await handler.remove('session'), isFalse);
    expect(await handler.replace('session', 'a:0:{}'), isFalse);
    await handler.write('session', 'a:0:{}');
    await handler.destroy('session');
    expect(await handler.read('session'), isNull);
    expect(log.records, hasLength(1));
    log.assertLogged(LogLevel.warning, lock);
  });

  test('in a read-only directory the error is that of the delete', () async {
    await handler.write('session', 'a:0:{}');
    Process.runSync('chmod', ['555', dir.path]);
    addTearDown(() => Process.runSync('chmod', ['755', dir.path]));
    try {
      File(p.join(dir.path, 'other')).writeAsStringSync('');
      markTestSkipped('root writes everywhere');
      return;
    } on FileSystemException {
      // As it should.
    }
    debugDelete = deleteNow;
    await expectLater(
      handler.remove('session'),
      throwsA(
        isA<PathAccessException>().having(
          (error) => p.basename(error.path!),
          'path',
          'session',
        ),
      ),
    );
  }, testOn: '!windows');

  test('a missing session, or directory, leaves no lock file', () async {
    expect(await handler.remove('session'), isFalse);
    expect(await handler.replace('session', 'a:0:{}'), isFalse);
    expect(dir.listSync(), isEmpty);
    final gone = p.join(dir.path, 'gone');
    final nowhere = FileSessionHandler(gone, lifetime: _day);
    expect(await nowhere.remove('session'), isFalse);
    expect(Directory(gone).existsSync(), isFalse);
  });
}
