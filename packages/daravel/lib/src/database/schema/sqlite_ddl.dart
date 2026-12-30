/// Reads the `CREATE TABLE` and `CREATE INDEX` statements `sqlite_master`
/// keeps, so that a table rebuild can change the parts it must and leave
/// every other character as it was written: SQLite's pragmas do not report
/// a `CHECK`, a collation, a conflict clause or `STRICT`. Internal to the
/// schema library.
library;

/// What a [SqliteToken] is.
enum SqliteTokenKind {
  /// A keyword or a bare name.
  word,

  /// A name in `"`, `` ` `` or `[ ]`.
  quoted,

  /// A string or blob literal.
  string,

  /// A number.
  number,

  /// Any other single character.
  symbol,
}

/// One token of a statement; blanks and comments are between tokens.
final class SqliteToken {
  /// The token [text] at [start].
  const SqliteToken(this.kind, this.text, this.start);

  /// What it is.
  final SqliteTokenKind kind;

  /// Its text, quotes included.
  final String text;

  /// Where it starts.
  final int start;

  /// Where it ends.
  int get end => start + text.length;

  /// Whether this is the keyword [upper] (given in upper case).
  bool isWord(String upper) =>
      kind == SqliteTokenKind.word && text.toUpperCase() == upper;

  /// Whether this is the character [symbol].
  bool isSymbol(String symbol) =>
      kind == SqliteTokenKind.symbol && text == symbol;

  /// The name this token gives, without its quotes.
  String get name {
    final quote = text[0];
    if (quote == '[') {
      return text.substring(1, text.length - 1);
    }
    if (quote == '"' || quote == '`' || quote == "'") {
      return text
          .substring(1, text.length - 1)
          .replaceAll('$quote$quote', quote);
    }
    return text;
  }
}

final RegExp _token = RegExp(
  r'(?<blank>\s+|--[^\n]*(?:\n|$)|/\*[\s\S]*?(?:\*/|$))'
  "|(?<string>[xX]?'[^']*(?:''[^']*)*')"
  r'|(?<quoted>"[^"]*(?:""[^"]*)*"|`[^`]*(?:``[^`]*)*`|\[[^\]]*\])'
  r'|(?<number>0[xX][0-9a-fA-F_]+|(?:\d[\d_]*(?:\.[\d_]*)?|\.\d[\d_]*)'
  r'(?:[eE][+-]?\d+)?)'
  r'|(?<word>[A-Za-z_\u0080-\uffff][A-Za-z0-9_$\u0080-\uffff]*)'
  r'|(?<symbol>[\s\S])',
);

/// The tokens of [sql].
List<SqliteToken> sqliteTokens(String sql) => [
  for (final match in _token.allMatches(sql))
    if (match.namedGroup('blank') == null)
      SqliteToken(
        match.namedGroup('string') != null
            ? SqliteTokenKind.string
            : match.namedGroup('quoted') != null
            ? SqliteTokenKind.quoted
            : match.namedGroup('number') != null
            ? SqliteTokenKind.number
            : match.namedGroup('word') != null
            ? SqliteTokenKind.word
            : SqliteTokenKind.symbol,
        match.group(0)!,
        match.start,
      ),
];

/// [name] in lower case as SQLite compares names: only the letters of ASCII
/// have one, so `"Ä"` and `"ä"` can be two columns of a table.
String sqliteFold(String name) => name.replaceAllMapped(
  RegExp('[A-Z]'),
  (letter) => letter[0]!.toLowerCase(),
);

/// Whether SQLite takes [a] and [b] for the same name.
bool sqliteSameName(String a, String b) => sqliteFold(a) == sqliteFold(b);

/// What a [SqliteClause] says.
enum SqliteClauseKind {
  /// `PRIMARY KEY`.
  primaryKey,

  /// `UNIQUE`.
  unique,

  /// `CHECK (...)`.
  check,

  /// `FOREIGN KEY ... REFERENCES`, or `REFERENCES` in a column.
  foreignKey,

  /// `[NOT] DEFERRABLE` in a column: part of the foreign key before it.
  deferrable,

  /// `[GENERATED ALWAYS] AS (...)`.
  generated,

  /// `COLLATE`.
  collate,

  /// `[NOT] NULL` or `DEFAULT`: what a column definition states itself.
  nullOrDefault,
}

/// A constraint of a column or of the table, with the blanks and comments
/// that follow it.
final class SqliteClause {
  /// The clause [text] of [kind], over [columns].
  const SqliteClause(
    this.kind,
    this.text, {
    this.name,
    this.columns = const [],
  });

  /// What it says.
  final SqliteClauseKind kind;

  /// Its text, as written.
  final String text;

  /// The name after `CONSTRAINT`, if any.
  final String? name;

  /// The columns of a table's key, unique or foreign key constraint; empty
  /// for a `CHECK` and for a clause of a column.
  final List<String> columns;

  /// Whether this constrains the column [column].
  bool names(String column) => columns.any((c) => sqliteSameName(c, column));

  /// Whether this constrains exactly [others], in their order.
  bool isOn(List<String> others) =>
      columns.length == others.length &&
      columns.indexed.every((c) => sqliteSameName(c.$2, others[c.$1]));

  /// Whether the text holds the keyword [upper].
  bool hasWord(String upper) => sqliteTokens(text).any((t) => t.isWord(upper));

  /// This clause with the expression between its parentheses given through
  /// [change]; for a `CHECK` or a generated column.
  SqliteClause mapExpression(String Function(String expression) change) {
    final tokens = sqliteTokens(text);
    final open = tokens.indexWhere((t) => t.isSymbol('('));
    if (open < 0) {
      return this;
    }
    final start = tokens[open].end;
    final end = tokens[_closing(tokens, open)].start;
    return SqliteClause(
      kind,
      text.replaceRange(start, end, change(text.substring(start, end))),
      name: name,
      columns: columns,
    );
  }

  /// This clause without the keyword [upper].
  SqliteClause without(String upper) {
    var result = text;
    for (final token in sqliteTokens(text).reversed) {
      if (token.isWord(upper)) {
        result = result.replaceRange(token.start, token.end, '');
      }
    }
    return SqliteClause(kind, result, name: name, columns: columns);
  }
}

/// A column definition: [head] (the name and the type) and its clauses.
final class SqliteColumnSql {
  /// The column [name], written as [head] and [clauses].
  SqliteColumnSql(this.name, this.head, this.clauses);

  /// The name, unquoted.
  final String name;

  /// The name and the type as written, with the blanks around them.
  final String head;

  /// The constraints, in order.
  final List<SqliteClause> clauses;

  /// Whether SQLite computes the column.
  bool get isGenerated => has(SqliteClauseKind.generated);

  /// Whether a clause of [kind] is there.
  bool has(SqliteClauseKind kind) => clauses.any((c) => c.kind == kind);

  /// Takes the foreign key [clause] out, with its `DEFERRABLE`.
  void removeForeignKey(SqliteClause clause) {
    final at = clauses.indexOf(clause);
    var end = at + 1;
    while (end < clauses.length &&
        clauses[end].kind == SqliteClauseKind.deferrable) {
      end++;
    }
    clauses.removeRange(at, end);
  }

  @override
  String toString() {
    final buffer = StringBuffer(head);
    var before = head;
    for (final clause in clauses) {
      if (before.trimRight() == before &&
          clause.text.trimLeft() == clause.text) {
        buffer.write(' ');
      }
      buffer.write(before = clause.text);
    }
    return '$buffer';
  }
}

/// A `CREATE TABLE` statement in parts. [toString] of one that was not
/// changed gives the statement back, but for a comma between two table
/// constraints written without one.
final class SqliteTableSql {
  SqliteTableSql._(this._head, this.columns, this.constraints, this._options);

  /// Reads [sql]. Throws a [FormatException] when it is not a
  /// `CREATE TABLE` with a list of columns.
  factory SqliteTableSql.parse(String sql) {
    final tokens = sqliteTokens(sql);
    final open = tokens.indexWhere((t) => t.isSymbol('('));
    if (open < 3 || !tokens[0].isWord('CREATE') || !tokens[1].isWord('TABLE')) {
      throw FormatException('not a CREATE TABLE', sql);
    }
    final close = _closing(tokens, open);
    final columns = <SqliteColumnSql>[];
    final constraints = <SqliteClause>[];
    var first = open + 1;
    var start = tokens[open].end;
    for (var i = first; i <= close; i++) {
      if (tokens[i].isSymbol('(')) {
        i = _closing(tokens, i);
        continue;
      }
      if (i != close && !tokens[i].isSymbol(',')) {
        continue;
      }
      if (i == first) {
        throw FormatException('an empty definition', sql);
      }
      final part = tokens.sublist(first, i);
      final end = tokens[i].start;
      if (_tableConstraints.any(part.first.isWord)) {
        constraints.addAll(_constraints(sql, part, start, end));
      } else {
        columns.add(_column(sql, part, start, end));
      }
      first = i + 1;
      start = tokens[i].end;
    }
    return SqliteTableSql._(
      sql.substring(0, tokens[open].end),
      columns,
      constraints,
      sql.substring(tokens[close].start),
    );
  }

  /// `CREATE TABLE name (`.
  final String _head;

  /// The columns, in order.
  final List<SqliteColumnSql> columns;

  /// The table constraints, in order.
  final List<SqliteClause> constraints;

  /// `)` and the table options.
  final String _options;

  bool _hasOption(String upper) =>
      sqliteTokens(_options).any((t) => t.isWord(upper));

  /// Whether the table is `STRICT`.
  bool get isStrict => _hasOption('STRICT');

  /// Whether the table is `WITHOUT ROWID`.
  bool get isWithoutRowid => _hasOption('WITHOUT');

  @override
  String toString() =>
      '$_head${[...columns, ...constraints.map((c) => c.text)].join(',')}'
      '$_options';
}

/// The keywords a table constraint starts with. SQLite takes none of them
/// as a bare column name.
const List<String> _tableConstraints = [
  'CONSTRAINT',
  'PRIMARY',
  'UNIQUE',
  'CHECK',
  'FOREIGN',
];

/// The index of the `)` closing the `(` at [open].
int _closing(List<SqliteToken> tokens, int open) {
  var depth = 0;
  for (var i = open; i < tokens.length; i++) {
    if (tokens[i].isSymbol('(')) {
      depth++;
    } else if (tokens[i].isSymbol(')') && --depth == 0) {
      return i;
    }
  }
  throw const FormatException('a parenthesis is not closed');
}

/// The table constraints in [tokens], from [start] to [end] of [sql]:
/// SQLite does not ask for a comma between two of them.
List<SqliteClause> _constraints(
  String sql,
  List<SqliteToken> tokens,
  int start,
  int end,
) {
  final found =
      <({SqliteClauseKind kind, int at, String? name, List<String> columns})>[];
  int? named;
  String? name;
  var i = 0;
  while (i < tokens.length) {
    final token = tokens[i];
    if (token.isSymbol('(')) {
      i = _closing(tokens, i) + 1;
      continue;
    }
    if (token.isWord('CONSTRAINT') && i + 1 < tokens.length) {
      // `CONSTRAINT a CONSTRAINT b CHECK (...)` is taken too.
      named ??= token.start;
      name = tokens[i + 1].name;
      i += 2;
      continue;
    }
    final kind = token.isWord('PRIMARY')
        ? SqliteClauseKind.primaryKey
        : token.isWord('UNIQUE')
        ? SqliteClauseKind.unique
        : token.isWord('CHECK')
        ? SqliteClauseKind.check
        : token.isWord('FOREIGN')
        ? SqliteClauseKind.foreignKey
        : null;
    if (kind != null) {
      found.add((
        kind: kind,
        at: named ?? token.start,
        name: name,
        columns: kind == SqliteClauseKind.check
            ? const []
            : _columnList(tokens, i),
      ));
      named = name = null;
    }
    i++;
  }
  return [
    for (final (n, clause) in found.indexed)
      SqliteClause(
        clause.kind,
        sql.substring(
          n == 0 ? start : clause.at,
          n + 1 < found.length ? found[n + 1].at : end,
        ),
        name: clause.name,
        columns: clause.columns,
      ),
  ];
}

/// The names that start the items of the first parentheses after [from].
List<String> _columnList(List<SqliteToken> tokens, int from) {
  final open = tokens.indexWhere((t) => t.isSymbol('('), from);
  if (open < 0) {
    throw const FormatException('a constraint without columns');
  }
  final close = _closing(tokens, open);
  return [
    for (var i = open + 1; i < close; i++)
      if (i == open + 1 || tokens[i - 1].isSymbol(',')) tokens[i].name,
  ];
}

/// The column definition in [tokens], from [start] to [end] of [sql].
SqliteColumnSql _column(
  String sql,
  List<SqliteToken> tokens,
  int start,
  int end,
) {
  final found = <({SqliteClauseKind kind, int at, String? name})>[];
  int? named;
  String? name;
  bool word(int i, String upper) =>
      i < tokens.length && tokens[i].isWord(upper);
  void add(SqliteClauseKind kind, int at) {
    found.add((kind: kind, at: named ?? tokens[at].start, name: name));
    named = name = null;
  }

  var i = 1;
  while (i < tokens.length) {
    if (tokens[i].isSymbol('(')) {
      i = _closing(tokens, i) + 1;
    } else if (word(i, 'CONSTRAINT') && i + 1 < tokens.length) {
      named ??= tokens[i].start;
      name = tokens[i + 1].name;
      i += 2;
    } else if (word(i, 'PRIMARY')) {
      add(SqliteClauseKind.primaryKey, i);
      i++;
    } else if (word(i, 'UNIQUE')) {
      add(SqliteClauseKind.unique, i);
      i++;
    } else if (word(i, 'CHECK')) {
      add(SqliteClauseKind.check, i);
      i++;
    } else if (word(i, 'COLLATE')) {
      add(SqliteClauseKind.collate, i);
      i += 2;
    } else if (word(i, 'NULL')) {
      add(SqliteClauseKind.nullOrDefault, i);
      i++;
    } else if (word(i, 'NOT') && word(i + 1, 'NULL')) {
      add(SqliteClauseKind.nullOrDefault, i);
      i += 2;
    } else if (word(i, 'DEFAULT')) {
      add(SqliteClauseKind.nullOrDefault, i);
      i++;
      if (i < tokens.length &&
          (tokens[i].isSymbol('-') || tokens[i].isSymbol('+'))) {
        i++;
      }
      // `DEFAULT NULL` is one clause; the parentheses of an expression are
      // skipped above.
      if (i < tokens.length && !tokens[i].isSymbol('(')) {
        i++;
      }
    } else if (word(i, 'DEFERRABLE') ||
        (word(i, 'NOT') && word(i + 1, 'DEFERRABLE'))) {
      add(SqliteClauseKind.deferrable, i);
      i += word(i, 'NOT') ? 2 : 1;
    } else if (word(i, 'GENERATED') && word(i + 1, 'ALWAYS')) {
      add(SqliteClauseKind.generated, i);
      i += word(i + 2, 'AS') ? 3 : 2;
    } else if (word(i, 'AS')) {
      add(SqliteClauseKind.generated, i);
      i++;
    } else if (word(i, 'REFERENCES')) {
      add(SqliteClauseKind.foreignKey, i);
      i += 2;
      if (i < tokens.length && tokens[i].isSymbol('(')) {
        i = _closing(tokens, i) + 1;
      }
      // `SET NULL` and `SET DEFAULT` are no clauses of the column.
      while (word(i, 'ON') || word(i, 'MATCH')) {
        i += word(i, 'MATCH')
            ? 2
            : (word(i + 2, 'SET') || word(i + 2, 'NO'))
            ? 4
            : 3;
      }
    } else {
      // The type, or the rest of a clause (`KEY ASC`, `ON CONFLICT FAIL`,
      // `STORED`).
      i++;
    }
  }
  return SqliteColumnSql(
    tokens.first.name,
    sql.substring(start, found.isEmpty ? end : found.first.at),
    [
      for (final (n, clause) in found.indexed)
        SqliteClause(
          clause.kind,
          sql.substring(
            clause.at,
            n + 1 < found.length ? found[n + 1].at : end,
          ),
          name: clause.name,
        ),
    ],
  );
}

/// Keywords of an expression that SQLite takes as no bare column name.
const Set<String> _reserved = {
  'AND',
  'BETWEEN',
  'CASE',
  'COLLATE',
  'DISTINCT',
  'ELSE',
  'ESCAPE',
  'EXISTS',
  'FROM',
  'IN',
  'IS',
  'ISNULL',
  'NOT',
  'NOTNULL',
  'NULL',
  'OR',
  'THEN',
  'WHEN',
  'WHERE',
};

/// The tokens of [tokens] that stand where a column name can: not a
/// keyword, a function (`lower(`), the table of `t.a`, the type of
/// `CAST(... AS type)`, the name after `COLLATE` nor the direction of an
/// index column (`a DESC`).
Iterable<SqliteToken> _columnNames(List<SqliteToken> tokens) sync* {
  var depth = 0;
  // The depth of the `CAST(` whose type is being read, or null.
  int? castType;
  for (final (i, token) in tokens.indexed) {
    final next = i + 1 < tokens.length ? tokens[i + 1] : null;
    if (token.isSymbol('(')) {
      depth++;
    } else if (token.isSymbol(')')) {
      depth--;
      if (castType != null && depth < castType) {
        castType = null;
      }
    } else if (token.isWord('AS')) {
      castType ??= depth;
    } else if ((token.kind == SqliteTokenKind.quoted ||
            (token.kind == SqliteTokenKind.word &&
                !_reserved.contains(token.text.toUpperCase()) &&
                !_isDirection(tokens, i))) &&
        castType == null &&
        !(i > 0 && tokens[i - 1].isWord('COLLATE')) &&
        !(next != null && (next.isSymbol('(') || next.isSymbol('.')))) {
      yield token;
    }
  }
}

/// Whether the token at [i] is the `ASC` or `DESC` after an index column,
/// and not a column of that name.
bool _isDirection(List<SqliteToken> tokens, int i) {
  if (i == 0 || !(tokens[i].isWord('ASC') || tokens[i].isWord('DESC'))) {
    return false;
  }
  final before = tokens[i - 1];
  return before.isSymbol(')') ||
      (before.kind != SqliteTokenKind.symbol &&
          !_reserved.contains(before.text.toUpperCase()));
}

/// Whether [expression] reads the column [column].
bool sqliteReads(String expression, String column) =>
    _columnNames(sqliteTokens(expression))
        .any((t) => sqliteSameName(t.name, column));

/// [expression], from a schema that is stored, for a new statement: a
/// double-quoted name that is none of [columns] is a string to SQLite when
/// it reads a stored schema, but an error in a new one unless the library
/// is built to allow it. It is written as the string it is.
String sqliteStringsQuoted(String expression, Iterable<String> columns) {
  var result = expression;
  for (final token in _columnNames(
    sqliteTokens(expression),
  ).toList().reversed) {
    if (token.text.startsWith('"') &&
        !const [
          'rowid',
          'oid',
          '_rowid_',
        ].any((c) => sqliteSameName(c, token.name)) &&
        !columns.any((c) => sqliteSameName(c, token.name))) {
      result = result.replaceRange(
        token.start,
        token.end,
        "'${token.name.replaceAll("'", "''")}'",
      );
    }
  }
  return result;
}

/// Where the column list of the `CREATE INDEX` [sql] starts.
int sqliteIndexColumnsStart(String sql) {
  final tokens = sqliteTokens(sql);
  // `CREATE [UNIQUE] INDEX name ON table (`: the names can be quoted and
  // hold a parenthesis, which is no token of its own then.
  return tokens.firstWhere((t) => t.isSymbol('(')).start;
}

/// The `CHECK` of [column] that the schema builder wrote for an
/// `enumeration`, or Laravel's for an `enum`: null when there is none. It is
/// told by all of these together, for any other is the application's: the
/// column has the type of an `enumeration` (Laravel's is `varchar`; in a
/// [strict] table `TEXT`), and the check has no name and says that the
/// column, in double quotes as both write it, is one of a list of strings,
/// and nothing else. Of two such lists it is the last, for the builder writes
/// its own behind those it finds.
SqliteClause? sqliteEnumCheck(SqliteColumnSql column, {bool strict = false}) {
  final type = sqliteTokens(column.head)
      .skip(1)
      .map((t) => t.text.toUpperCase())
      .join();
  if (!(strict ? const ['TEXT'] : const ['VARCHAR(255)', 'VARCHAR']).contains(
    type,
  )) {
    return null;
  }
  return column.clauses
      .where((c) => c.name == null && _listsStrings(c, column.name))
      .lastOrNull;
}

/// Whether the `CHECK` [clause] says no more than that [column] is one of a
/// list of strings.
bool _listsStrings(SqliteClause clause, String column) {
  final tokens = sqliteTokens(clause.text);
  final open = tokens.indexWhere((t) => t.isSymbol('('));
  if (clause.kind != SqliteClauseKind.check || open < 0) {
    return false;
  }
  final inside = tokens.sublist(open + 1, _closing(tokens, open));
  return inside.length > 4 &&
      inside[0].text.startsWith('"') &&
      sqliteSameName(inside[0].name, column) &&
      inside[1].isWord('IN') &&
      inside[2].isSymbol('(') &&
      _closing(inside, 2) == inside.length - 1 &&
      inside
          .sublist(3, inside.length - 1)
          .every((t) => t.text.startsWith("'") || t.isSymbol(','));
}
