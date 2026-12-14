/// Reads SQLite's columns, generated ones included, and the expressions of
/// the generated ones from the `CREATE TABLE` statement `sqlite_master`
/// keeps, as Laravel's `SQLiteProcessor::processColumns` does with a
/// regular expression: `PRAGMA table_xinfo` says which columns are
/// generated (`hidden` 2 and 3) but not how. Internal to the schema
/// library.
library;

import '../query_executor.dart';

/// The rows of `PRAGMA table_xinfo` for the table [wrapped] (quoted), or
/// those of `PRAGMA table_info` (without `hidden`, so none counts as
/// generated) when `table_xinfo` gives none: a SQLite library older than
/// 3.26 does not know it and ignores the pragma, as SQLite ignores every
/// unknown pragma. Generated columns came in 3.31, so such a library has
/// none to list.
Future<List<Map<String, Object?>>> sqliteTableColumns(
  QueryExecutor executor,
  String wrapped,
) async {
  final rows = await executor.select('PRAGMA table_xinfo($wrapped)');
  if (rows.isNotEmpty) {
    return rows;
  }
  return executor.select('PRAGMA table_info($wrapped)');
}

/// The expression of every generated column of [createSql], by column name
/// as `PRAGMA table_xinfo` gives it (unquoted).
///
/// A column definition is generated when it has `AS (...)` outside any
/// parentheses of its own (`GENERATED ALWAYS` may come before it). Quoted
/// names and strings, comments and nested parentheses are skipped, so a
/// comma or `AS` inside them does not count. The expression is the text
/// between the parentheses, trimmed.
Map<String, String> sqliteGenerationExpressions(String createSql) {
  final result = <String, String>{};
  for (final definition in _definitions(createSql)) {
    final named = _leadingName(definition);
    if (named == null) {
      continue;
    }
    final expression = _expression(definition, named.end);
    if (expression != null) {
      result[named.name] = expression;
    }
  }
  return result;
}

/// [expression] with its references to column [from] renamed to [to],
/// written by [wrap]: a bare name (in any case, as SQLite compares them) or
/// a quoted one. What only looks like a name keeps its text: a string, a
/// comment, a function (a name followed by `(`), a qualified name (`t.a`),
/// the type of `CAST(... AS type)`, the collation after `COLLATE`, and the
/// `x` of a blob literal (`x'00'`).
String sqliteRenameColumnReferences(
  String expression,
  String from,
  String to,
  String Function(String) wrap,
) {
  final target = from.toLowerCase();
  final out = StringBuffer();
  var depth = 0;
  // The depth of the `CAST(` whose type is being read, or null.
  int? castType;
  var afterCollate = false;
  var i = 0;
  while (i < expression.length) {
    final c = expression[i];
    final skipped = _skip(expression, i);
    if (skipped != i) {
      final text = expression.substring(i, skipped);
      final quoted = c == '"' || c == '`' || c == '[';
      final inner = text.length < 2 ? text : text.substring(1, text.length - 1);
      final name = c == '[' ? inner : inner.replaceAll('$c$c', c);
      final isName = quoted && castType == null && !afterCollate;
      out.write(isName && name.toLowerCase() == target ? wrap(to) : text);
      if (quoted) {
        afterCollate = false;
      }
      i = skipped;
      continue;
    }
    if (!_isWord(c)) {
      if (c == '(') {
        depth++;
      } else if (c == ')') {
        depth--;
        if (castType != null && depth < castType) {
          castType = null;
        }
      }
      out.write(c);
      i++;
      continue;
    }
    var end = i;
    while (end < expression.length && _isWord(expression[end])) {
      end++;
    }
    final word = expression.substring(i, end);
    final upper = word.toUpperCase();
    final call = _skipSpace(expression, end);
    final isFunction = call < expression.length && expression[call] == '(';
    final qualified = i > 0 && expression[i - 1] == '.';
    final blob = end < expression.length && expression[end] == "'";
    final isName =
        !isFunction && !qualified && !blob && castType == null && !afterCollate;
    out.write(isName && word.toLowerCase() == target ? wrap(to) : word);
    afterCollate = upper == 'COLLATE';
    if (upper == 'AS' && castType == null) {
      castType = depth;
    }
    i = end;
  }
  return out.toString();
}

/// The parts of the outer parentheses of [sql], split at their commas: the
/// column definitions and table constraints.
List<String> _definitions(String sql) {
  final parts = <String>[];
  var depth = 0;
  var start = 0;
  var i = 0;
  while (i < sql.length) {
    final skipped = _skip(sql, i);
    if (skipped != i) {
      i = skipped;
      continue;
    }
    switch (sql[i]) {
      case '(':
        depth++;
        if (depth == 1) {
          start = i + 1;
        }
      case ')':
        depth--;
        if (depth == 0) {
          parts.add(sql.substring(start, i));
          return parts;
        }
      case ',' when depth == 1:
        parts.add(sql.substring(start, i));
        start = i + 1;
    }
    i++;
  }
  return parts;
}

/// The keywords a table constraint starts with: such a part names no
/// column.
const Set<String> _constraintWords = {
  'CONSTRAINT',
  'PRIMARY',
  'UNIQUE',
  'CHECK',
  'FOREIGN',
};

/// The column name [definition] starts with, unquoted, and where it ends;
/// null for a table constraint.
({String name, int end})? _leadingName(String definition) {
  final i = _skipSpace(definition, 0);
  if (i >= definition.length) {
    return null;
  }
  final quote = definition[i];
  if (const {'"', '`', "'", '['}.contains(quote)) {
    final end = _skip(definition, i);
    final inner = definition.substring(i + 1, end - 1);
    return (
      name: quote == '[' ? inner : inner.replaceAll('$quote$quote', quote),
      end: end,
    );
  }
  var end = i;
  while (end < definition.length && _isWord(definition[end])) {
    end++;
  }
  final name = definition.substring(i, end);
  if (name.isEmpty || _constraintWords.contains(name.toUpperCase())) {
    return null;
  }
  return (name: name, end: end);
}

/// The text inside `AS (...)` of [definition] after [from], or null.
String? _expression(String definition, int from) {
  var i = from;
  while (i < definition.length) {
    final skipped = _skip(definition, i);
    if (skipped != i) {
      i = skipped;
      continue;
    }
    if (definition[i] == '(') {
      // `VARCHAR(255)`, `DEFAULT (...)`, `CHECK (...)`: not the column's own.
      i = _closing(definition, i) + 1;
      continue;
    }
    if (!_isWord(definition[i])) {
      i++;
      continue;
    }
    var end = i;
    while (end < definition.length && _isWord(definition[end])) {
      end++;
    }
    if (definition.substring(i, end).toUpperCase() == 'AS') {
      final open = _skipSpace(definition, end);
      if (open < definition.length && definition[open] == '(') {
        final close = _closing(definition, open);
        return definition
            .substring(open + 1, close.clamp(open + 1, definition.length))
            .trim();
      }
    }
    i = end;
  }
  return null;
}

/// The index of the `)` that closes the `(` at [open] (the length of [s]
/// when none does).
int _closing(String s, int open) {
  var depth = 0;
  var i = open;
  while (i < s.length) {
    final skipped = _skip(s, i);
    if (skipped != i) {
      i = skipped;
      continue;
    }
    if (s[i] == '(') {
      depth++;
    } else if (s[i] == ')') {
      depth--;
      if (depth == 0) {
        return i;
      }
    }
    i++;
  }
  return s.length;
}

/// The index past the whitespace and comments at [i].
int _skipSpace(String s, int i) {
  while (i < s.length) {
    if (s[i].trim().isEmpty) {
      i++;
      continue;
    }
    if (s.startsWith('--', i) || s.startsWith('/*', i)) {
      i = _skip(s, i);
      continue;
    }
    break;
  }
  return i;
}

/// The index past the quoted name, string or comment that starts at [i],
/// or [i] when none starts there. A doubled quote stays inside.
int _skip(String s, int i) {
  final c = s[i];
  if (c == '"' || c == '`' || c == "'") {
    var j = i + 1;
    while (j < s.length) {
      if (s[j] == c) {
        if (j + 1 < s.length && s[j + 1] == c) {
          j += 2;
          continue;
        }
        return j + 1;
      }
      j++;
    }
    return s.length;
  }
  if (c == '[') {
    final end = s.indexOf(']', i + 1);
    return end == -1 ? s.length : end + 1;
  }
  if (s.startsWith('--', i)) {
    final end = s.indexOf('\n', i);
    return end == -1 ? s.length : end + 1;
  }
  if (s.startsWith('/*', i)) {
    final end = s.indexOf('*/', i + 2);
    return end == -1 ? s.length : end + 2;
  }
  return i;
}

bool _isWord(String c) {
  final unit = c.codeUnitAt(0);
  return (unit >= 0x30 && unit <= 0x39) ||
      (unit >= 0x41 && unit <= 0x5a) ||
      (unit >= 0x61 && unit <= 0x7a) ||
      unit == 0x5f ||
      unit == 0x24 ||
      unit > 0x7f;
}
