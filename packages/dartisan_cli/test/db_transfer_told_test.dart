import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// What the target cannot hold is refused or told, with its table and column:
/// no value becomes another one without a word.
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

  /// Copies [values], given as SQL, from a column `v` of [from] in [source]
  /// to one of [into] in [target].
  Future<TransferReport> send(
    DatabaseManager source,
    String from,
    List<String> values,
    DatabaseManager target,
    String into,
  ) async {
    for (final (db, type) in [(source, from), (target, into)]) {
      addTearDown(() => db.statement('DROP TABLE IF EXISTS xfer_told'));
      await db.statement('DROP TABLE IF EXISTS xfer_told');
      await db.statement(
        'CREATE TABLE xfer_told (id INT PRIMARY KEY, v $type)',
      );
    }
    for (final (i, value) in values.indexed) {
      await source.statement('INSERT INTO xfer_told VALUES ($i, $value)');
    }
    return DatabaseTransfer(
      source: source,
      target: target,
      migrations: const [],
      migrate: false,
      tables: const {'xfer_told'},
      chunk: 2,
    ).run();
  }

  Future<Object?> held(DatabaseManager db, [String sql = 'v']) async =>
      (await db.select('SELECT $sql AS v FROM xfer_told ORDER BY id'))
          .map((row) => row['v'])
          .toList();

  final postgres = Platform.environment['DARAVEL_TEST_PG'] ?? '';
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'] ?? '';
  final noPostgres = postgres.isEmpty ? 'DARAVEL_TEST_PG not set' : null;
  final noMysql = mysql.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : null;

  for (final (name, url, skip) in [
    ('PostgreSQL', postgres, noPostgres),
    ('MySQL', mysql, noMysql),
  ]) {
    test('a number of $name with more digits than SQLite keeps', () async {
      const numbers = [
        '12345678901234567.25',
        '0.1',
        '-5',
        '1234567890123456789',
        '-0.12345678901234567890',
        'NULL',
      ];
      final target = open('sqlite::memory:');
      final report = await send(
        open(url),
        'DECIMAL(40, 20)',
        numbers,
        target,
        'NUMERIC',
      );
      expect(report.notes, [
        'xfer_told: 3 number(s) in v have more digits than SQLite keeps in a '
            'column of NUMERIC; the nearest ones were written',
      ]);
      // With digits behind the point a whole number is a double on its way.
      expect(
        await held(target, 'v = 0.1 OR v = -5 OR v = 1234567890123456789'),
        [0, 1, 1, 0, 0, null],
      );
      // A text keeps them all.
      final texts = open('sqlite::memory:');
      expect(
        (await send(
          open(url),
          'DECIMAL(40, 20)',
          numbers,
          texts,
          'TEXT',
        )).notes,
        isEmpty,
      );
      expect(
        await held(texts),
        contains('12345678901234567.25000000000000000000'),
      );
    }, skip: skip);
  }

  test('a list of PostgreSQL that has no JSON names its column', () async {
    for (final (type, value) in const [
      ('date[]', "'{2024-01-02}'"),
      ('time[]', "'{01:02:03}'"),
      ('float8[]', "'{NaN}'"),
      ('inet[]', "'{10.0.0.1}'"),
      ('char(3)[]', "'{a}'"),
    ]) {
      final target = open('sqlite::memory:');
      await expectLater(
        send(open(postgres), type, ['NULL', value], target, 'TEXT'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('xfer_told'), contains('"v"'), contains('TEXT')),
          ),
        ),
        reason: type,
      );
      expect(await target.table('xfer_told').count(), 0);
    }
  }, skip: noPostgres);

  test('a NaN of PostgreSQL is NULL for SQLite', () async {
    final report = await send(
      open(postgres),
      'DOUBLE PRECISION',
      const ["'NaN'", '1', "'Infinity'", 'NULL'],
      open('sqlite::memory:'),
      'REAL',
    );
    expect(report.notes, ['xfer_told: 1 NaN in v, which SQLite holds as NULL']);
  }, skip: noPostgres);

  test('a date of MySQL without a month or a day is NULL', () async {
    final source = open(mysql);
    final target = open('sqlite::memory:');
    await source.transaction(() async {
      await source.statement("SET SESSION sql_mode = ''");
      final report = await send(
        source,
        'DATETIME',
        const ["'0000-00-00 00:00:00'", "'2024-05-06 07:08:09'", 'NULL'],
        target,
        'DATETIME',
      );
      expect(report.notes, [
        'xfer_told: 1 date(s) in v without a month or a day (0000-00-00) were '
            'copied as NULL',
      ]);
    });
    expect(await held(target), [null, '2024-05-06 07:08:09', null]);
  }, skip: noMysql);

  test('and is counted before the rows are read: nothing is asked of MySQL '
      'after them', () async {
    final source = open(mysql);
    final asked = <String>[];
    source.listen((query) => asked.add(query.sql));
    await send(
      source,
      'DATETIME',
      const ["'2024-05-06 07:08:09'"],
      open('sqlite::memory:'),
      'DATETIME',
    );
    expect(asked.where((sql) => sql.contains('MONTH(')), hasLength(1));
    expect(asked.last, contains('LIMIT'), reason: asked.join('\n'));
  }, skip: noMysql);

  test(
    'MySQL makes no other number of one that its column cannot hold',
    () async {
      final target = open(mysql);
      for (final (into, value) in const [
        ('INT', '1.5'),
        ('BIGINT', "'2.5'"),
        // Whole for a double, which is nearest to them.
        ('INT', "'1.00000000000000001'"),
        ('BIGINT', "'9007199254740993.5'"),
        ('DECIMAL(8, 2)', '9e999'),
        ('DECIMAL(8, 2)', '-9e999'),
      ]) {
        await expectLater(
          send(open('sqlite::memory:'), '', ['1', value], target, into),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('xfer_told'),
                contains('"v"'),
                contains(into.split('(').first.toLowerCase()),
              ),
            ),
          ),
          reason: '$value in $into',
        );
        expect(await target.table('xfer_told').count(), 0);
      }
      await send(
        open('sqlite::memory:'),
        '',
        const ['1.0', "'7'", '1e3'],
        target,
        'INT',
      );
      expect(await held(target), [1, 7, 1000]);
    },
    skip: noMysql,
  );

  group('SQLite to PostgreSQL:', () {
    test('a text in a column of bytes is its bytes, not an escape', () async {
      final target = open(postgres);
      await send(
        open('sqlite::memory:'),
        'BLOB',
        // As PHP writes bytes, which need not be UTF-8.
        const [r"'\x41'", r"'a\b'", "CAST(x'ff00' AS TEXT)", "x'ff'"],
        target,
        'BYTEA',
      );
      expect(await held(target, "encode(v, 'hex')"), [
        '5c783431',
        '615c62',
        'ff00',
        'ff',
      ]);
    });

    test('bytes in a column of text are the text, or are refused', () async {
      final target = open(postgres);
      await send(
        open('sqlite::memory:'),
        'VARCHAR(20)',
        const ["x'6162'", "x'c3a9'", "'c'"],
        target,
        'VARCHAR(20)',
      );
      expect(await held(target), ['ab', 'é', 'c']);
      await expectLater(
        send(open('sqlite::memory:'), 'TEXT', const ["x'ff'"], target, 'TEXT'),
        throwsA(isA<QueryException>()),
      );
    });

    test('a boolean is what PostgreSQL takes for one', () async {
      final target = open(postgres);
      await send(
        open('sqlite::memory:'),
        '',
        const ["'on'", "'yes'", "'off'", "''", '0', "'F'", '2'],
        target,
        'BOOLEAN',
      );
      expect(await held(target), [
        true,
        true,
        false,
        false,
        false,
        false,
        true,
      ]);
      await expectLater(
        send(open('sqlite::memory:'), '', const ["'maybe'"], target, 'BOOLEAN'),
        throwsA(isA<QueryException>()),
      );
    });

    test('a time with an offset is the same moment', () async {
      final target = open(postgres);
      await send(
        open('sqlite::memory:'),
        'TEXT',
        const [
          "'2024-01-02T03:04:05+07:00'",
          "'2024-01-02 03:04:05.5-0230'",
          "'2024-01-02T03:04:05Z'",
          "'2024-01-02'",
        ],
        target,
        'TIMESTAMP(0)',
      );
      expect(await held(target, 'v::text'), [
        '2024-01-01 20:04:05',
        '2024-01-02 05:34:05',
        '2024-01-02 03:04:05',
        '2024-01-02 00:00:00',
      ]);
    });

    test('and in a primary key they are the same', () async {
      final source = open('sqlite::memory:');
      final target = open(postgres);
      for (final (type, into, values, sql, arrived) in const [
        (
          'BLOB',
          'BYTEA',
          [r"'\x41'", "x'ff'", "'\ufeffa'"],
          "encode(v, 'hex')",
          ['5c783431', 'efbbbf61', 'ff'],
        ),
        ('TEXT', 'TEXT', ["'a'", "x'6263'"], 'v', ['a', 'bc']),
      ]) {
        for (final (db, type) in [(source, type), (target, into)]) {
          addTearDown(() => db.statement('DROP TABLE IF EXISTS xfer_told'));
          await db.statement('DROP TABLE IF EXISTS xfer_told');
          await db.statement(
            'CREATE TABLE xfer_told (v $type NOT NULL PRIMARY KEY)',
          );
        }
        for (final value in values) {
          await source.statement('INSERT INTO xfer_told VALUES ($value)');
        }
        final transfer = DatabaseTransfer(
          source: source,
          target: target,
          migrations: const [],
          migrate: false,
          truncate: true,
          tables: const {'xfer_told'},
          chunk: 1,
        );
        await transfer.run();
        final rows = await target.select(
          'SELECT $sql AS v FROM xfer_told ORDER BY v',
        );
        expect([for (final row in rows) row['v']], arrived, reason: into);
        if (type == 'TEXT') {
          await source.statement("INSERT INTO xfer_told VALUES (x'ff')");
          await expectLater(
            transfer.run(),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('xfer_told: "v" has bytes'),
              ),
            ),
          );
        }
      }
    });
  }, skip: noPostgres);

  test('a day that does not exist stays one, which PostgreSQL refuses', () {
    Object? sent(String value) => adaptValue(
      value,
      'timestamp(0) without time zone',
      SqlDialect.postgres,
    );
    for (final none in const [
      '2024-02-31T12:00:00+02:00',
      '2023-02-29 12:00:00+00',
      '2024-13-01 12:00:00-05:00',
      '2024-01-02 25:00:00+02:00',
      '2024-01-02 24:30:00+02:00',
      // One that PostgreSQL has, and Dart has not.
      '280000-01-02 12:00:00+00',
    ]) {
      expect(sent(none), none);
    }
    expect(sent('2024-02-29 24:00:00+02:00'), DateTime.utc(2024, 2, 29, 22));
  });

  test('a year before the first one is written as ISO 8601 has it', () {
    final ides = DateTime.utc(-43, 3, 15);
    expect(adaptValue(ides, 'date', SqlDialect.sqlite), '-0043-03-15');
    expect(
      DateTime.parse('${adaptValue(ides, 'datetime', SqlDialect.sqlite)}Z'),
      ides,
    );
  });
}
