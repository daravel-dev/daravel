import 'package:meta/meta.dart';

import 'query_executor.dart' show SqlDialect;

/// Expands raw SQL bindings into a dialect's placeholders without touching
/// string literals, comments, `::casts` or PostgreSQL JSON operators
/// (ADR-005).
///
/// Supported styles:
/// - positional `?` with a `List` of values;
/// - named `:name` with a `Map` (a name may repeat; `::` casts and `:` inside
///   literals are left alone).
///
/// On PostgreSQL `??` outside them is the operator `?` (`??|` is `?|`), as
/// PDO writes it: beside bindings a lone `?` is a placeholder.
final class SqlBindings {
  const SqlBindings._();

  static final RegExp _nameStart = RegExp(r'[A-Za-z_]');
  static final RegExp _nameChar = RegExp(r'[A-Za-z0-9_]');

  /// Returns the SQL with placeholders rewritten by [placeholder] (1-based
  /// index) and the ordered bindings list.
  ///
  /// With [dialect] a text, a quoted name and a comment end where that
  /// database ends them: `'it\'s'` is one text of MySQL and MariaDB, `[it's]`
  /// a name of SQLite.
  static (String, List<Object?>) expand(
    String sql,
    Object? bindings,
    String Function(int index) placeholder, {
    @internal SqlDialect? dialect,
  }) {
    final isMySql = dialect?.isMySqlFamily ?? false;
    var (text, values, :left) = _expand(
      sql,
      bindings,
      placeholder,
      isMySql
          ? skipMySqlText
          : dialect == SqlDialect.sqlite
          ? _skipSqliteText
          : skipText,
    );
    if (left > 0 && isMySql && sql.contains(r'\')) {
      // As in [countPositional]: under `NO_BACKSLASH_ESCAPES` it is a letter.
      final plain = _expand(
        sql,
        bindings,
        placeholder,
        (sql, i) => skipMySqlText(sql, i, backslashes: false),
      );
      if (plain.left == 0) {
        (text, values, :left) = plain;
      }
    }
    if (left > 0 && bindings is List<Object?>) {
      throw ArgumentError(
        'SQL expects ${values.length} positional binding(s) but '
        '${bindings.length} were given.',
      );
    }
    return (text, values);
  }

  /// [expand] with [skip] for [skipText], and how many of [bindings] found no
  /// place.
  static (String, List<Object?>, {int left}) _expand(
    String sql,
    Object? bindings,
    String Function(int index) placeholder,
    int Function(String sql, int start) skip,
  ) {
    final positional = bindings is List<Object?> ? bindings : null;
    final named = bindings is Map<String, Object?> ? bindings : null;
    final values = <Object?>[];
    final used = named == null ? null : <String>{};
    final numbered = placeholder(1) != '?';
    final length = sql.length;
    // What stays as it is goes over in runs: `sql[copied..i)` still has to.
    final out = StringBuffer();
    var copied = 0;
    void put(String text, int start, int end) {
      if (copied < start) {
        out.write(sql.substring(copied, start));
      }
      out.write(text);
      copied = end;
    }

    var positionalIndex = 0;
    var i = 0;
    while (i < length) {
      switch (sql.codeUnitAt(i)) {
        // String literals, quoted identifiers and comments are copied
        // verbatim: ' " ` - / # [
        case 0x27 || 0x22 || 0x60 || 0x2d || 0x2f || 0x23 || 0x5b:
          final end = skip(sql, i);
          i = end > i ? end : i + 1;
        case 0x3f: // ?
          if (numbered && sql.startsWith('?', i + 1)) {
            put('?', i, i + 2);
            i += 2;
            continue;
          }
          // `?|`, `?&` and `?` followed by space+identifier are JSON operators
          // only when no positional bindings remain; otherwise treat as a slot.
          if (positional != null && positionalIndex < positional.length) {
            values.add(positional[positionalIndex++]);
            if (numbered) {
              put(placeholder(values.length), i, i + 1);
            }
          }
          i++;
        case 0x3a when named != null: // :
          final isCast = sql.startsWith(':', i + 1);
          final prevIsColon = i > 0 && sql.codeUnitAt(i - 1) == 0x3a;
          if (!isCast &&
              !prevIsColon &&
              i + 1 < length &&
              _nameStart.hasMatch(sql[i + 1])) {
            var end = i + 1;
            while (end < length && _nameChar.hasMatch(sql[end])) {
              end++;
            }
            final name = sql.substring(i + 1, end);
            if (named.containsKey(name)) {
              values.add(named[name]);
              used!.add(name);
              put(placeholder(values.length), i, end);
              i = end;
              continue;
            }
          }
          i++;
        default:
          i++;
      }
    }
    final left =
        (positional?.length ?? 0) -
        positionalIndex +
        (named?.length ?? 0) -
        (used?.length ?? 0);
    if (copied == 0) {
      return (sql, values, left: left);
    }
    put('', length, length);
    return (out.toString(), values, left: left);
  }

  /// The end of the string literal, quoted identifier or comment that starts
  /// at [start] in [sql], where a `?` is text; [start] when none does.
  @internal
  static int skipText(String sql, int start) {
    switch (sql[start]) {
      case final quote && ("'" || '"' || '`'):
        return _closingQuote(
          sql,
          start,
          quote,
          backslashes: quote == "'" && _escapeString(sql, start),
        );
      case '-' when sql.startsWith('-', start + 1):
        final end = sql.indexOf('\n', start);
        return end == -1 ? sql.length : end;
      case '/' when sql.startsWith('*', start + 1):
        final end = sql.indexOf('*/', start + 2);
        return end == -1 ? sql.length : end + 2;
      default:
        return start;
    }
  }

  /// How many placeholders [sql] has where they are numbered (PostgreSQL):
  /// its `?` outside strings, quoted names and comments that are not the
  /// operator `??`.
  @internal
  static int countNumbered(String sql) {
    var count = 0;
    for (var i = 0; i < sql.length; i++) {
      final end = skipText(sql, i);
      if (end > i) {
        i = end - 1;
      } else if (sql[i] == '?') {
        if (sql.startsWith('?', i + 1)) {
          i++;
        } else {
          count++;
        }
      }
    }
    return count;
  }

  /// How many placeholders [sql] has where they stay `?` (SQLite, and with
  /// [mysql] MySQL and MariaDB), and whether another `?` in it is text: in a
  /// string, a quoted name or a comment.
  @internal
  static (int, bool) countPositional(String sql, {required bool mysql}) {
    if (!mysql) {
      return _countPositional(sql, _skipSqliteText);
    }
    final escaped = _countPositional(sql, skipMySqlText);
    if (!sql.contains(r'\')) {
      return escaped;
    }
    // Under `NO_BACKSLASH_ESCAPES` it escapes nothing, and nothing here knows
    // the mode: the reading with more placeholders refuses less.
    final plain = _countPositional(
      sql,
      (sql, i) => skipMySqlText(sql, i, backslashes: false),
    );
    return plain.$1 > escaped.$1 ? plain : escaped;
  }

  static (int, bool) _countPositional(
    String sql,
    int Function(String sql, int start) skip,
  ) {
    var count = 0;
    var inText = false;
    for (var i = 0; i < sql.length; i++) {
      final end = skip(sql, i);
      if (end > i) {
        inText = inText || sql.substring(i, end).contains('?');
        i = end - 1;
      } else if (sql[i] == '?') {
        count++;
      }
    }
    return (count, inText);
  }

  /// [skipText] as SQLite reads it: `[name]` is a quoted name too.
  static int _skipSqliteText(String sql, int start) {
    if (sql[start] == '[') {
      final end = sql.indexOf(']', start);
      return end == -1 ? sql.length : end + 1;
    }
    return skipText(sql, start);
  }

  /// [skipText] as MySQL and MariaDB read it: a backslash escapes in a string,
  /// `#` begins a comment, `--` only before a blank, and `/*! ... */` is SQL.
  @internal
  static int skipMySqlText(String sql, int start, {bool backslashes = true}) {
    int line() {
      final end = sql.indexOf('\n', start);
      return end == -1 ? sql.length : end;
    }

    switch (sql[start]) {
      case final quote && ("'" || '"'):
        return _closingQuote(sql, start, quote, backslashes: backslashes);
      case '#':
        return line();
      case '-' when sql.startsWith('-', start + 1):
        return start + 2 == sql.length || sql.codeUnitAt(start + 2) <= 0x20
            ? line()
            : start;
      case '/'
          when sql.startsWith('*!', start + 1) ||
              sql.startsWith('*M!', start + 1):
        return start;
      default:
        return skipText(sql, start);
    }
  }

  /// Whether the string at [start] is PostgreSQL's `E'...'`, in which a
  /// backslash escapes the character after it.
  static bool _escapeString(String sql, int start) =>
      start > 0 &&
      (sql[start - 1] == 'E' || sql[start - 1] == 'e') &&
      (start == 1 || !_nameChar.hasMatch(sql[start - 2]));

  static int _closingQuote(
    String sql,
    int start,
    String quote, {
    required bool backslashes,
  }) {
    var i = start + 1;
    while (i < sql.length) {
      if (backslashes && sql[i] == r'\') {
        i += 2;
        continue;
      }
      if (sql[i] == quote) {
        if (i + 1 < sql.length && sql[i + 1] == quote) {
          i += 2; // escaped quote ('')
          continue;
        }
        return i + 1;
      }
      i++;
    }
    return sql.length;
  }
}
