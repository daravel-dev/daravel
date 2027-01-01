import 'dart:io';

import 'package:daravel/daravel.dart';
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
  final noPostgres = postgres.isEmpty ? 'DARAVEL_TEST_PG not set' : null;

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
  }, skip: noPostgres);

  test('a year before the first one is written as ISO 8601 has it', () {
    final ides = DateTime.utc(-43, 3, 15);
    expect(adaptValue(ides, 'date', SqlDialect.sqlite), '-0043-03-15');
    expect(
      DateTime.parse('${adaptValue(ides, 'datetime', SqlDialect.sqlite)}Z'),
      ides,
    );
  });
}
