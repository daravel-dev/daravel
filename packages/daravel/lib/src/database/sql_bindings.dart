import 'package:meta/meta.dart';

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
  static (String, List<Object?>) expand(
    String sql,
    Object? bindings,
    String Function(int index) placeholder,
  ) {
    final positional = bindings is List<Object?> ? bindings : null;
    final named = bindings is Map<String, Object?> ? bindings : null;
    final out = StringBuffer();
    final values = <Object?>[];
    final numbered = placeholder(1) != '?';
    var positionalIndex = 0;
    var i = 0;
    while (i < sql.length) {
      final char = sql[i];
      // String literals, quoted identifiers and comments are copied verbatim.
      final end = skipText(sql, i);
      if (end > i) {
        out.write(sql.substring(i, end));
        i = end;
        continue;
      }
      if (numbered && char == '?' && sql.startsWith('?', i + 1)) {
        out.write('?');
        i += 2;
        continue;
      }
      if (char == '?' && positional != null) {
        // `?|`, `?&` and `?` followed by space+identifier are JSON operators
        // only when no positional bindings remain; otherwise treat as a slot.
        if (positionalIndex < positional.length) {
          values.add(positional[positionalIndex++]);
          out.write(placeholder(values.length));
          i++;
          continue;
        }
      }
      if (char == ':' && named != null) {
        final isCast = i + 1 < sql.length && sql[i + 1] == ':';
        final prevIsColon = i > 0 && sql[i - 1] == ':';
        if (!isCast &&
            !prevIsColon &&
            i + 1 < sql.length &&
            _nameStart.hasMatch(sql[i + 1])) {
          var end = i + 1;
          while (end < sql.length && _nameChar.hasMatch(sql[end])) {
            end++;
          }
          final name = sql.substring(i + 1, end);
          if (named.containsKey(name)) {
            values.add(named[name]);
            out.write(placeholder(values.length));
            i = end;
            continue;
          }
        }
      }
      out.write(char);
      i++;
    }
    if (positional != null && positionalIndex != positional.length) {
      throw ArgumentError(
        'SQL expects $positionalIndex positional binding(s) but ${positional.length} were given.',
      );
    }
    return (out.toString(), values);
  }

  /// The end of the string literal, quoted identifier or comment that starts
  /// at [start] in [sql], where a `?` is text; [start] when none does.
  @internal
  static int skipText(String sql, int start) {
    switch (sql[start]) {
      case final quote && ("'" || '"' || '`'):
        return _closingQuote(sql, start, quote);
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

  /// Whether the string at [start] is PostgreSQL's `E'...'`, in which a
  /// backslash escapes the character after it.
  static bool _escapeString(String sql, int start) =>
      start > 0 &&
      (sql[start - 1] == 'E' || sql[start - 1] == 'e') &&
      (start == 1 || !_nameChar.hasMatch(sql[start - 2]));

  static int _closingQuote(String sql, int start, String quote) {
    final backslashes = quote == "'" && _escapeString(sql, start);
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
