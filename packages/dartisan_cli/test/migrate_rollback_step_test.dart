import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `migrate:rollback --step=N` takes back N migrations, as in Laravel, and
/// without it the last batch.
void main() {
  late Directory root;

  Application app(int migrations) => Application.configure(basePath: root.path)
      .withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': p.join(root.path, 'database.sqlite'),
      })
      .withMigrations([
        for (final table in ['a', 'b', 'c', 'd'].take(migrations))
          _Table(table),
      ])
      .create();

  /// Runs [args] with the first [migrations] registered: the exit code and
  /// the lines about migrations.
  Future<(int, List<String>)> run(
    List<String> args, {
    int migrations = 4,
  }) async {
    final out = _Lines();
    final code = await IOOverrides.runZoned(
      () => DartisanRunner(() => app(migrations)).execute(args),
      getCurrentDirectory: () => root,
      stdout: () => out,
      stderr: () => out,
    );
    await out.close();
    return (
      code,
      [
        for (final line in LineSplitter.split('$out'))
          if (line.contains('ollback') || line.startsWith('Rolled')) line,
      ],
    );
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('dartisan_rollback_step');
    addTearDown(() => root.deleteSync(recursive: true));
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    // `a` alone in the first batch, the others in the second.
    expect((await run(['migrate'], migrations: 1)).$1, 0);
    expect((await run(['migrate'])).$1, 0);
  });

  test('--step=1 takes back one migration of the batch', () async {
    final (code, lines) = await run(['migrate:rollback', '--step=1']);
    expect(code, 0);
    expect(lines, ['Rolled back: d']);
  });

  test('--step goes on into the batch before, and ends with the first '
      'migration', () async {
    expect((await run(['migrate:rollback', '--step=2'])).$2, [
      'Rolled back: d',
      'Rolled back: c',
    ]);
    expect((await run(['migrate:rollback', '--step=9'])).$2, [
      'Rolled back: b',
      'Rolled back: a',
    ]);
    expect((await run(['migrate:rollback', '--step=1'])).$2, [
      'Nothing to rollback.',
    ]);
  });

  test('without it the last batch is taken back', () async {
    expect((await run(['migrate:rollback'])).$2, [
      'Rolled back: d',
      'Rolled back: c',
      'Rolled back: b',
    ]);
  });
}

final class _Table extends Migration {
  const _Table(this.name);

  @override
  final String name;

  @override
  Future<void> up(SchemaBuilder schema) => schema.create(name, (t) => t.id());

  @override
  Future<void> down(SchemaBuilder schema) => schema.drop(name);
}

/// Collects what a command writes.
final class _Lines implements Stdout {
  final StringBuffer _text = StringBuffer();

  @override
  void write(Object? object) => _text.write(object);

  @override
  void writeln([Object? object = '']) => _text.writeln(object);

  @override
  Future<void> close() async {}

  @override
  bool get hasTerminal => false;

  @override
  String toString() => '$_text';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
