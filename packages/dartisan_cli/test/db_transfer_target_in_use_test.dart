import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A copy that says that it is done has left the rows of the source in the
/// target and no others, whoever else writes there.
void main() {
  DatabaseManager open(String url) {
    final connection = connectionFromSpec(
      url,
      const DatabaseConfig(defaultConnection: 'sqlite', connections: {}),
      basePath: '.',
    );
    final manager = DatabaseManager(
      DatabaseConfig(defaultConnection: 'db', connections: {'db': connection}),
      drivers: {
        'mysql': MySqlDriver.fromConfig,
        'mariadb': MySqlDriver.fromConfig,
      },
    );
    addTearDown(manager.closeAll);
    return manager;
  }

  final postgres = Platform.environment['DARAVEL_TEST_PG'] ?? '';
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'] ?? '';

  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_in_use_'));
  tearDown(() => dir.deleteSync(recursive: true));
  String file(String name) => 'sqlite:${p.join(dir.path, name)}';

  // Without a key nothing else keeps a row from being there twice.
  const made = 'CREATE TABLE xfer_twice (n INTEGER)';

  Future<Object> copy(String to, {void Function(String line)? log}) async {
    try {
      return await DatabaseTransfer(
        source: open(file('source.sqlite')),
        target: open(to),
        migrations: const [],
        migrate: false,
        tables: const {'xfer_twice'},
        chunk: 10,
        log: log,
      ).run();
    } on Object catch (error) {
      return error;
    }
  }

  for (final (name, url, skip) in [
    ('SQLite', null, null),
    ('PostgreSQL', postgres, postgres.isEmpty ? 'no DARAVEL_TEST_PG' : null),
    ('MySQL', mysql, mysql.isEmpty ? 'no DARAVEL_TEST_MYSQL' : null),
  ]) {
    test('two copies at once do not both end well: $name', () async {
      final to = url ?? file('target.sqlite');
      final source = open(file('source.sqlite'));
      await source.statement(made);
      await source.table('xfer_twice').insert([
        for (var i = 0; i < 50; i++) {'n': i},
      ]);
      final target = open(to);
      addTearDown(() => target.statement('DROP TABLE IF EXISTS xfer_twice'));
      await target.statement('DROP TABLE IF EXISTS xfer_twice');
      await target.statement(made);
      final ends = await Future.wait([copy(to), copy(to)]);
      expect(ends.whereType<TransferReport>(), hasLength(1), reason: '$ends');
      expect(await target.table('xfer_twice').count(), 50);
    }, skip: skip);
  }

  test(
    'MySQL: a row that somebody else writes meanwhile ends the copy',
    () async {
      final source = open(file('source.sqlite'));
      await source.statement(made);
      await source.table('xfer_twice').insert({'n': 1});
      final target = open(mysql);
      addTearDown(() => target.statement('DROP TABLE IF EXISTS xfer_twice'));
      await target.statement('DROP TABLE IF EXISTS xfer_twice');
      await target.statement(made);
      Future<void>? theirs;
      // Told when the rows of the table are written, before the end.
      final end = await copy(
        mysql,
        log: (_) => theirs ??= target.table('xfer_twice').insert({'n': 7}),
      );
      await theirs;
      final rows = await target.table('xfer_twice').pluck('n');
      // It came before the last look, or waited for the end.
      expect(
        rows,
        end is TransferReport ? unorderedEquals([1, 7]) : [7],
        reason: '$end',
      );
    },
    skip: mysql.isEmpty ? 'no DARAVEL_TEST_MYSQL' : null,
  );
}
