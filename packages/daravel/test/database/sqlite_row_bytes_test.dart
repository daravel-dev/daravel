import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart';
import 'package:test/test.dart';

/// The rows of a statement that SQLite runs again are the bytes SQLite holds,
/// copied. What an application gets of them, and the JSON written from them,
/// is what the values gave that a new statement reads (its text has another
/// comment each time).
final class Thing extends Model {
  static final ModelDefinition<Thing> definition = ModelDefinition<Thing>(
    table: 'things',
    factory: Thing.new,
    guarded: const [],
    hidden: ['secret'],
    appends: ['shout'],
    accessors: {'shout': (thing) => '${thing.getAttr<Object?>('b')}!'},
    casts: {
      'c': Cast.integer,
      'd': Cast.dateTime,
      'e': Cast.date,
      'f': Cast.boolean,
      'g': Cast.string,
      'h': Cast.decimal,
    },
  );

  @override
  ModelDefinition<Thing> get modelDefinition => definition;
}

void main() {
  late SqliteDriver driver;
  var comments = 0;

  setUp(() async {
    driver = SqliteDriver(path: ':memory:');
    await driver.connect();
  });
  tearDown(() => driver.close());

  Future<List<Map<String, Object?>>> fresh(String sql) =>
      driver.selectColumns('$sql /* ${comments++} */', const []);

  Future<List<Map<String, Object?>>> kept(String sql) async {
    await driver.selectColumns(sql, const []);
    return driver.selectColumns(sql, const []);
  }

  String shown(Object? value) => switch (value) {
    final Uint8List bytes => 'bytes $bytes',
    final double number => 'double ${number.isNegative} $number',
    _ => '${value.runtimeType} $value',
  };

  List<List<String>> cells(List<Map<String, Object?>> rows) => [
    for (final row in rows)
      [for (final e in row.entries) '${e.key} ${shown(e.value)}'],
  ];

  /// What [body] gives, or the error it ends with.
  String outcome(String Function() body) {
    try {
      return body();
    } on Object catch (error) {
      return 'throws ${error.runtimeType}';
    }
  }

  String json(Object? value) => switch (Response.json(value).body) {
    final BytesBody body => utf8.decode(body.bytes),
    final body => throw StateError('$body'),
  };

  final random = Random(20270101);
  T one<T>(List<T> of) => of[random.nextInt(of.length)];
  const edge = 9007199254740992;
  final texts = [
    '',
    'a',
    'seven b',
    'eight by',
    'nine byte',
    'exactly sixteen!',
    'say "no" \\ / and more',
    'line\nbreak\ttab\r\b\f',
    'zero\u0000 one\u0001 last\u001f del\u007f',
    'é',
    'only the last one é',
    '水火木金土',
    'smile 🙂 on',
    '\u2028\u2029',
    '\uFEFFmark',
    'x' * 300,
  ];
  final numbers = <Object>[
    0,
    1,
    -1,
    9,
    10,
    -10,
    edge - 1,
    edge,
    edge + 1,
    -edge - 1,
    0x7fffffffffffffff,
    -0x8000000000000000,
  ];
  final doubles = <Object>[
    0.5,
    -0.0,
    1.0,
    1e21,
    1e-7,
    5e-324,
    1.7976931348623157e308,
  ];
  final dates = [
    '2026-01-02',
    '2026-01-02 03:04:05',
    '2026-01-02T03:04:05',
    for (var digits = 1; digits <= 7; digits++)
      '2026-01-02 03:04:05.${'1234567'.substring(0, digits)}',
    '2024-02-29 23:59:59',
    '2023-02-29 23:59:59',
    '0000-00-00 00:00:00',
    '2026-01-02 03:04:05Z',
    '2026-01-02 03:04:05+07',
    'not a date',
  ];
  final blobs = [
    Uint8List(0),
    Uint8List.fromList([0, 255, 34]),
  ];

  Object? cell(String column) {
    if (random.nextInt(6) == 0) {
      return null;
    }
    if (random.nextInt(12) == 0) {
      return one<Object>([
        ...texts,
        ...numbers,
        ...doubles,
        ...dates,
        ...blobs,
      ]);
    }
    return switch (column) {
      'a' || 'secret' || 'g' => one<Object>(texts),
      'b' => one<Object>([...numbers, ...doubles]),
      'c' => one<Object>(numbers),
      'd' || 'e' => one<Object>(dates),
      'f' => one<Object>([0, 1]),
      'h' => one<Object>(doubles),
      _ => one<Object>(blobs),
    };
  }

  test('random rows of every type: values, models and JSON', () async {
    const columns = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'secret'];
    var buffers = 0;
    for (var round = 0; round < 60; round++) {
      await driver.execute('DROP TABLE IF EXISTS things');
      await driver.execute(
        'CREATE TABLE things (id INTEGER PRIMARY KEY, ${columns.join(', ')})',
      );
      // Most columns of a table are of one type, as an application's are.
      final mixed = round.isOdd;
      for (var i = random.nextInt(12); i > 0; i--) {
        await driver.execute(
          'INSERT INTO things (${columns.join(', ')}) '
          'VALUES (${List.filled(columns.length, '?').join(', ')})',
          [
            for (final column in columns)
              mixed || column.length > 1
                  ? cell(column)
                  : switch (column) {
                      'a' || 'g' => one(texts),
                      'b' || 'c' || 'f' => one(numbers),
                      'd' || 'e' => random.nextBool() ? null : one(dates),
                      'h' => one(doubles),
                      _ => one(blobs),
                    },
          ],
        );
      }
      // From another order the kinds are learnt from other rows.
      for (final order in ['id', 'id DESC']) {
        final sql = 'SELECT * FROM things ORDER BY $order';
        for (var again = 0; again < 2; again++) {
          final expected = await fresh(sql);
          final rows = await kept(sql);
          expect(expected, isA<ColumnRows>());
          expect(rows, isA<ResultBuffer>());
          buffers++;
          expect(cells(rows), cells(expected));
          expect(outcome(() => json(rows)), outcome(() => json(expected)));
          List<Thing> models(List<Map<String, Object?>> rows) =>
              Thing.definition.hydrateAll(rows);
          expect(
            outcome(() => json(models(rows))),
            outcome(() => json(models(expected))),
          );
          for (final (i, model) in models(rows).indexed) {
            final other = models(expected)[i];
            for (final model in [model, other]) {
              expect(model.isDirty(), isFalse);
              if (again == 1) {
                model.setAttr('a', 'new');
                expect(model.isDirty('a'), model.original['a'] != 'new');
                expect(model.isDirty('b'), isFalse);
              }
            }
            expect(cells([model.attributes]), cells([other.attributes]));
            expect(cells([model.original]), cells([other.original]));
            expect(
              outcome(() => jsonEncode(model.toJson())),
              outcome(() => jsonEncode(other.toJson())),
            );
            for (final column in columns) {
              String read(Thing model) =>
                  outcome(() => shown(model.getAttr<Object?>(column)));
              expect(read(model), read(other), reason: column);
            }
          }
        }
      }
    }
    expect(buffers, 240);
  });

  test('a text that is no UTF-8 is refused as before', () async {
    for (final bytes in [
      'ff',
      '61ff',
      'c3',
      'eda080',
      '6161616161616180',
      '8061616161616161616161616161616161',
    ]) {
      final sql = "SELECT CAST(X'$bytes' AS TEXT) AS v";
      Future<String> refused(Future<Object?> Function() run) async {
        try {
          return 'gave ${await run()}';
        } on FormatException catch (error) {
          return '${error.message} ${error.offset}';
        }
      }

      final expected = await refused(() => fresh(sql));
      expect(expected, isNot(startsWith('gave')));
      await driver.selectColumns('$sql WHERE ?', const [0]);
      // With no row it runs, and is kept.
      await driver.selectColumns('$sql WHERE ?', const [0]);
      expect(
        await refused(() => driver.selectColumns('$sql WHERE ?', const [1])),
        expected,
      );
    }
  });

  test('a text of any length and any place in the row', () async {
    const sql = 'SELECT ? AS a, ? AS b, ? AS c';
    for (var length = 0; length < 40; length++) {
      for (var strange = -1; strange < length; strange += 3) {
        final units = List.generate(length, (i) => 0x30 + i);
        if (strange >= 0) {
          units[strange] = 0xe9;
        }
        final text = String.fromCharCodes(units);
        final values = [text, length, '$text.'];
        for (var i = 0; i < 2; i++) {
          final rows = await driver.selectColumns(sql, values);
          expect(rows.single.values, values);
        }
      }
    }
  });

  group('a column of two types', () {
    Future<void> table(List<Object?> values) async {
      await driver.execute('DROP TABLE IF EXISTS t');
      await driver.execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v)');
      for (final value in values) {
        await driver.execute('INSERT INTO t (v) VALUES (?)', [value]);
      }
    }

    const sql = 'SELECT id, v FROM t ORDER BY id';

    test('keeps what was read before the second one came', () async {
      await table([null, 1, null, 2, 0.5, 'x', null, Uint8List(2), 3]);
      expect(cells(await kept(sql)), cells(await fresh(sql)));
    });

    test('has one object for its columns from then on', () async {
      await table([1, 0.5]);
      final first = await kept(sql) as ResultBuffer;
      expect(first.columns.kinds, [CellKind.int64Le, CellKind.boxed]);
      await driver.execute('DELETE FROM t WHERE v = 0.5');
      final second = await kept(sql) as ResultBuffer;
      expect(second.columns, same(first.columns));
      expect(second.single, {'id': 1, 'v': 1});
    });

    test('without a value it is text until one comes', () async {
      await table([null, null]);
      final empty = await kept(sql) as ResultBuffer;
      expect(empty.columns.kinds, [CellKind.int64Le, CellKind.text]);
      await driver.execute("UPDATE t SET v = 'x' WHERE id = 2");
      final text = await kept(sql) as ResultBuffer;
      expect(text.columns, same(empty.columns));
      expect([for (final row in text) row['v']], [null, 'x']);
      await table([null, 7]);
      expect([for (final row in await kept(sql)) row['v']], [null, 7]);
      // Those given before are as they were.
      expect([for (final row in text) row['v']], [null, 'x']);
    });
  });

  test('rows too big for a buffer come as lists', () async {
    await driver.execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)');
    for (var i = 0; i < 40; i++) {
      await driver.execute('INSERT INTO t (v, w) VALUES (?, ?)', [
        '$i é'.padLeft(3000, 'x'),
        i.isEven ? i : 'odd',
      ]);
    }
    const sql = 'SELECT v, id, w FROM t ORDER BY id';
    for (final limit in [21, 22, 40, 3]) {
      final rows = await kept('$sql LIMIT $limit');
      expect(
        rows,
        limit * 3000 > 65536 ? isA<ColumnRows>() : isA<ResultBuffer>(),
      );
      expect(cells(rows), cells(await fresh('$sql LIMIT $limit')));
    }
  });

  test('big values of a column of two types come as lists too', () async {
    for (final (big, isBig) in [
      ('zeroblob(70000)', true),
      ("printf('%.*c', 70000, 'x')", true),
      ('zeroblob(7000)', false),
    ]) {
      final sql = 'SELECT 1 AS v UNION ALL SELECT $big UNION ALL SELECT 2.5';
      // From the second run on the column is known to have two types.
      for (var i = 0; i < 3; i++) {
        final rows = await kept(sql);
        expect(
          rows,
          isBig ? isA<ColumnRows>() : isA<ResultBuffer>(),
          reason: '$big, run $i',
        );
        expect(cells(rows), cells(await fresh(sql)));
      }
    }
  });

  test('a database of UTF-16 gives the same', () async {
    await driver.close();
    driver = SqliteDriver(path: ':memory:');
    await driver.connect();
    await driver.execute("PRAGMA encoding = 'UTF-16'");
    await driver.execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)');
    for (final text in texts) {
      await driver.execute('INSERT INTO t (v) VALUES (?)', [text]);
    }
    const sql = 'SELECT v AS "é", id FROM t ORDER BY id';
    final rows = await kept(sql);
    expect(rows, isA<ResultBuffer>());
    expect(cells(rows), cells(await fresh(sql)));
  });

  test('rows given before stay when the statement runs again', () async {
    const sql = 'SELECT ? AS v, ? AS n';
    final given = [
      for (var i = 0; i < 20; i++)
        await driver.selectColumns(sql, ['text $i', i]),
    ];
    for (final (i, rows) in given.indexed) {
      expect(rows.single, {'v': 'text $i', 'n': i});
    }
  });
}
