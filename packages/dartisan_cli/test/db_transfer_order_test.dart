import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// A connection to SQLite that gives the key `z` as `a`.
final class _Misread implements DatabaseDriver {
  _Misread(this._driver);

  final SqliteDriver _driver;
  var _pages = 0;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    if (sql.contains('LIMIT') && ++_pages > 100) {
      throw UnsupportedError('it does not end');
    }
    return [
      for (final row in await _driver.select(sql, bindings))
        {...row, if (row['k'] == 'z') 'k': 'a'},
    ];
  }

  @override
  SqlDialect get dialect => _driver.dialect;

  @override
  String get name => _driver.name;

  @override
  bool get isConnected => _driver.isConnected;

  @override
  Future<void> connect() => _driver.connect();

  @override
  Future<void> close() => _driver.close();

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _driver.execute(sql, bindings);

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _driver.insertGetId(sql, bindings);

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _driver.transaction(body);
}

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

  test(
    'a text with a byte order mark in a key of numbers is no other one',
    () async {
      final source = open('sqlite::memory:');
      final target = open('sqlite::memory:');
      addTearDown(source.closeAll);
      addTearDown(target.closeAll);
      for (final db in [source, target]) {
        // SQLite keeps a text there that is no number.
        await db.statement('CREATE TABLE odd (k NUMERIC NOT NULL PRIMARY KEY)');
      }
      for (final k in const ['\ufeffa', '\ufeffb', 'a']) {
        await source.statement("INSERT INTO odd VALUES ('$k')");
      }
      await DatabaseTransfer(
        source: source,
        target: target,
        migrations: const [],
        migrate: false,
        chunk: 1,
      ).run();
      expect(
        await target.select('SELECT hex(k) AS k FROM odd ORDER BY odd.k'),
        [
          {'k': '61'},
          {'k': 'EFBBBF61'},
          {'k': 'EFBBBF62'},
        ],
      );
    },
  );

  test('a copy whose pages go round ends with the name of the table', () async {
    final folder = Directory.systemTemp.createTempSync('transfer_order');
    addTearDown(() => folder.deleteSync(recursive: true));
    final source = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'db',
        connections: {
          'db': ConnectionConfig(
            driver: 'sqlite',
            database: '${folder.path}/source.sqlite',
          ),
        },
      ),
      drivers: {
        'sqlite': (name, config) =>
            _Misread(SqliteDriver.fromConfig(name, config)),
      },
    );
    final target = open('sqlite::memory:');
    addTearDown(target.closeAll);
    addTearDown(source.closeAll);
    await source.statement('CREATE TABLE odd (k TEXT NOT NULL PRIMARY KEY)');
    await target.statement('CREATE TABLE odd (k TEXT)');
    for (final k in const ['a', 'b', 'c', 'z']) {
      await source.table('odd').insert({'k': k});
    }
    await expectLater(
      DatabaseTransfer(
        source: source,
        target: target,
        migrations: const [],
        migrate: false,
        chunk: 1,
      ).run(),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains('odd')),
      ),
    );
    expect(await target.table('odd').count(), 0);
  });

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

  /// Copies [table], made by [create] and filled with [rows] for each table,
  /// 50 rows at a time: the numbers `n` that arrive, in their order.
  Future<List<Object?>> copied(
    String url,
    List<String> create,
    Map<String, List<Map<String, Object?>>> rows, {
    List<String> drop = const ['DROP TABLE IF EXISTS xfer_key'],
    List<String> into = const ['xfer_key'],
  }) async {
    final source = open(url);
    final target = open('sqlite::memory:');
    addTearDown(target.closeAll);
    addTearDown(source.closeAll);
    for (final sql in drop) {
      addTearDown(() => source.statement(sql));
      await source.statement(sql);
    }
    for (final sql in create) {
      await source.statement(sql);
    }
    for (final MapEntry(key: table, value: all) in rows.entries) {
      for (var i = 0; i < all.length; i += 100) {
        await source.table(table).insert(all.skip(i).take(100).toList());
      }
    }
    for (final table in into) {
      await target.statement('CREATE TABLE $table (n INTEGER)');
    }
    await DatabaseTransfer(
      source: source,
      target: target,
      migrations: const [],
      migrate: false,
      tables: into.toSet(),
      chunk: 50,
    ).run();
    return [
      for (final table in into)
        ...await target.table(table).pluck('n') as List<Object?>,
    ]..sort((a, b) => (a! as int).compareTo(b! as int));
  }

  /// 230 keys made by [key], in no order, and their numbers.
  List<Map<String, Object?>> keyed(Map<String, Object?> Function(int i) key) =>
      [
        for (var i = 0; i < 230; i++) {...key(i * 7919 % 230), 'n': i},
      ];
  final all = [for (var i = 0; i < 230; i++) i];
  String mixed(int i) => '${i.isEven ? 'a' : 'B'}${i ~/ 3}-é$i';
  String uuid(int i) =>
      '${(i * 2654435761 % 4294967296).toRadixString(16).padLeft(8, '0')}-'
      '${(i * 40503 % 65536).toRadixString(16).padLeft(4, '0')}-'
      '${i.isEven ? '1' : '4'}abc-8def-0123456789ab';

  group('SQLite, a key', () {
    late Directory folder;
    setUp(() => folder = Directory.systemTemp.createTempSync('transfer_key'));
    tearDown(() => folder.deleteSync(recursive: true));

    test('of one integer that may be NULL', () async {
      expect(
        await copied(
          'sqlite:${folder.path}/source.sqlite',
          ['CREATE TABLE xfer_key (k INT PRIMARY KEY, n INTEGER)'],
          {
            'xfer_key': keyed((i) => {'k': i < 120 ? null : i}),
          },
        ),
        all,
      );
    });

    test('of a text whose column knows no case and whose key does', () async {
      expect(
        await copied(
          'sqlite:${folder.path}/source.sqlite',
          [
            'CREATE TABLE xfer_key (k TEXT COLLATE NOCASE NOT NULL, '
                'n INTEGER, PRIMARY KEY (k COLLATE BINARY))',
          ],
          {
            'xfer_key': keyed(
              (i) => {
                'k':
                    '${['ab', 'aB', 'AB'][i % 3]}${'${i ~/ 3}'.padLeft(3, '0')}',
              },
            ),
          },
        ),
        all,
      );
    });
  });

  final postgres = Platform.environment['DARAVEL_TEST_PG'] ?? '';
  group('PostgreSQL, a key', () {
    for (final (what, columns, key) in [
      ('of a text', 'k TEXT PRIMARY KEY', (int i) => {'k': mixed(i)}),
      ('of a CHAR', 'k CHAR(20) PRIMARY KEY', (int i) => {'k': mixed(i)}),
      ('of a UUID', 'k UUID PRIMARY KEY', (int i) => {'k': uuid(i)}),
      (
        'of a UUID and an integer',
        'k UUID, j BIGINT, PRIMARY KEY (j, k)',
        (int i) => {'k': uuid(i), 'j': i % 3},
      ),
      (
        'of a text without case',
        'k TEXT COLLATE xfer_ci, j INT, PRIMARY KEY (k, j)',
        (int i) => {'k': i.isEven ? 'abc' : 'ABC', 'j': i},
      ),
      (
        'of an interval',
        'k INTERVAL PRIMARY KEY',
        (int i) => {'k': '$i minutes'},
      ),
    ]) {
      test(what, () async {
        expect(
          await copied(
            postgres,
            [
              "CREATE COLLATION IF NOT EXISTS xfer_ci (provider = icu, "
                  "locale = 'und-u-ks-level2', deterministic = false)",
              'CREATE TABLE xfer_key ($columns, n INTEGER)',
            ],
            {'xfer_key': keyed(key)},
          ),
          all,
        );
      });
    }

    for (final (what, key, extra) in [
      ('one integer', 'k INT PRIMARY KEY', <String, Object?>{}),
      ('two columns', 'k INT, j INT, PRIMARY KEY (k, j)', {'j': 1}),
    ]) {
      const drop = ['DROP TABLE IF EXISTS xfer_key CASCADE'];
      final create = [
        'CREATE TABLE xfer_key ($key, n INTEGER)',
        'CREATE TABLE xfer_heir () INHERITS (xfer_key)',
      ];
      final rows = {
        'xfer_key': [
          for (var i = 0; i < 115; i++) {'k': i, 'n': i, ...extra},
        ],
        'xfer_heir': [
          for (var i = 115; i < 230; i++)
            {'k': (i - 115) ~/ 3, 'n': i, ...extra},
        ],
      };
      test('of $what, which a table inherits', () async {
        expect(await copied(postgres, create, rows, drop: drop), all);
      });
      test('of $what, copied with the table that inherits it', () async {
        expect(
          await copied(
            postgres,
            create,
            rows,
            drop: drop,
            into: ['xfer_key', 'xfer_heir'],
          ),
          all,
        );
      });
    }
  }, skip: postgres.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'] ?? '';
  test('a TINYINT(1) of MySQL comes over as the number it holds', () async {
    final source = open(mysql);
    final target = open('sqlite::memory:');
    addTearDown(target.closeAll);
    addTearDown(source.closeAll);
    addTearDown(() => source.statement('DROP TABLE IF EXISTS xfer_state'));
    await source.statement('DROP TABLE IF EXISTS xfer_state');
    const columns = 'id INT PRIMARY KEY, state TINYINT(1)';
    for (final manager in [source, target]) {
      await manager.statement('CREATE TABLE xfer_state ($columns)');
    }
    await source.statement(
      'INSERT INTO xfer_state VALUES (1, 0), (2, 1), (3, 2), (4, -1)',
    );
    await DatabaseTransfer(
      source: source,
      target: target,
      migrations: const [],
      migrate: false,
    ).run();
    expect(await target.table('xfer_state').orderBy('id').pluck('state'), [
      0,
      1,
      2,
      -1,
    ]);
  }, skip: mysql.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false);

  group('MySQL, a key', () {
    for (final (what, columns, key) in [
      (
        'of a text without case',
        'k VARCHAR(40) COLLATE utf8mb4_unicode_ci PRIMARY KEY',
        (int i) => {'k': mixed(i)},
      ),
      (
        'of a text without case and an integer',
        'k VARCHAR(40) COLLATE utf8mb4_unicode_ci, j INT, PRIMARY KEY (k, j)',
        (int i) => {'k': i.isEven ? 'abc ' : 'ABC', 'j': i},
      ),
      (
        'of a text in another character set',
        'k VARCHAR(40) CHARACTER SET latin1 PRIMARY KEY',
        (int i) => {'k': mixed(i)},
      ),
      ('of a CHAR', 'k CHAR(36) PRIMARY KEY', (int i) => {'k': uuid(i)}),
      (
        'of a TINYINT(1) that counts',
        'k TINYINT(1), j INT, PRIMARY KEY (k, j)',
        (int i) => {'k': i % 5, 'j': i},
      ),
      (
        'of an unsigned integer above 2^63',
        'k BIGINT UNSIGNED PRIMARY KEY',
        (int i) => {'k': '18446744073709551${'$i'.padLeft(3, '0')}'},
      ),
      (
        'of an ENUM with the letters int',
        "k ENUM('print','draft','binding') , j INT, PRIMARY KEY (k, j)",
        (int i) => {
          'k': ['print', 'draft', 'binding'][i % 3],
          'j': i,
        },
      ),
      (
        'of one ENUM with the letters int',
        "k ENUM(${[for (var i = 230; i > 0; i--) "'int$i'"].join(',')}) PRIMARY KEY",
        (int i) => {'k': 'int${i + 1}'},
      ),
      (
        'of a DECIMAL and a DATETIME(6)',
        'k DECIMAL(30,10), j DATETIME(6), PRIMARY KEY (k, j)',
        (int i) => {
          'k': '12345678901234567890.${'${i % 4}'.padLeft(10, '0')}',
          'j': '2026-01-01 00:00:00.${'$i'.padLeft(6, '0')}',
        },
      ),
      ('of a MariaDB UUID', 'k UUID PRIMARY KEY', (int i) => {'k': uuid(i)}),
      (
        'of a MariaDB UUID and an integer',
        'k UUID, j INT, PRIMARY KEY (j, k)',
        (int i) => {'k': uuid(i), 'j': i % 3},
      ),
    ]) {
      test(what, () async {
        if (columns.contains('UUID') && !mysql.startsWith('mariadb')) {
          markTestSkipped('MariaDB only');
          return;
        }
        expect(
          await copied(
            mysql,
            ['CREATE TABLE xfer_key ($columns, n INTEGER)'],
            {'xfer_key': keyed(key)},
          ),
          all,
        );
      });
    }
  }, skip: mysql.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false);
}
