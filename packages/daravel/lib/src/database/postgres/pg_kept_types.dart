import 'pg_shared_reads.dart';

/// Whether the server may keep a statement whose parameters have the types
/// [types], a `pg_type` each, when it is run with [values]: `null`, or one of
/// `PgWriter.parametersOf`.
///
/// The server decides on the type of a parameter when it prepares the
/// statement, and keeps it. When the column becomes another one, by a
/// migration of another process or because the `search_path` finds another
/// table, a value still goes through the old type first, and what that cannot
/// hold is lost without a word: `'0361'` for an `integer` that is a `varchar`
/// by now is stored as `361`. A statement that is parsed each time takes the
/// type of the column as it is. So one is kept only where the old type gives
/// the value on as it came, also when the column has become wider:
///
/// | Type of the parameter | Kept with | Why not with others |
/// |---|---|---|
/// | `bigint`, `integer`, `smallint` | an `int` that fits | a text: `'0361'`, `'+7'` |
/// | `numeric` | an `int` | a text: `'0361'`; a `double` or `'9.99'`: rounded for an `integer`, which refuses it |
/// | `text`, `varchar`, `json` | a text; `text` and `varchar` an `int` | |
/// | `boolean` | a `bool` | a text or an `int`: `1` becomes `true` |
/// | `timestamp`, `timestamptz` | a `DateTime`, `'2026-01-02 15:30:00'` | a text with an offset: `timestamp` drops it, `timestamptz` turns it into UTC |
/// | `date` | `'2026-01-02'` | a `DateTime`: the time of day |
/// | `uuid` | a text in small letters with dashes, as the server writes it | `'A0EE…'`, `'{a0ee…}'`: written anew |
/// | `real`, `double precision` | nothing | `real` has 6 digits; from `double precision` to `numeric` the server keeps 15 of 17 |
/// | `jsonb` | nothing | the order of the keys, a key given twice |
/// | `char(n)` | nothing | the blanks at the end |
/// | `time`, `timetz`, `interval`, `bytea`, `money`, `bit`, `inet`, an enum, an array, any other | nothing | written anew, or not known here |
///
/// `timestamp` and `timestamptz` say the same because a session of this client
/// is in UTC, and a [DateTime] is sent in UTC; a transaction that changes the
/// time zone keeps nothing (`PgStatement.mayRename`).
///
/// A statement that names a parameter twice is never kept ([pgNamesTwice]).
///
/// The value alone does not show everything. When the column has become
/// narrower or of another kind (`timestamp` to `date`, `numeric` to `integer`,
/// `text` to `jsonb`), an operator still works with the old type: `at < $1`
/// compares the time of day too, until it is prepared again within a minute
/// (`PgStatements.renew`). The guide says what to do where that is too long.
///
/// A statement that is not kept is sent as text each time, and costs the
/// server what it did before statements were kept.
bool pgMayKeep(List<int> types, List<Object?> values) {
  if (types.length != values.length) {
    return false; // The server refuses it, and says why.
  }
  for (var i = 0; i < types.length; i++) {
    final value = values[i];
    final type = types[i];
    if (value is int
        ? type == _int8 ||
              type == _int4 && value == value.toSigned(32) ||
              type == _text ||
              type == _varchar ||
              type == _numeric ||
              type == _int2 && value == value.toSigned(16)
        : value is String
        ? type == _text || type == _varchar || _isAsWritten(type, value)
        : value == null || value is bool && type == _bool) {
      continue;
    }
    return false;
  }
  return true;
}

const int _bool = 16, _int8 = 20, _int2 = 21, _int4 = 23, _text = 25;
const int _json = 114, _varchar = 1043, _date = 1082, _timestamp = 1114;
const int _timestamptz = 1184, _numeric = 1700, _uuid = 2950;

/// Whether [text] is what the server writes for the value of [type] that it
/// reads from it, or says as much.
bool _isAsWritten(int type, String text) => switch (type) {
  _timestamp || _timestamptz => _isTime(text),
  _uuid => _isUuid(text),
  _date => text.length == 10 && _hasDate(text),
  _json => true, // Keeps the text.
  _ => false,
};

const int _zero = 0x30, _nine = 0x39, _dash = 0x2d, _colon = 0x3a, _dot = 0x2e;

/// Whether [text] begins as `2026-01-02`.
bool _hasDate(String text) =>
    text.codeUnitAt(4) == _dash &&
    text.codeUnitAt(7) == _dash &&
    _isDigits(text, 0, 4) &&
    _isDigits(text, 5, 7) &&
    _isDigits(text, 8, 10);

/// `2026-01-02 15:30:00`, or what `dateParameter` writes:
/// `2026-01-02T15:30:00.000Z`, with three or six digits. Each digit is looked
/// at: `2026-01-02 15:30:+8` is as long, and has an offset.
bool _isTime(String text) {
  final length = text.length;
  return (length == 19 ||
          (length == 24 || length == 27) &&
              text.codeUnitAt(19) == _dot &&
              _isDigits(text, 20, length - 1) &&
              text.codeUnitAt(length - 1) == 0x5a) &&
      _hasDate(text) &&
      text.codeUnitAt(13) == _colon &&
      text.codeUnitAt(16) == _colon &&
      _isDigits(text, 11, 13) &&
      _isDigits(text, 14, 16) &&
      _isDigits(text, 17, 19);
}

bool _isDigits(String text, int start, int end) {
  for (var i = start; i < end; i++) {
    final c = text.codeUnitAt(i);
    if (c < _zero || c > _nine) {
      return false;
    }
  }
  return true;
}

bool _isUuid(String text) {
  if (text.length != 36) {
    return false;
  }
  for (var i = 0; i < 36; i++) {
    final c = text.codeUnitAt(i);
    if (i == 8 || i == 13 || i == 18 || i == 23
        ? c != _dash
        : (c < _zero || c > _nine) && (c < 0x61 || c > 0x66)) {
      return false;
    }
  }
  return true;
}

/// Whether [sql] names a parameter in two places: `v > $1` gives it the type
/// of the column, and `$1 / 2` beside it calculates with that. Kept, it would
/// go on as an `integer`, so that 5 / 2 is 2, when the column is `numeric` by
/// now. The query builder numbers each place, and so does a `?` or a `:name`:
/// only a text of the application with its own `$1` has this. One in a literal
/// counts too.
bool pgNamesTwice(String sql) {
  final seen = <int>{};
  for (var at = sql.indexOf(r'$'); at >= 0; at = sql.indexOf(r'$', at + 1)) {
    var number = 0;
    for (var i = at + 1; i < sql.length; i++) {
      final digit = sql.codeUnitAt(i) - _zero;
      if (digit < 0 || digit > 9) {
        break;
      }
      number = number * 10 + digit;
    }
    if (number > 0 && !seen.add(number)) {
      return true;
    }
  }
  return false;
}

/// Whether a literal of [sql] may be a date that depends on when it is read:
/// `at >= 'today'`. The server reads it as it prepares the statement, so a kept
/// one would go on with the day it was prepared on. (`now()` and `CURRENT_DATE`
/// are those of each run.) One that only holds the word counts too.
bool pgHasMoment(String sql) {
  if (!sql.contains("'") && !sql.contains(r'$')) {
    return false;
  }
  return _hasMomentWritten(sql) ||
      (sql.contains('\n') || sql.contains('\r')) &&
          (sql.contains('--') &&
                  (sql.length > _long || _tooLongToRead.hasMatch(sql)) ||
              _continued.hasMatch(sql) &&
                  _hasMomentWritten(sql.replaceAll(_continued, '')));
}

/// [pgHasMoment] of a text whose literals are each in one piece.
bool _hasMomentWritten(String sql) {
  if (sql.contains(r'\') && _escaped.hasMatch(sql)) {
    return true; // `E'n\157w'`: an escape can write any word.
  }
  if (!_moment.hasMatch(sql)) {
    return false;
  }
  if (sql.length > _long || _hidesLiterals.hasMatch(sql)) {
    return true; // Where a literal begins is not looked at more closely.
  }
  return _literal
      .allMatches(sql)
      .map((literal) => literal.group(0)!)
      .any((text) => text.startsWith("'") && _moment.hasMatch(text));
}

/// From here on a text is not looked through piece by piece, on the event loop
/// of all requests. A literal of megabytes is more than [_literal] can take: it
/// ends in a stack overflow.
const int _long = 64 * 1024;

final RegExp _moment = RegExp(
  r'(?<![a-z])(?:now|today|tomorrow|yesterday)(?![a-z])',
  caseSensitive: false,
);

/// Where a literal goes on in another line, which makes one of both:
/// `'no'`, and `'w'` below it, with any space between them. Comments of any
/// length or number are not looked for: the time this takes has to go with the
/// length of the text. So too there is one way only to read a space: up to the
/// first line break, and all that is behind it.
final RegExp _continued = RegExp(
  r"'[ \t\v\f]*(?:--[^\n\r]{0,100})?[\n\r][ \t\v\f\n\r]*"
  r"(?:--[^\n\r]{0,100}[\n\r][ \t\v\f\n\r]*){0,3}'",
);

/// Behind a literal more, or longer, comments than [_continued] reads: what
/// comes after them may go on with it.
final RegExp _tooLongToRead = RegExp(
  r"'[ \t\v\f]*(?:--[^\n\r]{101}|(?:--[^\n\r]{0,100})?[\n\r][ \t\v\f\n\r]*"
  r'(?:(?:--[^\n\r]{0,100}[\n\r][ \t\v\f\n\r]*){0,2}--[^\n\r]{101}|'
  r'(?:--[^\n\r]{0,100}[\n\r][ \t\v\f\n\r]*){3}--))',
);

/// `E'…'` or `U&'…'`.
final RegExp _escaped = RegExp("(?:e|u&)'", caseSensitive: false);

/// A comment, and a dollar quote.
final RegExp _hidesLiterals = RegExp(r'--|/\*|\$\D');

/// A literal, or a name in quotes, which may hold a `'`.
final RegExp _literal = RegExp("'(?:[^']|'')*'|\"[^\"]*\"");

/// Whether [sql], once it has run in a transaction, may have changed what the
/// name of a table or a type means there, or how a text is read as a value:
/// the `search_path`, the role, the time zone. What is not known here may.
///
/// The text does not show everything: a trigger, or a function behind a view
/// or in an `UPDATE`, can change a setting too.
bool pgMayRename(String sql) {
  final text = sql.trimRight();
  if (text.contains('/*') || text.contains('--') || text.contains('&"')) {
    return true; // May hide a name.
  }
  final end = text.indexOf(';');
  if (end >= 0 && end < text.length - 1) {
    return true; // A script.
  }
  switch (_firstWord.firstMatch(text)?.group(1)!.toLowerCase()) {
    case 'set' || 'reset':
      final name = _setting.firstMatch(text)?.group(1);
      return name == null || !_isHarmless(name);
    case 'select' || 'with' || 'values' || 'table':
      return text.length > _long ||
          _called
              .allMatches(text)
              .map((call) => call.group(1)!.toLowerCase())
              .any(
                (name) => name == 'set_config'
                    ? !_setsHarmless(text)
                    : !_words.contains(name) &&
                          !_plainOfServer.hasMatch(name) &&
                          !isPlainFunction(name),
              );
    case 'do' || 'call' || 'explain' || 'execute' || 'discard' || null:
      return true;
    default:
      return text.toLowerCase().contains('set_config') && !_setsHarmless(text);
  }
}

final RegExp _firstWord = RegExp(r'^[\s(]*([a-z]+)', caseSensitive: false);

/// The setting of a `SET` or `RESET`; `SET local.tenant` has one of that name.
final RegExp _setting = RegExp(
  r'^\s*(?:re)?set\s+(?:(?:local|session)\s+)?([a-z_][\w.]*)',
  caseSensitive: false,
);

final RegExp _setConfig = RegExp('set_config', caseSensitive: false);
final RegExp _setConfigOf = RegExp(
  r"set_config\s*\(\s*'([^']*)'",
  caseSensitive: false,
);

/// Every name before a parenthesis, without its schema. Only from its first
/// letter: tried from each, a file in base64 would take seconds.
final RegExp _called = RegExp(
  r'(?<![\w$\u0080-\uffff])([\w$\u0080-\uffff]+)"?\s*\(',
);

/// The functions of the server that an application calls in a transaction and
/// that change no setting. Not all that begin with `pg_`: anybody can make one.
final RegExp _plainOfServer = RegExp(
  r'^pg_(?:(?:try_)?advisory_(?:xact_)?(?:un)?lock(?:_shared|_all)?|sleep|'
  'notify|typeof|backend_pid|size_pretty|table_size|relation_size|'
  'total_relation_size|database_size|get_serial_sequence|column_size|'
  r'current_xact_id|cancel_backend|terminate_backend)$',
);

/// Whether each `set_config` of [text] names a setting that is harmless.
bool _setsHarmless(String text) {
  final names = _setConfigOf.allMatches(text);
  return names.length == _setConfig.allMatches(text).length &&
      names.every((name) => _isHarmless(name.group(1)!));
}

/// Whether the setting [name] has nothing to do with names and values: one of
/// an extension or the application (`app.tenant`), or a known one.
bool _isHarmless(String name) =>
    name.contains('.') ||
    name.toLowerCase().startsWith('enable_') ||
    _harmless.contains(name.toLowerCase());

const Set<String> _harmless = {
  'application_name', 'characteristics', 'client_min_messages', //
  'constraints', 'effective_cache_size', 'effective_io_concurrency',
  'idle_in_transaction_session_timeout', 'idle_session_timeout', 'jit',
  'lock_timeout', 'maintenance_work_mem', 'max_parallel_workers_per_gather',
  'plan_cache_mode', 'random_page_cost', 'row_security', 'seq_page_cost',
  'statement_timeout', 'synchronous_commit', 'transaction',
  'transaction_timeout', 'work_mem',
};

/// What stands before a parenthesis and calls nothing of the application.
const Set<String> _words = {
  'all', 'and', 'any', 'as', 'between', 'by', 'case', 'cast', 'char', //
  'currval', 'decimal', 'distinct', 'else', 'except', 'filter', 'from',
  'group', 'having', 'in', 'intersect', 'interval', 'is', 'join', 'lastval',
  'lateral', 'like', 'limit', 'materialized', 'nextval', 'not', 'numeric',
  'offset', 'on', 'or', 'over', 'row', 'select', 'setval', 'some', 'then',
  'time', 'timestamp', 'timestamptz', 'union', 'using', 'values', 'varchar',
  'when', 'where',
};
