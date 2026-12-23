import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart';
import 'package:daravel/src/database/result_buffer.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

/// What a database driver gives an application: every type, NULL, dates no
/// `DateTime` can hold, numbers beyond 2^53, and rows by position as well as
/// maps. The expected values are written out, so that every client of a driver
/// (`DB_PGSQL_CLIENT`) and every server is held to the same ones: what the
/// drivers of 1.32 gave.
///
/// [open] gives a driver that is not connected; one that gives maps only says
/// so with [byPosition].
void postgresValues(
  String client,
  DatabaseDriver Function() open, {
  bool byPosition = true,
}) {
  group('PostgreSQL values, $client:', () {
    late DatabaseDriver driver;
    setUpAll(() async {
      driver = open();
      await driver.connect();
    });
    tearDownAll(() => driver.close());

    test('every type', () async {
      for (final (expression, expected) in _postgres) {
        final sql = 'SELECT $expression AS v';
        expect(
          _shown((await driver.select(sql)).single['v']),
          expected,
          reason: expression,
        );
        expect(await _byPosition(driver, sql), [
          [expected],
        ], reason: 'by position: $expression');
      }
    });

    test('NULL of every type, beside a value', () async {
      for (final (expression, expected) in _postgres) {
        final sql =
            'SELECT CASE WHEN n = 2 THEN NULL ELSE v END AS v, n '
            'FROM (SELECT $expression AS v) a, generate_series(1, 3) n '
            'ORDER BY n';
        expect(await _byPosition(driver, sql), [
          [expected, 'int 1'],
          ['null', 'int 2'],
          [expected, 'int 3'],
        ], reason: expression);
      }
    });

    test('parameters', () async {
      for (final (expression, value, expected) in _postgresParameters) {
        expect(
          _shown(
            (await driver.select('SELECT $expression AS v', [
              value,
            ])).single['v'],
          ),
          expected,
          reason: '$expression with ${_shown(value)}',
        );
      }
    });

    _forms(
      () => driver,
      byPosition: byPosition,
      wide:
          "SELECT n AS id, CASE WHEN n % 3 = 0 THEN NULL ELSE 'name ' || n END "
          'AS name, n * 1000000007::int8 AS big, n % 2 = 0 AS even, '
          "timestamp '2024-01-01' + n * interval '1 minute' AS at, "
          "repeat('é', n % 5) AS text "
          r'FROM generate_series(1, $1::int4) n ORDER BY n',
      row: (n) => [
        'int $n',
        if (n % 3 == 0) 'null' else 'String name $n',
        'int ${n * 1000000007}',
        'bool ${n.isEven}',
        _shown(
          DatabaseDateTime(
            DateTime.utc(2024, 1, 1, 0, n),
            '${DateTime.utc(2024, 1, 1, 0, n)}'.substring(0, 19),
          ),
        ),
        'String ${'é' * (n % 5)}',
      ],
      repeat: r"SELECT repeat('x', $1::int4) AS v",
      column: (type) =>
          'DROP TABLE IF EXISTS driver_values; '
          'CREATE TABLE driver_values (id int, v $type)',
    );
  });
}

/// The same for MySQL and MariaDB. The session of `open` has no `sql_mode`,
/// so that it takes a zero date.
void mysqlValues(
  String client,
  DatabaseDriver Function() open, {
  bool byPosition = true,
}) {
  group('MySQL values, $client:', () {
    late DatabaseDriver driver;
    setUpAll(() async {
      driver = open();
      await driver.connect();
    });
    tearDownAll(() => driver.close());

    test('every type of an expression', () async {
      final version =
          (await driver.select('SELECT VERSION() AS v')).single['v']! as String;
      for (final (expression, text, binary) in _mysql) {
        // MariaDB reads the literal as 0.
        final expected = version.contains('MariaDB') && text == 'double -0.0'
            ? 'double 0.0'
            : text;
        final sql = 'SELECT $expression AS v';
        expect(
          _shown((await driver.select(sql)).single['v']),
          expected,
          reason: expression,
        );
        expect(await _byPosition(driver, sql), [
          [expected],
        ], reason: 'by position: $expression');
        // With a parameter: a prepared statement, the binary protocol.
        final prepared = '$sql WHERE 1 = ?';
        expect(
          _shown((await driver.select(prepared, [1])).single['v']),
          binary ?? expected,
          reason: 'prepared: $expression',
        );
        expect(await _byPosition(driver, prepared, [1]), [
          [binary ?? expected],
        ], reason: 'prepared, by position: $expression');
      }
    });

    test('every type of a column, and NULL beside it', () async {
      addTearDown(() => _script(driver, 'DROP TABLE IF EXISTS driver_values'));
      for (final (type, values, text, binary) in _mysqlColumns) {
        await _script(
          driver,
          'DROP TABLE IF EXISTS driver_values; CREATE TABLE driver_values '
          '(id INT AUTO_INCREMENT PRIMARY KEY, v $type)',
        );
        for (final value in ['NULL', ...values, 'NULL']) {
          await driver.execute('INSERT INTO driver_values (v) VALUES ($value)');
        }
        List<List<String>> rows(List<String> expected) => [
          for (final (i, value) in ['null', ...expected, 'null'].indexed)
            ['int ${i + 1}', value],
        ];
        const sql = 'SELECT id, v FROM driver_values';
        expect(
          _cells(await driver.select('$sql ORDER BY id')),
          rows(text),
          reason: type,
        );
        expect(
          await _byPosition(driver, '$sql ORDER BY id'),
          rows(text),
          reason: 'by position: $type',
        );
        expect(
          _cells(await driver.select('$sql WHERE id > ? ORDER BY id', [0])),
          rows(binary ?? text),
          reason: 'prepared: $type',
        );
        expect(
          await _byPosition(driver, '$sql WHERE id > ? ORDER BY id', [0]),
          rows(binary ?? text),
          reason: 'prepared, by position: $type',
        );
      }
    });

    test('parameters', () async {
      for (final (expression, value, expected) in _mysqlParameters) {
        expect(
          _shown(
            (await driver.select('SELECT $expression AS v', [
              value,
            ])).single['v'],
          ),
          expected,
          reason: '$expression with ${_shown(value)}',
        );
      }
    });

    _forms(
      () => driver,
      byPosition: byPosition,
      wide:
          'WITH RECURSIVE s (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM s '
          'WHERE n < 999) '
          "SELECT n AS id, IF(n % 3 = 0, NULL, CONCAT('name ', n)) AS name, "
          'CAST(n * 1000000007 AS SIGNED) AS big, n % 2 = 0 AS even, '
          "TIMESTAMP'2024-01-01 00:00:00' + INTERVAL n MINUTE AS at, "
          "REPEAT('é', n % 5) AS text "
          'FROM s WHERE n <= ? ORDER BY n',
      row: (n) => [
        'int $n',
        if (n % 3 == 0) 'null' else 'String name $n',
        'int ${n * 1000000007}',
        'int ${n.isEven ? 1 : 0}',
        'String ${'${DateTime.utc(2024, 1, 1, 0, n)}'.substring(0, 19)}',
        'String ${'é' * (n % 5)}',
      ],
      repeat: "SELECT REPEAT('x', ?) AS v",
      column: (type) =>
          'DROP TABLE IF EXISTS driver_values; '
          'CREATE TABLE driver_values (id int, v $type)',
    );
  });
}

/// How rows come: maps an application may change, and by position with one
/// table of columns for a statement.
void _forms(
  DatabaseDriver Function() of, {
  required bool byPosition,
  required String wide,
  required List<String> Function(int n) row,
  required String repeat,
  required String Function(String type) column,
}) {
  // Above and below the size up to which a client may keep the reply.
  for (final count in [0, 1, 2, 50, 999]) {
    test('$count rows', () async {
      final expected = [for (var n = 1; n <= count; n++) row(n)];
      expect(_cells(await of().select(wide, [count])), expected);
      expect(await _byPosition(of(), wide, [count]), expected);
    });
  }

  test('a value of 16 MB', () async {
    // One byte more than a packet of MySQL holds, and all that MariaDB gives
    // with its default max_allowed_packet.
    const length = 16 * 1024 * 1024;
    for (final rows in [
      await of().select(repeat, [length]),
      await ColumnSelect.run(of(), repeat, [length]),
    ]) {
      final value = rows.single['v']! as String;
      expect(value.length, length);
      expect(value.codeUnits.every((unit) => unit == 0x78), isTrue);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('the maps of a select are the application\'s', () async {
    final rows = await of().select('SELECT 1 AS a, 2 AS b');
    rows.single['a'] = 'changed';
    rows.single['c'] = 3;
    rows.add({'d': 4});
    expect(rows, [
      {'a': 'changed', 'b': 2, 'c': 3},
      {'d': 4},
    ]);
    expect(await of().select('SELECT 1 AS a, 2 AS b'), [
      {'a': 1, 'b': 2},
    ]);
  });

  test('of two columns of one name the last counts', () async {
    const sql = 'SELECT 1 AS a, 2 AS b, 3 AS a';
    for (final rows in [
      await of().select(sql),
      await ColumnSelect.run(of(), sql, const []),
    ]) {
      expect(rows, [
        {'a': 3, 'b': 2},
      ]);
      expect(rows.single.keys, ['a', 'b']);
    }
  });

  test('a statement keeps its table of columns until they change', () async {
    addTearDown(() => _script(of(), 'DROP TABLE IF EXISTS driver_values'));
    const sql = 'SELECT * FROM driver_values';
    Future<List<Map<String, Object?>>> read(QueryExecutor from) =>
        ColumnSelect.run(from, sql, const []);
    await _script(of(), column('int'));
    await of().execute('INSERT INTO driver_values VALUES (1, 7)');
    final first = await read(of());
    expect(first, [
      {'id': 1, 'v': 7},
    ]);
    final table = _tableOf(first);
    expect(table, byPosition ? isNotNull : isNull);
    if (table == null) {
      return;
    }
    expect(_tableOf(await read(of())), same(table));
    await of().transaction((tx) async {
      expect(_tableOf(await read(tx)), same(table));
    });
    await _script(of(), column('varchar(9)'));
    await of().execute("INSERT INTO driver_values VALUES (1, '7')");
    expect(await read(of()), [
      {'id': 1, 'v': '7'},
    ]);
    await _script(of(), 'ALTER TABLE driver_values ADD w int');
    final wider = await read(of());
    expect(wider, [
      {'id': 1, 'v': '7', 'w': null},
    ]);
    expect(_tableOf(wider)!.names, ['id', 'v', 'w']);
    expect(table.names, ['id', 'v']);
  });
}

/// Runs [sql], several statements.
Future<void> _script(QueryExecutor driver, String sql) =>
    UnpreparedExecutor.run(driver, sql);

ColumnTable? _tableOf(List<Map<String, Object?>> rows) => switch (rows) {
  ColumnRows(:final columns) => columns,
  ResultBuffer(:final columns) => columns,
  _ => null,
};

List<List<String>> _cells(List<Map<String, Object?>> rows) => [
  for (final row in rows) [for (final value in row.values) _shown(value)],
];

/// The rows of [sql] read by position, which are the maps too.
Future<List<List<String>>> _byPosition(
  QueryExecutor driver,
  String sql, [
  List<Object?> bindings = const [],
]) async {
  final rows = await ColumnSelect.run(driver, sql, bindings);
  final maps = _cells(rows);
  final cells = switch (rows) {
    ColumnRows(:final rows) => [
      for (final row in rows) [for (final value in row) _shown(value)],
    ],
    ResultBuffer() => [
      for (var row = 0; row < rows.length; row++)
        [
          for (var i = 0; i < rows.columns.names.length; i++)
            _shown(rows.value(row, i)),
        ],
    ],
    _ => maps,
  };
  expect(cells, maps);
  return cells;
}

/// [value] with its type, by the names an application knows.
String _shown(Object? value) => switch (value) {
  null => 'null',
  final DatabaseDateTime date =>
    'date ${date.text} ${date.toIso8601String()} ${date.isUtc}',
  final Uint8List bytes => 'bytes $bytes',
  final pg.UndecodedBytes raw => 'undecoded ${raw.typeOid} ${raw.bytes}',
  final BigInt number => 'BigInt $number',
  final pg.TsQuery query => 'TsQuery $query',
  final Map<Object?, Object?> map =>
    '{${map.entries.map((e) => '${e.key}: ${_shown(e.value)}').join(', ')}}',
  final List<Object?> list => '${_type(list)} [${list.map(_shown).join(', ')}]',
  _ => '${value.runtimeType} $value',
};

String _type(List<Object?> list) => switch (list) {
  List<int?>() => 'List<int?>',
  List<double?>() => 'List<double?>',
  List<bool?>() => 'List<bool?>',
  List<String?>() => 'List<String?>',
  List<DateTime?>() => 'List<DateTime?>',
  _ => 'List<Object?>',
};

final _postgresParameters = <(String, Object?, String)>[
  (r'$1::int4', 5, 'int 5'),
  (r'$1::int8', -9223372036854775808, 'int -9223372036854775808'),
  (r'$1::int8', 9007199254740993, 'int 9007199254740993'),
  (r'$1::text', 7, 'String 7'),
  (r'$1::text', '', 'String '),
  (r'$1::text', 'Zoë 🎉 \' " \\ \n', 'String Zoë 🎉 \' " \\ \n'),
  (r'$1::text', true, 'String TRUE'),
  (r'$1::bool', false, 'bool false'),
  (r'$1::float8', 1.5, 'double 1.5'),
  (r'$1::float8', double.nan, 'double NaN'),
  (r'$1::float8', double.negativeInfinity, 'double -Infinity'),
  (r'$1::float8', 1e300, 'double 1e+300'),
  (r'$1::numeric', 0.1, 'String 0.1'),
  (
    r'$1::numeric',
    '12345678901234567890.123456789',
    'String 12345678901234567890.123456789',
  ),
  (
    r'$1::timestamp',
    DateTime.utc(2024, 2, 29, 1, 2, 3, 4, 5),
    'date 2024-02-29 01:02:03.004005 2024-02-29T01:02:03.004005Z true',
  ),
  (r'$1::timestamp', 'infinity', 'String infinity'),
  (
    r'$1::date',
    DateTime.utc(-43, 3, 15),
    'date 0044-03-15 BC -0043-03-15T00:00:00.000Z true',
  ),
  (r'$1::bytea', Uint8List.fromList([0, 255, 16]), 'bytes [0, 255, 16]'),
  (r'octet_length($1)', Uint8List(0), 'int 0'),
  (r'$1::int4[]', [1, 2, null], 'List<int?> [int 1, int 2, null]'),
  (
    r'$1::text[]',
    ['a', 'b "c"', null],
    'List<String?> [String a, String b "c", null]',
  ),
  (
    r'$1::jsonb',
    {
      'a': 1,
      'b': [true, null],
    },
    '{a: int 1, b: List<Object?> [bool true, null]}',
  ),
  (r'$1::text', null, 'null'),
  (r'$1::int4', null, 'null'),
];

final _mysqlParameters = <(String, Object?, String)>[
  ('? + 0', 5, 'int 5'),
  ('CAST(? AS SIGNED)', -9223372036854775808, 'int -9223372036854775808'),
  ('CAST(? AS SIGNED)', 9007199254740993, 'int 9007199254740993'),
  ("CONCAT(?, '')", 7, 'String 7'),
  ("CONCAT(?, '')", '', 'String '),
  ("CONCAT(?, '')", 'Zoë 🎉 \' " \\ \n', 'String Zoë 🎉 \' " \\ \n'),
  ('CAST(? AS SIGNED)', true, 'int 1'),
  ('CAST(? AS SIGNED)', false, 'int 0'),
  ('? + 0e0', 1.5, 'double 1.5'),
  (
    'CAST(? AS DECIMAL(40,9))',
    '12345678901234567890.123456789',
    'String 12345678901234567890.123456789',
  ),
  // The driver binds a date to the second.
  (
    'CAST(? AS DATETIME(6))',
    DateTime.utc(2024, 2, 29, 1, 2, 3, 4, 5),
    'String 2024-02-29 01:02:03',
  ),
  ('HEX(?)', Uint8List.fromList([0, 255, 16]), 'String 00FF10'),
  ('LENGTH(?)', Uint8List(0), 'int 0'),
  ('?', null, 'null'),
];

/// Expressions and what each is read as.
const _postgres = <(String, String)>[
  ('1::int2', 'int 1'),
  ('(-32768)::int2', 'int -32768'),
  ('2147483647::int4', 'int 2147483647'),
  ('-1::int4', 'int -1'),
  ('9223372036854775807::int8', 'int 9223372036854775807'),
  ('(-9223372036854775808)::int8', 'int -9223372036854775808'),
  ('9007199254740993::int8', 'int 9007199254740993'),
  ('1.5::float4', 'double 1.5'),
  ('0.1::float4', 'double 0.10000000149011612'),
  ('0.1::float8', 'double 0.1'),
  ("'NaN'::float8", 'double NaN'),
  ("'-Infinity'::float8", 'double -Infinity'),
  ("'Infinity'::float4", 'double Infinity'),
  ("'-0'::float8", 'double -0.0'),
  ('1e300::float8', 'double 1e+300'),
  (
    '12345678901234567890.123456789::numeric',
    'String 12345678901234567890.123456789',
  ),
  ('0::numeric', 'String 0'),
  ('-0.00010::numeric', 'String -0.00010'),
  ('1.10::numeric(10,2)', 'String 1.10'),
  ("'NaN'::numeric", 'String NaN'),
  ("'Infinity'::numeric", 'String Infinity'),
  ('true', 'bool true'),
  ('false', 'bool false'),
  ("''::text", 'String '),
  (r''''Zoë 🎉 "q" \ /'::text''', r'''String Zoë 🎉 "q" \ /'''),
  ("'ab'::char(5)", 'String ab   '),
  ("'v'::varchar(3)", 'String v'),
  ("'n'::name", 'String n'),
  (r''''c'::"char"''', 'undecoded 18 [99]'),
  (r"'\x00ff10'::bytea", 'bytes [0, 255, 16]'),
  ("''::bytea", 'bytes []'),
  ("'2024-02-29'::date", 'date 2024-02-29 2024-02-29T00:00:00.000Z true'),
  (
    "'0044-03-15 BC'::date",
    'date 0044-03-15 BC -0043-03-15T00:00:00.000Z true',
  ),
  ("'infinity'::date", 'String infinity'),
  ("'-infinity'::date", 'String -infinity'),
  ("'5874897-01-01'::date", 'String 5874897-01-01'),
  ("'0001-01-01'::date", 'date 0001-01-01 0001-01-01T00:00:00.000Z true'),
  ("'9999-12-31'::date", 'date 9999-12-31 9999-12-31T00:00:00.000Z true'),
  ("'10000-01-01'::date", 'date 10000-01-01 +010000-01-01T00:00:00.000Z true'),
  (
    "'2024-01-01'::timestamp",
    'date 2024-01-01 00:00:00 2024-01-01T00:00:00.000Z true',
  ),
  (
    "'2024-01-01 10:00:00.5'::timestamp",
    'date 2024-01-01 10:00:00.5 2024-01-01T10:00:00.500Z true',
  ),
  (
    "'1969-12-31 23:59:59.999999'::timestamp",
    'date 1969-12-31 23:59:59.999999 1969-12-31T23:59:59.999999Z true',
  ),
  ("'-infinity'::timestamp", 'String -infinity'),
  ("'294276-01-01'::timestamp", 'String 294276-01-01 00:00:00'),
  (
    "'2024-07-01 10:00:00.000001+07'::timestamptz",
    'date 2024-07-01 03:00:00.000001+00 2024-07-01T03:00:00.000001Z true',
  ),
  (
    "'0044-03-15 10:00:00+00 BC'::timestamptz",
    'date 0044-03-15 10:00:00+00 BC -0043-03-15T10:00:00.000Z true',
  ),
  ("'infinity'::timestamptz", 'String infinity'),
  ("'10:11:12.5'::time", 'Time Time(10:11:12.500)'),
  (
    "'10:11:12+07'::timetz",
    'undecoded 1266 [0, 0, 0, 8, 137, 210, 80, 0, 255, 255, 157, 144]',
  ),
  (
    "'1 year 2 days 03:04:05.6'::interval",
    'Interval 12 months 2 days 11045600000 microseconds',
  ),
  (
    "'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::uuid",
    'String a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11',
  ),
  (
    r''''{"a": [1, null, "x"]}'::json''',
    '{a: List<Object?> [int 1, null, String x]}',
  ),
  (r''''{"a": 1.5, "b": {}}'::jsonb''', '{a: double 1.5, b: {}}'),
  (r''''{"n": 9007199254740993}'::jsonb''', '{n: int 9007199254740993}'),
  ("'null'::jsonb", 'null'),
  ("'[]'::jsonb", 'List<Object?> []'),
  (r''''"s"'::json''', 'String s'),
  ("'{1,2,NULL}'::int4[]", 'List<int?> [int 1, int 2, null]'),
  ("'{1,2}'::int8[]", 'List<int?> [int 1, int 2]'),
  (
    r''''{a,"b c",NULL}'::text[]''',
    'List<String?> [String a, String b c, null]',
  ),
  ("'{}'::text[]", 'List<String?> []'),
  (
    "'{{1,2},{3,4}}'::int4[]",
    'List<Object?> [List<int?> [int 1, int 2], List<int?> [int 3, int 4]]',
  ),
  ("'{1.5}'::float8[]", 'List<double?> [double 1.5]'),
  ("'{t,f}'::bool[]", 'List<bool?> [bool true, bool false]'),
  (
    "'{2024-01-01,infinity}'::date[]",
    'List<Object?> [DateTime 2024-01-01 00:00:00.000Z, String infinity]',
  ),
  (
    "'{2024-01-01 10:00}'::timestamp[]",
    'List<DateTime?> [DateTime 2024-01-01 10:00:00.000Z]',
  ),
  ("'{1.10}'::numeric[]", 'List<String?> [String 1.10]'),
  ("'10.0.0.1'::inet", 'String 10.0.0.1'),
  ("'10.0.0.0/8'::cidr", 'String 10.0.0.0/8'),
  ("'2001:db8::1/64'::inet", 'String 2001:db8::1/64'),
  ("'08:00:2b:01:02:03'::macaddr", 'String 08:00:2b:01:02:03'),
  ("'08:00:2b:01:02:03:04:05'::macaddr8", 'String 08:00:2b:01:02:03:04:05'),
  ("'[1,5)'::int4range", 'IntRange IntRange(1,5,Bounds(inclusive,exclusive))'),
  ("'[2024-01-01,infinity)'::daterange", 'String [2024-01-01,infinity)'),
  ("'(1,2)'::point", 'Point Point(1.0,2.0)'),
  ("'<(1,2),3>'::circle", 'Circle Circle(Point(1.0,2.0),3.0)'),
  ("'101'::bit(3)", 'undecoded 1560 [0, 0, 0, 3, 160]'),
  ("'101'::varbit", 'undecoded 1562 [0, 0, 0, 3, 160]'),
  ("'12.34'::money", 'undecoded 790 [0, 0, 0, 0, 0, 0, 4, 210]'),
  ("'a & b'::tsquery", "TsQuery 'a' & 'b'"),
  ("'a:1 b:2'::tsvector", 'TsVector a:1 b:2'),
  ("'pg_class'::regclass", 'int 1259'),
  ('17::oid', 'int 17'),
  ("'<a/>'::xml", 'undecoded 142 [60, 97, 47, 62]'),
  (
    'row(1, 2)',
    'undecoded 2249 [0, 0, 0, 2, 0, 0, 0, 23, 0, 0, 0, 4, 0, 0, 0, 1, 0, 0, 0, 23, 0, 0, 0, 4, 0, 0, 0, 2]',
  ),
  ("'x'::unknown", 'String x'),
];

/// Expressions, their value in the text protocol, and in the binary one where
/// that differs.
const _mysql = <(String, String, String?)>[
  ('1', 'int 1', null),
  ('-1', 'int -1', null),
  ('CAST(9223372036854775807 AS SIGNED)', 'int 9223372036854775807', null),
  ('CAST(-9223372036854775808 AS SIGNED)', 'int -9223372036854775808', null),
  (
    'CAST(18446744073709551615 AS UNSIGNED)',
    'BigInt 18446744073709551615',
    null,
  ),
  ('CAST(9223372036854775808 AS UNSIGNED)', 'BigInt 9223372036854775808', null),
  ('9007199254740993', 'int 9007199254740993', null),
  ('1.10', 'String 1.10', null),
  (
    'CAST(12345678901234567890.123456789 AS DECIMAL(40,9))',
    'String 12345678901234567890.123456789',
    null,
  ),
  ('0.1e0', 'double 0.1', null),
  ('1e300', 'double 1e+300', null),
  ('-0.0e0', 'double -0.0', null),
  ('TRUE', 'int 1', null),
  ("''", 'String ', null),
  ('\'Zoë 🎉 "q" \\\\ /\'', r'''String Zoë 🎉 "q" \ /''', null),
  ("CAST('ab' AS CHAR(5))", 'String ab', null),
  ("X'00FF10'", 'bytes [0, 255, 16]', null),
  ("CAST('ab' AS BINARY(4))", 'bytes [97, 98, 0, 0]', null),
  ("DATE'2024-02-29'", 'String 2024-02-29', null),
  ("DATE'0001-01-01'", 'String 0001-01-01', null),
  ("DATE'9999-12-31'", 'String 9999-12-31', null),
  ("TIMESTAMP'2024-01-01 10:00:00'", 'String 2024-01-01 10:00:00', null),
  ("TIMESTAMP'2024-01-01 00:00:00'", 'String 2024-01-01 00:00:00', null),
  (
    "TIMESTAMP'2024-01-01 10:00:00.5'",
    'String 2024-01-01 10:00:00.5',
    'String 2024-01-01 10:00:00.500000',
  ),
  (
    "TIMESTAMP'2024-01-01 10:00:00.000001'",
    'String 2024-01-01 10:00:00.000001',
    null,
  ),
  ("TIME'10:11:12'", 'String 10:11:12', null),
  ("TIME'-838:59:59'", 'String -838:59:59', null),
  ("CAST('10:11:12.5' AS TIME(6))", 'String 10:11:12.500000', null),
  (
    "JSON_OBJECT('a', 1, 'b', JSON_ARRAY(NULL, 'x'))",
    'String {"a": 1, "b": [null, "x"]}',
    null,
  ),
  ('NULL', 'null', null),
];

/// Columns, the values put in, and those read by the text protocol and, where
/// they differ, by the binary one.
const _mysqlColumns = <(String, List<String>, List<String>, List<String>?)>[
  ('TINYINT', ['-128', '127'], ['int -128', 'int 127'], null),
  (
    'TINYINT(1)',
    ['1', '0', '5', '-3'],
    ['int 1', 'int 0', 'int 1', 'int 0'],
    null,
  ),
  ('TINYINT UNSIGNED', ['255'], ['int 255'], null),
  ('SMALLINT', ['-32768'], ['int -32768'], null),
  ('SMALLINT UNSIGNED', ['65535'], ['int 65535'], null),
  ('MEDIUMINT', ['-8388608'], ['int -8388608'], null),
  ('MEDIUMINT UNSIGNED', ['16777215'], ['int 16777215'], null),
  ('INT', ['-2147483648'], ['int -2147483648'], null),
  ('INT UNSIGNED', ['4294967295'], ['int 4294967295'], null),
  ('INT(6) ZEROFILL', ['42'], ['int 42'], null),
  (
    'BIGINT',
    ['-9223372036854775808', '9007199254740993'],
    ['int -9223372036854775808', 'int 9007199254740993'],
    null,
  ),
  (
    'BIGINT UNSIGNED',
    ['18446744073709551615', '1'],
    ['BigInt 18446744073709551615', 'int 1'],
    null,
  ),
  (
    'FLOAT',
    ['0.1', '1.5'],
    ['double 0.1', 'double 1.5'],
    ['double 0.10000000149011612', 'double 1.5'],
  ),
  ('DOUBLE', ['0.1', '1e300'], ['double 0.1', 'double 1e+300'], null),
  ('DECIMAL(10,2)', ['1.10', '-0.05'], ['String 1.10', 'String -0.05'], null),
  ('BIT(1)', ["b'1'"], ['bytes [1]'], null),
  ('BIT(10)', ["b'1000000001'"], ['bytes [2, 1]'], null),
  ('YEAR', ['2024'], ['int 2024'], null),
  (
    'DATE',
    ["'2024-02-29'", "'0000-00-00'", "'2024-00-10'"],
    ['String 2024-02-29', 'null', 'null'],
    null,
  ),
  (
    'DATETIME',
    ["'2024-01-01 10:00:00'", "'0000-00-00 00:00:00'"],
    ['String 2024-01-01 10:00:00', 'null'],
    null,
  ),
  (
    'DATETIME(6)',
    ["'2024-01-01 10:00:00.000001'", "'2024-01-01 00:00:00'"],
    ['String 2024-01-01 10:00:00.000001', 'String 2024-01-01 00:00:00.000000'],
    ['String 2024-01-01 10:00:00.000001', 'String 2024-01-01 00:00:00'],
  ),
  (
    'DATETIME(3)',
    ["'2024-01-01 10:00:00.5'"],
    ['String 2024-01-01 10:00:00.500'],
    ['String 2024-01-01 10:00:00.500000'],
  ),
  (
    'TIMESTAMP NULL',
    ["'2024-01-01 10:00:00'", "'0000-00-00 00:00:00'"],
    ['String 2024-01-01 10:00:00', 'null'],
    null,
  ),
  (
    'TIME',
    ["'-838:59:59'", "'00:00:00'"],
    ['String -838:59:59', 'String 00:00:00'],
    null,
  ),
  (
    'TIME(3)',
    ["'10:11:12.5'"],
    ['String 10:11:12.500'],
    ['String 10:11:12.500000'],
  ),
  ('CHAR(5)', ["'ab'"], ['String ab'], null),
  ('VARCHAR(20)', ["'é🎉'", "''"], ['String é🎉', 'String '], null),
  ('BINARY(3)', ["'a'"], ['bytes [97, 0, 0]'], null),
  ('VARBINARY(5)', ["X'00FF'"], ['bytes [0, 255]'], null),
  ('TINYTEXT', ["'t'"], ['String t'], null),
  ('TEXT', ["'text'"], ['String text'], null),
  ('LONGTEXT', ["'long'"], ['String long'], null),
  ('TINYBLOB', ["X'00'"], ['bytes [0]'], null),
  ('BLOB', ["X'FFFE'", "''"], ['bytes [255, 254]', 'bytes []'], null),
  ('LONGBLOB', ["X'01'"], ['bytes [1]'], null),
  ("ENUM('a','b')", ["'b'"], ['String b'], null),
  ("SET('x','y')", ["'x,y'"], ['String x,y'], null),
  (
    'JSON',
    ['\'{"a": [1, null]}\'', "'null'"],
    ['String {"a": [1, null]}', 'String null'],
    null,
  ),
  ('VARCHAR(5) CHARACTER SET latin1', ["'é'"], ['String é'], null),
  ('VARCHAR(5) COLLATE utf8mb4_bin', ["'bin'"], ['String bin'], null),
];
