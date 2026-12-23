import 'dart:math';

import 'pg_alarm.dart';

/// A read that shared a connection was not executed, for certain: it was never
/// sent, or the server ended the session before. It may go to another
/// connection.
final class PgNotRun implements Exception {
  /// Because of [cause]; [wasSent] says which of the two.
  PgNotRun(this.cause, {this.wasSent = false});

  /// What happened to the connection.
  final Object cause;
  final bool wasSent;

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

/// Whether [sql] is proved to be one plain `SELECT` that others can wait
/// behind and that needs nothing of its session: no lock, nothing written, no
/// call but of [_functions]. Whatever is not understood is not plain, so false
/// says nothing about [sql].
///
/// The text does not show every function: a view, an operator, a cast and
/// `row.function` can run one of the user's own.
bool isPlainRead(String sql) {
  final n = sql.length;
  var i = 0;
  var isFirst = true;
  var afterDot = false;
  while (i < n) {
    final c = sql.codeUnitAt(i);
    if (_isLetter(c)) {
      final start = i;
      do {
        i++;
      } while (i < n && _isPart(sql.codeUnitAt(i)));
      final word = sql.substring(start, i).toLowerCase();
      if (isFirst) {
        if (word != 'select') {
          return false;
        }
        isFirst = false;
      }
      if (!afterDot && _never.contains(word)) {
        return false;
      }
      final next = i < n ? sql.codeUnitAt(i) : 0;
      if (next == _quote || next == _doubleQuote) {
        return false; // E'..', U&"..", a type in front of its text.
      }
      var at = i;
      while (at < n && _isSpace(sql.codeUnitAt(at))) {
        at++;
      }
      if (at < n &&
          sql.codeUnitAt(at) == _open &&
          (afterDot || !_words.contains(word) && !_functions.contains(word))) {
        return false;
      }
      afterDot = false;
      continue;
    }
    if (_isSpace(c)) {
      i++;
      continue;
    }
    if (isFirst) {
      return false;
    }
    afterDot = false;
    switch (c) {
      case _quote:
        // A backslash may or may not hide the quote behind it: that depends on
        // `standard_conforming_strings`.
        i++;
        while (true) {
          if (i >= n || sql.codeUnitAt(i) == _backslash) {
            return false;
          }
          if (sql.codeUnitAt(i++) == _quote) {
            if (i < n && sql.codeUnitAt(i) == _quote) {
              i++;
            } else {
              break;
            }
          }
        }
      case _doubleQuote:
        final end = sql.indexOf('"', i + 1);
        if (end < 0) {
          return false;
        }
        i = end + 1;
        var at = i;
        while (at < n && _isSpace(sql.codeUnitAt(at))) {
          at++;
        }
        if (at < n && sql.codeUnitAt(at) == _open) {
          return false; // A function by a quoted name.
        }
      case _dollar:
        // `$1`, but not `$$`.
        if (++i >= n || !_isDigit(sql.codeUnitAt(i))) {
          return false;
        }
        while (i < n && _isDigit(sql.codeUnitAt(i))) {
          i++;
        }
        if (i < n && _isPart(sql.codeUnitAt(i))) {
          return false;
        }
      case _dot:
        afterDot = true;
        i++;
      case _minus || _slash when i + 1 < n && _isComment(c, sql, i + 1):
        return false;
      case _semicolon || _backslash || 0:
        return false;
      case _and when i + 1 < n && sql.codeUnitAt(i + 1) == _quote:
        return false; // U&'..'.
      default:
        if (c > 0x7e) {
          return false;
        }
        i++;
        if (_isDigit(c)) {
          while (i < n && _isPart(sql.codeUnitAt(i))) {
            i++;
          }
        }
    }
  }
  return !isFirst;
}

const _quote = 0x27, _doubleQuote = 0x22, _backslash = 0x5c, _open = 0x28;
const _dollar = 0x24, _dot = 0x2e, _minus = 0x2d, _slash = 0x2f;
const _and = 0x26, _semicolon = 0x3b, _star = 0x2a;

bool _isComment(int c, String sql, int next) =>
    sql.codeUnitAt(next) == (c == _minus ? _minus : _star);

bool _isLetter(int c) =>
    c >= 0x61 && c <= 0x7a || c >= 0x41 && c <= 0x5a || c == 0x5f;

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

bool _isPart(int c) => _isLetter(c) || _isDigit(c) || c == _dollar;

bool _isSpace(int c) => c == 0x20 || c >= 0x09 && c <= 0x0d;

/// The words that may lock, write, or make something: `SELECT ... INTO`,
/// `FOR UPDATE`, a `WITH` that deletes. Also where they do nothing
/// (`substring(a FOR 2)`).
const Set<String> _never = {
  'for', 'into', 'insert', 'update', 'delete', 'merge', 'lock', //
};

/// The words of SQL, and the types, that may stand before a parenthesis.
const Set<String> _words = {
  'all', 'and', 'any', 'as', 'between', 'by', 'case', 'cast', 'coalesce', //
  'distinct', 'else', 'except', 'exists', 'filter', 'from', 'greatest',
  'having', 'ilike', 'in', 'intersect', 'is', 'join', 'lateral', 'least',
  'like', 'limit', 'not', 'nullif', 'offset', 'on', 'or', 'over', 'select',
  'some', 'then', 'union', 'using', 'values', 'when', 'where',
  'char', 'character', 'decimal', 'numeric', 'time', 'timestamp',
  'timestamptz', 'varchar',
};

/// Functions of PostgreSQL that only compute, and quickly.
const Set<String> _functions = {
  'abs', 'age', 'array_agg', 'array_length', 'avg', 'bool_and', 'bool_or', //
  'btrim', 'cardinality', 'ceil', 'ceiling', 'char_length', 'concat',
  'concat_ws', 'count', 'date', 'date_part', 'date_trunc', 'dense_rank',
  'every', 'extract', 'first_value', 'floor', 'json_agg',
  'json_array_length', 'json_build_array', 'json_build_object',
  'json_extract_path_text', 'jsonb_agg', 'jsonb_array_length',
  'jsonb_build_array', 'jsonb_build_object', 'jsonb_extract_path_text',
  'jsonb_typeof', 'lag', 'last_value', 'lead', 'left', 'length', 'lower',
  'ltrim', 'max', 'md5', 'min', 'mod', 'now', 'ntile', 'percent_rank',
  'plainto_tsquery', 'position', 'power', 'random', 'rank', 'replace',
  'right', 'round', 'row_number', 'rtrim', 'sign', 'split_part', 'sqrt',
  'string_agg', 'strpos', 'substr', 'substring', 'sum', 'to_char', 'to_date',
  'to_number', 'to_timestamp', 'to_tsquery', 'to_tsvector', 'trim', 'trunc',
  'ts_rank', 'upper', 'websearch_to_tsquery',
};
