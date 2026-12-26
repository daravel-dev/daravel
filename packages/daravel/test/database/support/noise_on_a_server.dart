import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/query/sql_effect.dart';
import 'package:daravel/src/database/query/transaction_effect.dart';
import 'package:test/test.dart';

import 'sql_noise.dart';

/// What a server has run of a script, by its own account.
final class Ran {
  const Ran(
    this.all, {
    required this.hasFailed,
    required this.writes,
    this.empty = 0,
  });

  /// Of a script that the server does not tell enough about.
  const Ran.unheard() : this(const [], hasFailed: true, writes: false);

  /// What each statement was that it has answered well.
  final List<EndStepKind> all;

  /// Whether it has refused one behind them, or the whole.
  final bool hasFailed;

  /// Whether one of them writes something but the end of a transaction.
  final bool writes;

  /// How many of them are nothing but comments, which MySQL answers as well.
  final int empty;

  @override
  String toString() =>
      '${all.map((kind) => kind.name).join(' ')}${hasFailed ? ' !' : ''}';
}

/// Runs random scripts ([SqlNoise]) in a `DB.transaction` of [db], and has what
/// the reader of SQL makes of each compared with what the server says that it
/// ran ([hears]). And with how the call ended: what the script has rolled back
/// at last must never be told as saved, nor what it has saved as lost.
///
/// The same scripts each time. `DARAVEL_SQL_NOISE_SECONDS` draws others for that
/// long, `DARAVEL_SQL_NOISE_SEED` is the first of them, else one at random.
/// [tellsEach] is false for a client that hears nothing of the state between
/// two statements of a script.
Future<void> noiseOnAServer(
  DatabaseManager db, {
  required Future<Ran> Function(Future<void> Function() script) hears,
  bool tellsEach = true,
  int scripts = 1200,
}) async {
  final environment = Platform.environment;
  final seconds = int.tryParse(environment['DARAVEL_SQL_NOISE_SECONDS'] ?? '');
  final from =
      int.tryParse(environment['DARAVEL_SQL_NOISE_SEED'] ?? '') ??
      (seconds == null ? 0 : Random().nextInt(1 << 30));
  final dialect = db.dialectOf();
  final table = 'noise_${pid}_${Random().nextInt(1 << 30)}';
  for (final name in [table, '${table}_y']) {
    await db.unprepared('CREATE TABLE $name (n INT)');
  }
  addTearDown(() async {
    // That with the rules, which are about both, goes first.
    for (final name in ['${table}_y', table]) {
      await db.unprepared('DROP TABLE $name');
    }
  });

  var row = 0;
  Future<(String?, Ran)> run(String sql) async {
    Ran? heard;
    var runs = 0;
    Object? error;
    row--;
    try {
      await db.transaction(() async {
        runs++;
        await db.table(table).insert({'n': row});
        heard = await hears(() async {
          try {
            await db.unprepared(sql);
          } on Object {
            // That the script is refused is no matter here.
          }
        });
      }, attempts: 2);
    } on Object catch (thrown) {
      if (heard == null) {
        rethrow;
      }
      error = thrown;
    }
    final ran = heard!;
    final fault =
        _read(sql, dialect, ran) ??
        _told(sql, dialect, ran, error, tellsEach: tellsEach) ??
        (runs == 1 ? null : 'run again: $runs times');
    if (fault != null || ran.hasFailed) {
      return (fault, ran);
    }
    final end = ran.all.where((kind) => _ends(kind, dialect)).firstOrNull;
    final isThere = await db.table(table).where('n', row).count() == 1;
    return isThere == (end == null ? error == null : !_rollsBack(end))
        ? (null, ran)
        : ('the row before it: is there: $isThere, and it ran $ran', ran);
  }

  final watch = Stopwatch()..start();
  final faults = <String, String>{};
  var accepted = 0;
  var seed = from;
  for (
    ;
    faults.length < 25 &&
        (seconds == null
            ? seed < from + scripts
            : watch.elapsed.inSeconds < seconds);
    seed++
  ) {
    final parts = SqlNoise(Random(seed), dialect, table: table).script();
    final (fault, ran) = await run(parts.join());
    accepted += ran.hasFailed ? 0 : 1;
    if (fault == null) {
      continue;
    }
    final kind = fault.split(':').first;
    final short = (await _shortest(parts, (some) async {
      final (fault, now) = await run(some.join());
      return now.hasFailed == ran.hasFailed &&
          (fault?.startsWith(kind) ?? false);
    })).join();
    faults['$kind ${short.replaceAll(RegExp(r'\d+'), '1')}'] =
        'seed $seed: ${(await run(short)).$1}\n    '
        '${short.replaceAll(table, 't').replaceAll('\n', r'\n').replaceAll('\r', r'\r')}';
  }
  if (seconds != null) {
    print('$accepted of ${seed - from} scripts from seed $from were run');
  }
  expect(faults, isEmpty, reason: '\n${faults.values.join('\n\n')}');
  // Most of them have to be right SQL, or nothing is seen.
  expect(accepted, greaterThan((seed - from) ~/ 3));
}

/// What the reader has wrong of [sql]; null when nothing.
String? _read(String sql, SqlDialect dialect, Ran ran) {
  final steps = SqlEffect.endSteps(sql, dialect, isScript: true);
  final read = [for (final step in steps.all.take(steps.read)) step.kind];
  final known = min(read.length, ran.all.length);
  for (var i = 0; i < known; i++) {
    if (read[i] != ran.all[i]) {
      return 'read as: ${read[i].name} at $i, and it ran $ran';
    }
  }
  if (read.length < ran.all.length) {
    if (steps.rest == null) {
      return 'taken apart: into ${read.length} statements, and it ran $ran';
    }
    if (!mayGiveUp(sql, dialect)) {
      return 'given up: at <${steps.rest}>, and it ran $ran';
    }
    final last = steps.all.last.kind;
    if (last != EndStepKind.mayEnd &&
        ran.all.skip(read.length).any(_rollsBack)) {
      return 'the rest: is told as ${last.name}, and it ran $ran';
    }
  }
  if (ran.hasFailed) {
    return null;
  }
  if (steps.rest == null && read.length > ran.all.length) {
    return 'taken apart: into ${read.length} statements, and it ran $ran';
  }
  // What else is asked of the text. Each may be wrong on one side only.
  final isOne = ran.all.length - ran.empty == 1;
  final saves = ran.all.any(_saves);
  if (SqlEffect.onlyReads(sql, dialect) && (!isOne || ran.writes)) {
    return 'only reads: it does not, it ran $ran';
  }
  if (SqlEffect.isAllOrNothing(sql, dialect) && !isOne) {
    return 'all or nothing: it ran $ran';
  }
  if (SqlEffect.leavesTransactionOpen(sql, dialect) && saves) {
    return 'leaves it open: it ran $ran';
  }
  if (!SqlEffect.saves(sql, dialect) && ran.writes) {
    return 'saves nothing: it writes, it ran $ran';
  }
  if (!SqlEffect.failsInPart(sql, dialect) &&
      !isOne &&
      (dialect.isMySqlFamily || saves)) {
    return 'fails as one: it ran $ran';
  }
  if (ran.all.any((kind) => _saves(kind) || _rollsBack(kind)) &&
      SqlEffect.onTransaction(sql, dialect, isScript: true) ==
          TransactionEffect.none) {
    return 'ends nothing: it ran $ran';
  }
  return null;
}

/// What is wrong of how the call has ended, with [error] or without.
String? _told(
  String sql,
  SqlDialect dialect,
  Ran ran,
  Object? error, {
  required bool tellsEach,
}) {
  final isMySql = dialect.isMySqlFamily;
  final isUnread = mayGiveUp(sql, dialect);
  var isOpen = true;
  EndStepKind? last;
  for (final kind in ran.all) {
    if (_ends(kind, dialect) &&
        // With nothing open there is nothing to undo on MySQL, nor to be told.
        (isOpen || _rollsBack(kind) && !(isMySql && isUnread))) {
      last = kind;
    }
    isOpen = switch (kind) {
      EndStepKind.saves || EndStepKind.rollsBack => false,
      EndStepKind.changesSchema => false,
      EndStepKind.none || EndStepKind.goesBack => isOpen,
      _ => true,
    };
  }
  final isLost = last != null && _rollsBack(last);
  final said = '${error ?? 'done'}'.split('\n').first;
  if (error == null && isLost) {
    return 'LOST WORK IS TOLD AS SAVED: it ran $ran';
  }
  if (error == null && ran.hasFailed && dialect == SqlDialect.postgres) {
    return 'A FAILED SCRIPT IS TOLD AS SAVED: it ran $ran';
  }
  // PostgreSQL has one tag for a ROLLBACK, for one that begins the next and for
  // one to a savepoint, and MySQL says that nothing is open, but not how it
  // ended: there the text has to.
  final isUnsaid =
      !tellsEach ||
      (isMySql
          ? RegExp('rollback|call|execute', caseSensitive: false).hasMatch(sql)
          : ran.all.contains(EndStepKind.goesBack) ||
                ran.all.contains(EndStepKind.rollsBackAndBegins));
  if (error != null && !isLost && !ran.hasFailed && !(isUnsaid && isUnread)) {
    return 'saved work is told as lost: it ran $ran; $said';
  }
  return null;
}

bool _saves(EndStepKind kind) => const {
  EndStepKind.saves,
  EndStepKind.savesAndBegins,
  EndStepKind.changesSchema,
}.contains(kind);

bool _rollsBack(EndStepKind kind) =>
    kind == EndStepKind.rollsBack || kind == EndStepKind.rollsBackAndBegins;

/// Whether it ends a transaction that is open.
bool _ends(EndStepKind kind, SqlDialect dialect) =>
    _saves(kind) ||
    _rollsBack(kind) ||
    kind == EndStepKind.begins && dialect.isMySqlFamily;

/// Whether nobody can say where a text or a comment of [sql] ends without the
/// settings of the session: the reader says so then.
bool mayGiveUp(String sql, SqlDialect dialect) => dialect.isMySqlFamily
    ? sql.contains(r'\') ||
          RegExp(r'/\*M?!|/\*(?:[^*]|\*(?!/))*/\*|--[^\s]').hasMatch(sql)
    : sql.contains(r'\') ||
          {for (final one in RegExp(r'\$\w*\$').allMatches(sql)) one[0]!}.any(
            (tag) =>
                tag != tag.toLowerCase() || sql.contains(tag.toUpperCase()),
          );

/// As `shortest`, for a question to a server.
Future<List<String>> _shortest(
  List<String> parts,
  Future<bool> Function(List<String>) isStill,
) async {
  var best = parts;
  for (var size = max(1, best.length ~/ 2); size >= 1; size ~/= 2) {
    for (var at = 0; at < best.length;) {
      final tried = [
        ...best.take(at),
        ...best.skip(min(at + size, best.length)),
      ];
      if (await isStill(tried)) {
        best = tried;
      } else {
        at += size;
      }
    }
  }
  return best;
}
