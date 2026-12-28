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

    test('only the keyword AUTOINCREMENT makes a key count', () async {
      Future<bool> counts(String columns) async {
        await db.statement('DROP TABLE IF EXISTS keys');
        await db.statement('CREATE TABLE keys ($columns)');
        final column = (await schema.getColumns('keys')).first;
        expect([column.name, column.primary], ['id', true]);
        return column.autoIncrement;
      }

      for (final columns in [
        "id INTEGER PRIMARY KEY, a TEXT DEFAULT 'autoincrement'",
        "id INTEGER PRIMARY KEY, a TEXT CHECK (a <> 'it''s AUTOINCREMENT')",
        'id INTEGER PRIMARY KEY, "autoincrement" TEXT',
        'id INTEGER PRIMARY KEY, `autoincrement` TEXT',
        'id INTEGER PRIMARY KEY, [autoincrement] TEXT',
        'id INTEGER PRIMARY KEY, autoincrement_from INTEGER',
        'id INTEGER PRIMARY KEY /* no AUTOINCREMENT */',
        'id INTEGER PRIMARY KEY -- no AUTOINCREMENT\n',
      ]) {
        expect(await counts(columns), isFalse, reason: columns);
      }
      for (final columns in [
        'id INTEGER PRIMARY KEY AUTOINCREMENT',
        "id INTEGER PRIMARY KEY /* it's */ autoincrement, a TEXT",
        'id INTEGER, a TEXT, PRIMARY KEY (id AUTOINCREMENT)',
      ]) {
        expect(await counts(columns), isTrue, reason: columns);
      }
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

    test('a rebuild refuses a generated column whose expression it cannot '
        'read, before it writes anything (#904)', () async {
      await db.statement(
        'CREATE TABLE gen_unread (id INTEGER PRIMARY KEY, a TEXT, '
        'b TEXT GENERATED ALWAYS AS (lower(a)) VIRTUAL)',
      );
      await db.table('gen_unread').insert({'a': 'ABC'});
      // The CREATE TABLE text loses the expression, while table_xinfo still
      // reads the schema SQLite parsed before: b is generated, and its
      // expression is nowhere to be read.
      await db.statement('PRAGMA writable_schema = ON');
      await db.statement(
        "UPDATE sqlite_master SET sql = replace(sql, "
        "' GENERATED ALWAYS AS (lower(a)) VIRTUAL', '') "
        "WHERE name = 'gen_unread'",
      );
      await db.statement('PRAGMA writable_schema = OFF');
      expect(
        (await schema.getColumns('gen_unread')).last.generation?.type,
        ColumnGenerationType.virtual,
      );
      await expectLater(
        schema.table('gen_unread', (t) => t.text('a').nullable().change()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('[b]'), contains('[gen_unread]')),
          ),
        ),
      );
      final tables = await db.select(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name LIKE '%gen_unread%'",
      );
      expect(tables.map((r) => r['name']), [
        'gen_unread',
      ], reason: 'no new table was made, nothing was dropped');
      expect(await db.table('gen_unread').sole(), {
        'id': 1,
        'a': 'ABC',
        'b': 'abc',
      });
    });

    test('a rebuild that drops a generated column whose expression it '
        'cannot read drops it (#904)', () async {
      await db.statement(
        'CREATE TABLE gen_unread_drop (id INTEGER PRIMARY KEY, a TEXT, '
        'b TEXT GENERATED ALWAYS AS (lower(a)) VIRTUAL)',
      );
      await db.table('gen_unread_drop').insert({'a': 'ABC'});
      await db.statement('PRAGMA writable_schema = ON');
      await db.statement(
        "UPDATE sqlite_master SET sql = replace(sql, "
        "' GENERATED ALWAYS AS (lower(a)) VIRTUAL', '') "
        "WHERE name = 'gen_unread_drop'",
      );
      await db.statement('PRAGMA writable_schema = OFF');
      await schema.table('gen_unread_drop', (t) {
        t.dropColumn('b');
        t.text('a').nullable().change();
      });
      final after = await schema.getColumns('gen_unread_drop');
      expect(after.map((c) => c.name), ['id', 'a']);
      expect(after[1].nullable, isTrue, reason: 'the change was applied');
      expect(await db.table('gen_unread_drop').sole(), {'id': 1, 'a': 'ABC'});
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

  group('virtualAs and storedAs compile per dialect (#478)', () {
    const sqlite = SqliteSchemaGrammar();
    const postgres = PostgresSchemaGrammar();
    const mysql = MySqlSchemaGrammar();
    const mariadb = MySqlSchemaGrammar(SqlDialect.mariadb);

    Blueprint nullable() => Blueprint('t')
      ..string('a')
      ..string('b').nullable().virtualAs('lower(a)')
      ..integer('c').unsigned().nullable().storedAs('length(a) + 1');
    Blueprint stored() => Blueprint('t')
      ..string('a')
      ..string('b').nullable().storedAs('lower(a)')
      ..integer('c').storedAs('length(a)');

    test('the definition keeps the generation, the last call winning', () {
      final column = Blueprint('t').integer('c').virtualAs('a + 1');
      expect(
        column.generation,
        const ColumnGeneration(
          type: ColumnGenerationType.virtual,
          expression: 'a + 1',
        ),
      );
      expect(
        column.storedAs('a + 2').generation,
        const ColumnGeneration(
          type: ColumnGenerationType.stored,
          expression: 'a + 2',
        ),
      );
      expect(Blueprint('t').integer('c').generation, isNull);
    });

    test('SQLite: GENERATED ALWAYS AS (...) VIRTUAL or STORED', () {
      expect(
        sqlite.compileCreate(nullable()).single,
        'CREATE TABLE "t" ("a" VARCHAR(255) NOT NULL, '
        '"b" VARCHAR(255) GENERATED ALWAYS AS (lower(a)) VIRTUAL NULL, '
        '"c" INTEGER GENERATED ALWAYS AS (length(a) + 1) STORED NULL)',
      );
      expect(
        sqlite.compileCreate(stored()).single,
        contains(
          '"c" INTEGER GENERATED ALWAYS AS (length(a)) STORED NOT NULL)',
        ),
      );
    });

    test('PostgreSQL: stored only', () {
      expect(
        postgres.compileCreate(stored()).single,
        'CREATE TABLE "t" ("a" VARCHAR(255) NOT NULL, '
        '"b" VARCHAR(255) GENERATED ALWAYS AS (lower(a)) STORED NULL, '
        '"c" INTEGER GENERATED ALWAYS AS (length(a)) STORED NOT NULL)',
      );
      expect(
        () => postgres.compileCreate(nullable()),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(contains('[b]'), contains('storedAs')),
          ),
        ),
      );
    });

    test('MySQL: the null clause after the generation', () {
      expect(
        mysql.compileCreate(nullable()).single,
        'CREATE TABLE `t` (`a` VARCHAR(255) NOT NULL, '
        '`b` VARCHAR(255) GENERATED ALWAYS AS (lower(a)) VIRTUAL, '
        '`c` INT UNSIGNED GENERATED ALWAYS AS (length(a) + 1) STORED) '
        'DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci',
      );
      expect(
        mysql.compileCreate(stored()).single,
        contains('`c` INT GENERATED ALWAYS AS (length(a)) STORED NOT NULL)'),
      );
    });

    test('MariaDB: no null clause, and no NOT NULL generated column', () {
      expect(
        mariadb.compileCreate(nullable()).single,
        mysql.compileCreate(nullable()).single,
      );
      expect(
        () => mariadb.compileCreate(stored()),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(contains('[c]'), contains('nullable()')),
          ),
        ),
      );
    });

    test('an auto-increment column cannot be generated: id() (#904)', () {
      for (final grammar in [sqlite, postgres, mysql, mariadb]) {
        for (final blueprint in [
          Blueprint('t')..id().storedAs('1'),
          Blueprint('t')..id().virtualAs('1'),
        ]) {
          expect(
            () => grammar.compileCreate(blueprint),
            throwsA(
              isA<ArgumentError>().having(
                (e) => e.message,
                'message',
                contains('[id]'),
              ),
            ),
            reason: '${grammar.dialect}',
          );
        }
      }
    });

    test('a generated column takes no default', () {
      for (final grammar in [sqlite, postgres, mysql, mariadb]) {
        expect(
          () => grammar.compileCreate(
            Blueprint('t')..integer('c').nullable().defaultTo(1).storedAs('2'),
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains('[c]'),
            ),
          ),
          reason: '${grammar.dialect}',
        );
        expect(
          () => grammar.compileCreate(
            Blueprint('t')
              ..timestamp('at').nullable().useCurrent().storedAs('2'),
          ),
          throwsArgumentError,
          reason: '${grammar.dialect}',
        );
      }
    });

    test('added and changed columns', () {
      Blueprint add() =>
          Blueprint('t', alter: true)
            ..integer('c').nullable().storedAs('a + 1');
      Blueprint change() =>
          Blueprint('t', alter: true)
            ..integer('c').nullable().storedAs('a + 1').change();
      expect(postgres.compileAlter(add()), [
        'ALTER TABLE "t" ADD COLUMN "c" INTEGER '
            'GENERATED ALWAYS AS (a + 1) STORED NULL',
      ]);
      expect(mysql.compileAlter(add()), [
        'ALTER TABLE `t` ADD COLUMN `c` INT GENERATED ALWAYS AS (a + 1) STORED',
      ]);
      expect(mysql.compileAlter(change()), [
        'ALTER TABLE `t` MODIFY `c` INT GENERATED ALWAYS AS (a + 1) STORED',
      ]);
      expect(
        () => postgres.compileAlter(change()),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('[c]'),
          ),
        ),
      );
    });

    test('SQLite rebuilds the table for a stored column only', () {
      const version = SqliteVersion(3, 45, 0);
      expect(
        sqlite.requiresRebuild(
          Blueprint('t', alter: true)
            ..integer('c').nullable().storedAs('a + 1'),
          version,
        ),
        isTrue,
      );
      expect(
        sqlite.requiresRebuild(
          Blueprint('t', alter: true)
            ..integer('c').nullable().virtualAs('a + 1'),
          version,
        ),
        isFalse,
      );
    });
  });

  group('sqlite generated columns from the Blueprint (#478)', () {
    test('a NOT NULL virtual column is added to a table with rows', () async {
      await schema.create('t', (t) {
        t.id();
        t.string('a');
      });
      await db.table('t').insert([
        {'a': 'x'},
        {'a': 'yy'},
      ]);
      await schema.table('t', (t) => t.integer('n').virtualAs('length(a)'));
      final columns = await schema.getColumns('t');
      expect(columns.last.nullable, isFalse);
      expect(
        columns.last.generation,
        const ColumnGeneration(
          type: ColumnGenerationType.virtual,
          expression: 'length(a)',
        ),
      );
      expect((await db.table('t').orderBy('id').pluck('n')), [1, 2]);
    });

    test(
      'a rebuild refuses a generated auto-increment column (#904)',
      () async {
        await db.statement('CREATE TABLE gen_inc (a TEXT)');
        await expectLater(
          schema.table('gen_inc', (t) => t.id().storedAs('1')),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains('[id]'),
            ),
          ),
        );
        expect((await schema.getColumns('gen_inc')).map((c) => c.name), ['a']);
      },
    );

    test('a rebuild refuses a default on a generated column', () async {
      await schema.create('t', (t) {
        t.id();
        t.string('a');
      });
      await expectLater(
        schema.table('t', (t) {
          t.string('a').defaultTo('x').storedAs("'y'").change();
        }),
        throwsArgumentError,
      );
      expect((await schema.getColumns('t'))[1].generation, isNull);
    });

    test('a rebuild turns a plain column into a generated one', () async {
      await schema.create('t', (t) {
        t.id();
        t.string('a');
        t.string('lowered').nullable();
        t.foreignId('x').nullable();
      });
      await db.table('t').insert({'a': 'ABC', 'lowered': 'old'});
      await schema.table('t', (t) {
        t.string('lowered').nullable().storedAs('lower(a)').change();
      });
      expect((await db.table('t').sole())['lowered'], 'abc');
      expect(
        (await schema.getColumns('t'))[2].generation,
        const ColumnGeneration(
          type: ColumnGenerationType.stored,
          expression: 'lower(a)',
        ),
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

  test('virtualAs and storedAs create, add and change them (#478)', () async {
    // PostgreSQL's columns are stored: Daravel refuses virtualAs there, as
    // Laravel does.
    final virtual = dialect != SqlDialect.postgres;
    await schema.create('gen_cols', (t) {
      t.id();
      t.integer('tenant_id');
      t.string('status', length: 20);
      final flag = t.tinyInteger('active_flag').nullable();
      const active = "CASE WHEN status IN ('open', 'pending') THEN 1 END";
      virtual ? flag.virtualAs(active) : flag.storedAs(active);
      t.string('status_upper', length: 20).nullable().storedAs('upper(status)');
      // The issue's case: one open or pending row per tenant, any number of
      // closed ones, since NULLs do not collide.
      t.unique(['tenant_id', 'active_flag']);
    });
    Future<Map<String, ColumnInfo>> columns() async => {
      for (final c in await schema.getColumns('gen_cols')) c.name: c,
    };
    final created = await columns();
    expect(
      created['active_flag']!.generation?.type,
      virtual ? ColumnGenerationType.virtual : ColumnGenerationType.stored,
    );
    expect(
      created['status_upper']!.generation?.type,
      ColumnGenerationType.stored,
    );
    expect(created['status']!.generation, isNull);

    await db.table('gen_cols').insert([
      {'tenant_id': 1, 'status': 'open'},
      {'tenant_id': 1, 'status': 'closed'},
      {'tenant_id': 1, 'status': 'closed'},
      {'tenant_id': 2, 'status': 'pending'},
    ]);
    await expectLater(
      db.table('gen_cols').insert({'tenant_id': 1, 'status': 'pending'}),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
    final rows = await db.table('gen_cols').orderBy('id').get();
    expect(rows.map((r) => r['status_upper']), [
      'OPEN',
      'CLOSED',
      'CLOSED',
      'PENDING',
    ]);
    expect(rows.map((r) => r['active_flag']), [1, null, null, 1]);

    // Added to a table with rows: SQLite adds no stored column with ALTER
    // TABLE there, so it rebuilds the table.
    await schema.table('gen_cols', (t) {
      t.integer('tenant_twice').nullable().storedAs('tenant_id * 2');
      if (virtual) {
        t.integer('tenant_next').nullable().virtualAs('tenant_id + 1');
      }
    });
    var added = await db.table('gen_cols').orderBy('id').get();
    expect(added.map((r) => r['tenant_twice']), [2, 2, 2, 4]);
    if (virtual) {
      expect(added.map((r) => r['tenant_next']), [2, 2, 2, 3]);
    }
    expect(
      (await columns())['tenant_twice']!.generation?.type,
      ColumnGenerationType.stored,
    );
    // The unique index is still there.
    await expectLater(
      db.table('gen_cols').insert({'tenant_id': 2, 'status': 'open'}),
      throwsA(isA<UniqueConstraintViolationException>()),
    );

    if (!virtual) {
      // PostgreSQL turns no column into a generated one in place.
      await expectLater(
        schema.table('gen_cols', (t) {
          t
              .integer('tenant_twice')
              .nullable()
              .storedAs('tenant_id * 3')
              .change();
        }),
        throwsUnsupportedError,
      );
      return;
    }
    await schema.table('gen_cols', (t) {
      t.integer('tenant_next').nullable().virtualAs('tenant_id + 2').change();
    });
    added = await db.table('gen_cols').orderBy('id').get();
    expect(added.map((r) => r['tenant_next']), [3, 3, 3, 4]);
    expect(
      (await columns())['tenant_next']!.generation?.type,
      ColumnGenerationType.virtual,
    );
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
