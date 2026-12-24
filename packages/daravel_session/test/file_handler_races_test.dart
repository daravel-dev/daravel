import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel_session/daravel_session.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Sweeps in another isolate until [stop] is set (a file in the directory).
Future<void> _sweep(String directory) async {
  final handler = FileSessionHandler(directory, lifetime: Duration.zero);
  final stop = File(p.join(directory, '.stop'));
  while (!stop.existsSync()) {
    await handler.gc(Duration.zero);
  }
}

const Duration _day = Duration(days: 1);

/// Removes the 200 sessions from [start] on; the ones this call ended.
Future<List<String>> _removeAll(String path, DateTime start) async {
  final handler = FileSessionHandler(path, lifetime: _day);
  await Future<void>.delayed(start.difference(DateTime.now()));
  return [
    for (var i = 0; i < 200; i++)
      if (await handler.remove('session$i')) 'session$i',
  ];
}

/// SG-1: the file driver's `read` and `destroy` race the sweep of another
/// isolate (or process, or Laravel's) without failing the request; the
/// sweep leaves dotfiles alone; `gcBatch` must be at least 1.
void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('daravel_session_races_');
  });

  tearDown(() async {
    for (var i = 0; i < 50; i++) {
      try {
        dir.deleteSync(recursive: true);
        return;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  test('read and destroy while another isolate sweeps: no error, 1 500 '
      'rounds', () async {
    final handler = FileSessionHandler(
      dir.path,
      lifetime: const Duration(hours: 2),
    );
    final sweeper = Isolate.run(() => _sweep(dir.path));
    final errors = <Object>[];
    for (var i = 0; i < 1500; i++) {
      final id = 'session${i % 20}';
      try {
        await handler.write(id, 'a:0:{}');
        await handler.read(id);
        await handler.destroy(id);
      } on Object catch (error) {
        errors.add(error);
      }
    }
    File(p.join(dir.path, '.stop')).writeAsStringSync('');
    await sweeper;
    expect(errors, isEmpty, reason: '${errors.take(3)}');
    expect(
      [
        for (final entity in dir.listSync())
          // Windows takes its deletes in turn through this one, and keeps it.
          if (p.basename(entity.path) != '.daravel-remove.lock')
            p.basename(entity.path),
      ],
      ['.stop'],
      reason: 'every session is gone, and no temporary file is left',
    );
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('of two removes at once one alone is true', () async {
    final [one, two] = [
      for (var i = 0; i < 2; i++)
        FileSessionHandler(dir.path, lifetime: const Duration(hours: 2)),
    ];
    for (var i = 0; i < 300; i++) {
      await one.write('session', 'a:0:{}');
      final done = await Future.wait([
        one.remove('session'),
        two.remove('session'),
      ]);
      expect(done..sort((a, b) => a ? -1 : 1), [true, false], reason: '$i');
    }
    expect(await one.remove('session'), isFalse);
    // Windows has one file for the order of all removes, a dotfile: neither
    // sweep, Laravel's or this one, takes it for a session.
    expect(
      dir.listSync().map((file) => p.basename(file.path)),
      everyElement(startsWith('.')),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('of three isolates one alone removes a session', () async {
    final path = dir.path;
    final handler = FileSessionHandler(path, lifetime: _day);
    for (var i = 0; i < 200; i++) {
      await handler.write('session$i', 'a:0:{}');
    }
    final start = DateTime.now().add(const Duration(seconds: 1));
    final won = await Future.wait([
      for (var i = 0; i < 3; i++) Isolate.run(() => _removeAll(path, start)),
    ]);
    expect(
      won.expand((ids) => ids).toList()..sort(),
      [for (var i = 0; i < 200; i++) 'session$i']..sort(),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a session that is being read is removed all the same', () async {
    final handler = FileSessionHandler(
      dir.path,
      lifetime: const Duration(hours: 2),
    );
    await handler.write('session', 'a:0:{}');
    final reader = File(p.join(dir.path, 'session')).openSync();
    final removed = handler.remove('session');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    reader.closeSync();
    expect(await removed, isTrue);
    expect(await handler.read('session'), isNull);
  });

  test('a missing session reads as null and destroys quietly', () async {
    final handler = FileSessionHandler(
      dir.path,
      lifetime: const Duration(hours: 2),
    );
    expect(await handler.read('missing'), isNull);
    await handler.destroy('missing');
  });

  test('the sweep leaves dotfiles alone, as Laravel ignores them', () async {
    final keep = File(p.join(dir.path, '.gitignore'))..writeAsStringSync('*');
    final session = File(p.join(dir.path, 'old'))..writeAsStringSync('a:0:{}');
    final past = DateTime.now().subtract(const Duration(days: 2));
    keep.setLastModifiedSync(past);
    session.setLastModifiedSync(past);
    final handler = FileSessionHandler(
      dir.path,
      lifetime: const Duration(hours: 2),
      // Both files in one call, however slowly the machine examines them.
      gcBudget: const Duration(hours: 1),
    );
    await handler.gc(const Duration(hours: 2));
    expect(keep.existsSync(), isTrue);
    expect(session.existsSync(), isFalse);
  });

  test('gcBatch below 1 is refused', () {
    expect(
      () => FileSessionHandler(dir.path, lifetime: Duration.zero, gcBatch: 0),
      throwsA(isA<ArgumentError>()),
    );
  });
}
