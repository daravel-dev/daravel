/// Whether [sql] is one plain `SELECT` that others can wait behind and that
/// needs nothing of its session: no lock, nothing written, no variable, no
/// call but of [plainFunctions]. What is not known here is not plain, so false
/// says nothing about [sql].
///
/// What stands for one thing on one server and for another elsewhere, or with
/// another `sql_mode`, is not plain either: double quotes, a backslash in a
/// text, every comment. The text does not show a view that calls a function.
bool isPlainRead(String sql) => _PlainRead(sql)._isOne();

/// Reads a text token by token, and knows of each place whether a value has
/// just ended there. Nothing can be called where one has, and there a word is
/// one of the few that may follow, or the text is not understood.
final class _PlainRead {
  _PlainRead(this._sql) : _length = _sql.length;

  final String _sql;
  final int _length;
  int _at = 0;

  /// Whether a value, or a name, has just ended.
  bool _isValue = false;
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
      case _backtick:
        return !_isValue && _quotedName();
      case _quote:
        return !_isValue && _text() && _ended(_Last.other);
      case _question:
        _at++;
        // `?a` is the placeholder, and then a word: not written like that.
        return !_isValue &&
            (_at >= _length || !_isPart(_code)) &&
            _ended(_Last.other);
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
    }
    if (_isDigit(c)) {
      return !_isValue && _number() && _ended(_Last.other);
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
    if (_at < _length && _code == _quote) {
      return false; // N'..', _utf8mb4'..', date'..'
    }
    final before = _word;
    if (before == 'as') {
      return !_opens() && !_never.contains(word) && _ended(_Last.name);
    }
    if (_never.contains(word)) {
      return false;
    }
    if (_reserved.contains(word)) {
      return _goesOn(word);
    }
    if (_values.contains(word)) {
      return !_opens() && _ended(_Last.other) && (_word = word) == word;
    }
    switch (word) {
      case 'group' || 'order':
        return !_opens() && _goesOn(word);
      case 'by':
        return (before == 'group' || before == 'order') && _goesOn(word);
    }
    if (_isValue) {
      switch (word) {
        case 'is' || 'like' || 'between' || 'escape' || 'div' || 'xor':
          return !_opens() && _goesOn(word);
        case 'inner' || 'left' || 'right' || 'cross':
          return !_opens() && _goesOn(word);
        case 'join':
          return _goesOn(word);
        case _:
          return false;
      }
    }
    switch (word) {
      case 'like' || 'between' when before == 'not':
        return !_opens() && _goesOn(word);
      case 'outer' when _sides.contains(before):
        return !_opens() && _goesOn(word);
      case 'join' when _sides.contains(before) || before == 'outer':
        return _goesOn(word);
    }
    // `count (a)`, with a space, calls a function of the user.
    if (_at < _length && _code == _open) {
      return plainFunctions.contains(word) && _goesOn('');
    }
    return !_opens() && _ended(_Last.name);
  }

  static const Set<String> _sides = {'inner', 'left', 'right', 'cross'};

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
    final end = _sql.indexOf('`', _at + 1);
    _at = end + 1;
    // Two of them in a name are one: not seen here, for it is rare.
    return end >= 0 &&
        !(_at < _length && _code == _backtick) &&
        _ended(_Last.quoted);
  }

  /// The rest of a text without a backslash, whose meaning `sql_mode` says.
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
  bool _number() {
    if (!_digits()) {
      return false;
    }
    if (_at < _length && _code == _dot) {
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

  /// `.name`, `` .`name` `` or `.*`, which may only follow a name, at once:
  /// the function of a schema can be called with spaces in it.
  bool _member() {
    if (!_isValue || _last != _Last.name && _last != _Last.quoted) {
      return false;
    }
    _at++;
    if (_at >= _length) {
      return false;
    }
    final c = _code;
    if (c == _star) {
      _at++;
      return _ended(_Last.other);
    }
    if (c == _backtick) {
      final start = _at + 1;
      return _quotedName() && !_isNext(_sql.substring(start, _at - 1));
    }
    if (!_isLetter(c)) {
      return false;
    }
    return !_isNext(_nextWord()) &&
        !(_at < _length && _code == _quote) &&
        _ended(_Last.name);
  }

  /// `s.nextval`: with `sql_mode=ORACLE` MariaDB takes the next number of the
  /// sequence `s` for it, a write. A column of that name runs alone as well.
  static bool _isNext(String member) => member.toLowerCase() == 'nextval';

  bool _operator() {
    final start = _at;
    while (_at < _length && _signs.contains(_sql[_at])) {
      _at++;
    }
    var sign = _sql.substring(start, _at);
    if (sign.contains('--') || sign.contains('/*')) {
      return false; // A comment.
    }
    if (sign.length > 1 && sign.endsWith('-')) {
      sign = sign.substring(0, sign.length - 1); // `=-1`
      _at--;
    }
    if (!_isValue) {
      return sign == '*' ? _ended(_Last.other) : sign == '-' && _goesOn('');
    }
    return _operators.contains(sign) && _goesOn('');
  }
}

enum _Last { name, quoted, closed, other }

const _quote = 0x27, _backtick = 0x60, _backslash = 0x5c, _open = 0x28;
const _dollar = 0x24, _dot = 0x2e, _star = 0x2a, _close = 0x29;
const _comma = 0x2c, _question = 0x3f;

bool _isLetter(int c) =>
    c >= 0x61 && c <= 0x7a || c >= 0x41 && c <= 0x5a || c == 0x5f;

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

bool _isPart(int c) => _isLetter(c) || _isDigit(c) || c == _dollar;

bool _isSpace(int c) => c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d;

/// The words that may lock, write, set something or keep something for the
/// next statement. The place would refuse most of them as well.
const Set<String> _never = {
  'for', 'into', 'insert', 'update', 'delete', 'lock', 'with', 'procedure', //
  'sql_calc_found_rows', 'handler', 'call', 'values',
};

/// The words after which more must come, and that the servers reserve: no
/// function has such a name, so a parenthesis may follow, also after a space.
const Set<String> _reserved = {
  'all', 'and', 'as', 'case', 'distinct', 'else', 'except', 'exists', //
  'from', 'having', 'in', 'intersect', 'limit', 'not', 'offset', 'on', 'or',
  'select', 'then', 'union', 'using', 'when', 'where',
};

/// The words that end a value, or are one.
const Set<String> _values = {
  'asc', 'current_date', 'current_timestamp', 'desc', 'end', 'false', 'null', //
  'true',
};

const String _signs = '+-*/<>=!%^&|';

const Set<String> _operators = {
  '+', '-', '*', '/', '%', '=', '<>', '!=', '<', '>', '<=', '>=', '<=>', //
  '->', '->>', '&&', '||', '&', '|', '^', '<<', '>>',
};

/// Functions that only compute, and quickly. All of them are built in on every
/// version from MySQL 5.7 and MariaDB 10.6 on, so that one of the user's own
/// with such a name is not the one that is called.
const Set<String> plainFunctions = {
  'abs', 'avg', 'ceil', 'ceiling', 'char_length', 'coalesce', 'concat', //
  'concat_ws', 'count', 'curdate', 'curtime', 'date', 'date_format',
  'datediff', 'day', 'dayofmonth', 'dayofweek', 'dayofyear', 'find_in_set',
  'floor', 'format', 'from_unixtime', 'greatest', 'group_concat', 'hour',
  'if', 'ifnull', 'instr', 'isnull', 'json_arrayagg', 'json_contains',
  'json_contains_path', 'json_extract', 'json_length', 'json_object',
  'json_objectagg', 'json_type', 'json_unquote', 'json_valid', 'last_day',
  'least', 'left', 'length', 'locate', 'lower', 'ltrim', 'max', 'md5', 'min',
  'minute', 'mod', 'month', 'now', 'nullif', 'pow', 'power', 'quarter',
  'rand', 'replace', 'right', 'round', 'rtrim', 'second', 'sign', 'sqrt',
  'substr', 'substring', 'substring_index', 'sum', 'time', 'timediff',
  'timestamp', 'trim', 'truncate', 'unix_timestamp', 'upper', 'week',
  'weekday', 'year',
};
