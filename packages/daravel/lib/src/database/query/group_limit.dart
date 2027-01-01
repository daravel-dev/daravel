import '../query_executor.dart';
import '../sql_bindings.dart';
import 'query_ast.dart';

/// The limit and offset of an eager-load batch query, applied to each
/// parent instead of the whole batch (#869), as Laravel 11's `groupLimit`.
///
/// The query runs as written, without its orders, limit and offset, as a
/// derived table ([sourceAlias]); its rows are numbered there with
/// `ROW_NUMBER() OVER (PARTITION BY ...)` by the names they have, so an
/// order by an alias reads the value the query selected; and those of each
/// parent past [offset] up to [offset] + [limit] are kept. An order the
/// rows do not hold is selected too, under a reserved name the rows read
/// drop.
///
/// Internal to eager loading (`ModelQuery.readPerParent`): it is not
/// exported, and the query's own limit and offset are moved here once its
/// global scopes are applied.
final class GroupLimit {
  /// The bounds [limit] and [offset] for each value of [partition].
  const GroupLimit({
    required this.partition,
    required this.table,
    required this.key,
    this.limit,
    this.offset,
  });

  /// The name of the column holding the parent's key in the rows
  /// (`post_id`, `pivot_user_id`, `laravel_through_key`).
  final String partition;

  /// The related table, which a bare column the query orders by is read
  /// from.
  final String table;

  /// The related model's key, qualified (`comments.id`), breaking ties in
  /// the query's order when the rows can hold it: not in a grouped query,
  /// nor in a `DISTINCT` one that does not select it.
  final String key;

  /// The rows kept for each parent, or null for every one.
  final int? limit;

  /// The rows skipped for each parent, or null for none.
  final int? offset;

  /// The start of the names the numbered query adds: a column or alias so
  /// named is refused in the selection.
  static const String reservedPrefix = '__daravel_';

  /// The row number the query adds and the rows read drop.
  static const String rowNumberColumn = '__daravel_group_row';

  /// The alias of the numbered rows.
  static const String tableAlias = '__daravel_group';

  /// The alias of the query's own rows, which are numbered.
  static const String sourceAlias = '__daravel_group_source';

  /// The name of the [index]-th expression selected only to number the
  /// rows by.
  static String orderColumn(int index) => '${reservedPrefix}order_$index';
}

/// What a select list projects, for a query on [table]: the tables it
/// selects every column of, and the name in the rows of each column it
/// lists. A raw entry is read as a comma-separated list; an expression
/// that is neither a column nor aliased has a name only the database knows
/// and is left out. On PostgreSQL ([dialect]) the unquoted names of a raw
/// entry are read in lower case, as it folds them.
final class Projection {
  /// Reads [columns], a select list on [table] (empty: every column).
  Projection(List<Object> columns, this.table, {this.dialect}) {
    if (columns.isEmpty) {
      wildcards.add(table);
      return;
    }
    for (final column in columns) {
      switch (column) {
        case SubSelect(:final alias):
          _output(alias, null);
          aliases.add(alias);
        case RawExpression(:final sql):
          final text = withoutComments(sql, dialect: dialect);
          hasUnknown = hasUnknown || _mayHideEntries(text);
          for (final part in parts(text, backslashEscapes: _backslashes)) {
            _entry(folded(part));
          }
        case String():
          _entry(column);
      }
    }
  }

  /// The database the select list is written for, when known.
  final SqlDialect? dialect;

  bool get _backslashes =>
      dialect == SqlDialect.mysql || dialect == SqlDialect.mariadb;

  /// [sql] as the database reads its unquoted names: in lower case on
  /// PostgreSQL.
  String folded(String sql) {
    if (dialect != SqlDialect.postgres) {
      return sql;
    }
    final buffer = StringBuffer();
    String? quote;
    for (var i = 0; i < sql.length; i++) {
      final char = sql[i];
      if (quote != null) {
        if (char == quote) {
          quote = null;
        }
        buffer.write(char);
      } else if (char == "'" || char == '"') {
        quote = char;
        buffer.write(char);
      } else {
        buffer.write(char.toLowerCase());
      }
    }
    return '$buffer';
  }

  /// The names of the listed entries that are aliases of an expression or
  /// of a column of another name (`points * 2 AS score`, a `withCount`
  /// column), which the database reads in an `ORDER BY` only on their own.
  final Set<String> aliases = {};

  /// The query's table, which a bare name reads from.
  final String table;

  /// The tables every column of which is selected (`posts.*`; `*` is
  /// [table]'s).
  final Set<String> wildcards = {};

  /// Whether a bare `*` is selected, which gives the joined tables' columns
  /// too.
  bool isOfAllTables = false;

  /// The name in the rows of each listed column, by its qualified source:
  /// `posts.title` → `title`, `role_user.user_id as pivot_user_id` →
  /// `pivot_user_id`.
  final Map<String, String> sources = {};

  /// The names of the listed entries in the rows.
  final Set<String> outputs = {};

  /// Whether the rows may have a name that is not among [outputs]: that of an
  /// expression without `AS`, which the database gives or the text hides
  /// (`nick 'name'`, `posts.name::text`, `(posts).*`).
  bool hasUnknown = false;

  /// What has each of [outputs], in lower case: a column with its table, or
  /// null for an expression.
  final Map<String, Set<String?>> _named = {};

  /// Whether [sql], a raw entry without its comments, may have more entries
  /// than [parts] finds: a quote may begin or end where it sees none (behind a
  /// backslash, between dollars, in the brackets of a name), and so may a
  /// comment (`/*! ... */` is none to MySQL, nor is `1--1`).
  bool _mayHideEntries(String sql) =>
      sql.contains('--') ||
      sql.contains('/*') ||
      sql.contains('*/') ||
      switch (dialect) {
        SqlDialect.postgres => sql.contains(r'\') || sql.contains(r'$'),
        SqlDialect.mysql || SqlDialect.mariadb => sql.contains(r'\'),
        SqlDialect.sqlite => sql.contains('['),
        _ => true,
      };

  static const String _q = r'''[`"]?''';
  // An identifier: not a number (`1 AS one` reads no column).
  static const String _name = r'([A-Za-z_]\w*)';
  static final RegExp _wildcard = RegExp('^$_q$_name$_q\\.\\*\$');
  static final RegExp _reference = RegExp(
    '^$_q$_name$_q(?:\\.$_q$_name$_q)?\$',
  );
  static final RegExp _alias = RegExp(
    '^(.+?)\\s+as\\s+$_q(\\w+)$_q\$',
    caseSensitive: false,
    dotAll: true,
  );
  // An alias without `AS`: an identifier after a complete expression.
  static final RegExp _implicitAlias = RegExp(
    '^(.*[\\w)\'"`])\\s+$_q(\\w+)$_q\$',
    dotAll: true,
  );

  /// The number of a row, which SQLite calls by the name of the key.
  static final RegExp rowNumber = RegExp(
    '(?:^|\\.)$_q(?:rowid|oid|_rowid_)$_q\$',
    caseSensitive: false,
  );
  static const Set<String> _keywords = {
    'and', 'asc', 'case', 'desc', 'distinct', 'else', 'end', 'false', 'in', //
    'is', 'like', 'not', 'null', 'or', 'then', 'true', 'when',
  };

  void _entry(String entry) {
    final text = entry.trim();
    if (text == '*') {
      wildcards.add(table);
      isOfAllTables = true;
      return;
    }
    if (_wildcard.firstMatch(text) case final match?) {
      wildcards.add(match[1]!);
      return;
    }
    if (_reference.firstMatch(text) case final match?) {
      _output(match[2] ?? match[1]!, _qualified(match));
      // `"name"` is a text to MySQL, and PostgreSQL has called `true` `bool`.
      hasUnknown =
          hasUnknown ||
          _keywords.contains(text.toLowerCase()) ||
          (_backslashes && text.contains('"')) ||
          (dialect == SqlDialect.sqlite && rowNumber.hasMatch(text));
      return;
    }
    final named = _alias.firstMatch(text);
    // Without `AS` the last word may be one of the expression
    // (`posts.name::character varying`).
    hasUnknown = hasUnknown || named == null;
    final aliased =
        named ??
        switch (_implicitAlias.firstMatch(text)) {
          final match? when !_keywords.contains(match[2]!.toLowerCase()) =>
            match,
          _ => null,
        };
    if (aliased != null) {
      final name = aliased[2]!;
      final source = _reference.firstMatch(aliased[1]!.trim());
      _output(name, source == null ? null : _qualified(source));
      if (source == null || (source[2] ?? source[1]) != name) {
        aliases.add(name);
      }
    }
  }

  /// [sql] with a blank for each comment, as [dialect] writes them.
  static String withoutComments(String sql, {SqlDialect? dialect}) {
    final mysql = dialect?.isMySqlFamily ?? false;
    if (!sql.contains('--') &&
        !sql.contains('/*') &&
        !(mysql && sql.contains('#'))) {
      return sql;
    }
    final out = StringBuffer();
    for (var i = 0; i < sql.length;) {
      final end = mysql
          ? SqlBindings.skipMySqlText(sql, i)
          : SqlBindings.skipText(sql, i);
      final comment = end > i && '-/#'.contains(sql[i]);
      final next = end > i ? end : i + 1;
      out.write(comment ? ' ' : sql.substring(i, next));
      i = next;
    }
    return '$out';
  }

  void _output(String name, String? source) {
    outputs.add(name);
    (_named[name.toLowerCase()] ??= {}).add(source);
    if (source != null) {
      sources.putIfAbsent(source, () => name);
    }
  }

  String _qualified(RegExpMatch reference) => reference[2] == null
      ? '$table.${reference[1]}'
      : '${reference[1]}.${reference[2]}';

  /// The name in the rows of [column]: a bare name the list holds, or the
  /// listed or wildcard column it reads (a bare name from [table]); null
  /// when the rows do not hold it.
  String? outputOf(String column) {
    final reference = _reference.firstMatch(column.trim());
    if (reference == null) {
      return null;
    }
    if (reference[2] == null && outputs.contains(reference[1])) {
      return reference[1];
    }
    final source = _qualified(reference);
    final dot = source.indexOf('.');
    return sources[source] ??
        (wildcards.contains(source.substring(0, dot))
            ? source.substring(dot + 1)
            : null);
  }

  /// Whether the rows hold [column] (bare: [table]'s) under its own name:
  /// listed, aliased to it from an expression, or under a wildcard of its
  /// table; not when that name is another table's column.
  bool holds(String column) {
    final reference = _reference.firstMatch(column.trim());
    if (reference == null) {
      return false;
    }
    final source = _qualified(reference);
    final dot = source.indexOf('.');
    final name = source.substring(dot + 1);
    return wildcards.contains(source.substring(0, dot)) ||
        sources[source] == name ||
        (outputs.contains(name) &&
            !sources.entries.any((e) => e.value == name && e.key != source));
  }

  /// Whether what the rows have under the name of [column], which is written
  /// with its table, is that column for certain: nothing else that is selected
  /// may give that name too, and nothing may have a name that is not known.
  /// [hasJoins] tells whether the query joins tables.
  bool holdsAlone(String column, {required bool hasJoins}) {
    final dot = column.lastIndexOf('.');
    final of = column.substring(0, dot);
    final name = column.substring(dot + 1);
    final named = _named[name.toLowerCase()];
    return !hasUnknown &&
        (sources[column] == name || wildcards.contains(of)) &&
        !(isOfAllTables && hasJoins) &&
        wildcards.every((table) => table == of) &&
        (named == null || named.every((source) => source == column));
  }

  /// Whether [name] is listed, and only as the alias of one thing (it is none in
  /// `distinct city`).
  bool isAlias(String name) {
    final named = _named[name.toLowerCase()];
    return aliases.contains(name) &&
        named!.length == 1 &&
        !_keywords.contains(named.single?.split('.').last.toLowerCase());
  }

  /// Whether one of these entries may have the name [alias] in the rows.
  bool mayName(String alias) =>
      hasUnknown ||
      wildcards.isNotEmpty ||
      _named.containsKey(alias.toLowerCase());

  /// [sql] split at its commas outside parentheses, quotes and comments
  /// (`/* */`, `--`); with [backslashEscapes] (MySQL) a backslash escapes
  /// the character after it in a quoted string.
  static List<String> parts(String sql, {bool backslashEscapes = false}) {
    final parts = <String>[];
    var depth = 0;
    var start = 0;
    String? quote;
    for (var i = 0; i < sql.length; i++) {
      final char = sql[i];
      if (quote != null) {
        if (backslashEscapes && char == r'\' && quote != '`') {
          i++;
        } else if (char == quote) {
          quote = null;
        }
      } else if (char == "'" || char == '"' || char == '`') {
        quote = char;
      } else if (char == '/' && sql.startsWith('/*', i)) {
        final end = sql.indexOf('*/', i + 2);
        i = end < 0 ? sql.length : end + 1;
      } else if (char == '-' && sql.startsWith('--', i)) {
        final end = sql.indexOf('\n', i);
        i = end < 0 ? sql.length : end;
      } else if (char == '(') {
        depth++;
      } else if (char == ')') {
        depth--;
      } else if (char == ',' && depth == 0) {
        parts.add(sql.substring(start, i));
        start = i + 1;
      }
    }
    return parts..add(sql.substring(start));
  }

  /// The names [sql] uses on their own (not after a `.`), outside strings:
  /// an alias among them is read where a column of that name would be.
  static Set<String> namesIn(String sql) {
    final names = <String>{};
    final name = RegExp(r'[A-Za-z_]\w*');
    for (var i = 0; i < sql.length; i++) {
      final char = sql[i];
      if (char == "'") {
        final end = sql.indexOf("'", i + 1);
        i = end < 0 ? sql.length : end;
      } else if (char == '"' || char == '`') {
        final end = sql.indexOf(char, i + 1);
        if (end < 0) {
          break;
        }
        if (i == 0 || sql[i - 1] != '.') {
          names.add(sql.substring(i + 1, end));
        }
        i = end;
      } else if (name.matchAsPrefix(sql, i) case final match?
          when i == 0 || !RegExp(r'[\w.]').hasMatch(sql[i - 1])) {
        names.add(match[0]!);
        i = match.end - 1;
      }
    }
    return names;
  }
}
