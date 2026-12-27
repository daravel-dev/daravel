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

  group('pages begin behind the last key', () {
    late Directory folder;
    late DatabaseManager source, target;

    setUp(() {
      folder = Directory.systemTemp.createTempSync('transfer_keys');
      source = open('sqlite:${folder.path}/source.sqlite');
      target = open('sqlite::memory:');
    });
    tearDown(() async {
      await source.closeAll();
      await target.closeAll();
      folder.deleteSync(recursive: true);
    });

    /// Copies table `t` of [columns] with [rows], and returns the queries
    /// that read its rows, first page left out.
    Future<List<QueryExecuted>> copy(
      String columns,
      List<Map<String, Object?>> rows, {
      String? into,
    }) async {
      await source.statement('CREATE TABLE t ($columns)');
      await target.statement('CREATE TABLE t (${into ?? columns})');
      for (var i = 0; i < rows.length; i += 200) {
        final end = i + 200 > rows.length ? rows.length : i + 200;
        await source.table('t').insert(rows.sublist(i, end));
      }
      final pages = <QueryExecuted>[];
      final stop = source.listen((event) {
        if (event.sql.contains('FROM "t"') && event.sql.contains('LIMIT')) {
          pages.add(event);
        }
      });
      await DatabaseTransfer(
        source: source,
        target: target,
        migrations: const [],
        migrate: false,
        chunk: 50,
      ).run();
      stop();
      expect(await target.table('t').orderBy('n').pluck('n'), [
        for (var i = 0; i < rows.length; i++) i,
      ]);
      return pages.sublist(1);
    }

    /// Whether SQLite goes to the first row of [page] by an index, and reads
    /// on from there without sorting.
    Future<void> expectSought(QueryExecuted page) async {
      final plan = await source.select(
        'EXPLAIN QUERY PLAN ${page.sql}',
        page.bindings,
      );
      final steps = [for (final row in plan) '${row['detail']}'];
      expect(steps, [contains('SEARCH')], reason: page.sql);
    }

    test('of two columns, in the order of the key', () async {
      final pages = await copy(
        'n INTEGER NOT NULL, b INTEGER NOT NULL, a VARCHAR(20) NOT NULL, '
        'PRIMARY KEY (a, b)',
        [
          for (var i = 0; i < 420; i++)
            {'n': i, 'a': "o'${i % 3}", 'b': i * 7919 % 420},
        ],
      );
      expect(pages, hasLength(8));
      for (final page in pages) {
        expect(page.sql, isNot(contains('OFFSET')));
        await expectSought(page);
      }
    });

    test('of a text', () async {
      final pages = await copy(
        'id VARCHAR(36) NOT NULL PRIMARY KEY, n INTEGER',
        [
          for (var i = 0; i < 230; i++)
            {'id': '${i.isEven ? 'a' : 'A'}-${i * 7919 % 230}', 'n': i},
        ],
      );
      expect(pages, hasLength(4));
      for (final page in pages) {
        expect(page.sql, isNot(contains('OFFSET')));
        await expectSought(page);
      }
    });

    test('also when the target does not have the key', () async {
      final pages = await copy(
        'a INTEGER NOT NULL, b INTEGER NOT NULL, n INTEGER, '
        'PRIMARY KEY (a, b)',
        [
          for (var i = 0; i < 120; i++) {'a': i % 2, 'b': i, 'n': i},
        ],
        into: 'n INTEGER',
      );
      expect(pages, hasLength(2));
      expect(
        pages.map((page) => page.sql),
        everyElement(isNot(contains('OFFSET'))),
      );
    });

    test('but not where SQLite lets a key be NULL: no row is lost', () async {
      final pages = await copy(
        'a TEXT, b INTEGER, n INTEGER, PRIMARY KEY (a, b)',
        [
          for (var i = 0; i < 120; i++)
            {'a': i < 90 ? null : 'a', 'b': i.isEven ? null : i, 'n': i},
        ],
      );
      expect(pages.map((page) => page.sql), everyElement(contains('OFFSET')));
    });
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
