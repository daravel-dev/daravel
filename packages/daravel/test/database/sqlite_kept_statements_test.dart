import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart';
import 'package:daravel/src/database/sqlite_select.dart';
import 'package:daravel/src/database/transaction_level.dart' show GivenUpLevel;
import 'package:sqlite3/sqlite3.dart' show SqliteException, sqlite3;
import 'package:test/test.dart';

/// A `SELECT` that comes again runs on the statement prepared for it before.
/// Whatever happened in between, it gives what a statement prepared just now
/// gives: the same text with another comment behind it is always such a one.
void main() {
  late SqliteDriver driver;
  var comments = 0;

  setUp(() async {
    driver = SqliteDriver(path: ':memory:');
    await driver.connect();
    await driver.execute(
      'CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT, score NUMERIC)',
    );
    for (var i = 1; i <= 5; i++) {
      await driver.execute('INSERT INTO notes VALUES (?, ?, ?)', [
        i,
        'note $i',
        i.isEven ? i / 4 : i,
      ]);
    }
  });

  tearDown(() => driver.close());

  /// Every row with the types of its values, by position and as maps.
  Future<List<String>> shown(
    String sql,
    List<Object?> bindings, {
    bool isNew = false,
  }) async => [
    for (final rows in [
      await driver.selectColumns(
        isNew ? '$sql /* ${comments++} */' : sql,
        bindings,
      ),
      await driver.select(isNew ? '$sql /* ${comments++} */' : sql, bindings),
    ])
      for (final row in rows)
        [
          for (final MapEntry(:key, :value) in row.entries)
            '$key: ${value.runtimeType} $value',
        ].join(', '),
  ];

  /// [sql] three times, the last on a kept statement, and what a new one says.
  Future<List<String>> same(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    final fresh = await shown(sql, bindings, isNew: true);
    for (var i = 0; i < 3; i++) {
      expect(await shown(sql, bindings), fresh, reason: '$sql, run $i');
    }
    return fresh;
  }

  test('is kept from its second run on, and used from then on', () async {
    const sql = 'SELECT * FROM notes WHERE id = ?';
    expect(driver.keptStatements, 0);
    await driver.select(sql, [1]);
    expect(driver.keptStatements, 0, reason: 'most never come again');
    await driver.select(sql, [2]);
    expect(driver.keptStatements, 1);
    expect((await driver.select(sql, [3])).single['title'], 'note 3');
    expect((await driver.selectColumns(sql, [4])).single['title'], 'note 4');
    expect(driver.keptStatements, 1);
  });

  test('only a SELECT is kept', () async {
    for (final sql in [
      'PRAGMA foreign_keys',
      'WITH n AS (SELECT 1 AS v) SELECT v FROM n',
      "INSERT INTO notes (title) VALUES ('x') RETURNING title",
      'EXPLAIN SELECT 1',
    ]) {
      for (var i = 0; i < 3; i++) {
        await driver.select(sql);
      }
    }
    expect(driver.keptStatements, 0);
    // The answer of a PRAGMA is a part of its compiled statement.
    await driver.execute('PRAGMA foreign_keys = OFF');
    expect((await driver.select('PRAGMA foreign_keys')).single.values, [0]);
  });

  test('every type of value, bound and read', () async {
    const sql = 'SELECT ? AS a, typeof(?) AS b';
    for (final value in <Object?>[
      null,
      0,
      -1,
      1.0,
      1,
      1.5,
      9223372036854775807,
      -9223372036854775808,
      '',
      '1',
      'é水🙂',
      'a\u0000b',
      '\uFEFFmark',
      Uint8List(0),
      Uint8List.fromList([0, 255]),
      true,
      DateTime.utc(2026, 1, 2, 3, 4, 5),
      [1, 2],
      {'a': 1},
      BigInt.from(7),
    ]) {
      await same(sql, [value, value]);
    }
  });

  test('a value is bound again when only its type is another', () async {
    const sql = 'SELECT ? AS a';
    for (final value in [1, 1, 1.0, 1.0, 1, '1', null, 0, 0.0, -0.0, 0]) {
      final row = (await driver.select(sql, [value])).single;
      expect(
        '${row['a'].runtimeType} ${row['a']}',
        '${value.runtimeType} $value',
      );
    }
  });

  test('parameters that change by turns', () async {
    const sql =
        'SELECT id FROM notes WHERE id > ? ORDER BY id LIMIT ? OFFSET ?';
    final random = Random(38);
    for (var i = 0; i < 200; i++) {
      final from = random.nextInt(4);
      final limit = random.nextInt(4);
      final offset = random.nextInt(3);
      expect(
        [
          for (final row in await driver.selectColumns(sql, [
            from,
            limit,
            offset,
          ]))
            row['id'],
        ],
        [for (var id = from + 1; id <= 5; id++) id].skip(offset).take(limit),
        reason: '$from, $limit, $offset',
      );
    }
    expect(driver.keptStatements, 1);
  });

  test('the wrong number of values is refused as before', () async {
    const sql = 'SELECT * FROM notes WHERE id = ?';
    Future<String> refused(String sql, List<Object?> bindings) async {
      try {
        await driver.select(sql, bindings);
        return 'nothing';
      } on ArgumentError catch (error) {
        return '$error';
      }
    }

    for (final bindings in [
      <Object?>[],
      [1, 2],
    ]) {
      final fresh = await refused('$sql /* ${comments++} */', bindings);
      expect(fresh, contains('Expected 1 parameters'));
      await driver.select(sql, [1]);
      await driver.select(sql, [1]);
      expect(await refused(sql, bindings), fresh);
      expect((await driver.select(sql, [2])).single['id'], 2);
    }
  });

  group('a schema that changes:', () {
    const all = 'SELECT * FROM notes ORDER BY id';

    test('columns added, renamed and dropped', () async {
      await same(all);
      await driver.execute(
        "ALTER TABLE notes ADD COLUMN kind TEXT DEFAULT 'k'",
      );
      expect((await same(all)).first, contains('kind: String k'));
      await driver.execute('ALTER TABLE notes RENAME COLUMN title TO label');
      expect((await same(all)).first, contains('label: String note 1'));
      await driver.execute('ALTER TABLE notes RENAME COLUMN label TO title');
      expect((await same(all)).first, isNot(contains('label')));
      await driver.execute('ALTER TABLE notes DROP COLUMN score');
      expect((await same(all)).first, isNot(contains('score')));
    });

    test('a column renamed while there is no row', () async {
      await driver.execute('DELETE FROM notes');
      await same(all);
      await driver.execute('ALTER TABLE notes RENAME COLUMN title TO label');
      expect(await same(all), isEmpty);
      await driver.execute("INSERT INTO notes VALUES (1, 'a', 2)");
      expect((await same(all)).first, contains('label: String a'));
    });

    test('a table dropped, and made again', () async {
      await same(all);
      await driver.execute('DROP TABLE notes');
      Future<Object> refused(String sql) async {
        try {
          await driver.select(sql);
        } on SqliteException catch (error) {
          return error;
        }
        return 'nothing';
      }

      final kept = await refused(all) as SqliteException;
      final fresh = await refused('$all /* now */') as SqliteException;
      expect(kept.message, fresh.message);
      expect(kept.operation, fresh.operation);
      expect(kept.extendedResultCode, fresh.extendedResultCode);
      expect(kept.causingStatement, all);
      expect(driver.isMissingTableError(kept, 'notes'), isTrue);
      expect(driver.keptStatements, 0);
      await driver.execute('CREATE TABLE notes (other TEXT, id INTEGER)');
      await driver.execute("INSERT INTO notes VALUES ('x', 9)");
      expect((await same(all)).first, 'other: String x, id: int 9');
    });

    test('a temporary table in front of it, and gone again', () async {
      await same(all);
      await driver.execute('CREATE TEMP TABLE notes (id INTEGER)');
      expect(await same(all), isEmpty);
      await driver.execute('DROP TABLE temp.notes');
      expect(await same(all), hasLength(10));
    });

    test('taken back with its transaction', () async {
      await same(all);
      await expectLater(
        driver.transaction((tx) async {
          await driver.execute('ALTER TABLE notes ADD COLUMN kind TEXT');
          expect((await same(all)).first, contains('kind'));
          throw const FormatException('back');
        }),
        throwsFormatException,
      );
      expect((await same(all)).first, isNot(contains('kind')));
    });
  });

  test('two columns of one name are no rows by position', () async {
    const sql = 'SELECT id, title AS id FROM notes ORDER BY notes.id LIMIT 1';
    expect((await same(sql)).toSet(), {'id: String note 1'});
    final rows = await driver.selectColumns(sql, const []);
    expect(await Response.json(rows).bodyText(), '[{"id":"note 1"}]');
    expect(rows, isNot(isA<ColumnRows>()));
    expect(rows, isNot(isA<ResultBuffer>()));
  });

  test('a row belongs to whoever asked for it', () async {
    const sql = 'SELECT * FROM notes ORDER BY id';
    for (var i = 0; i < 3; i++) {
      for (final rows in [
        await driver.select(sql),
        await driver.selectColumns(sql, const []),
      ]) {
        expect(rows.first['title'], 'note 1');
        final row = rows.first..['title'] = 'changed';
        expect(row['title'], 'changed');
      }
    }
  });

  test('an error while rows are read says what it did, and the statement is '
      'prepared again', () async {
    const sql =
        "SELECT json_extract(CASE WHEN id = ? THEN '{' ELSE '{}' END, '\$') "
        'AS v FROM notes ORDER BY id';
    Future<SqliteException> failed(String sql) async {
      try {
        await driver.select(sql, [3]);
      } on SqliteException catch (error) {
        return error;
      }
      throw StateError('It did not fail');
    }

    await driver.select(sql, [0]);
    await driver.select(sql, [0]);
    expect(driver.keptStatements, 1);
    final kept = await failed(sql);
    expect(driver.keptStatements, 0);
    final fresh = await failed('$sql -- new');
    expect('$kept', '$fresh'.replaceAll(' -- new', ''));
    expect(kept.message, 'malformed JSON');
    expect(await driver.select(sql, [0]), hasLength(5));
  });

  test('an error before the first row is told, and the query not run '
      'again', () async {
    // Fails with 0; would pass half of the times, were it run again.
    const sql =
        "SELECT json_extract(CASE WHEN ? OR (random() & 1) THEN '{}' "
        "ELSE '{' END, '\$') AS v";
    var failed = 0;
    for (var i = 0; i < 1000; i++) {
      await driver.select(sql, [1]);
      await driver.select(sql, [1]);
      try {
        await driver.select(sql, [0]);
      } on SqliteException catch (error) {
        expect(error.message, contains('malformed JSON'));
        expect(error.operation, 'selecting from statement');
        failed++;
      }
    }
    // Of 1000 some 500, or 250 when each is tried twice.
    expect(failed, greaterThan(375));
  });

  test('a kept statement holds no lock and no snapshot', () async {
    final directory = Directory.systemTemp.createTempSync('daravel_kept_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final path = '${directory.path}/kept.sqlite';
    final one = SqliteDriver(path: path, busyTimeout: Duration.zero);
    final two = SqliteDriver(path: path, busyTimeout: Duration.zero);
    await one.connect();
    await two.connect();
    await one.execute('CREATE TABLE t (id INTEGER)');
    const sql = 'SELECT count(*) AS n FROM t';
    for (var i = 0; i < 4; i++) {
      expect((await one.select(sql)).single['n'], i);
      expect((await two.selectColumns(sql, const [])).single['n'], i);
      await (i.isEven ? one : two).execute('INSERT INTO t VALUES (1)');
    }
    // Refused while a statement still reads.
    await one.execute('VACUUM');
    expect(
      (await one.select('PRAGMA wal_checkpoint(TRUNCATE)')).single['busy'],
      0,
    );
    await two.execute('DROP TABLE t');
    // On Windows the folder is deleted only once both files are let go.
    await one.close();
    await two.close();
  });

  test('close() lets them go, and connect() begins without any', () async {
    const sql = 'SELECT 1 AS one';
    await driver.select(sql);
    await driver.select(sql);
    expect(driver.keptStatements, 1);
    await driver.close();
    expect(driver.keptStatements, 0);
    await expectLater(driver.select(sql), throwsStateError);
    await driver.connect();
    expect((await driver.select(sql)).single['one'], 1);
    expect((await driver.select(sql)).single['one'], 1);
  });

  test('what is never kept takes no place of a kept one', () async {
    const sql = 'SELECT 1 AS v';
    await driver.select(sql);
    await driver.select(sql);
    for (var i = 0; i < 300; i++) {
      await driver.select('PRAGMA foreign_keys /* $i */');
    }
    expect(driver.keptStatements, 1);
  });

  test('many statements by turns: a bounded number is kept', () async {
    for (var round = 0; round < 3; round++) {
      for (var i = 0; i < 400; i++) {
        final sql = 'SELECT $i AS v';
        await driver.select(sql);
        expect((await driver.select(sql)).single['v'], i);
        expect((await driver.select('SELECT 7 AS often')).single.values, [7]);
        expect(driver.keptStatements, lessThanOrEqualTo(256));
      }
    }
    expect(driver.keptStatements, greaterThan(100));
  });

  test('a long value is let go of after its run', () async {
    const sql = 'SELECT length(?) AS v';
    await driver.select(sql, ['a']);
    await driver.select(sql, ['a']);
    expect(driver.keptStatements, 1);
    expect((await driver.select(sql, ['x' * 100000])).single['v'], 100000);
    expect(driver.keptStatements, 1);
    expect((await driver.select(sql, ['x' * 100000])).single['v'], 100000);
    expect((await driver.select(sql, [null])).single['v'], null);
    expect((await driver.select(sql, ['abc'])).single['v'], 3);
  });

  test('a long value is let go of when another is of a rare type', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    final select = SqliteSelect(
      db.prepare('SELECT length(?) AS a, length(?) AS b'),
    );
    addTearDown(select.close);
    expect(
      select.read(['x' * 100000, Uint8List(1)], byPosition: false),
      isNull,
    );
    expect(select.holdsLongText, isFalse);
    expect(select.read(['x' * 100000, 'b'], byPosition: false), [
      {'a': 100000, 'b': 1},
    ]);
    expect(select.holdsLongText, isFalse);
  });

  group('a kept SELECT, though SQLite answers at once,', () {
    const sql = 'SELECT count(*) AS n FROM notes';
    late List<Future<List<Map<String, Object?>>> Function()> ways;

    setUp(() async {
      ways = [
        () => driver.select(sql),
        () => driver.selectColumns(sql, const []),
      ];
      for (final ask in [...ways, ...ways]) {
        expect((await ask()).single['n'], 5);
      }
      expect(driver.keptStatements, 1);
    });

    test('waits for a transaction that it is no part of', () async {
      final hasWritten = Completer<void>(), mayEnd = Completer<void>();
      final transaction = driver.transaction((tx) async {
        await tx.execute('DELETE FROM notes');
        for (final rows in [
          await tx.select(sql),
          await driver.selectColumns(sql, const []),
        ]) {
          expect(rows.single['n'], 0);
        }
        hasWritten.complete();
        await mayEnd.future;
        throw const FormatException('Taken back.');
      });
      await hasWritten.future;
      final answers = [for (final ask in ways) ask()];
      mayEnd.complete();
      await expectLater(transaction, throwsFormatException);
      for (final answer in answers) {
        expect((await answer).single['n'], 5);
      }
    });

    test('is not run for work that was given up', () async {
      for (final ask in ways) {
        await runZoned(
          () => expectLater(ask(), throwsFormatException),
          zoneValues: {TransactionLevel.zoneKey: _GivenUp()},
        );
      }
    });

    test('fails in its future', () async {
      const sql = "SELECT json_extract(?, '\$') AS v";
      for (final ask in <Future<Object?> Function(String, List<Object?>)>[
        driver.select,
        driver.selectColumns,
      ]) {
        await ask(sql, ['1']);
        await ask(sql, ['1']);
        final failing = ask(sql, ['{']);
        await expectLater(failing, throwsA(isA<SqliteException>()));
      }
    });
  });

  test(
    'a value of Dart is bound as the text or number it stands for',
    () async {
      for (final (value, bound) in <(Object, Object)>[
        (true, 1),
        (false, 0),
        (DateTime.utc(2026, 1, 2, 3, 4, 5), '2026-01-02 03:04:05'),
        (_Fruit.pear, 'pear'),
        ({'a': 1}, '{"a":1}'),
        ([1, 2], '[1,2]'),
        (1.5, 1.5),
      ]) {
        const sql = 'SELECT ? AS v';
        final bindings = [value];
        for (var i = 0; i < 3; i++) {
          expect((await driver.select(sql, bindings)).single['v'], bound);
        }
        expect(bindings, [value]);
      }
      await expectLater(
        driver.select('SELECT ? AS v', [Object()]),
        throwsArgumentError,
      );
    },
  );
}

enum _Fruit { pear }

/// The level of a transaction that nobody waits for any more.
final class _GivenUp implements GivenUpLevel {
  @override
  void throwIfGivenUp() => throw const FormatException('Given up.');

  @override
  bool get isLeftBehind => false;

  @override
  bool get hasFailed => false;

  @override
  void failed(Object error, StackTrace stackTrace) {}
}
