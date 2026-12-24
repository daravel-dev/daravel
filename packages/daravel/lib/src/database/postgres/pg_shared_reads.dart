import 'dart:math';

import 'pg_alarm.dart';

/// A read that shared a connection has left nothing behind, for certain: it was
/// never sent, the server ended the session before it came to it, or it was
/// cancelled for the reads behind it and so undone. It may go to another
/// connection.
final class PgNotRun implements Exception {
  /// Because of [cause]; [wasSent] says whether the server had it.
  PgNotRun(this.cause, {this.wasSent = false}) : isStopped = false;

  /// Cancelled for the reads behind it, on a connection that is whole
  /// ([PgWireConnection.again]); [cause] is what the server said.
  PgNotRun.stopped(this.cause) : wasSent = true, isStopped = true;

  /// What happened to it, or to the connection.
  final Object cause;
  final bool wasSent;
  final bool isStopped;

  @override
  String toString() => '${wasSent ? 'Not run' : 'Never sent'}: $cause';
}

/// What the runs of a statement have shown so far: whether it is short enough
/// to share a connection with others, who wait while it runs.
final class PgReadHistory {
  /// Longer than [maxTime] microseconds on the server, or a bigger answer, and
  /// it is long.
  static const int maxTime = 100 * 1000, maxSize = 64 * 1024;

  /// Longer than this is long when it happens twice within [_memory] runs.
  /// Once, it may as well have been this process that was held up.
  static const int doubtfulTime = 10 * 1000;
  static const int _memory = 16;

  /// How long others wait behind a read, in microseconds, until they or it go
  /// to another connection. Far more than [doubtfulTime], for on a busy machine
  /// short reads take that long too.
  static const int longPatience = 50 * 1000;

  /// [longPatience], and less for one that is long by now: as one before it in
  /// the same line has shown, or one on another connection.
  int get patience => isShort ? longPatience : doubtfulTime;

  /// How long a statement that was long runs alone, in microseconds.
  static const int restTime = 1000 * 1000;

  /// Whether it may share. The first run is always alone.
  bool isShort = false;
  int _restsUntil = 0;

  /// The runs until a doubtful one is forgotten, and when that ended.
  int _doubt = 0;
  int _doubtedAt = -1;

  /// It ran from [begun] to [now] ([pgNow]), [time] microseconds of it on the
  /// server, and gave [size] bytes.
  void ran(int time, int size, int begun, int now) {
    if (time > maxTime || size > maxSize) {
      wasLong(now);
    } else if (time > doubtfulTime) {
      if (begun < _doubtedAt) {
        return; // Held up together with the one before.
      }
      if (_doubt > 0) {
        wasLong(now);
      } else {
        _doubt = _memory;
        _doubtedAt = now;
      }
    } else {
      if (_doubt > 0) {
        _doubt--;
      }
      if (now >= _restsUntil) {
        isShort = true;
      }
    }
  }

  /// It took too long, also when nobody knows how long: its time was up.
  void wasLong(int now) {
    isShort = false;
    _doubt = 0;
    _restsUntil = now + restTime;
  }
}

/// How many reads may be cancelled for those behind them: a small share of all
/// statements, whatever the rule for each of them says. Each such cancel costs
/// the server a second run, and the pool a connection.
final class PgCancelBudget {
  /// One for so many statements, and so many at once.
  static const int share = 50, most = 20;
  int _saved = share * most;

  /// A statement has ended.
  void ended() {
    if (_saved < share * most) {
      _saved++;
    }
  }

  bool get isSpent => _saved < share;

  /// One is cancelled.
  void spend() => _saved -= share;
}

/// How long the way to the server and back takes: the shortest run seen
/// lately, which has almost nothing else in it.
final class PgRoundTrip {
  int _shortest = never;

  /// It, or 0 as long as nothing is known.
  int get time => _shortest == never ? 0 : _shortest;

  /// What is left of [elapsed], a run with one round trip in it, without that.
  int without(int elapsed) {
    // It grows by a thousandth each time: the server may have moved.
    _shortest = _shortest == never
        ? elapsed
        : min(elapsed, _shortest + (_shortest >> 10) + 1);
    return elapsed - _shortest;
  }
}

/// Whether [sql] is one plain `SELECT` that others can wait behind and that
/// needs nothing of its session: no lock, nothing written, no call but of
/// [_functions]. What is not known here is not plain, so false says nothing
/// about [sql].
///
/// The text does not show every function: a view, an operator of a type and
/// `row.function` can run one of the user's own, and so does one with the name
/// of a function of PostgreSQL and other parameters.
bool isPlainRead(String sql) => _PlainRead(sql)._isOne();

/// Reads a text token by token, and knows of each place whether a value has
/// just ended there. That is what tells `over` from a function `over(1)`:
/// nothing can be called where a value has ended, and there a word is one of
/// the few that may follow, or the text is not understood.
final class _PlainRead {
  _PlainRead(this._sql) : _length = _sql.length;

  final String _sql;
  final int _length;
  int _at = 0;

  /// Whether a value, or a name, has just ended.
  bool _isValue = false;

  /// Whether that was a name, a quoted name, or a closed parenthesis.
  _Last _last = _Last.other;

  /// The word before, when it was one of SQL.
  String _word = '';
  int _depth = 0;

  bool _isOne() {
    _space();
    while (_at < _length && _code == _open) {
      _depth++; // `(SELECT ..) UNION (SELECT ..)`
      _at++;
      _space();
    }
    if (_at >= _length || !_isLetter(_code) || _nextWord() != 'select') {
      return false;
    }
    _word = 'select';
    while (true) {
      _space();
      if (_at >= _length) {
        return _isValue && _depth == 0;
      }
      if (!_token()) {
        return false;
      }
    }
  }

  int get _code => _sql.codeUnitAt(_at);

  bool _token() {
    final c = _code;
    if (_isLetter(c)) {
      return _isKnown(_nextWord());
    }
    switch (c) {
      case _doubleQuote:
        return !_isValue && _quotedName();
      case _quote:
        // After a name it would be a value of that type.
        return !_isValue && _text() && _ended(_Last.other);
      case _dollar:
        _at++;
        return !_isValue && _number() && _ended(_Last.other);
      case _dot:
        return _member();
      case _open:
        if (_isValue) {
          return false;
        }
        _depth++;
        _at++;
        return _goesOn('');
      case _close:
        _at++;
        return --_depth >= 0 && _ended(_Last.closed);
      case _comma:
        _at++;
        return _goesOn('');
      case _colon:
        return _cast();
    }
    if (_isDigit(c)) {
      return !_isValue && _number(isDecimal: true) && _ended(_Last.other);
    }
    return _operator();
  }

  /// A value has ended.
  bool _ended(_Last last) {
    _isValue = true;
    _last = last;
    _word = '';
    return true;
  }

  /// A value, or more words, must come after [word] or a sign.
  bool _goesOn(String word) {
    _isValue = false;
    _word = word;
    return true;
  }

  bool _isKnown(String word) {
    if (_at < _length && (_code == _quote || _code == _doubleQuote) ||
        word == 'u' && _sql.startsWith('&', _at)) {
      return false; // E'..', U&'..', a type in front of its text.
    }
    final before = _word;
    if (before == 'as') {
      return !_opens() && _ended(_Last.name);
    }
    if (_never.contains(word)) {
      return false;
    }
    if (_reserved.contains(word)) {
      // `DISTINCT ON (a)` is followed by a value, unlike all other `)`.
      return !(word == 'on' && before == 'distinct') && _goesOn(word);
    }
    if (_values.contains(word)) {
      return _ended(_Last.other) && (_word = word) == word;
    }
    switch (word) {
      case 'group' || 'order' || 'partition':
        // `partition` begins what is in a parenthesis.
        return !_opens() && _goesOn(word);
      case 'by':
        return (before == 'group' ||
                before == 'order' ||
                before == 'partition') &&
            _goesOn(word);
    }
    if (_isValue) {
      switch (word) {
        case 'over' || 'filter':
          return _last == _Last.closed && _goesOn(word);
        case 'is' || 'like' || 'ilike' || 'between' || 'escape' || 'nulls':
          return !_opens() && _goesOn(word);
        case 'inner' || 'left' || 'right' || 'full' || 'cross':
          return !_opens() && _goesOn(word);
        case 'join':
          return (_last != _Last.name || !_opens()) && _goesOn(word);
        case _:
          return false;
      }
    }
    switch (word) {
      case 'like' || 'ilike' || 'between' when before == 'not':
        return !_opens() && _goesOn(word);
      case 'outer' when _sides.contains(before):
        return !_opens() && _goesOn(word);
      case 'join' when _sides.contains(before) || before == 'outer':
        return _goesOn(word);
      case 'first' || 'last' when before == 'nulls':
        return _ended(_Last.other);
    }
    if (_opens()) {
      return _functions.contains(word) && _goesOn('');
    }
    return _ended(_Last.name);
  }

  static const Set<String> _sides = {'inner', 'left', 'right', 'full', 'cross'};

  /// Whether a parenthesis comes next.
  bool _opens() {
    _space();
    return _at < _length && _code == _open;
  }

  void _space() {
    while (_at < _length && _isSpace(_code)) {
      _at++;
    }
  }

  /// The word that begins here, in small letters.
  String _nextWord() {
    final start = _at;
    while (_at < _length && _isPart(_code)) {
      _at++;
    }
    return _sql.substring(start, _at).toLowerCase();
  }

  bool _quotedName() {
    final end = _sql.indexOf('"', _at + 1);
    _at = end + 1;
    // Two quotes in a name are one: not seen here, for it is rare.
    return end >= 0 &&
        !(_at < _length && _code == _doubleQuote) &&
        _ended(_Last.quoted);
  }

  /// The rest of a text, in the only form that means the same everywhere: a
  /// backslash may or may not hide the quote behind it, as
  /// `standard_conforming_strings` says.
  bool _text() {
    _at++;
    while (_at < _length && _code != _backslash) {
      if (_sql.codeUnitAt(_at++) == _quote) {
        if (_at >= _length || _code != _quote) {
          return true;
        }
        _at++;
      }
    }
    return false;
  }

  /// `12` or `1.5`, with nothing at its end that some version reads as a part
  /// of it, and others as the next word.
  bool _number({bool isDecimal = false}) {
    if (!_digits()) {
      return false;
    }
    if (isDecimal && _at < _length && _code == _dot) {
      _at++;
      if (!_digits()) {
        return false;
      }
    }
    return _at >= _length ||
        !_isPart(_code) && _code != _dot && _code != _quote && _code < 0x7f;
  }

  bool _digits() {
    final start = _at;
    while (_at < _length && _isDigit(_code)) {
      _at++;
    }
    return _at > start;
  }

  /// `.name`, `."name"` or `.*`, which may only follow a name.
  bool _member() {
    if (!_isValue || _last != _Last.name && _last != _Last.quoted) {
      return false;
    }
    _at++;
    _space();
    if (_at >= _length) {
      return false;
    }
    final c = _code;
    if (c == _star) {
      _at++;
      return _ended(_Last.other);
    }
    if (c == _doubleQuote) {
      return _quotedName();
    }
    if (!_isLetter(c)) {
      return false;
    }
    _nextWord();
    return !(_at < _length && (_code == _quote || _code == _doubleQuote)) &&
        _ended(_Last.name);
  }

  /// `::type`, for the types of PostgreSQL that a query is likely to name.
  bool _cast() {
    if (!_isValue || !_sql.startsWith('::', _at)) {
      return false;
    }
    _at += 2;
    if (_at >= _length || !_isLetter(_code) || !_types.contains(_nextWord())) {
      return false;
    }
    if (_sql.startsWith('[]', _at)) {
      _at += 2;
    }
    return _ended(_Last.other);
  }

  bool _operator() {
    final start = _at;
    while (_at < _length && _signs.contains(_sql[_at])) {
      _at++;
    }
    var sign = _sql.substring(start, _at);
    if (sign.contains('--')) {
      return false; // A comment.
    }
    // `->>-1` is `->>` and `-1`; but `@>-1` is an operator `@>-`.
    if (sign.length > 1 && sign.endsWith('-') && !sign.contains(_noMinus)) {
      sign = sign.substring(0, sign.length - 1);
      _at--;
    }
    if (!_isValue) {
      return sign == '*' ? _ended(_Last.other) : sign == '-' && _goesOn('');
    }
    return _operators.contains(sign) && _goesOn('');
  }
}

enum _Last { name, quoted, closed, other }

const _quote = 0x27, _doubleQuote = 0x22, _backslash = 0x5c, _open = 0x28;
const _dollar = 0x24, _dot = 0x2e, _star = 0x2a, _close = 0x29;
const _comma = 0x2c, _colon = 0x3a;

bool _isLetter(int c) =>
    c >= 0x61 && c <= 0x7a || c >= 0x41 && c <= 0x5a || c == 0x5f;

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

bool _isPart(int c) => _isLetter(c) || _isDigit(c) || c == _dollar;

bool _isSpace(int c) => c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d;

/// The words that may lock, write, or make something: `SELECT ... INTO`,
/// `FOR UPDATE`, a `WITH` that deletes. The place would refuse them as well.
const Set<String> _never = {
  'for', 'into', 'insert', 'update', 'delete', 'merge', 'lock', 'with', //
};

/// The words after which more must come, and that PostgreSQL reserves: no
/// function has such a name, so a parenthesis may follow.
const Set<String> _reserved = {
  'all', 'and', 'any', 'as', 'case', 'distinct', 'else', 'except', 'from', //
  'having', 'in', 'intersect', 'lateral', 'limit', 'not', 'offset', 'on',
  'or', 'select', 'some', 'then', 'union', 'using', 'when', 'where',
};

/// The reserved words that end a value, or are one.
const Set<String> _values = {
  'asc', 'current_date', 'current_timestamp', 'desc', 'end', 'false', 'null', //
  'true',
};

const String _signs = '+-*/<>=~!@#%^&|?`';

/// With one of these in it, an operator may end in a minus.
final RegExp _noMinus = RegExp(r'[~!@#%^&|`?]');

const Set<String> _operators = {
  '+', '-', '*', '/', '%', '||', '=', '<>', '!=', '<', '>', '<=', '>=', //
  '~', '~*', '!~', '!~*', '->', '->>', '#>', '#>>', '@>', '<@', '?', '?|',
  '?&', '&&', '@@', '<->', '<=>', '<#>', '&', '|', '<<', '>>',
};

/// The types a value may be cast to.
const Set<String> _types = {
  'bigint', 'bool', 'boolean', 'bytea', 'date', 'float4', 'float8', 'int', //
  'int2', 'int4', 'int8', 'integer', 'interval', 'json', 'jsonb', 'numeric',
  'real', 'regconfig',
  'smallint', 'text', 'time', 'timestamp', 'timestamptz', 'uuid', 'varchar',
};

/// Whether [name], in small letters, is one of [_functions].
bool isPlainFunction(String name) => _functions.contains(name);

/// Functions of PostgreSQL that only compute, and quickly; the first line is of
/// those that are words of SQL, whose name no other function can have.
const Set<String> _functions = {
  'coalesce', 'exists', 'extract', 'greatest', 'least', 'nullif', //
  'position', 'substring', 'trim',
  'abs', 'age', 'array_agg', 'array_length', 'avg', 'bool_and', 'bool_or',
  'btrim', 'cardinality', 'ceil', 'ceiling', 'char_length', 'concat',
  'concat_ws', 'count', 'date', 'date_part', 'date_trunc', 'dense_rank',
  'every', 'first_value', 'floor', 'json_agg', 'json_array_length',
  'json_build_array', 'json_build_object', 'json_extract_path_text',
  'jsonb_agg', 'jsonb_array_length', 'jsonb_build_array',
  'jsonb_build_object', 'jsonb_extract_path_text', 'jsonb_typeof', 'lag',
  'last_value', 'lead', 'left', 'length', 'lower', 'ltrim', 'max', 'md5',
  'min', 'mod', 'now', 'ntile', 'percent_rank', 'plainto_tsquery', 'power',
  'random', 'rank', 'replace', 'right', 'round', 'row_number', 'rtrim',
  'sign', 'split_part', 'sqrt', 'string_agg', 'strpos', 'substr', 'sum',
  'to_char', 'to_date', 'to_number', 'to_timestamp', 'to_tsquery',
  'to_tsvector', 'trunc', 'ts_rank', 'upper', 'websearch_to_tsquery',
};
