import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/number_options.dart';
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

/// Reads `--time` as [NumberOptions.seconds] does.
final class _Ask extends Command<int> {
  _Ask() {
    argParser.addOption('time');
  }

  Duration? time;

  @override
  String get name => 'ask';
  @override
  String get description => 'Asks.';
  @override
  int run() {
    time = seconds('time');
    return 0;
  }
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

  Future<Duration?> seconds(String given) async {
    final ask = _Ask();
    await (CommandRunner<int>(
      'x',
      'x',
    )..addCommand(ask)).run(['ask', '--time=$given']);
    return ask.time;
  }

  test('a time above 0 is never none, nor less than a timer counts', () async {
    expect(await seconds('0'), Duration.zero);
    expect(await seconds('0.0000001'), const Duration(milliseconds: 1));
    expect(await seconds('0.0009'), const Duration(milliseconds: 1));
    expect(await seconds('0.5'), const Duration(milliseconds: 500));
    expect(await seconds('90'), const Duration(seconds: 90));
    expect(await seconds(''), isNull);
  });

  for (final given in ['1e308', '1e18', 'Infinity', 'NaN', '-1']) {
    test('a time of $given is a usage error', () async {
      await expectLater(seconds(given), throwsA(isA<UsageException>()));
    });
  }

  for (final given in ['', '0', '-1']) {
    test('db:replicate --retain=$given is a usage error: it says what to '
        'delete', () async {
      final (code, out) = await run([
        'db:replicate',
        '--once',
        '--disk=local',
        '--retain=$given',
      ]);
      expect(code, 64, reason: out);
      expect(out, contains('--retain must be'));
      expect(out, contains('got "$given"'));
    });
  }

  // A new snapshot with each sync deletes the generations that `--at` reads,
  // and no pause between two syncs is a busy loop.
  for (final option in ['snapshot-hours', 'interval']) {
    test('db:replicate --$option=0 is a usage error', () async {
      final (code, out) = await run([
        'db:replicate',
        '--once',
        '--disk=local',
        '--$option=0',
      ]);
      expect(code, 64, reason: out);
      expect(out, contains('--$option must be more than 0'));
    });
  }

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
