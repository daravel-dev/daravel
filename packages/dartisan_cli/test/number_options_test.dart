import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class _Out implements Stdout {
  _Out(this.text);
  final StringBuffer text;
  @override
  void write(Object? object) => text.write(object);
  @override
  void writeln([Object? object = '']) => text.writeln(object);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A number of an option that is none is told, not passed over.
void main() {
  late Directory root;

  Application createApp() => Application.configure(basePath: root.path)
      .withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': p.join(root.path, 'app.sqlite'),
      })
      .withLogLevel(LogLevel.emergency)
      .create();

  setUp(() async {
    root = Directory.systemTemp.createTempSync('dartisan_numbers');
    final app = createApp();
    await app.boot();
    await app.run(() async {
      await DB.statement('CREATE TABLE notes (id INTEGER PRIMARY KEY, n TEXT)');
      await DB.table('notes').insert({'n': 'first'});
    });
    await app.shutdown();
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<(int, String)> run(List<String> args) async {
    final out = StringBuffer();
    final code = await IOOverrides.runZoned(
      () => DartisanRunner(createApp).execute(args),
      stdout: () => _Out(out),
      stderr: () => _Out(out),
    );
    return (code, '$out');
  }

  test('db:backup --keep=14d makes the backup, deletes none and is a usage '
      'error', () async {
    final backups = Directory(p.join(root.path, 'storage', 'backups'))
      ..createSync(recursive: true);
    final old = [
      for (final day in ['01', '02'])
        File(p.join(backups.path, 'app-2020-01-$day-020000.sqlite'))
          ..writeAsStringSync('old'),
    ];
    final (code, out) = await run(['db:backup', '--keep=14d']);
    expect(code, 64, reason: out);
    expect(out, contains('Backed up to '));
    expect(out, contains('--keep must be an integer, got "14d".'));
    expect(backups.listSync(), hasLength(3));
    expect(old.every((file) => file.existsSync()), isTrue);
    // A script with a variable that is not set.
    expect(
      (await run(['db:backup', '--output=${root.path}/b', '--keep='])).$1,
      0,
    );
  });

  test('db:table --limit=abc is a usage error', () async {
    var (code, out) = await run(['db:table', 'notes', '--limit=abc']);
    expect(code, 64, reason: out);
    expect(out, contains('--limit must be an integer, got "abc".'));
    (code, out) = await run(['db:table', 'notes', '--limit=1']);
    expect(code, 0);
    expect(out, contains('first'));
  });

  for (final option in [
    'interval',
    'checkpoint-pages',
    'snapshot-hours',
    'retain',
  ]) {
    test('db:replicate --$option=abc is a usage error', () async {
      final (code, out) = await run([
        'db:replicate',
        '--once',
        '--disk=local',
        '--$option=abc',
      ]);
      expect(code, 64, reason: out);
      expect(out, contains('--$option must be'));
      expect(out, contains('got "abc"'));
    });
  }
}
