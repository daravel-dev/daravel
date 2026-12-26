import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/body_ends.dart';
import 'package:daravel/src/database/query/sql_effect.dart';
import 'package:daravel/src/database/query/transaction_effect.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/sql_noise.dart';

/// What the reader of SQL makes of a script, against what SQLite makes of it:
/// that takes the script apart itself, and tells behind each statement whether
/// a transaction is open. Nothing is written down by hand here, so a text that
/// nobody has thought of is found as well.
///
/// The same scripts each time. `DARAVEL_SQL_NOISE_SECONDS` draws others for that
/// long, `DARAVEL_SQL_NOISE_SEED` is the first of them, else one at random.
void main() {
  final environment = Platform.environment;
  final seconds = int.tryParse(environment['DARAVEL_SQL_NOISE_SECONDS'] ?? '');
  final first = int.tryParse(environment['DARAVEL_SQL_NOISE_SEED'] ?? '');

  test('SQLite and the reader see the same statements in a script', () {
    final sqlite = _Sqlite();
    addTearDown(sqlite.close);
    final from = first ?? (seconds == null ? 0 : Random().nextInt(1 << 30));
    final watch = Stopwatch()..start();
    final faults = <String, String>{};
    var accepted = 0;
    var seed = from;
    for (
      ;
      faults.length < 25 &&
          (seconds == null
              ? seed < from + 6000
              : watch.elapsed.inSeconds < seconds);
      seed++
    ) {
      final parts = SqlNoise(Random(seed), SqlDialect.sqlite).script();
      final did = sqlite.run(parts.join());
      if (did == null) {
        continue;
      }
      accepted++;
      if (_fault(parts.join(), did) case final fault?) {
        final kind = fault.split(':').first;
        final short = shortest(parts, (some) {
          final did = sqlite.run(some.join());
          return did != null &&
              (_fault(some.join(), did)?.startsWith(kind) ?? false);
        }).join();
        faults['$kind ${short.replaceAll(RegExp(r'\d+'), '1')}'] =
            'seed $seed: ${_fault(short, sqlite.run(short)!)}\n  $short'
                .replaceAll('\n  ', '\n    ');
      }
    }
    if (seconds != null) {
      print('$accepted of ${seed - from} scripts from seed $from were run');
    }
    expect(faults, isEmpty, reason: '\n${faults.values.join('\n\n')}');
    // Most of them have to be right SQL, or nothing is seen.
    expect(accepted, greaterThan((seed - from) ~/ 3));
  }, timeout: Timeout(Duration(seconds: (seconds ?? 0) * 2 + 60)));
}

/// What a statement has done to the transaction.
enum _Did { nothing, began, saved, lost }

/// What the reader has wrong of [sql], when SQLite says that its statements
/// [did] this; null when it has not.
String? _fault(String sql, ({List<_Did> did, bool writes}) seen) {
  const dialect = SqlDialect.sqlite;
  final did = seen.did;
  final isOpen = did.fold(
    true,
    (isOpen, one) => switch (one) {
      _Did.nothing => isOpen,
      _Did.began => true,
      _ => false,
    },
  );
  final steps = SqlEffect.endSteps(sql, dialect, isScript: true);
  final ends = BodyEnds(dialect)
    ..begin()
    ..ran(sql, isScript: true, isOpen: isOpen);
  final end = did.where((one) => one == _Did.saved || one == _Did.lost);
  final how = switch (end.lastOrNull) {
    null => BodyEnd.none,
    _Did.saved => BodyEnd.saved,
    _ => BodyEnd.rolledBack,
  };
  if (ends.last != how) {
    final isWorse = how == BodyEnd.rolledBack && ends.last != BodyEnd.unknown;
    return '${isWorse ? 'LOST WORK IS TOLD AS SAVED' : 'told as'}: '
        '${ends.last.name}, and it is ${how.name}; $did';
  }
  if (did.isEmpty) {
    return null;
  }
  if (steps.rest != null) {
    return 'given up: at ${steps.rest}; $did';
  }
  final kinds = [for (final step in steps.all) step.kind];
  if (kinds.length != did.length) {
    return 'taken apart: into $kinds, and not $did';
  }
  var wasOpen = true;
  for (final (i, one) in did.indexed) {
    final fits = switch (one) {
      _Did.nothing =>
        const {EndStepKind.none, EndStepKind.goesBack}.contains(kinds[i]) ||
            wasOpen && kinds[i] == EndStepKind.setsSavepoint ||
            wasOpen && kinds[i] == EndStepKind.releases,
      _Did.began => const {
        EndStepKind.begins,
        EndStepKind.setsSavepoint,
      }.contains(kinds[i]),
      _Did.saved => const {
        EndStepKind.saves,
        EndStepKind.releases,
      }.contains(kinds[i]),
      _Did.lost => kinds[i] == EndStepKind.rollsBack,
    };
    if (!fits) {
      return 'read as: ${kinds[i]} at $i of $kinds, and not $did';
    }
    wasOpen = one == _Did.nothing ? wasOpen : one == _Did.began;
  }
  // What else is asked of the text. Each may be wrong on one side only.
  final endsOne = did.any((one) => one == _Did.saved || one == _Did.lost);
  if (SqlEffect.onlyReads(sql, dialect) &&
      (did.length > 1 || seen.writes || did.single != _Did.nothing)) {
    return 'only reads: it does not; $did';
  }
  if (SqlEffect.isAllOrNothing(sql, dialect) && did.length > 1) {
    return 'all or nothing: it is ${did.length} statements';
  }
  if (SqlEffect.leavesTransactionOpen(sql, dialect) &&
      did.contains(_Did.saved)) {
    return 'leaves it open: it saves; $did';
  }
  if (!SqlEffect.saves(sql, dialect) && seen.writes) {
    return 'saves nothing: it writes; $did';
  }
  if (!SqlEffect.failsInPart(sql, dialect) && did.length > 1) {
    return 'fails as one: it is ${did.length} statements';
  }
  final effect = SqlEffect.onTransaction(sql, dialect, isScript: true);
  if (endsOne && effect == TransactionEffect.none) {
    return 'ends nothing: it does; $did';
  }
  return null;
}

/// A database that takes scripts apart and runs them one by one.
final class _Sqlite {
  _Sqlite() : _db = sqlite3.openInMemory() {
    _db.execute(
      'CREATE TABLE t (n INTEGER); CREATE TABLE t_y (n INTEGER); '
      'CREATE TABLE marks (n INTEGER)',
    );
    _mark = _db.prepare('INSERT INTO marks VALUES (?)');
    _marks = _db.prepare('SELECT count(*) AS n FROM marks WHERE n = ?');
  }

  final Database _db;
  late final PreparedStatement _mark;
  late final PreparedStatement _marks;

  /// What each statement of [sql] has done in a transaction that is open, and
  /// whether one of them writes; null when SQLite refuses it.
  ({List<_Did> did, bool writes})? run(String sql) {
    _db.execute('BEGIN');
    final List<PreparedStatement> all;
    try {
      all = _db.prepareMultiple(sql);
    } on SqliteException {
      _reset(const []);
      return null;
    }
    final did = <_Did>[];
    var writes = false;
    try {
      for (final (i, one) in all.indexed) {
        final wasOpen = !_db.autocommit;
        if (wasOpen) {
          _mark.execute([i]);
        }
        one.executeWith(StatementParameters.bindCustom((_) {}));
        writes = writes || !one.isReadOnly;
        final isOpen = !_db.autocommit;
        did.add(
          wasOpen == isOpen
              ? _Did.nothing
              : isOpen
              ? _Did.began
              : _marks.select([i]).single['n'] == 0
              ? _Did.lost
              : _Did.saved,
        );
      }
      return (did: did, writes: writes);
    } on SqliteException {
      return null;
    } finally {
      _reset(all);
    }
  }

  void _reset(List<PreparedStatement> all) {
    for (final one in all) {
      one.close();
    }
    if (!_db.autocommit) {
      _db.execute('ROLLBACK');
    }
    _db.execute('DELETE FROM marks');
  }

  void close() => _db.close();
}
