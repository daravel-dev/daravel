import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The migrate commands behind the migration lock: they say that they wait,
/// and end with one line when `DB_MIGRATION_LOCK_TIMEOUT` has passed.
void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_migrate_lock');
    addTearDown(() => root.deleteSync(recursive: true));
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
  });

  Application createApp(String wait, [List<Migration> migrations = const []]) =>
      Application.configure(basePath: root.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': p.join(root.path, 'database.sqlite'),
            'DB_MIGRATION_LOCK_TIMEOUT': wait,
          })
          .withMigrations(migrations)
          .create();

  Future<(int, String, String)> run(
    String wait,
    List<String> args, [
    List<Migration> migrations = const [],
  ]) async {
    final out = _Lines();
    final err = _Lines();
    final code = await IOOverrides.runZoned<Future<int>>(
      () => DartisanRunner(() => createApp(wait, migrations)).execute(args),
      getCurrentDirectory: () => root,
      stdout: () => out,
      stderr: () => err,
    );
    await out.close();
    await err.close();
    return (code, '$out', '$err');
  }

  for (final command in [
    ['migrate'],
    ['migrate:rollback'],
    ['migrate:reset'],
    ['migrate:fresh'],
  ]) {
    test('${command.single} waits for another process, or gives up', () async {
      final app = createApp('60');
      await app.boot();
      addTearDown(app.shutdown);
      final gate = Completer<void>();
      final held = app.container.make<Migrator>().locked(() => gate.future);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final (refused, _, error) = await run('0', command);
      expect(refused, 1);
      expect(error, contains('Another process is migrating'));
      expect(error, contains('DB_MIGRATION_LOCK_TIMEOUT'));

      Timer(const Duration(milliseconds: 400), gate.complete);
      final (code, out, _) = await run('10', command);
      expect(code, 0);
      expect('waiting for it to finish'.allMatches(out), hasLength(1));
      await held;

      final (_, quiet, _) = await run('10', command);
      expect(quiet, isNot(contains('waiting for it to finish')));
    });
  }

  test('migrate names a migration another process did meanwhile', () async {
    final (code, out, _) = await run(
      '10',
      ['migrate'],
      const [_RecordsNext(), _Never()],
    );
    expect(code, 0);
    expect(out, contains('Skipped: b (another process has done it meanwhile)'));
    expect(out, isNot(contains('Migrated: b')));
  });
}

/// Records `b` as run, as a process that lost its lock does.
final class _RecordsNext extends Migration {
  const _RecordsNext();

  @override
  String get name => 'a';

  @override
  Future<void> up(SchemaBuilder schema) =>
      DB.table('migrations').insert({'migration': 'b', 'batch': 1});

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

final class _Never extends Migration {
  const _Never();

  @override
  String get name => 'b';

  @override
  Future<void> up(SchemaBuilder schema) => throw StateError('ran twice');

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

/// Collects what a command writes.
final class _Lines implements Stdout {
  final StringBuffer _text = StringBuffer();

  @override
  Encoding encoding = utf8;

  @override
  void write(Object? object) => _text.write(object);

  @override
  void writeln([Object? object = '']) => _text.writeln(object);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _text.writeAll(objects, separator);

  @override
  bool get hasTerminal => false;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  String toString() => '$_text';

  @override
  Object? noSuchMethod(Invocation invocation) =>
      invocation.isMethod ? Future<void>.value() : null;
}
