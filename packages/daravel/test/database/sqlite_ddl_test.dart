import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/schema/sqlite_ddl.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// The reader of stored SQLite statements a table rebuild edits (#983).
void main() {
  const statements = [
    'CREATE TABLE t (a)',
    'CREATE TABLE t(a,b , c INT)',
    'CREATE TABLE "t (x, y)"("primary" INT, [check, ] TEXT, `it``s` TEXT)',
    'CREATE TABLE t (a DOUBLE PRECISION, b UNSIGNED BIG INT(8, 2) NOT NULL)',
    "CREATE TABLE t (a TEXT DEFAULT 'it''s, (', b INT DEFAULT -5 UNIQUE, "
        'c REAL DEFAULT +1.5e-3 CHECK (c > .5), d DEFAULT NULL NOT NULL, '
        "e DEFAULT CURRENT_TIMESTAMP, f DEFAULT (1 + (2)), g DEFAULT x'00')",
    'CREATE TABLE t (id INTEGER CONSTRAINT pk PRIMARY KEY ASC ON CONFLICT '
        'FAIL AUTOINCREMENT)',
    'CREATE TABLE t (a REFERENCES p MATCH FULL ON DELETE SET NULL ON UPDATE '
        'SET DEFAULT NOT DEFERRABLE INITIALLY IMMEDIATE NOT NULL, '
        'b REFERENCES p (x) ON DELETE NO ACTION ON UPDATE RESTRICT UNIQUE)',
    'CREATE TABLE t (a, b AS (a) UNIQUE, c INT GENERATED ALWAYS AS (a || '
        "'AS (') STORED CHECK (c <> 1))",
    'CREATE TABLE t (a, b, CONSTRAINT x PRIMARY KEY (a COLLATE NOCASE DESC, '
        'b), CHECK (a <> b), FOREIGN KEY (a, b) REFERENCES p (x, y) ON '
        'DELETE CASCADE) WITHOUT ROWID',
    'CREATE TABLE t (a /* , ) */ INT, -- b, (\n b TEXT -- the last\n) STRICT',
    'CREATE TABLE t (\n  a CONSTRAINT one CONSTRAINT two CHECK (a),\n'
        '  "b" COLLATE NOCASE COLLATE BINARY\n)',
  ];

  test('a statement nothing was changed in comes back as it was', () {
    for (final sql in statements) {
      expect('${SqliteTableSql.parse(sql)}', sql);
    }
  });

  test('SQLite reads the same columns', () async {
    final db = sqliteInMemory();
    addTearDown(db.closeAll);
    for (final sql in statements) {
      final parsed = SqliteTableSql.parse(sql);
      await db.statement(sql);
      final name = (await db.select(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name <> 'sqlite_sequence'",
      )).single['name']!;
      final columns = await db.select('SELECT * FROM pragma_table_xinfo(?)', [
        name,
      ]);
      expect(
        [for (final c in parsed.columns) (c.name, c.isGenerated)],
        [for (final c in columns) (c['name'], c['hidden'] != 0)],
        reason: sql,
      );
      expect(
        parsed.columns.any((c) => c.has(SqliteClauseKind.foreignKey)) ||
            parsed.constraints.any(
              (c) => c.kind == SqliteClauseKind.foreignKey,
            ),
        (await db.select('SELECT 1 FROM pragma_foreign_key_list(?)', [
          name,
        ])).isNotEmpty,
        reason: sql,
      );
      await db.statement('DROP TABLE "$name"');
    }
  });

  test('two table constraints without a comma are two', () {
    final table = SqliteTableSql.parse(
      'CREATE TABLE t (a, b, UNIQUE (a) CONSTRAINT "x y" UNIQUE (b, "A") '
      'ON CONFLICT FAIL CHECK (a))',
    );
    expect(
      [for (final c in table.constraints) (c.kind, c.name, c.columns.join())],
      [
        (SqliteClauseKind.unique, null, 'a'),
        (SqliteClauseKind.unique, 'x y', 'bA'),
        (SqliteClauseKind.check, null, ''),
      ],
    );
    expect(table.constraints[1].isOn(['B', 'a']), isTrue);
    expect(table.constraints[1].isOn(['a', 'b']), isFalse);
  });

  test('what is no table with columns is refused', () {
    for (final sql in [
      '',
      'CREATE VIEW v AS SELECT (1)',
      'CREATE VIRTUAL TABLE v USING fts5(a)',
      'CREATE TABLE t (a',
      'CREATE TABLE t (a,, b)',
    ]) {
      expect(
        () => SqliteTableSql.parse(sql),
        throwsFormatException,
        reason: sql,
      );
    }
  });

  group('sqliteReads', () {
    test('a name, bare or quoted, in any case', () {
      for (final sql in [
        'lower(a)',
        '(A)',
        '"a" + 1',
        't.a',
        '[a]',
        '(`a`)',
        '(b) WHERE a',
        'CASE WHEN a THEN 1 END',
      ]) {
        expect(sqliteReads(sql, 'a'), isTrue, reason: sql);
      }
    });

    test('what only looks like one', () {
      for (final sql in [
        'a(b)',
        "'a'",
        "a'00' || b".replaceFirst('a', 'x'),
        '/* a */ b -- a',
        'a.b',
        'CAST(b AS a)',
        'b COLLATE a',
        'ab + ba',
      ]) {
        expect(sqliteReads(sql, 'a'), isFalse, reason: sql);
      }
      expect(sqliteReads("x'00'", 'x'), isFalse);
      expect(sqliteReads('(a DESC, lower(b) ASC)', 'desc'), isFalse);
      expect(sqliteReads('(a DESC, lower(b) ASC)', 'asc'), isFalse);
      expect(sqliteReads('(desc DESC) WHERE NOT desc', 'desc'), isTrue);
      expect(sqliteReads('(a) WHERE b IS NOT NULL', 'null'), isFalse);
    });
  });

  test('sqliteStringsQuoted writes a double-quoted string as a string', () {
    expect(
      sqliteStringsQuoted(
        '"a" IN ("x", "it\'s", "say ""hi""") OR t."b" = "f"(1) '
        'OR CAST("rowid" AS "TEXT") = [y] COLLATE "NOCASE"',
        ['A', 'b'],
      ),
      '"a" IN (\'x\', \'it\'\'s\', \'say "hi"\') OR t."b" = "f"(1) '
      'OR CAST("rowid" AS "TEXT") = [y] COLLATE "NOCASE"',
    );
  });

  test('sqliteEnumCheck knows the list of an enum column only', () {
    bool isEnum(String check, {String type = 'VARCHAR(255)'}) =>
        sqliteEnumCheck(
          SqliteTableSql.parse('CREATE TABLE t (s $type $check)')
              .columns
              .single,
        ) !=
        null;
    expect(isEnum("CHECK (\"s\" IN ('a', 'b'))"), isTrue);
    expect(isEnum("check (\"s\" in ('a'))", type: 'varchar'), isTrue);
    expect(isEnum("CHECK (\"s\" IN ('a'))", type: 'TEXT'), isFalse);
    expect(isEnum("CHECK (\"s\" IN ('a'))", type: 'VARCHAR(20)'), isFalse);
    expect(isEnum("CONSTRAINT x CHECK (\"s\" in ('a'))"), isFalse);
    expect(isEnum("CHECK (s IN ('a', 'b'))"), isFalse);
    expect(isEnum("CHECK (\"s\" IN ('a') OR s IS NULL)"), isFalse);
    expect(isEnum("CHECK (lower(s) IN ('a'))"), isFalse);
    expect(isEnum("CHECK (s NOT IN ('a'))"), isFalse);
    expect(isEnum('CHECK (s IN (1, x))'), isFalse);
    expect(isEnum('CHECK ("s" IN (0, 1))'), isFalse);
    expect(isEnum('CHECK (s <> 1)'), isFalse);
  });

  test('the DDL of the grammar is read', () async {
    final sql = const SqliteSchemaGrammar()
        .compileCreate(
          Blueprint('t')
            ..id()
            ..enumeration('kind', ['a', "b'c)"]).defaultTo('a')
            ..string('email').unique()
            ..foreignId('user_id')
                .nullable()
                .constrained('users')
                .cascadeOnDelete()
            ..string('low').nullable().storedAs('lower(email)')
            ..timestamps(),
        )
        .first;
    expect('${SqliteTableSql.parse(sql)}', sql);
  });
}
