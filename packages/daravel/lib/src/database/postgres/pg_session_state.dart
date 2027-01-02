// Follows package:postgres 3.8.0, lib/src/connection/session_state.dart
// (https://github.com/isoos/postgresql-dart), BSD-3-Clause: see
// THIRD_PARTY_NOTICES.md.

/// What the text of a statement hints about the server session state it may
/// leave behind. The hints are only used together with the command tag the
/// server answers with (see [SessionStateTracker]), so they are deliberately
/// cheap: one pass over the code units, no regular expressions, and no
/// handling of quotes or comments: a word in one of these counts like any
/// other. So a word may only ever add a hint. One that takes a hint away, as
/// `LOCAL` does, counts where nothing but blanks stand between, and what is not
/// understood is a hint. A false hint costs at most one extra reset.
class SqlSessionHints {
  /// A `SET` that is not for certain `SET LOCAL` or `SET TRANSACTION`.
  final bool sessionSet;

  /// A cursor `WITH HOLD`, which outlives its transaction.
  final bool hold;

  /// `TEMP`, `TEMPORARY`, or the schema `pg_temp`.
  final bool temp;

  /// An `INTO` clause (`SELECT ... INTO TEMP`), or a `CREATE`: the server
  /// answers `CREATE TEMP TABLE ... AS SELECT` with `SELECT 3` as well.
  final bool into;

  /// A call of `set_config(...)` or `lo_*(...)`.
  final bool stateFunction;

  /// A call of a session-level advisory lock function (the `_xact_` variants
  /// release themselves).
  final bool sessionLock;

  /// `LISTEN`, `RESET` and the like: a tag of their own, but not in a block.
  final bool stateWord;

  /// `CALL` or `DO`, when the text begins with that word: the tag it would have
  /// had when it fails. `CALL` too for a text that begins with no word, such as
  /// one behind a comment.
  final String? code;

  const SqlSessionHints({
    this.sessionSet = false,
    this.hold = false,
    this.temp = false,
    this.into = false,
    this.stateFunction = false,
    this.sessionLock = false,
    this.stateWord = false,
    this.code,
  });

  static const none = SqlSessionHints();

  /// Of a text that may hide any name.
  static const all = SqlSessionHints(
    sessionSet: true,
    hold: true,
    temp: true,
    into: true,
    stateFunction: true,
    sessionLock: true,
    stateWord: true,
  );

  /// Whether the statement, completed with [tag], has made something
  /// temporary: `CREATE TEMP TABLE|VIEW|SEQUENCE ...`,
  /// `CREATE TEMP TABLE ... AS ...` or `SELECT ... INTO TEMP ...`, or one of
  /// these in a `DO` block or a `CALL`, whose tag does not tell what ran, or
  /// behind an `EXPLAIN ANALYZE`.
  bool makesTemporary(String tag) =>
      temp &&
      (tag.startsWith('CREATE') ||
          (tag.startsWith('SELECT') || tag == 'EXPLAIN') && into ||
          tag == 'DO' ||
          tag == 'CALL');
}

const _a = 0x61, _z = 0x7a, _upperA = 0x41, _upperZ = 0x5a;
const _zero = 0x30, _nine = 0x39, _underscore = 0x5f, _paren = 0x28;
const _quote = 0x22, _slash = 0x2f, _star = 0x2a, _minus = 0x2d;

bool _isWordChar(int c) =>
    (c >= _a && c <= _z) ||
    (c >= _upperA && c <= _upperZ) ||
    (c >= _zero && c <= _nine) ||
    c == _underscore;

bool _isSpace(int c) => c == 0x20 || (c >= 0x09 && c <= 0x0d);

int _lower(int c) => c >= _upperA && c <= _upperZ ? c + 0x20 : c;

bool _startsWith(String sql, int start, int end, String lower) {
  if (end - start < lower.length) return false;
  for (var k = 0; k < lower.length; k++) {
    if (_lower(sql.codeUnitAt(start + k)) != lower.codeUnitAt(k)) {
      return false;
    }
  }
  return true;
}

/// Where the blanks that begin at [i] end.
int _afterSpace(String sql, int i) {
  while (i < sql.length && _isSpace(sql.codeUnitAt(i))) {
    i++;
  }
  return i;
}

/// Whether a `SET` that ends at [end] is for certain `SET LOCAL` or
/// `SET TRANSACTION`: such a word follows after nothing but blanks, and behind
/// it, again after blanks, a name. In `SET local.tenant = 1` it is a name
/// itself.
bool _isLimited(String sql, int end) {
  final start = _afterSpace(sql, end);
  final stop =
      start +
      (_startsWith(sql, start, sql.length, 'local')
          ? 5
          : _startsWith(sql, start, sql.length, 'transaction')
          ? 11
          : 0);
  final next = _afterSpace(sql, stop);
  if (stop == start || next == stop || next == sql.length) {
    return false;
  }
  final c = sql.codeUnitAt(next);
  return _isWordChar(c) || c == _quote;
}

/// Whether the name that ends at [end] may be called there: a parenthesis
/// follows, or a comment that may have one behind it.
bool _isCalled(String sql, int end) {
  final n = sql.length;
  // The end of a quoted name.
  final i = _afterSpace(
    sql,
    end < n && sql.codeUnitAt(end) == _quote ? end + 1 : end,
  );
  if (i >= n) return false;
  final c = sql.codeUnitAt(i);
  final after = i + 1 < n ? sql.codeUnitAt(i + 1) : 0;
  return c == _paren ||
      c == _slash && after == _star ||
      c == _minus && after == _minus;
}

bool _wordEquals(String sql, int start, int end, String lower) =>
    end - start == lower.length && _startsWith(sql, start, end, lower);

/// See [SqlSessionHints.code].
String? _codeOf(String sql) {
  final start = _afterSpace(sql, 0);
  if (start == sql.length || sql.codeUnitAt(start) == _paren) {
    return null; // `(SELECT …) UNION …`
  }
  if (!_isWordChar(sql.codeUnitAt(start))) {
    return 'CALL';
  }
  var end = start;
  while (end < sql.length && _isWordChar(sql.codeUnitAt(end))) {
    end++;
  }
  return _wordEquals(sql, start, end, 'call')
      ? 'CALL'
      : _wordEquals(sql, start, end, 'do')
      ? 'DO'
      : null;
}

/// Scans [sql] for [SqlSessionHints].
SqlSessionHints scanSessionHints(String sql) {
  var sessionSet = false;
  var hold = false;
  var temp = false;
  var into = false;
  var stateFunction = false;
  var sessionLock = false;
  var stateWord = false;

  // Where the `hold` of a `without hold` begins.
  var noHold = -1;

  final n = sql.length;
  var i = 0;
  while (i < n) {
    if (!_isWordChar(sql.codeUnitAt(i))) {
      i++;
      continue;
    }
    final start = i;
    while (i < n && _isWordChar(sql.codeUnitAt(i))) {
      i++;
    }
    final len = i - start;

    switch (len) {
      case 1:
        // U&"set\005fconfig": a name that cannot be read here.
        if (_wordEquals(sql, start, i, 'u') && sql.startsWith('&"', i)) {
          return SqlSessionHints.all;
        }
      case 3:
        if (_wordEquals(sql, start, i, 'set') && !_isLimited(sql, i)) {
          sessionSet = true;
        }
      case 4:
        if (_wordEquals(sql, start, i, 'temp')) {
          temp = true;
        } else if (_wordEquals(sql, start, i, 'into')) {
          into = true;
        } else if (_wordEquals(sql, start, i, 'hold') && start != noHold) {
          hold = true;
        } else if (_wordEquals(sql, start, i, 'load')) {
          stateWord = true;
        }
      case 5:
        if (_wordEquals(sql, start, i, 'reset')) stateWord = true;
      case 6:
        if (_wordEquals(sql, start, i, 'create')) into = true;
        if (_wordEquals(sql, start, i, 'listen')) stateWord = true;
      case 7:
        if (_wordEquals(sql, start, i, 'without')) noHold = _afterSpace(sql, i);
        if (_wordEquals(sql, start, i, 'pg_temp')) temp = true;
        if (_wordEquals(sql, start, i, 'discard') ||
            _wordEquals(sql, start, i, 'prepare')) {
          stateWord = true;
        }
      case 9:
        if (_wordEquals(sql, start, i, 'temporary')) temp = true;
    }

    // `pg_temp_3`, the schema by its own name.
    temp = temp || len > 8 && _startsWith(sql, start, i, 'pg_temp_');

    // Function-like hints only count when called, so that a column named
    // `lo_value` does not.
    final isFunction =
        (len >= 3 && _startsWith(sql, start, i, 'lo_')) ||
        _wordEquals(sql, start, i, 'set_config') ||
        _startsWith(sql, start, i, 'pg_advisory_lock') ||
        _startsWith(sql, start, i, 'pg_try_advisory_lock');
    if (isFunction && _isCalled(sql, i)) {
      stateFunction = true;
      if (_startsWith(sql, start, i, 'pg_')) sessionLock = true;
    }
  }
  final code = _codeOf(sql);
  return (code != null ||
          sessionSet ||
          hold ||
          temp ||
          into ||
          stateFunction ||
          sessionLock ||
          stateWord)
      ? SqlSessionHints(
          sessionSet: sessionSet,
          hold: hold,
          temp: temp,
          into: into,
          stateFunction: stateFunction,
          sessionLock: sessionLock,
          stateWord: stateWord,
          code: code,
        )
      : SqlSessionHints.none;
}

/// Whether a command that the server tells with the number of its rows can
/// have left nothing in the session, and is none that
/// [SessionStateTracker.commandComplete] has to look at: [word] is the first
/// four bytes of its tag (`SELECT 3`, `INSERT 0 1`, `UPDATE 2`, `DELETE 0`).
bool isOnlyRows(int word, SqlSessionHints hints) =>
    !hints.stateFunction &&
    !hints.sessionLock &&
    switch (word) {
      0x494e5345 || 0x55504441 || 0x44454c45 => true, // INSE, UPDA, DELE
      0x53454c45 => !hints.into, // SELE
      _ => false,
    };

/// Tracks whether the server session may hold state that outlives the work
/// done on it, from the command tags the server answers with and the
/// [SqlSessionHints] of the statement.
///
/// The tag says what actually ran (`UPDATE 3`, `SET`, `LISTEN`...), so words
/// in `UPDATE ... SET`, literals, comments or identifiers don't count. It
/// can't tell `SET` from `SET LOCAL`, a temporary from a regular table or a
/// `set_config` call from any other `SELECT`, which the hints cover.
///
/// Inside a transaction block state is only pending: it is kept when the
/// block commits and dropped when it rolls back, as the server rolls it back
/// too. Session-level advisory locks and prepared statements are not
/// transactional and count at once.
class SessionStateTracker {
  bool _dirty = false;
  bool _holdsLocks = false;

  var _inTransaction = false;
  var _pendingDirty = false;

  // `ROLLBACK` is also the tag of `ROLLBACK TO SAVEPOINT`, and of a `COMMIT`
  // of a failed transaction. Which one it was is told by the transaction
  // status of the `ReadyForQuery` that follows.
  var _rollbackSeen = false;

  /// Whether the session may have changed state that a reset would undo.
  bool get isDirty => _dirty;

  /// Whether a session-level advisory lock may be held.
  bool get mayHoldLocks => _holdsLocks;

  void clear() {
    _dirty = false;
    _holdsLocks = false;
    _pendingDirty = false;
    _rollbackSeen = false;
    _inTransaction = false;
  }

  /// A session-level advisory lock may be held from now on.
  void _mayHaveLocked() {
    _dirty = true;
    _holdsLocks = true;
  }

  /// A statement failed. What it did is undone, but for a lock that it took and
  /// a statement that it prepared before. Unless it [isFirst] of its text,
  /// nothing says what it was: then it may have been a `CALL`.
  void failed(SqlSessionHints hints, {required bool isFirst}) {
    final code = isFirst ? hints.code : 'CALL';
    if (hints.sessionLock || code == 'CALL') {
      _mayHaveLocked();
    } else if (code == 'DO' && _changesSession('DO', hints)) {
      _dirty = true;
    }
  }

  /// A statement completed that [isOnlyRows].
  void rowsComplete() {
    if (_rollbackSeen) {
      // More statements after it in the same exchange: don't try to follow
      // which transaction it ended, keep what is pending.
      _rollbackSeen = false;
      _commitPending();
    }
  }

  /// A statement completed with the command [tag] (`UPDATE 3`, `SET`...).
  void commandComplete(String tag, SqlSessionHints hints) {
    if (tag != 'ROLLBACK') {
      rowsComplete();
    }
    switch (tag) {
      case 'BEGIN' || 'START TRANSACTION':
        _inTransaction = true;
        return;
      case 'COMMIT' || 'PREPARE TRANSACTION':
        _inTransaction = false;
        _commitPending();
        return;
      case 'ROLLBACK':
        _rollbackSeen = true;
        return;
      case 'SAVEPOINT' || 'RELEASE':
        return;
    }
    if (hints.sessionLock || tag == 'CALL') {
      // Nothing here says what a procedure does: it may set what it likes, and
      // take a lock, which a rollback does not give back.
      _mayHaveLocked();
    }
    if (_changesSession(tag, hints)) {
      // A prepared statement stays, whatever becomes of the transaction.
      final stays = tag == 'PREPARE' || tag == 'DO' && hints.stateWord;
      if (_inTransaction && !stays) {
        _pendingDirty = true;
      } else {
        _dirty = true;
      }
    }
  }

  /// The server is ready for a new query, in a transaction or not.
  void readyForQuery({required bool inTransaction}) {
    _inTransaction = inTransaction;
    if (_rollbackSeen) {
      _rollbackSeen = false;
      if (!inTransaction) {
        // A real rollback: the server undid what the block did.
        _pendingDirty = false;
      }
    }
    if (!inTransaction) {
      // Normally already settled by the COMMIT; if not, stay on the safe side.
      _commitPending();
    }
  }

  void _commitPending() {
    if (_pendingDirty) {
      _dirty = true;
      _pendingDirty = false;
    }
  }

  static bool _changesSession(String tag, SqlSessionHints hints) {
    if (hints.stateFunction) return true;
    switch (tag) {
      case 'SET':
        // With `pg_temp` in it, what is made after it may be temporary.
        return hints.sessionSet || hints.temp;
      case 'DO' when hints.sessionSet || hints.hold || hints.stateWord:
        return true;
      case 'LISTEN' || 'PREPARE' || 'LOAD':
        return true;
      case 'RESET' || 'DISCARD ALL':
        // What the connection itself has set is gone too.
        return true;
      case 'DECLARE CURSOR':
        return hints.hold;
    }
    return hints.makesTemporary(tag);
  }
}
