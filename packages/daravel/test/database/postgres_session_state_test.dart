import 'package:daravel/src/database/postgres/pg_session_state.dart';
import 'package:test/test.dart';

/// The first four bytes of [tag], as the connection reads them.
int _word(String tag) =>
    tag.codeUnits.take(4).fold(0, (word, unit) => word << 8 | unit);

/// Every combination of what a text can hint.
final List<SqlSessionHints> _hints = [
  for (var bits = 0; bits < 128; bits++)
    SqlSessionHints(
      sessionSet: bits & 1 != 0,
      hold: bits & 2 != 0,
      temp: bits & 4 != 0,
      into: bits & 8 != 0,
      stateFunction: bits & 16 != 0,
      sessionLock: bits & 32 != 0,
      stateWord: bits & 64 != 0,
    ),
];

/// What came before the tag that is asked about.
final Map<String, void Function(SessionStateTracker)> _before = {
  'nothing': (_) {},
  'a transaction': (state) => state.commandComplete('BEGIN', _hints.first),
  'a transaction that has set something': (state) => state
    ..commandComplete('BEGIN', _hints.first)
    ..commandComplete('SET', _hints[1]),
  'a rollback in the same script': (state) => state
    ..commandComplete('BEGIN', _hints.first)
    ..commandComplete('SET', _hints[1])
    ..commandComplete('ROLLBACK', _hints.first),
};

/// Whether the session is dirty and may hold locks: now, and once the server
/// is ready inside a transaction, or outside of one.
List<bool> _seen(SessionStateTracker state, {required bool inTransaction}) => [
  state.isDirty,
  state.mayHoldLocks,
  ...[
    (state..readyForQuery(inTransaction: inTransaction)).isDirty,
    state.mayHoldLocks,
    (state..readyForQuery(inTransaction: false)).isDirty,
  ],
];

void main() {
  const ofRows = ['SELECT 3', 'INSERT 0 1', 'UPDATE 2', 'DELETE 0'];

  test(
    'a tag of rows that is not looked at leaves what looking at it does',
    () {
      var short = 0;
      for (final hints in _hints) {
        for (final tag in ofRows) {
          if (!isOnlyRows(_word(tag), hints)) {
            continue;
          }
          short++;
          expect(hints.makesTemporary(tag), isFalse);
          for (final MapEntry(key: before, value: prepare) in _before.entries) {
            for (final inTransaction in [false, true]) {
              final looked = SessionStateTracker();
              final passed = SessionStateTracker();
              prepare(looked);
              prepare(passed);
              looked.commandComplete(tag, hints);
              passed.rowsComplete();
              expect(
                _seen(passed, inTransaction: inTransaction),
                _seen(looked, inTransaction: inTransaction),
                reason: '$tag after $before, in transaction: $inTransaction',
              );
            }
          }
        }
      }
      // Of 32 combinations without a call: the three writes with each, and a
      // SELECT with the half that has no INTO.
      expect(short, 3 * 32 + 16);
    },
  );

  test('rows after a rollback in one script keep what was set', () {
    // Which transaction it ended is not followed: the session may be dirty.
    final state = SessionStateTracker();
    _before['a rollback in the same script']!(state);
    state
      ..rowsComplete()
      ..readyForQuery(inTransaction: false);
    expect(state.isDirty, isTrue);
    final undone = SessionStateTracker();
    _before['a rollback in the same script']!(undone);
    undone.readyForQuery(inTransaction: false);
    expect(undone.isDirty, isFalse);
  });

  test('every other tag is looked at', () {
    const others = [
      ...['SET', 'SHOW', 'RESET', 'SAVEPOINT', 'START TRANSACTION', 'BEGIN'],
      ...['COMMIT', 'ROLLBACK', 'RELEASE', 'PREPARE', 'PREPARE TRANSACTION'],
      ...['DEALLOCATE', 'DEALLOCATE ALL', 'DISCARD ALL', 'DECLARE CURSOR'],
      ...['CREATE TABLE', 'ALTER TABLE', 'DROP TABLE', 'DO', 'CALL', 'LISTEN'],
      ...['EXPLAIN', 'LOAD', 'MERGE 3', 'FETCH 3', 'MOVE 3', 'COPY 3'],
    ];
    for (final tag in others) {
      expect(isOnlyRows(_word(tag), SqlSessionHints.none), isFalse);
    }
  });

  test('the queries of an application are not looked at', () {
    for (final (sql, tag) in [
      ('select * from "chirps" where "id" = \$1 limit 1', 'SELECT 1'),
      ('insert into "chirps" ("a") values (\$1) returning "id"', 'INSERT 0 1'),
      ('update "chirps" set "message" = \$1 where "id" = \$2', 'UPDATE 1'),
      ('delete from "chirps" where "id" = \$1', 'DELETE 1'),
    ]) {
      expect(isOnlyRows(_word(tag), scanSessionHints(sql)), isTrue);
    }
    for (final (sql, tag) in [
      ('create table "t" as select 1', 'SELECT 1'),
      ('select 1 into temp "t"', 'SELECT 1'),
      ("select set_config('a.b', '1', false)", 'SELECT 1'),
      ('select pg_advisory_lock(1)', 'SELECT 1'),
      ("update t set a = set_config('a.b', '1', false)", 'UPDATE 1'),
      ('delete from t where pg_try_advisory_lock(id)', 'DELETE 1'),
    ]) {
      expect(isOnlyRows(_word(tag), scanSessionHints(sql)), isFalse);
    }
  });
}
