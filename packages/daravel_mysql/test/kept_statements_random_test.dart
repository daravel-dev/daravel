@Tags(['integration'])
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import '../../daravel/test/database/support/kept_twins.dart';

/// `postgres_kept_statements_random_test.dart` for MySQL and MariaDB: the same
/// random steps on an application that keeps its prepared statements and on
/// one that prepares each anew. `{db}` in a step is the database of the
/// application, `{db}_2` another one with tables of the same names.
///
/// Left out is what the guide says can last for a minute: on MySQL, not on
/// MariaDB, a number or a date that another process has made a text or a `BIT`
/// (`kept_statement_age_test.dart`).
///
/// Runs when `DARAVEL_TEST_MYSQL_ROOT` is set, a user that may create
/// databases, with the same few seeds each time. `DARAVEL_KEPT_SECONDS` runs
/// others for that long, `DARAVEL_KEPT_SEED` is the first of them, else one at
/// random.
void main() {
  final environment = Platform.environment;
  final url = environment['DARAVEL_TEST_MYSQL_ROOT'];
  if (url == null || url.isEmpty) {
    test(
      'kept statements (skipped: DARAVEL_TEST_MYSQL_ROOT not set)',
      () {},
      skip: true,
    );
    return;
  }
  final seconds = int.tryParse(environment['DARAVEL_KEPT_SECONDS'] ?? '') ?? 0;
  final first = int.tryParse(environment['DARAVEL_KEPT_SEED'] ?? '');
  final from = first ?? (seconds > 0 ? Random().nextInt(1 << 30) : 1);

  test(
    'A kept statement answers as a new one',
    () async {
      final kept = _Lane(url, 'daravel_test_twin_kept', keeps: true);
      final fresh = _Lane(url, 'daravel_test_twin_fresh', keeps: false);
      addTearDown(kept.close);
      addTearDown(fresh.close);

      final version = await fresh.other.select('SELECT VERSION() AS v');
      final isMariaDb = '${version.single['v']}'.contains('MariaDB');

      Future<Difference?> play(List<String> tables, List<Step> steps) async {
        await kept.begin(tables);
        await fresh.begin(tables);
        // The columns that were numbers or dates since the statements were
        // prepared, and those of them that another process has made another.
        var counted = await fresh.countedColumns();
        String? exception;
        for (final (i, step) in steps.indexed) {
          final (a, b) = (await kept.run(step), await fresh.run(step));
          if (step case Script(:final sql)
              when RegExp(
                r'\b(?:alter|drop|create)\b',
                caseSensitive: false,
              ).hasMatch(sql)) {
            // A change of its own has all prepared again.
            counted = await fresh.countedColumns();
            exception = null;
          } else if (step is Other && !isMariaDb) {
            final now = await fresh.countedColumns();
            counted = counted.union(now);
            final all = await fresh.countedColumns(all: true);
            final texts = counted.difference(now).intersection(all);
            exception = texts.isEmpty
                ? null
                : 'a number or a date made a text or a bit';
          }
          if (a.join('\n') != b.join('\n')) {
            return Difference(i + 1, step, a, b, exception);
          }
        }
        final (a, b) = (await kept.contents(), await fresh.contents());
        return a.join('\n') == b.join('\n')
            ? null
            : Difference(
                steps.length,
                const Script('(the tables)'),
                a,
                b,
                exception,
              );
      }

      final faults = <String>[];
      final watch = Stopwatch()..start();
      var seeds = 0;
      var exceptions = 0;
      for (
        var seed = from;
        seconds == 0
            ? seeds < 12
            : watch.elapsed.inSeconds < seconds && faults.length < 6;
        seed++
      ) {
        seeds++;
        final make = _Steps(seed);
        final (tables, steps) = make.all(60);
        final found = await play(tables, steps);
        if (found == null) {
          continue;
        }
        if (found.exception != null) {
          exceptions++;
          continue;
        }
        final (few, last) = await fewest(steps, found, (steps) async {
          final it = await play(tables, steps);
          return it?.exception == null ? it : null;
        });
        faults.add(
          'DARAVEL_KEPT_SEED=$seed\n${tables.take(2).join('\n')}\n'
          '${few.join('\n')}\n=> $last',
        );
        if (seconds == 0) {
          break;
        }
      }
      final tally =
          '$seeds seeds, ${kept.answers} answers of which ${kept.errors} were '
          'errors, prepared ${kept.prepares} times and ${fresh.prepares} times '
          'without keeping; $exceptions times the exception of the guide';
      if (seconds > 0) {
        print(tally);
      }
      expect(faults, isEmpty, reason: faults.join('\n\n'));
      expect(kept.prepares, lessThan(fresh.prepares * 0.8), reason: tally);
    },
    timeout: seconds == 0
        ? null
        : Timeout(Duration(seconds: seconds * 3 + 300)),
  );
}

final class _Undone implements Exception {}

/// The application on databases of its own, and another process beside it.
final class _Lane {
  _Lane(this.url, this.database, {required this.keeps});

  final String url;
  final String database;
  final bool keeps;
  late DatabaseManager app = _open(database, keeps ? 32 : 1);
  late final DatabaseManager other = _open('mysql', 1);
  int answers = 0, errors = 0, prepares = 0;

  DatabaseManager _open(String database, int keep) {
    final uri = Uri.parse(url);
    final [user, secret] = uri.userInfo.split(':');
    return DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(
            driver: 'mysql',
            host: uri.host,
            port: uri.port,
            database: database,
            username: user,
            password: Uri.decodeComponent(secret),
            options: {'pool': 1, 'statement_cache_size': keep},
          ),
        },
      ),
      drivers: {'mysql': MySqlDriver.fromConfig},
    );
  }

  Future<void> close() async {
    await other.unprepared(
      'DROP DATABASE IF EXISTS $database; '
      'DROP DATABASE IF EXISTS ${database}_2',
    );
    await app.closeAll();
    await other.closeAll();
  }

  Future<void> begin(List<String> tables) async {
    await _countPrepares();
    await app.closeAll();
    for (final sql in [
      'DROP DATABASE IF EXISTS {db}', 'DROP DATABASE IF EXISTS {db}_2', //
      'CREATE DATABASE {db}', 'CREATE DATABASE {db}_2', ...tables,
    ]) {
      await other.unprepared(_own(sql));
    }
    app = _open(database, keeps ? 32 : 1);
  }

  String _own(String sql) => sql.replaceAll('{db}', database);

  Future<void> _countPrepares() async {
    if (answers == 0) {
      return;
    }
    final rows = await app.select(
      "SHOW SESSION STATUS LIKE 'Com_stmt_prepare'",
    );
    prepares += int.parse('${rows.single['Value']}');
  }

  Future<List<String>> run(Step step) async {
    final seen = <String>[];
    await _do(step, seen);
    answers += seen.length;
    errors += seen.where((it) => it.startsWith('error')).length;
    return seen;
  }

  /// [answer] with 5, 5.0 and `'5.000'` as one: what a calculated column is
  /// (`id * ?`), a `BIGINT`, a `DOUBLE` or a `DECIMAL` with how many digits,
  /// MySQL takes from the first values of the prepared statement. Its value it
  /// takes from those of the run.
  static String _numbers(String answer) => answer.replaceAllMapped(
    RegExp(r"(')?(?:(?:int|double) )?(-?\d+)(?:\.(\d*?)0*)?(?![\d.e:-])(')?"),
    (it) => it[1] != it[4]
        ? it[0]!
        : it[3] == null || it[3]!.isEmpty
        ? it[2] == '-0'
              ? '0'
              : it[2]!
        : '${it[2]}.${it[3]}',
  );

  Future<void> _do(Step step, List<String> seen) async {
    Future<void> tell(Future<Object?> Function() work) async {
      if (!keeps) {
        // Takes the one place there is.
        await app.select('SELECT ? AS nothing', [1]);
      }
      try {
        final answer = shown(await work());
        seen.add(step is Run ? _numbers(answer) : answer);
      } catch (error) {
        seen.add(codeOf(error));
      }
    }

    switch (step) {
      case Run():
        for (var i = 0; i < step.times; i++) {
          await tell(
            () => step.sql.startsWith('SELECT')
                ? app.select(step.sql, step.values)
                : app.statement(step.sql, step.values),
          );
        }
      case Build():
        await tell(() => step.call(app));
      case Script():
        await tell(() async {
          await app.unprepared(_own(step.sql));
          return 'done';
        });
      case Block():
        try {
          await app.transaction(() async {
            for (final inner in step.steps) {
              await _do(inner, seen);
            }
            if (!step.commits) {
              throw _Undone();
            }
          });
          seen.add('committed');
        } on _Undone {
          seen.add('rolled back');
        } catch (error) {
          seen.add('ended: ${codeOf(error)}');
        }
      case Other():
        for (final (i, sql) in step.ways.indexed) {
          try {
            await other.unprepared(_own(sql));
            seen.add('way $i');
            return;
          } catch (error) {
            seen.add(codeOf(error));
          }
        }
      case Together() || Restart():
        throw UnsupportedError('$step');
    }
  }

  /// The columns that hold numbers or dates, or [all], as `table.column`.
  Future<Set<String>> countedColumns({bool all = false}) async => {
    for (final row in await other.select(
      "SELECT CONCAT(table_name, '.', column_name) AS name "
      'FROM information_schema.columns WHERE table_schema = ? AND '
      'data_type REGEXP ?',
      [database, if (all) '.' else 'int|decimal|float|double|date|time|year'],
    ))
      '${row['name']}',
  };

  Future<List<String>> contents() async {
    final all = <String>[];
    for (final database in [database, '${database}_2']) {
      for (final table in ['t0', 't1']) {
        final columns = [
          for (final row in await other.select(
            'SELECT column_name AS name FROM information_schema.columns '
            'WHERE table_schema = ? AND table_name = ? '
            'ORDER BY ordinal_position',
            [database, table],
          ))
            '${row['name']}',
        ];
        if (columns.isEmpty) {
          continue;
        }
        final values = [
          for (final name in columns)
            'HEX(CAST(`$name` AS BINARY)) AS `$name`, `$name` AS `${name}_`',
        ].join(', ');
        for (final row in await other.select(
          'SELECT $values FROM `$database`.`$table` ORDER BY id',
        )) {
          all.add('${database == this.database ? 1 : 2}.$table ${shown(row)}');
        }
      }
    }
    return all;
  }
}

/// The types of the columns, each with texts that it takes.
const Map<String, List<String>> _types = {
  'tinyint(1)': ['0', '1', '2', '-1'],
  'smallint': ['0', '1', '-1', '5', '361'],
  'int': ['0', '1', '-7', '5', '361', '2147483647'],
  'int unsigned': ['0', '1', '5', '361', '4294967295'],
  'bigint': ['0', '1', '5', '9007199254740993', '9223372036854775807'],
  'bigint unsigned': ['0', '5', '9007199254740993', '18446744073709551615'],
  'decimal(10,2)': ['0', '5', '1.10', '361'],
  'decimal(30,10)': ['0', '5', '1.10', '9007199254740993'],
  'float': ['0', '0.1', '5'],
  'double': ['0', '0.1', '5', '0.30000000000000004', '16777217'],
  'varchar(5)': ['', 'a', '0361', '5', 'ab  '],
  'varchar(40)': ['', 'a', 'A', '0361', '5', 'ab  ', '2026-01-02'],
  'varchar(40) collate utf8mb4_bin': ['', 'a', 'A', '0361', '5'],
  'varchar(40) character set latin1': ['', 'a', 'A', '0361', '5'],
  'text': ['', 'a', '0361', '5', 'ünï'],
  'char(6)': ['', 'a', '0361', '5'],
  'date': ['2026-01-02', '2026-01-03'],
  'datetime': ['2026-01-02 00:00:00', '2026-01-02 15:30:00'],
  'datetime(6)': ['2026-01-02 00:00:00', '2026-01-02 15:30:01.25'],
  'timestamp': ['2026-01-02 00:00:00', '2026-01-02 15:30:00'],
  'time': ['15:30:00', '00:00:00'],
  'year': ['2026', '1999'],
  'json': ['{"b": 1, "a": 2}', '[1, 2]', '5'],
  'varbinary(20)': ['a', '0361'],
  "enum('open','done')": ['open', 'done'],
  'bit(4)': ['5'],
};

final class _Steps {
  _Steps(int seed) : random = Random(seed);

  final Random random;
  final Map<String, String> types = {'t0.id': 'int', 't1.id': 'int'};
  int _id = 100;

  T of<T>(List<T> choices) => choices[random.nextInt(choices.length)];
  bool chance(int percent) => random.nextInt(100) < percent;

  String created(String name, {bool isKnown = false, int rows = 8}) {
    final own = {
      for (final c in ['a', 'b', 'c', 'd']) c: of(_types.keys.toList()),
    };
    if (isKnown) {
      own.forEach((c, type) => types['${name.split('.').last}.$c'] = type);
    }
    final values = [
      for (var i = 1; i <= rows; i++)
        "($i, ${own.values.map((type) => chance(12)
            ? 'NULL'
            : type.startsWith('bit')
            ? '5'
            : "'${of(_types[type]!)}'").join(', ')})",
    ];
    return 'CREATE TABLE $name (id int PRIMARY KEY, '
        '${own.entries.map((e) => '${e.key} ${e.value} NULL').join(', ')}); '
        'INSERT INTO $name VALUES ${values.join(', ')}';
  }

  Object? value(String table, String column) {
    final type = types['$table.$column'] ?? '';
    if (chance(25)) {
      final any = of(anyValues);
      final looks = _shape(any);
      // What MySQL makes of a text that is no number, or no date, beside a
      // column of one is not said either, nor of a number beside a date.
      final fits =
          any == null ||
          (RegExp('date|time').hasMatch(type)
              ? looks.startsWith('t') || any is DateTime
              : looks.isEmpty ||
                    RegExp('char|text|json|bin').hasMatch(type) ||
                    !'tx'.contains(looks[0]));
      return fits ? any : null;
    }
    final text = of(_types[types['$table.$column']] ?? const ['a']);
    // As an application gives it: a number as one, mostly.
    return chance(8)
        ? null
        : chance(70)
        ? int.tryParse(text) ?? double.tryParse(text) ?? text
        : text;
  }

  (String, List<Object? Function()>) text() {
    final t = of(const ['t0', 't1']);
    final u = t == 't0' ? 't1' : 't0';
    final [c, d, e] = [
      for (var i = 0; i < 3; i++) of(const ['a', 'b', 'c', 'd']),
    ];
    final op = of(const ['=', '<', '>', '<=', '>=', '<>', '<=>']);
    final sign = of(const ['+', '-', '*', '/', '||', '%']);
    // A number of a date is left out: MySQL gives `day - ?` as an integer at
    // first, and as a decimal when the same prepared statement runs again.
    final n = of([
      'id',
      for (final c in ['a', 'b', 'c', 'd'])
        if (RegExp('int|dec|double|float').hasMatch(types['$t.$c'] ?? '')) c,
    ]);
    // Nor is a number divided by a date, when the column is one by now.
    Object? nv() {
      final it = value(t, n);
      return it is DateTime || _shape(it).startsWith(RegExp('[tx]')) ? 5 : it;
    }

    Object? cv() => value(t, c);
    Object? dv() => value(t, d);
    Object? ev() => value(u, e);
    int id() => random.nextInt(10);
    int next() => chance(85) ? _id++ : id();
    final cast = of(const [
      'signed',
      'char',
      'decimal(10,2)',
      'datetime',
      'json',
      'binary',
    ]);
    return of([
      ('INSERT INTO $t (id, $c) VALUES (?, ?)', [next, cv]),
      if (c != d)
        (
          'INSERT INTO $t (id, $c, $d) VALUES (?, ?, ?), (?, ?, ?)',
          [next, cv, dv, next, cv, dv],
        ),
      (
        'INSERT INTO $t (id, $c) VALUES (?, ?) '
            'ON DUPLICATE KEY UPDATE $c = VALUES($c)',
        [id, cv],
      ),
      ('INSERT IGNORE INTO $t (id, $c) VALUES (?, ?)', [next, cv]),
      ('UPDATE $t SET $c = ? WHERE id = ?', [cv, id]),
      ('UPDATE $t SET $c = ? WHERE id = ?', [cv, id]),
      ('UPDATE $t SET $c = $n + ? WHERE id = ?', [nv, id]),
      ('UPDATE $t SET $c = COALESCE(?, $c) WHERE id = ?', [cv, id]),
      ('UPDATE $t SET $c = CASE WHEN $c $op ? THEN ? ELSE $c END', [cv, cv]),
      ('DELETE FROM $t WHERE $c $op ? AND id > ?', [cv, id]),
      for (var i = 0; i < 4; i++)
        ('SELECT id, $c FROM $t WHERE $c $op ? ORDER BY id', [cv]),
      ('SELECT * FROM $t WHERE $c $op ? ORDER BY id', [cv]),
      ('SELECT id, $d FROM $t WHERE $c IN (?, ?, ?) ORDER BY id', [cv, cv, cv]),
      ('SELECT id FROM $t WHERE $c BETWEEN ? AND ? ORDER BY id', [cv, cv]),
      (
        'SELECT id, $c FROM $t WHERE $c LIKE ? ORDER BY id',
        [
          () => of(['%', '5%', 'a%', 5]),
        ],
      ),
      ('SELECT id, $c FROM $t ORDER BY id LIMIT ? OFFSET ?', [id, id]),
      ('SELECT id, $n $sign ? AS v FROM $t ORDER BY id', [nv]),
      // Not `? / price`: how many digits it has MySQL decides anew, and
      // otherwise, when another process has changed the table.
      if (sign != '/') ('SELECT id, ? $sign $n AS v FROM $t ORDER BY id', [nv]),
      ('SELECT ? AS v', [cv]),
      ('SELECT CAST(? AS $cast) AS v', [cv]),
      ("SELECT ? = 'a' AS v, \"a\" AS w", [cv]),
      (
        'SELECT id, COALESCE(?, $c) AS v, GREATEST($c, ?) AS w FROM $t ORDER BY id',
        [cv, cv],
      ),
      (
        'SELECT id, CASE WHEN $c $op ? THEN ? ELSE $c END AS v FROM $t ORDER BY id',
        [cv, cv],
      ),
      (
        'SELECT COUNT(*) AS n, SUM($c) AS s, MAX($c) AS m FROM $t WHERE $d $op ?',
        [dv],
      ),
      (
        'SELECT $t.id, $u.id AS other FROM $t JOIN $u ON $t.id = $u.id '
            'WHERE $u.$e $op ? AND $t.$c $op ? ORDER BY $t.id',
        [ev, cv],
      ),
      (
        'SELECT id FROM $t WHERE $c IN (SELECT $e FROM $u WHERE id > ?) ORDER BY id',
        [id],
      ),
      ('SELECT id, $c FROM $t WHERE $c $op ? ORDER BY id FOR UPDATE', [cv]),
      (
        "SELECT id, $c->>'\$.b' AS v FROM $t WHERE $c->>'\$.b' = ? ORDER BY id",
        [cv],
      ),
      (
        'SELECT id, DATE($c) AS v FROM $t WHERE DATE($c) = ? ORDER BY id',
        [
          () => of(const ['2026-01-02', '2026-01-03', null]),
        ],
      ),
      ('SELECT id, CONCAT($c, ?) AS v FROM $t ORDER BY id', [cv]),
    ]);
  }

  final List<(String, List<Object? Function()>)> _known = [];

  Run run([int times = 0]) {
    if (_known.length < 5 || chance(15)) {
      _known.add(text());
      if (_known.length > 9) {
        _known.removeAt(random.nextInt(4));
      }
    }
    return runOf(of(_known), times);
  }

  Run runOf((String, List<Object? Function()>) text, [int times = 0]) {
    final values = [for (final value in text.$2) value()];
    return Run(
      '${text.$1} /* ${values.map(_shape).join()} */',
      values,
      times > 0
          ? times
          : chance(40)
          ? 2 + random.nextInt(3)
          : 1,
    );
  }

  /// MySQL gives a parameter the type that the first text looks like, and
  /// stays with it: after `'0.1'` the product with `'0'` is a `DECIMAL`, and
  /// alone an integer. So it is with every client that prepares, and a text of
  /// each look has a statement of its own here.
  static String _shape(Object? value) => switch (value) {
    String() || Map<String, Object?>() => switch ('$value') {
      // With its length, its sign and its blanks: how many digits a quotient
      // has comes from the first one too.
      final text when RegExp(r'^\s*[-+]?\d+\s*$').hasMatch(text) =>
        'i${text.length}${text.trim() == text ? '' : '_'}'
            '${text.trim().startsWith(RegExp('[-+]')) ? '-' : ''}',
      final text when double.tryParse(text)?.isFinite ?? false =>
        text.contains('e') ? 'e' : 'd${text.split('.').last.length}',
      // No day of the calendar.
      '2026-02-30' => 'x',
      final text when text.startsWith('20') => 't${text.length}',
      _ => 'x',
    },
    _ => '',
  };

  List<String> change() {
    final t = of(const ['t0', 't1']);
    final c = of(const ['a', 'b', 'c', 'd']);
    final type = of(_types.keys.toList());
    return of<List<String> Function()>([
      for (var i = 0; i < 5; i++)
        () {
          types['$t.$c'] = type;
          return [
            'ALTER TABLE {db}.$t MODIFY $c $type NULL',
            'UPDATE {db}.$t SET $c = NULL; '
                'ALTER TABLE {db}.$t MODIFY $c $type NULL',
          ];
        },
      () => [
        'ALTER TABLE {db}.$t ADD ${of(const ['e', 'f'])} $type NULL',
      ],
      () => [
        'ALTER TABLE {db}.$t DROP ${of(const ['e', 'f'])}',
      ],
      () {
        final d = c == 'a' ? 'b' : 'a';
        final was = types['$t.$c']!;
        types['$t.$c'] = types['$t.$d']!;
        types['$t.$d'] = was;
        return [
          'ALTER TABLE {db}.$t RENAME COLUMN $c TO x, '
              'RENAME COLUMN $d TO $c, RENAME COLUMN x TO $d',
        ];
      },
      () => ['DROP TABLE {db}.$t; ${created('{db}.$t', isKnown: true)}'],
      () => ['CREATE INDEX i${random.nextInt(99)} ON {db}.$t ($c)'],
    ])();
  }

  Step session() => Script(
    of(const [
      'USE {db}_2', 'USE {db}', 'USE `{db}_2`', 'use {db}', //
      "SET SESSION sql_mode = CONCAT(@@sql_mode, ',PIPES_AS_CONCAT')",
      "SET SESSION sql_mode = CONCAT(@@sql_mode, ',ANSI_QUOTES')",
      "SET SESSION sql_mode = ''",
      'SET SESSION sql_mode = DEFAULT',
      'SET NAMES utf8mb4 COLLATE utf8mb4_bin',
      'SET NAMES utf8mb4',
      "SET time_zone = '+08:00'",
      "SET time_zone = '+00:00'",
      'CREATE TEMPORARY TABLE t0 (id int PRIMARY KEY, a varchar(9), b int, '
          'c date, d double)',
      'DROP TEMPORARY TABLE IF EXISTS t0',
    ]),
  );

  Step build() {
    final t = of(const ['t0', 't1']);
    final [c, d] = [
      for (var i = 0; i < 2; i++) of(const ['a', 'b', 'c', 'd']),
    ];
    // A text only for a text ([_shape]).
    Object? fit(String column) {
      final it = value(t, column);
      final isText = RegExp('char|text').hasMatch(types['$t.$column'] ?? '');
      return isText || it is! String && it is! Map ? it : null;
    }

    final (first, second, third) = (fit(c), fit(c), fit(d));
    final id = random.nextInt(10);
    final (a, b) = (_id++, _id++);
    final all = '$t $c $d $id $a ${[first, second, third].map(shown)}';
    return of([
      Build(
        'insert $all',
        (db) => db.table(t).insert([
          {'id': a, c: first, d: third},
          {'id': b, c: second, d: third},
        ]),
      ),
      Build(
        'upsert $all',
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
        'whereIn $all',
        (db) => db.table(t).whereIn(c, [first, second]).orderBy('id').get(),
      ),
      Build(
        'updateOrInsert $all',
        (db) => db.table(t).updateOrInsert({'id': id}, {c: first}),
      ),
      Build(
        'update $all',
        (db) => db.table(t).where(c, first).update({d: third}),
      ),
      Build(
        'increment $all',
        (db) => db.table(t).where('id', id).increment(c, 2),
      ),
      Build('count $all', (db) => db.table(t).where(c, first).count()),
    ]);
  }

  /// The tables, and [length] steps or a few more.
  (List<String>, List<Step>) all(int length) {
    final tables = [
      created('{db}.t0', isKnown: true),
      created('{db}.t1', isKnown: true),
      created('{db}_2.t0'),
      created('{db}_2.t1'),
    ];
    final steps = <Step>[];
    while (steps.length < length) {
      switch (random.nextInt(100)) {
        case < 45:
          steps.add(run());
        case < 60:
          // A kept one, a change under it, and the same one again.
          final it = text();
          steps
            ..add(runOf(it, 2))
            ..add(chance(70) ? Other(change()) : session());
          final again = [runOf(it, 1), runOf(it, 2)];
          steps.addAll(
            chance(60) ? again : [Block(again, commits: chance(60))],
          );
        case < 75:
          steps.add(
            Block([
              for (var i = 1 + random.nextInt(5); i > 0; i--)
                chance(75) ? run() : build(),
              if (chance(20))
                Block([run(), build(), run()], commits: chance(50)),
              if (chance(30)) run(),
            ], commits: chance(65)),
          );
        case < 84:
          steps.add(build());
        case < 92:
          steps.add(Other(change()));
        case < 96:
          // The way that empties the column first: [types] is what it is then.
          steps.add(Script(change().last));
        default:
          steps.add(session());
      }
    }
    return (tables, steps);
  }
}
