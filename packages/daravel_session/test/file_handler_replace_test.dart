import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_session/src/session_file.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const Duration _lifetime = Duration(hours: 2);

/// Starts and saves the session [id] as [rounds] requests do, one after the
/// other: how many of them did not find its user.
Future<int> _requests(String directory, String id, int rounds) =>
    Isolate.run(() async {
      final handler = FileSessionHandler(directory, lifetime: _lifetime);
      var without = 0;
      for (var i = 0; i < rounds; i++) {
        final session = Session(name: 's', handler: handler, id: id);
        await session.start();
        if (session.id != id || !session.has('user')) {
          without++;
        }
        await session.save();
      }
      return without;
    });

/// The `file` driver writes a session beside its file and renames it over
/// the file: a request that reads meanwhile sees the old session or the new
/// one, never an empty file, which it would save as an empty session.
void main() {
  late Directory dir;
  late FileSessionHandler handler;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('daravel_session_replace_');
    handler = FileSessionHandler(dir.path, lifetime: _lifetime);
  });

  tearDown(() {
    debugTreatAsWindows = false;
    debugRename = renameNow;
    dir.deleteSync(recursive: true);
  });

  File file(String name) => File(p.join(dir.path, name));
  List<String> names() =>
      [for (final entry in dir.listSync()) p.basename(entry.path)]..sort();

  FileSystemException busy(int code) => FileSystemException(
    'Cannot rename file',
    file('s').path,
    OSError('The process cannot access the file', code),
  );

  test('requests at the same time in two isolates keep the session', () async {
    final session = Session(name: 's', handler: handler);
    await session.start();
    session
      ..put('user', 1)
      ..put('cart', 'x' * 500);
    await session.save();

    final without = await Future.wait([
      for (var i = 0; i < 2; i++) _requests(dir.path, session.id, 300),
    ]);

    expect(without, [0, 0]);
    expect(await handler.read(session.id), contains('cart'));
    expect(names(), [session.id]);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a session deleted while it is replaced stays deleted', () async {
    await handler.write('s', 'old');
    final replaced = handler.replace('s', 'x' * 100000);
    file('s').deleteSync();
    expect(await replaced, isFalse);
    expect(names(), isEmpty);
    expect(await handler.replace('s', 'new'), isFalse);
    expect(names(), isEmpty);
  });

  test('an error leaves the old session and no other file', () async {
    await handler.write('s', 'old');
    debugRename = (temporary, path) => throw busy(28);
    await expectLater(
      handler.write('s', 'new'),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      handler.replace('s', 'new'),
      throwsA(isA<FileSystemException>()),
    );
    expect(names(), ['s']);
    expect(await handler.read('s'), 'old');
  });

  test('the file keeps its mode', () async {
    int mode() => file('s').statSync().mode & 0xfff;
    await handler.write('s', 'one');
    final fresh = file('other')..writeAsStringSync('');
    expect(mode(), fresh.statSync().mode & 0xfff);
    for (final kept in ['600', '660', '640']) {
      Process.runSync('chmod', [kept, file('s').path]);
      await handler.write('s', 'two');
      expect(mode().toRadixString(8), kept);
      expect(await handler.replace('s', 'three'), isTrue);
      expect(mode().toRadixString(8), kept);
    }
  }, testOn: '!windows');

  test('and its owner and group', () async {
    String owner() => '${Process.runSync('ls', ['-ln', file('s').path]).stdout}'
        .split(RegExp(r'\s+'))
        .sublist(2, 4)
        .join(':');
    await handler.write('s', 'one');
    final changed = Process.runSync('chown', ['33:34', file('s').path]);
    if (changed.exitCode != 0) {
      markTestSkipped('only root can give a file away');
      return;
    }
    await handler.write('s', 'two');
    expect(owner(), '33:34');
    expect(await handler.replace('s', 'three'), isTrue);
    expect(owner(), '33:34');
  }, testOn: '!windows');

  group('the sweep', () {
    const temporary = '.s.0123456789abcdef.tmp';

    Future<void> sweep() => FileSessionHandler(
      dir.path,
      lifetime: _lifetime,
      gcBudget: const Duration(hours: 1),
    ).gc(Duration.zero);

    test('leaves the file of a write that goes on', () async {
      await handler.write('s', 'old');
      final writes = [for (var i = 0; i < 20; i++) handler.write('$i', 'new')];
      final sweeps = [for (var i = 0; i < 20; i++) sweep()];
      await Future.wait([...writes, ...sweeps]);
      file(temporary).writeAsStringSync('');
      await sweep();
      expect(names().where((name) => name.startsWith('.')), [temporary]);
    });

    test('takes the one of a process that died, and no other', () async {
      final old = DateTime.now().subtract(const Duration(hours: 2));
      for (final name in [temporary, '.gitignore', '.notes.tmp']) {
        file(name)
          ..writeAsStringSync('')
          ..setLastModifiedSync(old);
      }
      await sweep();
      expect(names(), ['.gitignore', '.notes.tmp']);
    });
  });

  test('a file that another handle has open is replaced and deleted once it '
      'is closed', () async {
    // On Windows neither goes while the handle is open.
    for (final change in <Future<Object?> Function()>[
      () => handler.write('s', 'new'),
      () => handler.replace('s', 'new'),
      () => handler.remove('s'),
    ]) {
      file('s').writeAsStringSync('old');
      final open = file('s').openSync();
      final changed = change();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      open.closeSync();
      expect(await changed, isNot(false));
      expect(names().where((name) => name != 's'), isEmpty);
    }
    expect(names(), isEmpty);
  });

  for (final code in [5, 32]) {
    test('Windows refuses the rename for a moment (error $code): it is '
        'tried again', () async {
      debugTreatAsWindows = true;
      await handler.write('s', 'old');
      var refused = 3;
      debugRename = (temporary, path) =>
          refused-- > 0 ? throw busy(code) : renameNow(temporary, path);
      expect(await handler.replace('s', 'new'), isTrue);
      expect(await handler.read('s'), 'new');

      // A session that ends while it waits stays ended.
      refused = 3;
      debugRename = (temporary, path) {
        if (refused-- > 0) {
          file('s').deleteSync();
          throw busy(code);
        }
        renameNow(temporary, path);
      };
      expect(await handler.replace('s', 'newer'), isFalse);
      expect(names(), isEmpty);
    });
  }
}
