import 'package:daravel/daravel.dart';

import 'schema_diff.dart';

/// The keys, indexes and checks of each of [tables] in [db], each as one
/// line of SQL without its name: `PRIMARY KEY (id)`, `UNIQUE (email)`,
/// `INDEX (queue)`, `FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE
/// CASCADE`, `CHECK (...)`.
///
/// Two databases on the same kind of server write the same one alike, so
/// the lines are compared as they are. The checks of SQLite, which has them
/// in the text of the `CREATE TABLE` only, are left out. A primary key there
/// that reads as the rowid, which SQLite fills in, and is not says so:
/// `PRIMARY KEY (id) (not the rowid)`.
Future<Map<String, List<String>>> readKeys(
  DatabaseManager db,
  Iterable<String> tables,
) async {
  final schema = SchemaBuilder(await db.executor());
  final keys = {for (final table in tables) table: <String>[]};
  if (keys.isEmpty) {
    return keys;
  }
  final dialect = schema.grammar.dialect;
  if (dialect == SqlDialect.postgres) {
    await _postgresKeys(db, keys);
    return keys;
  }
  await (dialect.isMySqlFamily ? _mySqlKeys(db, keys) : _sqliteKeys(db, keys));
  final quote = schema.grammar.quoteOpen;
  final own = dialect.isMySqlFamily
      ? (await db.select('SELECT DATABASE() AS name')).single['name']
      : 'main';
  for (final MapEntry(key: table, value: lines) in keys.entries) {
    for (final key in await schema.getForeignKeys(table)) {
      final to = [
        if (key.foreignSchema != own) _named(key.foreignSchema, quote),
        _named(key.foreignTable, quote),
      ].join('.');
      String named(List<String> columns) =>
          [for (final name in columns) _named(name, quote)].join(', ');
      // What the server does without the clause, under its two names.
      String clause(String event, String? action) => switch (action) {
        null || 'no action' => '',
        'restrict' when dialect.isMySqlFamily => '',
        _ => ' ON $event ${action.toUpperCase()}',
      };
      lines.add(
        'FOREIGN KEY (${named(key.columns)}) REFERENCES $to'
        // SQLite: none named means its primary key.
        '${key.foreignColumns.isEmpty ? '' : ' (${named(key.foreignColumns)})'}'
        '${clause('UPDATE', key.onUpdate)}${clause('DELETE', key.onDelete)}',
      );
    }
  }
  return keys;
}

/// [name] as a line has it: in quotes unless it is all letters, digits and
/// underscores, as PostgreSQL writes it. `a, b` can be the name of a column,
/// too.
String _named(Object? name, String quote) => RegExp(r'^\w+$').hasMatch('$name')
    ? '$name'
    : '$quote${'$name'.replaceAll(quote, quote * 2)}$quote';

/// What differs between the keys, indexes and checks of [expected] and
/// [actual] ([readKeys]) in the tables that both have. One that is there
/// twice counts once: it holds and finds the same.
List<SchemaDifference> diffKeys(
  Map<String, List<String>> expected,
  Map<String, List<String>> actual,
) => [
  for (final MapEntry(key: table, value: wanted) in expected.entries)
    if (actual[table] case final had?) ...[
      for (final key in {...wanted}.difference({...had}))
        SchemaDifference(
          table,
          null,
          SchemaDifferenceKind.missingKey,
          expected: key,
        ),
      for (final key in {...had}.difference({...wanted}))
        SchemaDifference(
          table,
          null,
          SchemaDifferenceKind.extraKey,
          actual: key,
        ),
    ],
];

/// As the server writes them itself: `pg_get_indexdef` and
/// `pg_get_constraintdef`, with expressions, predicates and all.
Future<void> _postgresKeys(
  DatabaseManager db,
  Map<String, List<String>> keys,
) async {
  final tables = [...keys.keys];
  final asked = 'c.relname IN (${_placeholders(tables)})';
  final rows = await db.select(
    'SELECT c.relname AS tbl, '
    "CASE WHEN i.indisprimary THEN 'PRIMARY KEY ' "
    "WHEN i.indisunique THEN 'UNIQUE ' ELSE 'INDEX ' END AS kind, "
    'pg_get_indexdef(i.indexrelid) AS def, '
    "CASE WHEN k.condeferrable THEN ' DEFERRABLE' ELSE '' END "
    "|| CASE WHEN k.condeferred THEN ' INITIALLY DEFERRED' ELSE '' END "
    "|| CASE WHEN i.indisvalid THEN '' ELSE ' (invalid)' END AS more "
    'FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid '
    'JOIN pg_namespace n ON n.oid = c.relnamespace '
    // Its own constraint: a foreign key has the index it refers to there.
    'LEFT JOIN pg_constraint k ON k.conindid = i.indexrelid '
    "AND k.contype IN ('p', 'u', 'x') "
    'WHERE n.nspname = current_schema() AND $asked '
    'UNION ALL '
    "SELECT c.relname, '', pg_get_constraintdef(k.oid), '' "
    'FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid '
    'JOIN pg_namespace n ON n.oid = c.relnamespace '
    "WHERE n.nspname = current_schema() AND k.contype IN ('f', 'c', 'x') "
    'AND $asked '
    'ORDER BY 1, 2, 3',
    [...tables, ...tables],
  );
  for (final row in rows) {
    final def = '${row['def']}'.replaceFirst(_indexHead, '');
    keys['${row['tbl']}']?.add('${row['kind']}$def${row['more']}');
  }
}

String _placeholders(List<String> values) =>
    List.filled(values.length, '?').join(', ');

Future<void> _mySqlKeys(
  DatabaseManager db,
  Map<String, List<String>> keys,
) async {
  final tables = [...keys.keys];
  final asked = 'table_name IN (${_placeholders(tables)})';
  // Every column: `expression` is MySQL's from 8.0.13 only, `is_visible` its
  // own and `ignored` MariaDB's. MySQL names them in upper case.
  Future<List<Map<String, Object?>>> read(
    String sql, [
    List<Object?> bindings = const [],
  ]) async => [
    for (final row in await db.select(sql, bindings))
      {
        for (final MapEntry(:key, :value) in row.entries)
          key.toLowerCase(): value,
      },
  ];
  final indexes = <(String, String), List<Map<String, Object?>>>{};
  for (final row in await read(
    'SELECT * FROM information_schema.statistics '
    'WHERE table_schema = DATABASE() AND $asked '
    'ORDER BY table_name, index_name, seq_in_index',
    tables,
  )) {
    indexes
        .putIfAbsent(('${row['table_name']}', '${row['index_name']}'), () => [])
        .add(row);
  }
  for (final MapEntry(key: (table, name), value: parts) in indexes.entries) {
    final first = parts.first;
    final kind = name == 'PRIMARY'
        ? 'PRIMARY KEY'
        : '${first['non_unique']}' == '0'
        ? 'UNIQUE'
        : 'INDEX';
    final columns = [
      for (final part in parts)
        '${part['column_name'] == null ? '(${part['expression']})' : _named(part['column_name'], '`')}'
            '${part['sub_part'] == null ? '' : '(${part['sub_part']})'}'
            '${part['collation'] == 'D' ? ' DESC' : ''}',
    ];
    final type = first['index_type'] == 'BTREE'
        ? ''
        : '${first['index_type']} ';
    final unused = first['is_visible'] == 'NO' || first['ignored'] == 'YES';
    keys[table]?.add(
      '$kind $type(${columns.join(', ')})${unused ? ' (not used)' : ''}',
    );
  }
  // MySQL before 8.0.16 has no such table, and no check either.
  if ((await db.select(
    'SELECT table_name AS name FROM information_schema.tables '
    "WHERE table_schema = 'information_schema' "
    "AND table_name = 'CHECK_CONSTRAINTS'",
  )).isEmpty) {
    return;
  }
  // MariaDB names a check within its table, MySQL within the database.
  final clauses = {
    for (final check in await read(
      'SELECT * FROM information_schema.check_constraints '
      'WHERE constraint_schema = DATABASE()',
    ))
      (check['table_name'], check['constraint_name']): check['check_clause'],
  };
  for (final row in await read(
    'SELECT * FROM information_schema.table_constraints '
    "WHERE table_schema = DATABASE() AND constraint_type = 'CHECK' "
    'AND $asked '
    'ORDER BY table_name, constraint_name',
    tables,
  )) {
    final (table, name) = (row['table_name'], row['constraint_name']);
    if (clauses[(table, name)] ?? clauses[(null, name)] case final clause?) {
      keys['$table']?.add(
        'CHECK ($clause)'
        '${row['enforced'] == 'NO' ? ' (not enforced)' : ''}',
      );
    }
  }
}

Future<void> _sqliteKeys(
  DatabaseManager db,
  Map<String, List<String>> keys,
) async {
  for (final MapEntry(key: table, value: lines) in keys.entries) {
    final primary = await db.select(
      'SELECT name, type FROM pragma_table_info(?) WHERE pk > 0 ORDER BY pk',
      [table],
    );
    final indexes = await db.select(
      'SELECT l.name, l."unique" AS uniq, l.partial, l.origin, m.sql '
      'FROM pragma_index_list(?) l '
      "LEFT JOIN sqlite_master m ON m.type = 'index' AND m.name = l.name "
      'ORDER BY l.name',
      [table],
    );
    if (primary.isNotEmpty) {
      // The rowid has no index of its own. `INTEGER(8)`, `INTEGER PRIMARY KEY
      // DESC` and a table WITHOUT ROWID have one: nobody numbers their rows.
      final looksLikeRowid =
          primary.length == 1 &&
          bareSqliteType('${primary.single['type']}') == 'integer';
      final other = indexes.any((index) => index['origin'] == 'pk');
      lines.add(
        'PRIMARY KEY '
        '(${[for (final row in primary) _named(row['name'], '"')].join(', ')})'
        '${looksLikeRowid && other ? ' (not the rowid)' : ''}',
      );
    }
    for (final index in indexes) {
      if (index['origin'] == 'pk') {
        continue;
      }
      final columns = await db.select(
        'SELECT name, "desc" AS descending, upper(coll) AS coll '
        'FROM pragma_index_xinfo(?) '
        'WHERE "key" = 1 ORDER BY seqno',
        ['${index['name']}'],
      );
      final kind = index['uniq'] == 1 ? 'UNIQUE' : 'INDEX';
      // An expression has no name there, and a predicate no row at all:
      // both are in the text of the CREATE INDEX only.
      final plain =
          index['partial'] == 0 && columns.every((c) => c['name'] != null);
      lines.add(
        plain
            ? '$kind (${[for (final c in columns) '${_named(c['name'], '"')}'
                    '${c['coll'] == 'BINARY' ? '' : ' COLLATE ${c['coll']}'}'
                    '${c['descending'] == 1 ? ' DESC' : ''}'].join(', ')})'
            : '$kind ${'${index['sql']}'.replaceFirst(_indexHead, '')}',
      );
    }
  }
}

/// A name in SQL: quoted (four ways on SQLite) or plain.
const String _name =
    r'''(?:"(?:[^"]|"")*"|`(?:[^`]|``)*`|'(?:[^']|'')*'|\[[^\]]*\]|[^\s."'`(\[]+)''';

/// What a CREATE INDEX, as SQLite keeps it or PostgreSQL writes it, says
/// before its columns: the index, the table and `USING btree`, the usual
/// method. Another method stays.
final RegExp _indexHead = RegExp(
  '^CREATE\\s+(?:UNIQUE\\s+)?INDEX\\s+$_name\\s*ON\\s*(?:ONLY\\s+)?'
  '(?:$_name\\.)?$_name\\s*(?:USING\\s+(?:btree\\s+)?)?',
  caseSensitive: false,
);
