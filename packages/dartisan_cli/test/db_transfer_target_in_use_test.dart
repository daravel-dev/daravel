import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/mysql_waiting.dart';

/// A copy that says that it is done has left the rows of the source in the
/// target and no others, whoever else writes there.
void main() {
  DatabaseManager open(String url, {String? isolation}) {
    final named = connectionFromSpec(
      url,
      const DatabaseConfig(defaultConnection: 'sqlite', connections: {}),
      basePath: '.',
    );
    final connection = ConnectionConfig(
      driver: named.driver,
      database: named.database,
      host: named.host,
      port: named.port,
      username: named.username,
      password: named.password,
      options: {...named.options, 'isolation_level': ?isolation},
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

  test('MySQL: nor is one written behind the last look where the connection is '
      'at READ COMMITTED', () async {
    final source = open(file('source.sqlite'));
    final target = open(mysql, isolation: 'READ COMMITTED');
    final other = open(mysql, isolation: 'READ COMMITTED');
    const tables = ['xfer_twice', 'xfer_twice_z'];
    for (final db in [source, target]) {
      for (final table in tables) {
        addTearDown(() => db.statement('DROP TABLE IF EXISTS $table'));
        await db.statement('DROP TABLE IF EXISTS $table');
        await db.statement(
          'CREATE TABLE $table (n INTEGER'
          '${table == tables.last ? ' PRIMARY KEY' : ''})',
        );
      }
    }
    for (final table in tables) {
      await source.table(table).insert({'n': 1});
    }
    Future<Object>? copied;
    Object? refused;
    final look = open(mysql);
    try {
      // The copy waits for this one when it looks at its last table once more,
      // and has looked at the first one.
      await other.transaction(() async {
        await other.table('xfer_twice_z').insert({'n': 7});
        copied = DatabaseTransfer(
          source: source,
          target: target,
          migrations: const [],
          migrate: false,
          tables: tables.toSet(),
        ).run().then<Object>((report) => report, onError: (Object e) => e);
        await mysqlWaiting(
          look,
          'SELECT COUNT%xfer_twice_z%LOCK IN SHARE MODE%',
        );
        await other.table('xfer_twice').insert({'n': 7});
        await other.table('xfer_twice_z').where('n', 7).delete();
      });
    } on Object catch (error) {
      refused = error; // Each waits for the other, and MySQL ends one.
    }
    final end = await copied!;
    final rows = await target.table('xfer_twice').pluck('n');
    final Object? ended;
    if (end is TransferReport) {
      expect(rows, [1], reason: '$refused');
      ended = refused;
    } else {
      expect((rows, refused), ([7], null), reason: '$end');
      ended = end;
    }
    expect('$ended', contains('1213'), reason: 'a deadlock, and nothing else');
  }, skip: mysql.isEmpty ? 'no DARAVEL_TEST_MYSQL' : null);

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
