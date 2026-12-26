import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// Every row comes over once. A table without one whole number as its key is
/// read a page at a time by an offset, and where the order leaves two rows
/// equal a server may turn them round between two pages: one came twice, the
/// other never, and the number of rows was right.
void main() {
  DatabaseManager open(String url) {
    final connection = connectionFromSpec(
      url,
      const DatabaseConfig(defaultConnection: 'sqlite', connections: {}),
      basePath: '.',
    );
    return DatabaseManager(
      DatabaseConfig(defaultConnection: 'db', connections: {'db': connection}),
      drivers: {
        'mysql': MySqlDriver.fromConfig,
        'mariadb': MySqlDriver.fromConfig,
      },
    );
  }

  const tables = {
    'xfer_plain': 'kind VARCHAR(20), v BIGINT, note TEXT',
    'xfer_pivot':
        'kind BIGINT NOT NULL, v BIGINT NOT NULL, note TEXT, '
        'PRIMARY KEY (kind, v)',
    'xfer_part':
        'v BIGINT NOT NULL, gone BIGINT NOT NULL, note TEXT, '
        'PRIMARY KEY (v, gone)',
  };
  const count = 3000;

  /// The rows of each table: many with the same `kind`, and texts that a
  /// server which sorts by the letters alone, or by the first of them, holds
  /// for one.
  List<Map<String, Object?>> rows(String table) => [
    for (var i = 0; i < count; i++)
      switch (table) {
        'xfer_part' => {'v': i % 3, 'gone': i, 'note': 'n$i'},
        'xfer_pivot' => {'kind': i % 3, 'v': i * 7919 % count, 'note': 'n$i'},
        _ => {
          'kind': i.isEven ? 'a' : 'A',
          'v': i % 2,
          'note': '${'x' * 1100}${i * 7919 % count}',
        },
      },
  ];

  Future<void> check(String url) async {
    final source = open(url);
    final target = open('sqlite::memory:');
    addTearDown(target.closeAll);
    addTearDown(source.closeAll);
    for (final MapEntry(key: table, value: columns) in tables.entries) {
      addTearDown(() => source.statement('DROP TABLE IF EXISTS $table'));
      await source.statement('DROP TABLE IF EXISTS $table');
      await source.statement('CREATE TABLE $table ($columns)');
      await target.statement(
        table == 'xfer_part'
            ? 'CREATE TABLE $table (v BIGINT, note TEXT)'
            : 'CREATE TABLE $table ($columns)',
      );
      final all = rows(table);
      for (var i = 0; i < all.length; i += 500) {
        await source.table(table).insert(all.sublist(i, i + 500));
      }
    }
    await DatabaseTransfer(
      source: source,
      target: target,
      migrations: const [],
      migrate: false,
      tables: tables.keys.toSet(),
    ).run();
    for (final table in tables.keys) {
      final copied = await target.table(table).pluck('note') as List<Object?>;
      expect(copied, hasLength(count), reason: table);
      expect(copied.toSet(), hasLength(count), reason: table);
    }
  }

  test('SQLite', () async {
    final folder = Directory.systemTemp.createTempSync('transfer_order');
    addTearDown(() => folder.deleteSync(recursive: true));
    await check('sqlite:${folder.path}/source.sqlite');
  });

  for (final (name, variable) in const [
    ('PostgreSQL', 'DARAVEL_TEST_PG'),
    ('MySQL', 'DARAVEL_TEST_MYSQL'),
  ]) {
    final url = Platform.environment[variable];
    test(
      name,
      () => check(url!),
      skip: url == null || url.isEmpty ? '$variable not set' : false,
    );
  }
}
