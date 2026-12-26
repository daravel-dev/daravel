import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Random bodies of nested `DB.transaction`s with savepoints, errors, COMMITs
/// and ROLLBACKs of the application between them, on each manager of [open]:
/// how the call ended, the rows, the callbacks after a commit and after a
/// rollback and how often the body ran must be what [Paper] says.
///
/// The same seeds each time. `DARAVEL_SAVEPOINTS_SECONDS` runs others for that
/// long, `DARAVEL_SAVEPOINTS_SEED` is the first of them, else one at random.
void savepointWalks(
  Map<String, DatabaseManager Function()> open, {
  required SqlDialect dialect,
}) {
  final environment = Platform.environment;
  final seconds =
      int.tryParse(environment['DARAVEL_SAVEPOINTS_SECONDS'] ?? '') ?? 0;
  final first = int.tryParse(environment['DARAVEL_SAVEPOINTS_SEED'] ?? '');
  final from = first ?? (seconds > 0 ? Random().nextInt(1 << 30) : 0);
  // Runs beside this one use the same database.
  final table = 'savepoint_walks_${pid}_${Random().nextInt(1 << 30)}';

  late Map<String, DatabaseManager> managers;
  setUpAll(() async {
    managers = {
      for (final MapEntry(:key, :value) in open.entries) key: value(),
    };
    await managers.values.first.unprepared(
      'CREATE TABLE $table (n INT PRIMARY KEY)',
    );
    await managers.values.first.table(table).insert({'n': 0});
  });
  tearDownAll(() async {
    await managers.values.first.unprepared(
      'DROP TABLE IF EXISTS $table, ${table}_more',
    );
    for (final db in managers.values) {
      await db.closeAll();
    }
  });

  for (final ends in [
    Ends.none,
    Ends.sql,
    if (dialect.isMySqlFamily) Ends.create,
  ]) {
    test(
      'nested transactions with savepoints of the application${ends.also}',
      () async {
        /// What differs in [walk], null if nothing does.
        Future<String?> difference(Walk walk) async {
          final expected = Paper(walk, dialect).result;
          final got = {
            for (final MapEntry(:key, :value) in managers.entries)
              key: await walk.on(value, table, dialect),
          };
          return got.values.every((one) => one == expected)
              ? null
              : [
                  '  expected: $expected',
                  for (final MapEntry(:key, :value) in got.entries)
                    '  $key: $value',
                ].join('\n');
        }

        final faults = <String>[];
        final outcomes = <String, int>{};
        final watch = Stopwatch()..start();
        for (
          var seed = from;
          faults.length < 5 &&
              (seconds == 0
                  ? seed < from + 300
                  : watch.elapsed.inSeconds < seconds);
          seed++
        ) {
          final walk = Walk.drawn(seed, ends);
          final end = Paper(walk, dialect).result.split(' ').first;
          outcomes[end] = (outcomes[end] ?? 0) + 1;
          if (await difference(walk) == null) {
            continue;
          }
          final fewest = await walk.shrunk(
            (one) async => await difference(one) != null,
          );
          faults.add(
            'DARAVEL_SAVEPOINTS_SEED=$seed\n  all: $walk\n  fewest: $fewest\n'
            '${await difference(fewest) ?? '  (only now and then)'}',
          );
        }
        if (seconds > 0) {
          print('$outcomes');
        }
        expect(faults, isEmpty, reason: faults.join('\n\n'));
        for (final end in [
          'done',
          'stop',
          'error',
          if (ends == Ends.sql) 'ended',
        ]) {
          expect(outcomes[end], greaterThan(5), reason: '$end: $outcomes');
        }
      },
      timeout: Timeout(Duration(seconds: seconds * 2 + 300)),
    );
  }
}

/// How the bodies of a test end their transaction before they return.
enum Ends {
  none(''),
  sql(', which also ends the transaction itself'),

  /// By a `CREATE` too, at which MySQL and MariaDB commit.
  create(', which also creates tables');

  const Ends(this.also);
  final String also;
}

/// One thing a body does.
sealed class Step {
  const Step();
}

/// Inserts [n]. The row 0 is there: that one is refused.
final class Insert extends Step {
  const Insert(this.n, {this.isCaught = false});
  final int n;
  final bool isCaught;

  @override
  String toString() => 'insert $n${isCaught ? ' caught' : ''}';
}

/// A deadlock, as the server tells it, in the first [runs] runs of the body.
final class Deadlock extends Step {
  const Deadlock(this.runs);
  final int runs;

  @override
  String toString() => 'deadlock x$runs';
}

enum Verb { set, back, release }

/// A savepoint of the application, by one of the ways to write it.
final class Savepoint extends Step {
  const Savepoint(this.verb, this.name, this.spelling, {this.isCaught = false});
  final Verb verb;
  final String name;
  final int spelling;
  final bool isCaught;

  static const spellings = 5;

  bool get isScript => spelling == 3 && verb != Verb.set;

  String get sql => switch ((verb, spelling)) {
    (Verb.set, _) => 'SAVEPOINT $name',
    (Verb.back, 0) => 'ROLLBACK TO SAVEPOINT $name',
    (Verb.back, 1) => 'rollback work to $name',
    (Verb.back, 2) => '/* x */ ROLLBACK TO $name -- y',
    (Verb.back, 3) => 'SELECT 1; ROLLBACK TO $name',
    (Verb.back, _) => 'ROLLBACK TO SAVEPOINT $name /* daravel_sp_2 */',
    (Verb.release, 1) => 'release savepoint $name',
    (Verb.release, 2) => '/* x */ RELEASE SAVEPOINT $name -- y',
    (Verb.release, 3) => 'RELEASE SAVEPOINT $name; SELECT 1',
    (Verb.release, 4) => 'RELEASE SAVEPOINT $name /* daravel_sp_2 */',
    (Verb.release, _) => 'RELEASE SAVEPOINT $name',
  };

  @override
  String toString() => '"$sql"${isCaught ? ' caught' : ''}';
}

/// Ends the transaction, and may begin another.
final class End extends Step {
  const End(this.sql);
  final String sql;

  /// Those with a transaction after them. A `COMMIT` or `ROLLBACK` alone is
  /// drawn as the last step only: a write after one is refused, but not by
  /// `DB_PGSQL_CLIENT=package`, which has it saved on its own.
  static const goingOn = [
    'COMMIT AND CHAIN',
    'ROLLBACK AND CHAIN',
    'COMMIT; BEGIN',
    'ROLLBACK; BEGIN',
  ];

  bool get isCommit => sql.startsWith('COMMIT');
  bool get isLast => sql == 'COMMIT' || sql == 'ROLLBACK';

  @override
  String toString() => '"$sql"';
}

/// Makes a table that is there already. MySQL and MariaDB commit all the same,
/// and until the next `DB.transaction` every statement is saved at once.
final class Create extends Step {
  const Create();

  @override
  String toString() => 'create';
}

/// A `DB.transaction` in the one around it. [n] is what its callbacks tell.
final class Nested extends Step {
  const Nested(
    this.n,
    this.steps, {
    required this.isCaught,
    required this.throws,
  });
  final int n;
  final List<Step> steps;
  final bool isCaught;
  final bool throws;

  Nested having(List<Step> steps) =>
      Nested(n, steps, isCaught: isCaught, throws: throws);

  @override
  String toString() =>
      'transaction $n (${[...steps, if (throws) 'throw'].join(', ')})'
      '${isCaught ? ' caught' : ''}';
}

final class Stop implements Exception {
  const Stop();
}

/// The body of one `DB.transaction`.
final class Walk {
  const Walk(this.steps, {required this.attempts, required this.throws});

  factory Walk.drawn(int seed, Ends ends) {
    final random = Random(seed);
    var last = 0;
    final set = <String>[];
    Step savepoint(Verb verb, int depth) {
      // Mostly one that was set, for the server to have it, or that of a
      // DB.transaction.
      final name = switch (random.nextInt(12)) {
        0 => 'abc'[random.nextInt(3)],
        1 when depth > 1 => 'daravel_sp_${2 + random.nextInt(depth - 1)}',
        _ when verb == Verb.set || set.isEmpty => 'abc'[random.nextInt(3)],
        _ => set[random.nextInt(set.length)],
      };
      if (verb == Verb.set || set.isEmpty) {
        set.add(name);
        return Savepoint(Verb.set, name, 0);
      }
      return Savepoint(
        verb,
        name,
        random.nextInt(Savepoint.spellings),
        isCaught: random.nextInt(4) == 0,
      );
    }

    List<Step> steps(int depth) => [
      for (var left = 1 + random.nextInt(5); left > 0; left--)
        switch (random.nextInt(ends == Ends.none ? 31 : 34)) {
          < 8 => Insert(++last),
          8 => Insert(0, isCaught: random.nextInt(3) > 0),
          9 => Deadlock(1 + random.nextInt(3)),
          < 14 => savepoint(Verb.set, depth),
          < 19 => savepoint(Verb.back, depth),
          < 22 => savepoint(Verb.release, depth),
          < 31 when depth < 4 => Nested(
            ++last,
            steps(depth + 1),
            isCaught: random.nextBool(),
            throws: random.nextInt(4) == 0,
          ),
          < 31 => Insert(++last),
          _ when ends == Ends.create && random.nextInt(4) > 0 => const Create(),
          _ => End(End.goingOn[random.nextInt(End.goingOn.length)]),
        },
    ];
    return Walk(
      [
        ...steps(1),
        if (ends == Ends.sql && random.nextInt(8) == 0)
          End(random.nextBool() ? 'COMMIT' : 'ROLLBACK'),
      ],
      attempts: random.nextInt(3) == 0 ? 1 : 3,
      throws: random.nextInt(8) == 0,
    );
  }

  final List<Step> steps;
  final int attempts;
  final bool throws;

  /// The statement of [Create], for the tests of [table].
  static String create(String table) =>
      'CREATE TABLE IF NOT EXISTS ${table}_more (n INT)';

  /// How it went on [db]: how the call ended, what is in [table], and what the
  /// callbacks told.
  Future<String> on(
    DatabaseManager db,
    String table,
    SqlDialect dialect,
  ) async {
    await db.table(table).where('n', '>', 0).delete();
    final isPostgres = dialect == SqlDialect.postgres;
    final heard = <int>[];
    final undone = <int>[];
    var runs = 0;

    Future<void> maybe(bool isCaught, Future<void> Function() step) async {
      try {
        await step();
      } on Object {
        if (!isCaught) {
          rethrow;
        }
      }
    }

    Future<void> run(List<Step> steps) async {
      for (final step in steps) {
        switch (step) {
          case Insert(:final n, :final isCaught):
            await maybe(isCaught, () => db.table(table).insert({'n': n}));
          case Deadlock(runs: final until):
            if (runs <= until) {
              await db.statement(
                isPostgres
                    ? r"DO $$ BEGIN RAISE EXCEPTION 'drawn' "
                          r"USING ERRCODE = '40P01'; END $$"
                    : "SIGNAL SQLSTATE '40001' SET MYSQL_ERRNO = 1213, "
                          "MESSAGE_TEXT = 'drawn'",
              );
            }
          case Savepoint(:final sql, :final isCaught, :final isScript):
            await maybe(
              isCaught,
              () => isScript ? db.unprepared(sql) : db.statement(sql),
            );
          case End(:final sql):
            await db.unprepared(sql);
          case Create():
            await db.statement(create(table));
          case Nested(:final n, :final steps, :final isCaught, :final throws):
            await maybe(
              isCaught,
              () => db.transaction(() async {
                await db.afterCommit(() => heard.add(n));
                db.afterRollback(() => undone.add(n));
                await run(steps);
                if (throws) {
                  throw const Stop();
                }
              }),
            );
        }
      }
    }

    String end;
    try {
      await db.transaction(() async {
        runs++;
        await run(steps);
        if (throws) {
          throw const Stop();
        }
      }, attempts: attempts);
      end = 'done';
    } on Object catch (error) {
      end = error is Stop
          ? 'stop'
          : '$error'.contains('ended the transaction itself')
          ? 'ended'
          : 'error';
    }
    final rows = [
      for (final row in await db.table(table).where('n', '>', 0).get())
        row['n']! as int,
    ];
    return told(end, rows, heard, undone, runs);
  }

  static String told(
    String end,
    List<int> rows,
    List<int> heard,
    List<int> undone,
    int runs,
  ) =>
      '$end rows=${rows..sort()} committed=${heard..sort()} '
      'rolled back=${undone..sort()} runs=$runs';

  /// With as few steps as still make [fails] true.
  Future<Walk> shrunk(Future<bool> Function(Walk walk) fails) async {
    var walk = this;
    for (var isSmaller = true; isSmaller;) {
      isSmaller = false;
      for (final one in walk._smaller()) {
        if (await fails(one)) {
          walk = one;
          isSmaller = true;
          break;
        }
      }
    }
    return walk;
  }

  Iterable<Walk> _smaller() sync* {
    if (attempts > 1) {
      yield Walk(steps, attempts: 1, throws: throws);
    }
    if (throws) {
      yield Walk(steps, attempts: attempts, throws: false);
    }
    for (final fewer in _fewer(steps)) {
      yield Walk(fewer, attempts: attempts, throws: throws);
    }
  }

  static Iterable<List<Step>> _fewer(List<Step> steps) sync* {
    for (final (i, step) in steps.indexed) {
      final before = steps.sublist(0, i);
      final after = steps.sublist(i + 1);
      yield [...before, ...after];
      if (step is Nested) {
        for (final inner in _fewer(step.steps)) {
          yield [...before, step.having(inner), ...after];
        }
      }
    }
  }

  @override
  String toString() =>
      [...steps, if (throws) 'throw'].join(', ') +
      (attempts > 1 ? ' [attempts: $attempts]' : '');
}

/// What a [Walk] has to do, from the manual of the server and the guide of
/// `DB.transaction` ("Ending a transaction with SQL", "Retrying
/// transactions"), and not from what a client does.
final class Paper {
  Paper(this.walk, SqlDialect dialect)
    : _isPostgres = dialect == SqlDialect.postgres;

  final Walk walk;
  final bool _isPostgres;

  late final String result = _run();

  // The server: the rows that are saved, those of the open transaction, and
  // its savepoints with the rows there were when they were set. With none open
  // MySQL and MariaDB save each row at once and forget each savepoint.
  final List<int> _saved = [];
  final List<int> _rows = [];
  final List<(String, int)> _savepoints = [];
  bool _isOpen = false;

  /// PostgreSQL refuses everything after an error, until a rollback.
  bool _isFailed = false;

  /// MySQL and MariaDB have rolled it back at a deadlock.
  bool _isLost = false;

  /// The last end by SQL of the body: whether it saved what was open.
  bool? _hasSaved;

  /// After a `CREATE` a `DB.transaction` begins a transaction again, and those
  /// whose savepoints went with the commit have nothing to release. Not once
  /// the body has sent what may have ended the transaction in another way.
  final Set<String> _own = {};
  final Set<String> _committed = {};
  bool _isUnclear = false;

  /// Whether the last answer in the open transaction was an error, which does
  /// not tell whether the server rolled back at it; a duplicate row is known
  /// to roll nothing back. When a `CREATE` commits then, nobody knows what, and
  /// the driver begins no transaction again.
  bool _isInDoubt = false;

  int _runs = 0;
  final List<int> _heard = [];
  final List<int> _undone = [];

  String _run() {
    while (true) {
      _runs++;
      _rows.clear();
      _savepoints.clear();
      _own.clear();
      _committed.clear();
      _isUnclear = _isInDoubt = false;
      _isOpen = true;
      _isFailed = false;
      _isLost = false;
      final level = _Level();
      String end;
      try {
        _body(walk.steps, walk.throws, level, 1);
        if (_hasSaved == false) {
          throw const _Refused('ended');
        }
        _ask(); // The COMMIT.
        _saved.addAll(_rows);
        _heard.addAll(level.callbacks);
        end = 'done';
      } on Stop {
        end = 'stop';
      } on _Refused catch (error) {
        if (error.mayRunAgain && _hasSaved == null && _runs < walk.attempts) {
          _undone.addAll(level.callbacks);
          continue;
        }
        end = error.end;
      }
      if (end != 'done') {
        _undone.addAll(level.callbacks);
      }
      return Walk.told(end, _saved, _heard, _undone, _runs);
    }
  }

  void _body(List<Step> steps, bool throws, _Level level, int depth) {
    for (final step in steps) {
      if (step case Deadlock(:final runs) when _runs > runs) {
        continue; // Nothing is sent.
      }
      try {
        // A level whose savepoint could not be gone back to takes nothing.
        level.ensureOpen();
        switch (step) {
          case Insert(:final n):
            _ask();
            if (n == 0) {
              _refuse(isDuplicate: true);
            }
            (_isOpen ? _rows : _saved).add(n);
            _isInDoubt = false;
          case Deadlock():
            _ask();
            _deadlock();
          case Create():
            _ask();
            _commit();
            _isUnclear = _isUnclear || _isInDoubt;
            _isOpen = false;
          case Savepoint(:final verb, :final name, :final isScript):
            _isUnclear = _isUnclear || isScript || verb == Verb.back;
            if (isScript && verb == Verb.back) {
              _ask(); // The SELECT in front of it.
            }
            switch (verb) {
              case Verb.set:
                _set(name);
              case Verb.back:
                _back(name);
              case Verb.release:
                _release(name);
            }
          case End():
            _end(step);
          case Nested():
            _nested(step, level, depth + 1);
        }
      } on Object {
        final isCaught = switch (step) {
          Insert(:final isCaught) ||
          Savepoint(:final isCaught) ||
          Nested(:final isCaught) => isCaught,
          Deadlock() || End() || Create() => false,
        };
        if (!isCaught) {
          rethrow;
        }
      }
    }
    if (throws) {
      throw const Stop();
    }
    level.ensureOpen();
  }

  void _nested(Nested step, _Level parent, int depth) {
    final name = 'daravel_sp_$depth';
    try {
      if (!_isOpen && !_isUnclear) {
        _committed.addAll(_own);
        _isOpen = true;
      }
      _set(name);
      _own.add(name);
      _committed.remove(name);
    } on _Refused catch (error) {
      if (_isPostgres) {
        parent.failure = error;
      }
      rethrow;
    }
    final level = _Level()..callbacks.add(step.n);
    try {
      _body(step.steps, step.throws, level, depth);
      _ensureNoDeadlock();
      if (!_isOpen) {
        _committed.addAll(_own);
      }
      if (_isUnclear || !_committed.remove(name)) {
        _release(name);
      }
      _isInDoubt = false; // It asks, where there is nothing to release.
    } on Object {
      _undone.addAll(level.callbacks);
      try {
        _back(name);
      } on _Refused catch (error) {
        parent.failure = error;
      }
      rethrow;
    }
    parent.callbacks.addAll(level.callbacks);
  }

  void _ask() {
    _ensureNoDeadlock();
    if (_isFailed) {
      throw const _Refused('error');
    }
  }

  /// PostgreSQL goes back to a savepoint after one. MySQL and MariaDB have
  /// rolled the whole transaction back: a body that catches it runs again too.
  Never _deadlock() {
    _isLost = !_isPostgres;
    _refuse(mayRunAgain: true);
  }

  void _ensureNoDeadlock() {
    if (_isLost) {
      throw const _Refused('error', mayRunAgain: true);
    }
  }

  Never _refuse({bool mayRunAgain = false, bool isDuplicate = false}) {
    _isFailed = _isPostgres;
    if (_isOpen && !isDuplicate) {
      _isInDoubt = true;
    }
    throw _Refused('error', mayRunAgain: mayRunAgain);
  }

  void _set(String name) {
    _ask();
    if (!_isPostgres) {
      // One of the same name is replaced there, and hidden on PostgreSQL.
      _savepoints.removeWhere((one) => one.$1 == name);
    }
    if (_isOpen) {
      _savepoints.add((name, _rows.length));
    }
    _isInDoubt = false;
  }

  int _find(String name) {
    final at = _savepoints.lastIndexWhere((one) => one.$1 == name);
    return at < 0 ? _refuse() : at;
  }

  void _back(String name) {
    _ensureNoDeadlock();
    final at = _find(name);
    _rows.length = _savepoints[at].$2;
    _savepoints.length = at + 1;
    _isFailed = _isInDoubt = false;
  }

  void _release(String name) {
    _ask();
    _savepoints.length = _find(name);
    _isInDoubt = false;
  }

  void _end(End step) {
    _isUnclear = true;
    // A COMMIT after an error is a ROLLBACK on PostgreSQL.
    if (step.isCommit && !_isFailed) {
      _commit();
    } else {
      _hasSaved = false;
      _rows.clear();
      _savepoints.clear();
    }
    _isFailed = _isInDoubt = false;
    _isOpen = !step.isLast;
  }

  void _commit() {
    _hasSaved = true;
    _saved.addAll(_rows);
    _rows.clear();
    _savepoints.clear();
  }
}

final class _Level {
  final List<int> callbacks = [];

  /// Why the savepoint of a transaction in it could not be gone back to.
  _Refused? failure;

  void ensureOpen() {
    if (failure case final failure?) {
      throw failure;
    }
  }
}

final class _Refused implements Exception {
  const _Refused(this.end, {this.mayRunAgain = false});
  final String end;
  final bool mayRunAgain;
}
