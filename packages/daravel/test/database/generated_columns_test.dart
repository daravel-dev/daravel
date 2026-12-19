import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

Map<String, ColumnGeneration?> _generations(List<ColumnInfo> columns) => {
  for (final column in columns) column.name: column.generation,
};

/// Generated columns in `Schema.getColumns` (#541), in the shape of
/// Laravel 12's `Schema::getColumns()`: a `generation` of `virtual` or
/// `stored` and the expression, or none. [generatedColumnTests] runs on
/// every driver; the cases below it are SQLite's own (`table_xinfo`, the
/// expression read from the `CREATE TABLE` SQL as Laravel's
/// `SQLiteProcessor::processColumns` reads it, and the table rebuild).
void main() {
  forEachDatabase(generatedColumnTests);

  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = sqliteInMemory();
    schema = SchemaBuilder(await db.executor());
  });
  tearDown(() => db.closeAll());

  final generations = _generations;

  group('sqlite only', () {
    test('the issue: hasColumn sees a virtual generated column', () async {
      final base = Directory.systemTemp.createTempSync('daravel_541');
      addTearDown(() => base.deleteSync(recursive: true));
      final app = Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': '${base.path}/database.sqlite',
          })
          .withLogLevel(LogLevel.critical)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        await DB.statement(
          'CREATE TABLE t (a TEXT, '
          'b TEXT GENERATED ALWAYS AS (lower(a)) VIRTUAL)',
        );
        expect(await Schema.hasColumn('t', 'a'), isTrue);
        expect(await Schema.hasColumn('t', 'b'), isTrue);
      });
    });

    test(
      'virtual and stored columns are listed with their generation',
      () async {
        await db.statement(
          'CREATE TABLE gen (a TEXT NOT NULL, '
          'b TEXT NOT NULL GENERATED ALWAYS AS (lower(a)) VIRTUAL, '
          'c INTEGER GENERATED ALWAYS AS (length(a)) STORED, d TEXT)',
        );
        expect(await schema.hasColumns('gen', ['a', 'b', 'c', 'd']), isTrue);
        final columns = await schema.getColumns('gen');
        expect(columns.map((c) => c.name), ['a', 'b', 'c', 'd']);
        expect(columns.map((c) => c.type), ['TEXT', 'TEXT', 'INTEGER', 'TEXT']);
        expect(columns.map((c) => c.nullable), [false, false, true, true]);
        expect(columns.map((c) => c.defaultValue), everyElement(isNull));
        expect(generations(columns), {
          'a': null,
          'b': const ColumnGeneration(
            type: ColumnGenerationType.virtual,
            expression: 'lower(a)',
          ),
          'c': const ColumnGeneration(
            type: ColumnGenerationType.stored,
            expression: 'length(a)',
          ),
          'd': null,
        });
      },
    );

    test('the expression is read from the CREATE TABLE SQL', () async {
      await db.statement(
        'CREATE TABLE exprs ('
        '"x y" TEXT, '
        '[x] TEXT AS (upper("x y")), '
        "`x z` TEXT AS (coalesce(\"x y\", 'a, (b)') || abs((1 + (2 * 3)))) "
        'STORED, '
        '"Quoted""Name" INTEGER GENERATED ALWAYS AS (length([x])) VIRTUAL, '
        'xx TEXT /* AS (no) */ AS (trim(x)), '
        'plain TEXT CHECK (plain <> \'AS (no)\'), '
        'CONSTRAINT k UNIQUE (x))',
      );
      expect(generations(await schema.getColumns('exprs')), {
        'x y': null,
        'x': const ColumnGeneration(
          type: ColumnGenerationType.virtual,
          expression: 'upper("x y")',
        ),
        'x z': const ColumnGeneration(
          type: ColumnGenerationType.stored,
          expression: "coalesce(\"x y\", 'a, (b)') || abs((1 + (2 * 3)))",
        ),
        'Quoted"Name': const ColumnGeneration(
          type: ColumnGenerationType.virtual,
          expression: 'length([x])',
        ),
        'xx': const ColumnGeneration(
          type: ColumnGenerationType.virtual,
          expression: 'trim(x)',
        ),
        'plain': null,
      });
    });

    test('compileColumns and columnInfo report the generation type', () async {
      await db.statement(
        'CREATE TABLE gen (a TEXT, '
        'b TEXT GENERATED ALWAYS AS (lower(a)) VIRTUAL, '
        'c INTEGER GENERATED ALWAYS AS (length(a)) STORED)',
      );
      const grammar = SqliteSchemaGrammar();
      final rows = await db.select(
        grammar.compileColumns(),
        grammar.tableBindings('gen'),
      );
      // Without the CREATE TABLE SQL there is no expression to read.
      expect(generations([for (final row in rows) grammar.columnInfo(row)]), {
        'a': null,
        'b': const ColumnGeneration(type: ColumnGenerationType.virtual),
        'c': const ColumnGeneration(type: ColumnGenerationType.stored),
      });
    });

    test('the hidden columns of a virtual table stay out', () async {
      await db.statement('CREATE VIRTUAL TABLE docs USING fts5(title, body)');
      // fts5 adds the hidden columns `docs` and `rank` (hidden = 1 in
      // table_xinfo), which table_info did not list either.
      final columns = await schema.getColumns('docs');
      expect(columns.map((c) => c.name), ['title', 'body']);
      expect(columns.map((c) => c.generation), [null, null]);
      expect(await schema.hasColumn('docs', 'rank'), isFalse);
      const grammar = SqliteSchemaGrammar();
      final rows = await db.select(
        grammar.compileColumns(),
        grammar.tableBindings('docs'),
      );
      expect(rows.map((r) => r['name']), ['title', 'body']);
    });

    test('a table rebuild keeps generated columns and computes them', () async {
      await db.statement(
        'CREATE TABLE gen_rebuilt (id INTEGER PRIMARY KEY AUTOINCREMENT, '
        'a TEXT NOT NULL, '
        'b TEXT NOT NULL GENERATED ALWAYS AS (lower(a)) VIRTUAL, '
        'c INTEGER GENERATED ALWAYS AS (length(a)) STORED)',
      );
      await db.statement('CREATE INDEX gen_rebuilt_c ON gen_rebuilt (c)');
      await db.table('gen_rebuilt').insert({'a': 'ABC'});
      final before = await schema.getColumns('gen_rebuilt');
      // `change` takes the rebuild path, which copies the rows into a new
      // table: SQLite refuses an insert into a generated column.
      await schema.table('gen_rebuilt', (t) {
        t.string('a').nullable().change();
        t.string('note').nullable();
      });
      final after = await schema.getColumns('gen_rebuilt');
      expect(after.map((c) => c.name), ['id', 'a', 'b', 'c', 'note']);
      expect(generations(after), {...generations(before), 'note': null});
      expect(after[2].nullable, isFalse, reason: 'b keeps NOT NULL');
      expect(await db.table('gen_rebuilt').sole(), {
        'id': 1,
        'a': 'ABC',
        'b': 'abc',
        'c': 3,
        'note': null,
      });
      // The index on a generated column comes back.
      final indexes = await db.select("PRAGMA index_list('gen_rebuilt')");
      expect(indexes.map((r) => r['name']), contains('gen_rebuilt_c'));
      // The rebuilt table still computes them.
      await db.table('gen_rebuilt').insert({'a': 'Hello'});
      final second = await db.table('gen_rebuilt').where('id', 2).sole();
      expect([second['b'], second['c']], ['hello', 5]);
    });

    test('a rebuild that drops or renames a generated column', () async {
      await db.statement(
        'CREATE TABLE gen_edit (id INTEGER PRIMARY KEY, a TEXT, '
        'b TEXT GENERATED ALWAYS AS (lower(a)) VIRTUAL, '
        'c INTEGER GENERATED ALWAYS AS (length(a)) STORED)',
      );
      await db.table('gen_edit').insert({'id': 1, 'a': 'ABC'});
      await schema.table('gen_edit', (t) {
        t.string('a').nullable().change();
        t.dropColumn('b');
        t.renameColumn('c', 'size');
      });
      final columns = await schema.getColumns('gen_edit');
      expect(generations(columns), {
        'id': null,
        'a': null,
        'size': const ColumnGeneration(
          type: ColumnGenerationType.stored,
          expression: 'length(a)',
        ),
      });
      expect(await db.table('gen_edit').sole(), {
        'id': 1,
        'a': 'ABC',
        'size': 3,
      });
    });

    test('a rebuild renames a column in the generated expressions', () async {
      await db.statement(
        'CREATE TABLE gen_ref (id INTEGER PRIMARY KEY, a TEXT, '
        "b TEXT GENERATED ALWAYS AS (lower(a) || 'a' || \"a\" || "
        'max(1, length(a))) VIRTUAL)',
      );
      await db.table('gen_ref').insert({'id': 1, 'a': 'AB'});
      // The unique column takes the rebuild path; the rename goes with it.
      await schema.table('gen_ref', (t) {
        t.string('note').nullable().unique();
        t.renameColumn('a', 'title');
      });
      final columns = await schema.getColumns('gen_ref');
      expect(columns.map((c) => c.name), ['id', 'title', 'b', 'note']);
      expect(
        columns[2].generation,
        const ColumnGeneration(
          type: ColumnGenerationType.virtual,
          expression: "lower(\"title\") || 'a' || \"title\" || max(1, length(\"title\"))",
        ),
      );
      expect((await db.table('gen_ref').sole())['b'], 'abaAB2');
    });

    test('a rebuild that drops a column an expression uses fails', () async {
      await db.statement(
        'CREATE TABLE gen_used (id INTEGER PRIMARY KEY, a TEXT, '
        'b TEXT GENERATED ALWAYS AS (lower(a)) VIRTUAL)',
      );
      await db.table('gen_used').insert({'id': 1, 'a': 'AB'});
      // SQLite's own ALTER TABLE ... DROP COLUMN refuses it as well.
      await expectLater(
        schema.table('gen_used', (t) {
          t.string('note').nullable().unique();
          t.dropColumn('a');
        }),
        throwsA(isA<QueryException>()),
      );
      expect((await schema.getColumns('gen_used')).map((c) => c.name), [
        'id',
        'a',
        'b',
      ]);
      expect((await db.table('gen_used').sole())['b'], 'ab');
    });

    test(
      'a generated column changed to a plain one keeps its values',
      () async {
        await db.statement(
          'CREATE TABLE gen_plain (id INTEGER PRIMARY KEY, a TEXT, '
          'b TEXT GENERATED ALWAYS AS (lower(a)) VIRTUAL)',
        );
        await db.table('gen_plain').insert({'id': 1, 'a': 'ABC'});
        await schema.table(
          'gen_plain',
          (t) => t.string('b').nullable().change(),
        );
        final columns = await schema.getColumns('gen_plain');
        expect(columns.map((c) => c.generation), [null, null, null]);
        expect(await db.table('gen_plain').sole(), {
          'id': 1,
          'a': 'ABC',
          'b': 'abc',
        });
      },
    );
  });

  group('a SQLite library without table_xinfo (before 3.26)', () {
    test('getColumns and the rebuild read table_info instead', () async {
      await db.statement(
        'CREATE TABLE old_lib (id INTEGER PRIMARY KEY AUTOINCREMENT, '
        "a TEXT NOT NULL DEFAULT 'x')",
      );
      await db.table('old_lib').insert({'a': 'A'});
      final old = _NoTableXinfo(await db.executor());
      final builder = SchemaBuilder(old);
      final columns = await builder.getColumns('old_lib');
      expect(columns.map((c) => c.name), ['id', 'a']);
      expect(columns.map((c) => c.generation), [null, null]);
      expect(columns.first.autoIncrement, isTrue);
      expect(columns[1].defaultValue, "'x'");
      expect(await builder.hasColumn('old_lib', 'a'), isTrue);
      await builder.table('old_lib', (t) => t.string('a').nullable().change());
      expect(old.xinfoReads, greaterThan(0), reason: 'the stub was asked');
      expect((await schema.getColumns('old_lib')).map((c) => c.name), [
        'id',
        'a',
      ]);
      expect(await db.table('old_lib').sole(), {'id': 1, 'a': 'A'});
    });
  });

  group('grammars read the generation from their rows', () {
    test('MySQL and MariaDB: generation_expression and extra', () {
      const grammar = MySqlSchemaGrammar();
      ColumnGeneration? read(Map<String, Object?> row) => grammar.columnInfo({
        'name': 'b',
        'type': 'varchar(255)',
        'nullable': 'YES',
        'dflt': null,
        'ckey': '',
        ...row,
      }).generation;
      expect(read({'extra': '', 'expression': ''}), isNull);
      expect(read({'extra': '', 'expression': null}), isNull);
      expect(read({'extra': 'auto_increment'}), isNull);
      // MySQL 8 marks an expression default DEFAULT_GENERATED; it has no
      // generation expression.
      expect(read({'extra': 'DEFAULT_GENERATED', 'expression': ''}), isNull);
      expect(
        read({'extra': 'VIRTUAL GENERATED', 'expression': 'lower(`a`)'}),
        const ColumnGeneration(
          type: ColumnGenerationType.virtual,
          expression: 'lower(`a`)',
        ),
      );
      expect(
        read({'extra': 'STORED GENERATED', 'expression': 'length(`a`)'}),
        const ColumnGeneration(
          type: ColumnGenerationType.stored,
          expression: 'length(`a`)',
        ),
      );
    });

    test('PostgreSQL: is_generated, the expression and attgenerated', () {
      const grammar = PostgresSchemaGrammar();
      ColumnInfo read(Map<String, Object?> row) => grammar.columnInfo({
        'name': 'b',
        'type': 'text',
        'nullable': 'YES',
        'dflt': null,
        ...row,
      });
      expect(read({'generated': 'NEVER'}).generation, isNull);
      expect(read({}).generation, isNull);
      expect(
        read({'generated': 'ALWAYS', 'expression': 'lower(a)', 'kind': 's'})
            .generation,
        const ColumnGeneration(
          type: ColumnGenerationType.stored,
          expression: 'lower(a)',
        ),
      );
      expect(
        read({'generated': 'ALWAYS', 'expression': 'lower(a)', 'kind': 'v'})
            .generation,
        const ColumnGeneration(
          type: ColumnGenerationType.virtual,
          expression: 'lower(a)',
        ),
      );
      // An identity column is generated too in information_schema, but
      // by a sequence: is_generated stays NEVER for it.
      expect(
        read({'generated': 'NEVER', 'dflt': "nextval('t_id_seq'::regclass)"})
            .autoIncrement,
        isTrue,
      );
    });
  });
}

/// `getColumns`, `hasColumn` and `hasColumns` on a table with generated
/// columns, on the database [open] connects to (`daravel_mysql`'s
/// `orm_matrix_test.dart` runs it on MySQL and MariaDB). PostgreSQL has
/// virtual generated columns from version 18 only: before it, the table
/// has the stored one alone.
void generatedColumnTests(DatabaseOpener open) {
  late DatabaseManager db;
  late SchemaBuilder schema;
  late SqlDialect dialect;

  setUp(() async {
    db = open();
    dialect = db.dialectOf();
    schema = await freshSchema(db, const ['gen_cols']);
  });
  tearDown(() async {
    await schema.dropIfExists('gen_cols');
    await db.closeAll();
  });

  Future<bool> postgresHasVirtual() async =>
      int.parse(
        '${(await db.select('SHOW server_version_num')).single.values.single}',
      ) >=
      180000;

  test('generated columns are listed with their generation', () async {
    final virtual =
        dialect != SqlDialect.postgres || await postgresHasVirtual();
    // MariaDB refuses NOT NULL on a generated column.
    final mariadb =
        dialect.isMySqlFamily &&
        '${(await db.select('SELECT VERSION() AS v')).single['v']}'.contains(
          'MariaDB',
        );
    await db.statement(switch (dialect) {
      SqlDialect.sqlite =>
        'CREATE TABLE gen_cols (id INTEGER PRIMARY KEY, a TEXT NOT NULL, '
            'b TEXT NOT NULL GENERATED ALWAYS AS (lower(a)) VIRTUAL, '
            'c INTEGER GENERATED ALWAYS AS (length(a)) STORED, d TEXT)',
      SqlDialect.postgres =>
        'create table gen_cols (id bigserial primary key, a text not null, '
            '${virtual ? 'b text not null generated always as (lower(a)) virtual, ' : ''}'
            'c integer generated always as (length(a)) stored, d text)',
      SqlDialect.mysql || SqlDialect.mariadb =>
        'create table gen_cols (id bigint primary key auto_increment, '
            'a varchar(50) not null, '
            'b varchar(50) generated always as (lower(a)) virtual'
            '${mariadb ? '' : ' not null'}, '
            'c int generated always as (char_length(a)) stored, '
            'd varchar(50))',
    });
    final columns = await schema.getColumns('gen_cols');
    final names = ['id', 'a', if (virtual) 'b', 'c', 'd'];
    expect(columns.map((c) => c.name), names);
    expect(await schema.hasColumns('gen_cols', names), isTrue);
    expect(await schema.hasColumn('gen_cols', 'c'), isTrue);
    final quoted = dialect.isMySqlFamily ? '`a`' : 'a';
    expect(_generations(columns), {
      'id': null,
      'a': null,
      if (virtual)
        'b': ColumnGeneration(
          type: ColumnGenerationType.virtual,
          // MariaDB reports lower() as lcase().
          expression: mariadb ? 'lcase($quoted)' : 'lower($quoted)',
        ),
      'c': ColumnGeneration(
        type: ColumnGenerationType.stored,
        expression: dialect.isMySqlFamily
            ? 'char_length($quoted)'
            : 'length($quoted)',
      ),
      'd': null,
    });
    final byName = {for (final c in columns) c.name: c};
    if (virtual) {
      expect(byName['b']!.nullable, mariadb);
    }
    // MariaDB reports the default of every nullable column without one as
    // the text NULL, generated or not.
    expect(byName['c']!.defaultValue, mariadb ? 'NULL' : isNull);
    await db.table('gen_cols').insert({'a': 'ABC', 'd': 'x'});
    final row = await db.table('gen_cols').sole();
    expect(row['c'], 3);
    if (virtual) {
      expect(row['b'], 'abc');
    }
  });
}

/// An executor whose SQLite answers `PRAGMA table_xinfo` with no rows, as a
/// library older than 3.26 answers a pragma it does not know.
final class _NoTableXinfo implements QueryExecutor {
  _NoTableXinfo(this._inner);

  final QueryExecutor _inner;
  int xinfoReads = 0;

  @override
  SqlDialect get dialect => _inner.dialect;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    if (sql.startsWith('PRAGMA table_xinfo')) {
      xinfoReads++;
      return const [];
    }
    return _inner.select(sql, bindings);
  }

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.execute(sql, bindings);

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
}
