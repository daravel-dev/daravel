import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// A copy into PostgreSQL inside a transaction of the caller: what is no
/// business of the copy stays as the caller has it.
void main() {
  final postgres = Platform.environment['DARAVEL_TEST_PG'] ?? '';
  const schema = 'xfer_caller';

  DatabaseManager open(String url, {String? searchPath}) {
    final named = connectionFromSpec(
      url,
      const DatabaseConfig(defaultConnection: 'sqlite', connections: {}),
      basePath: '.',
    );
    final manager = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'db',
        connections: {
          'db': ConnectionConfig(
            driver: named.driver,
            database: named.database,
            host: named.host,
            port: named.port,
            username: named.username,
            password: named.password,
            options: {...named.options, 'search_path': ?searchPath},
          ),
        },
      ),
    );
    addTearDown(manager.closeAll);
    return manager;
  }

  /// A source with one row in `copied`, and a target with that table and what
  /// [others] make.
  Future<(DatabaseManager, DatabaseManager)> databases(
    List<String> others,
  ) async {
    final source = open('sqlite::memory:');
    await source.statement('CREATE TABLE copied (id INTEGER PRIMARY KEY, up)');
    await source.table('copied').insert({'id': 1, 'up': 1});
    final target = open(postgres, searchPath: schema);
    Future<void> clean() =>
        target.statement('DROP SCHEMA IF EXISTS $schema CASCADE');
    addTearDown(clean);
    await clean();
    for (final sql in [
      'CREATE SCHEMA $schema',
      'CREATE TABLE copied (id INT PRIMARY KEY, up INT CONSTRAINT copied_up '
          'REFERENCES copied DEFERRABLE INITIALLY DEFERRED)',
      'CREATE TABLE parents (id INT PRIMARY KEY)',
      ...others,
    ]) {
      await target.statement(sql);
    }
    return (source, target);
  }

  Future<TransferReport> copy(
    DatabaseManager source,
    DatabaseManager target, {
    bool truncate = false,
  }) => DatabaseTransfer(
    source: source,
    target: target,
    migrations: const [],
    migrate: false,
    truncate: truncate,
    tables: const {'copied'},
  ).run();

  /// A table [name] whose foreign key [key] to `parents` is [how].
  String child(String name, String key, String how) =>
      'CREATE TABLE $name (id INT CONSTRAINT $key REFERENCES parents $how)';

  group('a transaction of the caller on PostgreSQL:', () {
    test('a row of another table still waits for its parent', () async {
      final (source, target) = await databases([
        child('children', 'children_key', 'DEFERRABLE INITIALLY DEFERRED'),
      ]);
      await target.transaction(() async {
        await target.table('children').insert({'id': 7});
        expect((await copy(source, target)).rows, {'copied': 1});
        await target.table('parents').insert({'id': 7});
      });
      expect(await target.table('children').count(), 1);
      expect(await target.table('copied').count(), 1);
    });

    test('the constraints of another table are checked when the caller has '
        'said', () async {
      final (source, target) = await databases([
        child('soon', 'soon_key', 'DEFERRABLE INITIALLY DEFERRED'),
        child('late', 'late_key', 'DEFERRABLE INITIALLY IMMEDIATE'),
      ]);
      await target.transaction(() async {
        await target.statement('SET CONSTRAINTS soon_key IMMEDIATE');
        await target.statement('SET CONSTRAINTS late_key DEFERRED');
        await copy(source, target);
        await target.table('late').insert({'id': 8});
        await target.table('parents').insert({'id': 8});
        await expectLater(
          target.transaction(() => target.table('soon').insert({'id': 9})),
          throwsA(isA<QueryException>()),
        );
      });
      expect(await target.table('late').count(), 1);
    });

    test('a constraint that cannot wait again is a note: another table has '
        'the name for one that never waits', () async {
      final (source, target) = await databases([
        child('strict', 'copied_up', ''),
        'ALTER TABLE copied ADD CONSTRAINT copied_twice FOREIGN KEY (up) '
            'REFERENCES copied DEFERRABLE INITIALLY DEFERRED',
      ]);
      final report = await target.transaction(() async {
        final report = await copy(source, target);
        // The other one waits.
        await target.statement('ALTER TABLE copied DROP CONSTRAINT copied_up');
        await target.table('copied').insert({'id': 2, 'up': 3});
        await target.table('copied').insert({'id': 3});
        return report;
      });
      expect(report.notes, [contains('$schema.copied_up')]);
      expect(await target.table('copied').count(), 3);
    });

    test(
      '--truncate: a key of another table that waits is no obstacle',
      () async {
        final (source, target) = await databases([
          'CREATE TABLE users_of (id INT CONSTRAINT users_of_key '
              'REFERENCES copied DEFERRABLE INITIALLY DEFERRED)',
          // One that the copy itself makes wait, and puts back.
          'ALTER TABLE copied ADD CONSTRAINT copied_now FOREIGN KEY (up) '
              'REFERENCES copied',
          'INSERT INTO copied VALUES (1, 1)',
          'INSERT INTO users_of VALUES (1)',
        ]);
        await target.transaction(() => copy(source, target, truncate: true));
        expect(await target.table('users_of').count(), 1);
      },
    );
  }, skip: postgres.isEmpty ? 'DARAVEL_TEST_PG not set' : false);
}
