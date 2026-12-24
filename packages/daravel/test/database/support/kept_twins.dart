import 'dart:collection' show ListQueue;
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'test_databases.dart';

/// One thing that the application, or another process, does.
sealed class Step {
  const Step();
}

/// A statement of the application, [times] times.
final class Run extends Step {
  const Run(this.sql, this.values, [this.times = 1]);
  final String sql;
  final List<Object?> values;
  final int times;

  @override
  String toString() =>
      '${times == 1 ? '' : '$times x '}$sql  <- ${values.map(shown).toList()}';
}

/// A call of the query builder.
final class Build extends Step {
  const Build(this.name, this.call);
  final String name;
  final Future<Object?> Function(DatabaseManager db) call;

  @override
  String toString() => 'builder: $name';
}

/// Statements of requests that run at the same time.
final class Together extends Step {
  const Together(this.runs);
  final List<Run> runs;

  @override
  String toString() => 'together:\n    ${runs.join('\n    ')}';
}

/// A transaction, or a savepoint inside one.
final class Block extends Step {
  const Block(this.steps, {required this.commits});
  final List<Step> steps;
  final bool commits;

  @override
  String toString() =>
      'transaction, ${commits ? 'committed' : 'rolled back'}:\n    '
      '${steps.join('\n').replaceAll('\n', '\n    ')}';
}

/// A script on the application's connection.
final class Script extends Step {
  const Script(this.sql);
  final String sql;

  @override
  String toString() => 'script: $sql';
}

/// What another process does to the tables: the first of [ways] that works.
final class Other extends Step {
  const Other(this.ways, {this.hides = false});
  final List<String> ways;

  /// Whether it can put a table in front of another in the `search_path`.
  final bool hides;

  @override
  String toString() => 'another process: ${ways.join(' | ')}';
}

/// The application starts again, as the guide asks after some migrations.
final class Restart extends Step {
  const Restart();

  @override
  String toString() => 'restart';
}

/// A value with its Dart type, and all of its digits.
String shown(Object? value) => switch (value) {
  null => 'null',
  final DateTime at =>
    'DateTime(${at.isUtc ? '' : 'local '}${at.toIso8601String()})',
  final Uint8List bytes => 'bytes$bytes',
  final List<Object?> list => '[${list.map(shown).join(', ')}]',
  final Map<Object?, Object?> map =>
    '{${map.entries.map((e) => '${e.key}: ${shown(e.value)}').join(', ')}}',
  final int number => 'int $number',
  final double number => 'double $number',
  final bool flag => '$flag',
  final String text => "'$text'",
  _ => '${value.runtimeType} $value',
};

/// The SQLSTATE of [error], or its class when the server did not give it.
String codeOf(Object error) {
  final cause = error is QueryException ? error.previous : error;
  try {
    return 'error ${(cause as dynamic).code ?? cause.runtimeType}';
  } on NoSuchMethodError {
    return 'error ${cause.runtimeType}';
  }
}

/// A transaction that the test rolls back.
final class _Undone implements Exception {}

/// An error that may be the one the guide allows after another process has
/// changed a type.
final class _Stale implements Exception {
  _Stale(this.code);
  final String code;
}

/// The application on a database of its own, and another process beside it.
final class Lane {
  Lane(this.url, {required this.keeps, this.pool = 1, this.sharedReads = 0})
    : other = _open(url, 1, 0, 0);

  final String url;
  final bool keeps;
  final int pool;
  final int sharedReads;
  final DatabaseManager other;
  late DatabaseManager app = _start();

  /// Whether another process has changed the tables since a transaction failed
  /// for that the last time.
  bool mayBeStale = false;

  /// How many transactions failed so, and had to run again.
  int staleTransactions = 0;

  DatabaseManager _start() => _open(url, pool, keeps ? 100 : 0, sharedReads);

  static DatabaseManager _open(String url, int pool, int keep, int shared) {
    final uri = Uri.parse(url);
    final [user, secret] = uri.userInfo.split(':');
    return DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            database: uri.path.substring(1),
            host: uri.host,
            port: uri.port,
            username: user,
            password: Uri.decodeComponent(secret),
            options: {
              'pool': pool,
              'sslmode': 'disable',
              'client': 'daravel',
              'statement_cache_size': keep,
              'shared_reads': shared,
              'search_path': 'early,public',
            },
          ),
        },
      ),
    );
  }

  Future<void> restart() async {
    await app.closeAll();
    app = _start();
    mayBeStale = false;
  }

  Future<void> close() async {
    await app.closeAll();
    await other.closeAll();
  }

  /// Does [step], and gives what the application saw.
  Future<List<String>> run(Step step) async {
    final seen = <String>[];
    if (step is! Block) {
      await _do(step, seen, null);
      return seen;
    }
    final done = <Other, String>{};
    (int, String)? failed;
    while (true) {
      seen.clear();
      try {
        await _block(step, seen, done);
        if (failed case (final at, final code)) {
          if (at < seen.length && seen[at] == code) {
            // It fails so each time: an error of the statement itself, and the
            // one that is allowed may still come.
            mayBeStale = true;
          } else {
            staleTransactions++;
          }
        }
        return seen;
      } on _Stale catch (stale) {
        failed = (seen.length, stale.code);
        mayBeStale = false;
      }
    }
  }

  /// [done] is what other processes have done in the transaction before it had
  /// to run again; null outside of one.
  Future<void> _do(
    Step step,
    List<String> seen,
    Map<Other, String>? done,
  ) async {
    switch (step) {
      case Run():
        for (var i = 0; i < step.times; i++) {
          seen.add(await _tell(() => _run(step), inBlock: done != null));
        }
      case Build():
        seen.add(await _tell(() => step.call(app), inBlock: done != null));
      case Script():
        seen.add(
          await _tell(() async {
            await app.unprepared(step.sql);
            return 'done';
          }, inBlock: done != null),
        );
      case Together():
        seen.addAll(
          await Future.wait([
            for (final run in step.runs)
              _tell(() => _run(run), inBlock: done != null),
          ]),
        );
      case Block():
        await _block(step, seen, done!);
      case Other():
        seen.add(done?[step] ?? await _change(step));
        done?[step] = seen.last;
      case Restart():
        await restart();
    }
  }

  Future<void> _block(
    Block block,
    List<String> seen,
    Map<Other, String> done,
  ) async {
    try {
      await app.transaction(() async {
        for (final step in block.steps) {
          await _do(step, seen, done);
        }
        if (!block.commits) {
          throw _Undone();
        }
      });
      seen.add('committed');
    } on _Undone {
      seen.add('rolled back');
    } on _Stale {
      rethrow;
    } catch (error) {
      seen.add('ended: ${codeOf(error)}');
    }
  }

  static final RegExp _reads = RegExp(
    r'^\s*(?:select|with|table|values)\b|\breturning\b',
    caseSensitive: false,
  );

  Future<Object?> _run(Run run) async {
    final on = await app.executor();
    if (!_reads.hasMatch(run.sql)) {
      return on.execute(run.sql, run.values);
    }
    final rows = await on.select(run.sql, run.values);
    // An `UPDATE ... RETURNING` gives them as they lie on the disk, which
    // depends on when the server has cleaned a page.
    return run.sql.contains('ORDER BY')
        ? rows
        : (rows.map(shown).toList()..sort());
  }

  Future<String> _tell(
    Future<Object?> Function() work, {
    required bool inBlock,
  }) async {
    try {
      return shown(await work());
    } catch (error) {
      final code = codeOf(error);
      if (keeps &&
          inBlock &&
          mayBeStale &&
          (code == 'error 0A000' || code.startsWith('error 42'))) {
        throw _Stale(code);
      }
      return code;
    }
  }

  Future<String> _change(Other change) async {
    mayBeStale = true;
    var last = '';
    for (final (i, sql) in change.ways.indexed) {
      try {
        // It may meet a table that the open transaction holds.
        await other.unprepared("SET lock_timeout = '100ms'; $sql");
        return 'way $i';
      } catch (error) {
        last = codeOf(error);
      }
    }
    return last;
  }

  /// The types of the columns, by `table.column`, as the application's names
  /// mean them.
  Future<Map<String, String>> columns() async => {
    for (final row in await other.select(
      "SELECT n.nspname || '.' || c.relname || '.' || a.attname AS name, "
      'format_type(a.atttypid, a.atttypmod) AS type '
      'FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid '
      'JOIN pg_namespace n ON n.oid = c.relnamespace '
      "WHERE n.nspname IN ('early', 'public') AND c.relkind = 'r' "
      'AND a.attnum > 0 AND NOT a.attisdropped ORDER BY 1',
    ))
      '${row['name']}': '${row['type']}',
  };

  /// Every value of every table, as the server writes it, with its length.
  Future<List<String>> contents() async {
    final all = <String>[];
    final tables = <String, List<String>>{};
    for (final name in (await columns()).keys) {
      final [schema, table, column] = name.split('.');
      (tables['$schema.$table'] ??= []).add(column);
    }
    for (final MapEntry(key: table, value: names) in tables.entries) {
      final columns = [
        for (final name in names)
          "$name::text || ' ' || octet_length($name::text)",
      ].join(', ');
      for (final row in await other.select(
        'SELECT ARRAY[$columns]::text[]::text AS v FROM $table ORDER BY 1',
      )) {
        all.add('$table: ${row['v']}');
      }
    }
    return all;
  }

  final Map<String, int> _runs = {};

  /// How many statements ran by name since it was asked the last time. Known
  /// for one connection only.
  Future<int> ranByName() async {
    if (pool > 1) {
      return 0;
    }
    var more = 0;
    final now = {
      for (final row in await app.select(
        'SELECT name, generic_plans + custom_plans AS n '
        "FROM pg_prepared_statements WHERE statement NOT LIKE '%_plans%'",
      ))
        '${row['name']}': (row['n']! as num).toInt(),
    };
    for (final MapEntry(key: name, value: runs) in now.entries) {
      final before = _runs[name] ?? 0;
      more += runs >= before ? runs - before : runs;
    }
    _runs
      ..clear()
      ..addAll(now);
    return more;
  }
}

/// The types of the columns, each with texts that it takes.
const Map<String, List<String>> columnTypes = {
  'smallint': ['0', '1', '-1', '5', '361', '32767'],
  'integer': ['0', '1', '-7', '5', '361', '32768', '2147483647'],
  'bigint': ['0', '1', '5', '361', '9007199254740993', '9223372036854775807'],
  'numeric': ['0', '5', '361', '1.10', '9007199254740993', '16777217'],
  'numeric(10,2)': ['0', '5', '1.10', '361'],
  'real': ['0', '0.1', '5', '16777216'],
  'double precision': ['0', '0.1', '5', '0.30000000000000004', '16777217'],
  'text': ['', 'a', '0361', '5', 'ab  ', '{"b": 1}', 'ünï', '2026-01-02'],
  'character varying(5)': ['', 'a', '0361', '5', 'ab  '],
  'character varying(40)': ['', 'a', '0361', '5', 'ab  ', '2026-01-02'],
  'character(6)': ['', 'a', '0361', '5'],
  'boolean': ['true', 'false'],
  'timestamp without time zone': [
    '2026-01-02 00:00:00', //
    '2026-01-02 15:30:00', '2026-01-02 15:30:01.25', '0044-03-15 12:00:00 BC',
  ],
  'timestamp(0) without time zone': [
    '2026-01-02 00:00:00', '2026-01-02 15:30:00', //
  ],
  'timestamp with time zone': [
    '2026-01-02 00:00:00+00', '2026-01-02 15:30:00+00', //
    '2026-01-02 07:30:00+00',
  ],
  'date': ['2026-01-02', '2026-01-03', '2025-12-31'],
  'time without time zone': ['15:30:00', '00:00:00', '24:00:00'],
  'interval': ['1 day', '15:30:00', '24:00:00'],
  'uuid': [
    'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11',
    '00000000-0000-0000-0000-000000000000',
  ],
  'json': ['{"b": 1, "a": 2, "a": 3}', '{}', '[1, 2]', '5'],
  'jsonb': ['{"b": 1, "a": 2}', '{}', '[1, 2]', '5'],
  'bytea': [r'\x00ff', r'\x'],
  'inet': ['10.0.0.1', '10.0.0.0/24'],
  'bit(4)': ['1010', '0000'],
  'money': ['1.50', '5'],
  'integer[]': ['{1,2}', '{}'],
  'text[]': ['{a,b}', '{}'],
  'mood': ['open', 'done'],
  'word': ['a', '0361', '5'],
  'small': ['1', '5', '361'],
  'name': ['a', '0361'],
};

/// A type without its length: that of a parameter has none.
String baseOf(String type) =>
    type.replaceFirst(RegExp(r'\([\d,]+\)'), '').replaceAll('  ', ' ');

const _numbers = {
  'smallint', 'integer', 'bigint', 'numeric', 'real', 'double precision', //
};
const _texts = {'text', 'character varying'};
const _times = {'timestamp without time zone', 'timestamp with time zone'};

/// What each type of a parameter that is kept can become without a restart,
/// as the guide has it: a wider one.
const Map<String, Set<String>> _wider = {
  'smallint': {'integer', 'bigint', 'numeric', 'double precision', ..._texts},
  'integer': {'bigint', 'numeric', 'double precision', ..._texts},
  'bigint': {'numeric', ..._texts},
  'numeric': _texts,
  'text': _texts,
  'character varying': _texts,
  // `jsonb || $1` is another operator, and a text column takes what is no JSON.
  'json': {},
  'boolean': {},
  'timestamp without time zone': _times,
  'timestamp with time zone': _times,
  'date': _times,
  'uuid': _texts,
};

/// A parameter beside a column of a domain has the type under it.
const Map<String, String> _domains = {
  'word': 'character varying',
  'small': 'integer',
};

/// Those with a `||` of their own. Beside any other the parameter of
/// `column || $1` is a text, and a kept statement goes on with that.
const _joined = {'jsonb', 'bytea', 'bit', 'integer[]', 'text[]'};

/// Whether the guide asks for a restart after a column of type [before] has
/// become one of type [after]: narrower, or of another kind.
bool asksForRestart(String before, String after) {
  final (from, to) = (
    _domains[before] ?? baseOf(before),
    _domains[after] ?? baseOf(after),
  );
  if (from == to) {
    return false;
  }
  final wider = _wider[from];
  return _joined.contains(to) || wider != null && !wider.contains(to);
}

/// Values of every kind an application gives.
final List<Object?> anyValues = [
  null, 0, 1, -1, 5, 7, 361, 32767, 32768, -32769, 16777217, 2147483647, //
  2147483648, -2147483649, 9007199254740993, 9223372036854775807,
  -9223372036854775808, 0.5, 0.1, 5.0, -0.0, 1e300, 0.30000000000000004,
  1234567.891, 9007199254740993.0, double.nan, double.infinity, true, false,
  '', 'a', 'ab ', 'ab   ', 'a longer one', '0361', '+7', ' 8', '7 ', '1e3',
  '5', '5.50', '9.99', '-0', 'NaN', 'infinity', 'true', 't', 'yes', "it's",
  'nul\x00', 'Å-ünï-日本-🙂', '{"b": 1, "a": 2, "a": 3}', '{}', '[1, 2]',
  '{"a":"\\u0000"}', '2026-01-02', '2026-01-02 15:30:00',
  '2026-01-02 15:30:01.25', '2026-01-02T15:30:00.000Z',
  '2026-01-02T15:30:00.123456Z', '2026-01-02 15:30:00+08',
  '2026-01-02 15:30:+8', '2026-01-02 15:30', '2026-01-02 24:00:00',
  '01/02/2026', '13/02/2026', 'Jan 2 2026', '2026-02-30', '20260102',
  '0001-01-01 BC', '10:00:00', '24:00:00', '1 day',
  'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11',
  'A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11',
  '{a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11}', 'a0eebc999c0b4ef8bb6d6bb9bd380a11',
  '10.0.0.1', '10.0.0.1/32', '1010', '1', r'\x00ff', '{1,2}', 'open', 'done',
  <int>[1, 2], <int>[5, 361], <String>['a', '0361'], <String, Object?>{'a': 1},
  Uint8List.fromList([0, 255]), DateTime.utc(2026, 1, 2),
  DateTime.utc(2026, 1, 2, 15, 30), DateTime.utc(2026, 1, 2, 15, 30, 1, 250),
  DateTime.utc(2026, 1, 2, 15, 30, 1, 250, 7), DateTime(2026, 1, 2),
  DateTime(2026, 1, 2, 15, 30, 1, 0, 1), DateTime.utc(1, 1, 1),
];

/// Values that a parameter of each type is kept with, or nearly.
final Map<String, List<Object?>> _usual = {
  for (final type in ['smallint', 'integer', 'bigint', 'numeric', 'small'])
    type: [0, 1, 5, 7, -1, 361, 32767, 16777217, 2147483647, 9007199254740993],
  for (final type in ['real', 'double precision'])
    type: [0.5, 0.1, 5, 5.0, 16777217, 0.30000000000000004],
  for (final type in _texts)
    type: ['', 'a', 'ab', 'ab  ', '0361', '5', 5, 361, '{}', '2026-01-02'],
  'boolean': [true, false],
  for (final type in _times)
    type: [
      DateTime.utc(2026, 1, 2),
      DateTime.utc(2026, 1, 2, 15, 30),
      DateTime(2026, 1, 2, 15, 30, 1, 250, 7),
      '2026-01-02 15:30:00',
      '2026-01-02T15:30:00.123456Z',
      '2026-01-02 15:30:+8',
    ],
  'date': [
    '2026-01-02',
    '2026-01-03',
    '2025-12-31',
    DateTime.utc(2026, 1, 2, 15, 30),
  ],
  'uuid': ['a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'],
};

/// A place for a value: that of a column, by `table.column`, or of a type.
typedef Place = ({String? column, String type});

/// A statement of the application, which it runs again and again.
typedef Text = ({String sql, List<Place> places});

/// Makes steps: the same for the same [seed] and tables.
final class Steps {
  Steps(int seed) : random = Random(seed);

  final Random random;

  /// The columns as they are now.
  Map<String, String> columns = {};
  final List<Text> _known = [];
  int _id = 100;

  T of<T>(List<T> choices) => choices[random.nextInt(choices.length)];
  bool chance(int percent) => random.nextInt(100) < percent;

  String table() => of(const ['t0', 't1']);

  /// A type, one of those that a statement is kept for more often.
  String type() => chance(65)
      ? of([
          for (final type in columnTypes.keys)
            if (_wider.containsKey(baseOf(type))) type,
        ])
      : of(columnTypes.keys.toList());

  /// A column of [table] that is not its key, mostly one of [types].
  String column(String table, [Set<String>? types]) {
    final all = [
      for (final name in columns.keys)
        if (name.startsWith('public.$table.') && !name.endsWith('.id'))
          name.split('.').last,
    ];
    final fits = [
      for (final name in all)
        if (types?.contains(baseOf(columns['public.$table.$name']!)) ?? false)
          name,
    ];
    return fits.isNotEmpty && chance(90)
        ? of(fits)
        : all.isEmpty
        ? 'a'
        : of(all);
  }

  String typeOf(String table, String column) =>
      columns['early.$table.$column'] ??
      columns['public.$table.$column'] ??
      'text';

  Object? value(Place place, [int odd = 14]) {
    if (chance(odd)) {
      return of(anyValues);
    }
    final type = switch (place.column?.split('.')) {
      [final table, final column] => typeOf(table, column),
      _ => place.type,
    };
    if (chance(5)) {
      return null;
    }
    return of(
      _usual[baseOf(type)] ?? columnTypes[type] ?? const <Object?>['a'],
    );
  }

  Text text() {
    final t = table();
    final u = t == 't0' ? 't1' : 't0';
    final (c, d) = (column(t), column(t));
    final e = column(u);
    final type = this.type();
    final n = column(t, _numbers);
    final day = column(t, {..._times, 'date'});
    final op = of(const ['=', '<', '>', '<=', '>=', '<>']);
    final (s, sign) = switch (random.nextInt(10)) {
      < 5 => (n, of(const ['+', '-', '*', '/'])),
      < 7 => (column(t, _texts), '||'),
      < 9 => (day, of(const ['+', '-'])),
      _ => (c, '+'),
    };
    Place on(String column, [String? table]) =>
        (column: '${table ?? t}.$column', type: '');
    const Place id = (column: null, type: 'integer');
    const Place count = (column: null, type: 'smallint');
    final Place typed = (column: null, type: type);
    const Place like = (column: null, type: 'like');
    return of<Text Function()>([
      () => (
        sql: 'INSERT INTO $t (id, $c) VALUES (\$1, \$2)',
        places: [id, on(c)],
      ),
      if (c != d)
        () => (
          sql:
              'INSERT INTO $t (id, $c, $d) VALUES (\$1, \$2, \$3), '
              '(\$4, \$5, \$6) RETURNING *',
          places: [id, on(c), on(d), id, on(c), on(d)],
        ),
      () => (
        sql:
            'INSERT INTO $t (id, $c) VALUES (\$1, \$2) ON CONFLICT (id) '
            'DO UPDATE SET $c = excluded.$c RETURNING id, $c',
        places: [id, on(c)],
      ),
      () => (
        sql:
            'INSERT INTO $t (id, $c) SELECT id + \$1, $c FROM $t '
            'WHERE $c $op \$2 ON CONFLICT DO NOTHING',
        places: [count, on(c)],
      ),
      () => (sql: 'UPDATE $t SET $c = \$1 WHERE id = \$2', places: [on(c), id]),
      () => (
        sql: 'UPDATE $t SET $c = \$1 WHERE id < \$2 RETURNING id, $c',
        places: [on(c), id],
      ),
      if (c != d)
        () => (
          sql: 'UPDATE $t SET $c = \$1, $d = \$2 WHERE $c $op \$3',
          places: [on(c), on(d), on(c)],
        ),
      () => (
        sql: 'UPDATE $t SET $s = $s $sign \$1 WHERE id = \$2',
        places: [on(s), id],
      ),
      () => (
        sql: 'UPDATE $t SET $c = coalesce(\$1, $c) WHERE id = \$2',
        places: [on(c), id],
      ),
      () => (
        sql: 'UPDATE $t SET $c = CASE WHEN $c $op \$1 THEN \$2 ELSE $c END',
        places: [on(c), on(c)],
      ),
      () => (
        sql: 'DELETE FROM $t WHERE $c $op \$1 AND id > \$2',
        places: [on(c), id],
      ),
      () => (sql: 'DELETE FROM $t WHERE $c = \$1', places: [on(c)]),
      for (var i = 0; i < 3; i++)
        () => (
          sql: 'SELECT id, $c FROM $t WHERE $c $op \$1 ORDER BY id',
          places: [on(c)],
        ),
      () => (
        sql: 'SELECT * FROM $t WHERE $c $op \$1 ORDER BY id',
        places: [on(c)],
      ),
      () => (
        sql: 'SELECT id, $d FROM $t WHERE $c IN (\$1, \$2, \$3) ORDER BY id',
        places: [on(c), on(c), on(c)],
      ),
      () => (
        sql: 'SELECT id FROM $t WHERE $c BETWEEN \$1 AND \$2 ORDER BY id',
        places: [on(c), on(c)],
      ),
      () => (
        sql:
            'SELECT id, $c FROM $t WHERE ${column(t, _texts)} LIKE \$1 ORDER BY id',
        places: [like],
      ),
      () => (
        sql: 'SELECT id, $c FROM $t WHERE $c::text LIKE \$1 ORDER BY id',
        places: [like],
      ),
      () => (
        sql: 'SELECT id, $c FROM $t ORDER BY id LIMIT \$1 OFFSET \$2',
        places: [count, count],
      ),
      () => (
        sql: 'SELECT id, $s $sign \$1 AS v FROM $t ORDER BY id',
        places: [on(s)],
      ),
      () => (
        sql: 'SELECT id, \$1 $sign $s AS v FROM $t ORDER BY id',
        places: [on(s)],
      ),
      () => (sql: 'SELECT \$1::$type AS v', places: [typed]),
      () => (
        sql: 'SELECT id FROM $t WHERE $c = \$1::$type ORDER BY id',
        places: [typed],
      ),
      () => (
        sql:
            'SELECT id, coalesce(\$1, $c) AS v, greatest($c, \$2) AS w, '
            'nullif($c, \$3) AS x FROM $t ORDER BY id',
        places: [on(c), on(c), on(c)],
      ),
      () => (
        sql:
            'SELECT id, CASE WHEN $c $op \$1 THEN \$1 ELSE $c END AS v '
            'FROM $t ORDER BY id',
        places: [on(c)],
      ),
      () => (
        sql:
            'SELECT id, CASE WHEN $c $op \$1 THEN \$1 END AS v '
            'FROM $t ORDER BY id',
        places: [on(c)],
      ),
      () => (
        sql: 'SELECT id FROM $t WHERE $n >= \$1 AND id > \$1 / 2 ORDER BY id',
        places: [on(n)],
      ),
      () => (
        sql: 'SELECT count(*) AS n FROM $t WHERE $c $op \$1',
        places: [on(c)],
      ),
      () => (
        sql:
            'SELECT sum($n ORDER BY id) AS s, max($n) AS m FROM $t WHERE $n $op \$1',
        places: [on(n)],
      ),
      () => (
        sql: 'SELECT sum($n * \$1 ORDER BY id) AS s FROM $t',
        places: [on(n)],
      ),
      () => (
        sql:
            'SELECT $t.id, $u.id AS other FROM $t JOIN $u ON $t.id = $u.id '
            'WHERE $u.$e $op \$1 AND $t.$c $op \$2 ORDER BY $t.id',
        places: [on(e, u), on(c)],
      ),
      () => (
        sql:
            'SELECT id FROM $t WHERE $c IN (SELECT $c FROM $t '
            'WHERE $c $op \$1) ORDER BY id',
        places: [on(c)],
      ),
      () => (
        sql: 'SELECT id, $c FROM $t WHERE $c $op \$1 ORDER BY id FOR UPDATE',
        places: [on(c)],
      ),
      () => (
        sql: 'SELECT id FROM $t WHERE $day::date = \$1 ORDER BY id',
        places: [(column: null, type: 'date')],
      ),
      () => (
        sql:
            "SELECT id FROM $t WHERE ${column(t, const {'json', 'jsonb'})} ->> 'b' = \$1 ORDER BY id",
        places: [(column: null, type: 'text')],
      ),
      () => (
        sql: 'SELECT id FROM $t WHERE $c = ANY(\$1) ORDER BY id',
        places: [(column: null, type: 'integer[]')],
      ),
      () => (sql: 'SELECT $t AS v FROM $t ORDER BY id', places: []),
      () => (sql: 'SELECT id, $c FROM $t ORDER BY id', places: []),
      () => (
        sql:
            "SELECT 'now'::timestamptz = now() AS same, "
            "id FROM $t WHERE $c $op \$1 ORDER BY id",
        places: [on(c)],
      ),
    ])();
  }

  Run run() {
    if (_known.length < 5 || chance(12)) {
      _known.add(text());
      if (_known.length > 9) {
        _known.removeAt(random.nextInt(4));
      }
    }
    return runOf(of(_known));
  }

  /// [text] with values, of which [odd] in a hundred fit no type.
  Run runOf(Text text, {int odd = 14}) {
    var place = 0;
    final values = [
      for (final it in text.places)
        if (place++ >= 0 && it.type == 'integer' && it.column == null)
          text.sql.startsWith('INSERT') && chance(80)
              ? _id++
              : random.nextInt(12)
        else if (it.type == 'like')
          of(const ['%', '5%', '%a%', '2026%', 'ab', 5, null])
        else
          value(it, odd),
    ];
    return Run(text.sql, values, chance(45) ? 2 + random.nextInt(5) : 1);
  }

  Step build() {
    final t = table();
    final (c, d) = (column(t), column(t));
    final (first, second, third) = (
      value((column: '$t.$c', type: '')),
      value((column: '$t.$c', type: '')),
      value((column: '$t.$d', type: '')),
    );
    final id = random.nextInt(12);
    final (a, b) = (_id++, _id++);
    final op = of(const ['=', '<', '>', '<=', '>=', '!=']);
    final values = '${shown(first)}, ${shown(second)}, ${shown(third)}';
    return of<Step>([
      Build(
        '$t.insert($c, $d) $a $b $values',
        (db) => db.table(t).insert([
          {'id': a, c: first, d: third},
          {'id': b, c: second, d: third},
        ]),
      ),
      Build(
        '$t.upsert($c) $id $a $values',
        (db) => db
            .table(t)
            .upsert(
              [
                {'id': id, c: first},
                {'id': a, c: second},
              ],
              ['id'],
            ),
      ),
      Build(
        '$t.whereIn($c) $values',
        (db) => db.table(t).whereIn(c, [first, second]).orderBy('id').get(),
      ),
      Build(
        '$t.where($c $op).limit $values',
        (db) => db.table(t).where(c, op, first).orderBy('id').limit(3).get(),
      ),
      Build(
        '$t.updateOrInsert(id $id, $c) $values',
        (db) => db.table(t).updateOrInsert({'id': id}, {c: first}),
      ),
      Build(
        '$t.updateOrInsert($c, $d) $values',
        (db) => db.table(t).updateOrInsert({c: first}, {'id': a, d: third}),
      ),
      Build(
        '$t.increment($c) $id $values',
        (db) => db
            .table(t)
            .where('id', id)
            .increment(c, first is num && first.isFinite ? first : 1),
      ),
      Build(
        '$t.where($c $op).update($d) $values',
        (db) => db.table(t).where(c, op, first).update({d: third}),
      ),
      Build(
        '$t.count($c) $values',
        (db) => db.table(t).where(c, first).count(),
      ),
      Build(
        '$t.whereBetween($c) $values',
        (db) => db
            .table(t)
            .whereBetween(c, first ?? 0, second ?? 0)
            .orderBy('id')
            .pluck(c),
      ),
    ]);
  }

  String _created(String name) {
    final types = [for (var i = 0; i < 4; i++) '${'abcd'[i]} ${type()}'];
    return 'CREATE TABLE $name (id int PRIMARY KEY, ${types.join(', ')})';
  }

  /// A table with rows; [_created] with values for each column.
  String created(String name, {int rows = 10}) {
    final types = {
      for (final c in ['a', 'b', 'c', 'd']) c: type(),
    };
    final values = [
      for (var i = 1; i <= rows; i++)
        "($i, ${types.values.map((type) => chance(12) ? 'NULL' : "'${of(columnTypes[type]!)}'").join(', ')})",
    ];
    return 'CREATE TABLE $name (id int PRIMARY KEY, '
        '${types.entries.map((e) => '${e.key} ${e.value}').join(', ')}); '
        '${rows == 0 ? '' : 'INSERT INTO $name VALUES ${values.join(', ')};'}';
  }

  /// Another type for the column [c] of [t]; [wider] when the guide asks for
  /// no restart.
  List<String> alter(String t, String c, {required bool wider}) {
    final now = columns['public.$t.$c'] ?? 'text';
    final types = [
      for (final type in columnTypes.keys)
        if (type != now && (!wider || !asksForRestart(now, type))) type,
    ];
    final near = [
      for (final type in types)
        if (_wider[baseOf(now)]?.contains(baseOf(type)) ?? false) type,
    ];
    final to = near.isNotEmpty && chance(70)
        ? of(near)
        : types.isEmpty
        ? now
        : of(types);
    return [
      'ALTER TABLE public.$t ALTER $c TYPE $to USING $c::text::$to',
      'ALTER TABLE public.$t ALTER $c TYPE $to USING NULL',
    ];
  }

  final ListQueue<Step> _ahead = ListQueue();

  /// A statement that is kept, a change of its table, and the same one again,
  /// as [next] gives them one by one.
  void _changeUnderIt() {
    final text = this.text();
    final places = [for (final place in text.places) ?place.column];
    if (places.isEmpty) {
      return;
    }
    final [t, c] = of(places).split('.');
    Run some() {
      final run = runOf(text);
      return Run(run.sql, run.values, 1 + random.nextInt(3));
    }

    // Values that it is kept with, in most cases.
    Run usual() {
      final run = runOf(text, odd: 0);
      return Run(run.sql, run.values, 4 + random.nextInt(2));
    }

    _ahead.add(usual());
    switch (random.nextInt(10)) {
      case < 6:
        _ahead.add(Other(alter(t, c, wider: chance(85))));
      case < 8:
        final change = alter(t, c, wider: false).first;
        _ahead.add(
          Block([
            Script(change),
            usual(),
            if (chance(30))
              Block([
                Script(alter(t, c, wider: false).first),
                usual(),
              ], commits: false),
            if (chance(30)) usual(),
          ], commits: chance(40)),
        );
      case 8:
        _ahead.add(
          Block([
            Run(
              created(t, rows: 0)
                  .replaceFirst('CREATE TABLE', 'CREATE TEMP TABLE')
                  .replaceFirst('; ', chance(50) ? ' ON COMMIT DROP' : ''),
              const [],
            ),
            usual(),
            some(),
          ], commits: chance(40)),
        );
      default:
        _ahead.add(Block([setting(), usual(), some()], commits: chance(50)));
    }
    _ahead
      ..add(chance(50) ? some() : Block([some()], commits: true))
      ..add(some())
      ..add(some());
  }

  /// A change of a table; [wider] when the guide asks for no restart.
  List<String> change({required bool wider}) {
    final t = table();
    final c = column(t);
    return of<List<String> Function()>([
      for (var i = 0; i < 6; i++) () => alter(t, c, wider: wider),
      () => [
        'ALTER TABLE public.$t ADD ${of(const ['e', 'f', 'g'])} '
            '${type()}',
      ],
      if ('public.$t.'.allMatches(columns.keys.join(' ')).length > 3)
        () => ['ALTER TABLE public.$t DROP $c'],
      () => [
        'ALTER TABLE public.$t RENAME $c TO ${of(const ['h', 'a'])}',
      ],
      if (!wider)
        () => ['DROP TABLE public.$t; ${created('public.$t', rows: 5)}'],
      if (!wider) () => ['DROP TABLE IF EXISTS early.$t'],
      () => ['ALTER TABLE public.$t ALTER $c SET DEFAULT NULL'],
      () => ['TRUNCATE public.$t'],
      () => ['CREATE INDEX ON public.$t ($c)'],
    ])();
  }

  /// What a transaction can begin with, or a savepoint.
  Step setting() => of<Step Function()>([
    for (final schema in ['tenant_a', 'tenant_b', 'tenant_b, tenant_a']) ...[
      () => Run('SET LOCAL search_path = $schema', const []),
      () => Run("SELECT set_config('search_path', '$schema', true)", const []),
    ],
    () => const Run("SELECT public.use_tenant('tenant_a')", []),
    () => const Run("SET LOCAL TimeZone = 'Asia/Makassar'", []),
    () => const Run("SET LOCAL TIME ZONE '-03:30'", []),
    () => const Run("SET LOCAL DateStyle = 'SQL, DMY'", []),
    () => const Run("SET LOCAL statement_timeout = '20s'", []),
    () => const Run("SET LOCAL app.tenant = 'x'", []),
    () => const Run('SET LOCAL ROLE pg_read_all_data', []),
    () => const Script('SET LOCAL search_path = tenant_b; SELECT 1'),
    () => Run('${temporary()} ON COMMIT DROP', const []),
    () => Run(temporary(), const []),
    () => Run(
      'SELECT id, id + 1 AS a, make_timestamp(2026, 1, 2, 15, 30, 0) AS b INTO TEMP '
      '${table()} FROM ${table()}',
      const [],
    ),
  ])();

  String temporary() =>
      _created(table()).replaceFirst('CREATE TABLE', 'CREATE TEMP TABLE');

  /// A change that the application makes itself.
  Step own() {
    final [first, ...] = change(wider: false);
    return of<Step Function()>([
      for (var i = 0; i < 3; i++) () => Script(first),
      if (!first.contains(';')) () => Run(first, const []),
      () => Script(
        "DO \$x\$ BEGIN ${first.replaceAll('; ', '; ')}; END \$x\$".replaceAll(
          ';;',
          ';',
        ),
      ),
      () => Script(created('early.${table()}', rows: 4)),
      () => const Script(
        'DROP TABLE IF EXISTS early.t0; DROP TABLE IF EXISTS early.t1',
      ),
    ])();
  }

  Block block([int depth = 0]) {
    final steps = <Step>[
      if (chance(30)) setting(),
      for (var i = 1 + random.nextInt(5); i > 0; i--)
        switch (random.nextInt(100)) {
          < 60 => run(),
          < 72 => build(),
          < 80 when depth < 2 => block(depth + 1),
          < 86 => setting(),
          < 92 => own(),
          < 96 => Other(change(wider: true)),
          _ => run(),
        },
    ];
    return Block(steps, commits: chance(65));
  }

  Step next() {
    if (_ahead.isEmpty && chance(20)) {
      _changeUnderIt();
    }
    if (_ahead.isNotEmpty) {
      return _ahead.removeFirst();
    }
    switch (random.nextInt(100)) {
      case < 48:
        return run();
      case < 56:
        // Reads only: which of two writes comes first is not said.
        final reads = [
          for (var i = 0; i < 12; i++)
            if (run() case final it when it.sql.startsWith('SELECT')) it,
        ];
        return Together([
          for (final (i, it) in reads.indexed)
            i.isEven
                ? Run(it.sql, it.values)
                : Run(reads.first.sql, reads.first.values),
        ]);
      case < 72:
        return block();
      case < 80:
        return build();
      case < 91:
        return Other(change(wider: true));
      case < 94:
        return chance(75)
            ? Other(change(wider: false))
            : Other([created('early.${table()}', rows: 4)], hides: true);
      case < 97:
        return own();
      case < 98:
        return of(const [
          Script('DISCARD ALL'),
          Script('DEALLOCATE ALL'),
          Script('SET search_path = tenant_a'),
          Script("SET TimeZone = 'Asia/Makassar'"),
          Script("SET DateStyle = 'SQL, DMY'"),
        ]);
      default:
        return setting();
    }
  }
}

/// What the two did not agree on.
final class Difference {
  Difference(this.at, this.step, this.kept, this.fresh, this.exception);
  final int at;
  final Step step;
  final List<String> kept;
  final List<String> fresh;

  /// Why the guide asks for a restart, when it does.
  final String? exception;

  @override
  String toString() {
    final lines = <String>['step $at: $step'];
    for (var i = 0; i < max(kept.length, fresh.length); i++) {
      final (a, b) = (
        i < kept.length ? kept[i] : '-',
        i < fresh.length ? fresh[i] : '-',
      );
      if (a != b) {
        lines.add('  kept:  $a\n  fresh: $b');
      }
    }
    return lines.take(6).join('\n');
  }
}

/// How often what was met.
final class Tally {
  int seeds = 0, steps = 0, statements = 0, errors = 0;
  int counted = 0, runsByName = 0, stale = 0;
  final Map<String, int> exceptions = {};

  @override
  String toString() =>
      '$seeds seeds, $steps steps, $statements answers of which $errors were '
      'errors, $runsByName of $counted by name, $stale transactions run again; '
      'the exceptions of the guide: $exceptions';
}

/// Two databases with the same tables, and the same application on each: one
/// that keeps its statements, and one that does not.
final class Twins {
  Twins(this.kept, this.fresh, this.settings);

  final Lane kept;
  final Lane fresh;

  /// What `ALTER DATABASE` sets for every new session.
  final List<String> settings;

  /// The types each column has had since the statements were last prepared.
  final Map<String, Set<String>> _had = {};
  bool _hidden = false;

  List<Lane> get _both => [kept, fresh];

  Future<void> close() async {
    await kept.close();
    await fresh.close();
  }

  /// Empties both, and makes the tables of [tables].
  Future<Map<String, String>> begin(List<String> tables) async {
    for (final lane in _both) {
      final database = Uri.parse(lane.url).path.substring(1);
      await lane.other.unprepared(
        'DROP SCHEMA IF EXISTS early, tenant_a, tenant_b, public CASCADE; '
        'CREATE SCHEMA early; CREATE SCHEMA tenant_a; CREATE SCHEMA tenant_b; '
        'CREATE SCHEMA public; '
        "CREATE TYPE public.mood AS ENUM ('open', 'done'); "
        'CREATE DOMAIN public.word AS varchar(10); '
        'CREATE DOMAIN public.small AS int CHECK (value < 1000); '
        'CREATE FUNCTION public.use_tenant(name text) RETURNS void '
        'LANGUAGE plpgsql AS '
        r"$$ BEGIN PERFORM set_config('search_path', name, true); END $$; "
        'ALTER DATABASE $database RESET ALL; '
        '${[for (final it in settings) 'ALTER DATABASE $database SET $it;'].join()}'
        '${tables.join(' ')}',
      );
      await lane.restart();
    }
    _had.clear();
    _hidden = false;
    return _look();
  }

  Future<Map<String, String>> _look() async {
    final now = await fresh.columns();
    for (final MapEntry(:key, :value) in now.entries) {
      (_had[key] ??= {}).add(value);
    }
    return now;
  }

  String? _exception(Map<String, String> now) {
    if (_hidden) {
      return 'a table that hides one';
    }
    for (final MapEntry(:key, :value) in now.entries) {
      for (final before in _had[key] ?? const <String>{}) {
        if (asksForRestart(before, value)) {
          return '${baseOf(before)} to ${baseOf(value)}';
        }
      }
    }
    return null;
  }

  static bool _isOwnChange(Step step) => switch (step) {
    Run(:final sql) || Script(:final sql) => RegExp(
      r'\b(?:alter|create|drop|discard|into temp)\b',
      caseSensitive: false,
    ).hasMatch(sql),
    Block(:final steps) => steps.any(_isOwnChange),
    _ => false,
  };

  static bool _isChange(Step step) =>
      step is Other ||
      step is Block && step.steps.any(_isChange) ||
      _isOwnChange(step);

  /// Does [step] on both. Null when they agree.
  Future<Difference?> run(int at, Step step, Tally tally) async {
    final a = await kept.run(step);
    final b = await fresh.run(step);
    tally
      ..steps += 1
      ..statements += b.length
      ..errors += b.where((it) => it.startsWith('error')).length
      ..runsByName += await kept.ranByName();
    if (kept.pool == 1) {
      tally.counted += b.length;
    }
    if (step is Restart) {
      _had.clear();
      _hidden = false;
      await _look();
    } else if (_isChange(step)) {
      if (step is Other && step.hides) {
        _hidden = true;
      }
      if (_isOwnChange(step) && !_changesByOthers(step)) {
        // Then all is prepared again.
        _had.clear();
        _hidden = false;
      }
      await _look();
    }
    if (a.join('\n') == b.join('\n')) {
      return null;
    }
    return Difference(at, step, a, b, _exception(await fresh.columns()));
  }

  static bool _changesByOthers(Step step) =>
      step is Other || step is Block && step.steps.any(_changesByOthers);

  /// Compares the tables.
  Future<Difference?> end(int at) async {
    final a = await kept.contents();
    final b = await fresh.contents();
    return a.join('\n') == b.join('\n')
        ? null
        : Difference(
            at,
            const Script('(the tables)'),
            a,
            b,
            _exception(await fresh.columns()),
          );
  }
}

/// A run of [length] steps from [seed]: what was done, and where the two
/// differed.
Future<(List<String>, List<Step>, Difference?)> walk(
  Twins twins,
  int seed,
  int length,
  Tally tally,
) async {
  final make = Steps(seed);
  final tables = [
    make.created('public.t0'),
    make.created('public.t1'),
    for (final schema in ['tenant_a', 'tenant_b'])
      for (final table in ['t0', 't1']) make.created('$schema.$table', rows: 5),
  ];
  make.columns = await twins.begin(tables);
  final done = <Step>[];
  tally.seeds++;
  Future<Difference?> go(Step step) async {
    done.add(step);
    final found = await twins.run(done.length, step, tally);
    if (Twins._isChange(step)) {
      make.columns = await twins.fresh.columns();
    }
    return found;
  }

  for (var i = 0; i < length; i++) {
    final step = make.next();
    var found = await go(step);
    if (found == null && i % 10 == 9) {
      found = await twins.end(done.length);
    }
    if (found != null) {
      return (tables, done, found);
    }
    if (twins._exception(make.columns) != null && make.chance(50)) {
      await go(const Restart());
    }
  }

  return (tables, done, await twins.end(done.length));
}

/// The fewest of [steps] that still end in a difference the guide does not
/// name.
Future<(List<Step>, Difference)> shrunk(
  Twins twins,
  List<String> tables,
  List<Step> steps,
  Difference found,
) => fewest(steps, found, (steps) async {
  await twins.begin(tables);
  for (final (i, step) in steps.indexed) {
    final it = await twins.run(i + 1, step, Tally());
    if (it != null) {
      return it.exception == null ? it : null;
    }
  }
  final it = await twins.end(steps.length);
  return it?.exception == null ? it : null;
});

/// The fewest of [steps] for which [replay] still gives a difference, first
/// [found] with all of them.
Future<(List<Step>, Difference)> fewest(
  List<Step> steps,
  Difference found,
  Future<Difference?> Function(List<Step> steps) replay,
) async {
  var best = steps;
  var last = found;
  for (var size = max(1, best.length ~/ 2); ; size = max(1, size ~/ 2)) {
    var smaller = false;
    for (var at = best.length; at > 0;) {
      final from = max(0, at - size);
      final fewer = [...best.take(from), ...best.skip(at)];
      if (await replay(fewer) case final it?) {
        best = fewer;
        last = it;
        smaller = true;
      }
      at = from;
    }
    // The steps inside a transaction.
    if (size == 1) {
      for (var i = 0; i < best.length; i++) {
        if (best[i] case Block(:final steps, :final commits)) {
          for (var j = steps.length - 1; j >= 0; j--) {
            final now = (best[i] as Block).steps;
            if (j >= now.length) {
              continue;
            }
            final fewer = [...best];
            fewer[i] = Block([...now]..removeAt(j), commits: commits);
            if (await replay(fewer) case final it?) {
              best = fewer;
              last = it;
              smaller = true;
            }
          }
        }
      }
      if (!smaller) {
        return (best, last);
      }
    }
  }
}

/// Two new databases beside the one of [url].
Future<(String, String)> twinDatabases(String url) async => (
  await ownPostgresDatabase(url, 'twin_kept'),
  await ownPostgresDatabase(url, 'twin_fresh'),
);
