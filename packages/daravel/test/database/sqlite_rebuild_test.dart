import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// What a SQLite table rebuild must hand back unchanged: everything the
/// `CREATE TABLE` says beyond names, types and defaults, and everything
/// `DROP TABLE` takes with it (#983). `sqlite_rebuild_foreign_keys_test.dart`
/// covers the rows of referencing tables.
void main() {
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = sqliteInMemory();
    schema = SchemaBuilder(await db.executor());
  });
  tearDown(() => db.closeAll());

  Future<void> run(List<String> statements) async {
    for (final sql in statements) {
      await db.statement(sql);
    }
  }

  Future<String?> sqlOf(String name) async =>
      (await db.select('SELECT sql FROM sqlite_master WHERE name = ?', [
            name,
          ])).firstOrNull?['sql']
          as String?;

  /// The whole schema but for the tables themselves, to compare.
  Future<Map<String, Object?>> objects() async => {
    for (final row in await db.select(
      "SELECT type, name, sql FROM sqlite_master WHERE type <> 'table' "
      'AND sql IS NOT NULL ORDER BY name',
    ))
      '${row['type']} ${row['name']}': row['sql'],
  };

  Future<List<Object?>> values(String sql) async => [
    for (final row in await db.select(sql)) row.values.single,
  ];

  /// A change that rebuilds any table and touches none of its columns.
  Future<void> rebuild(String table) => schema.table(
    table,
    (t) => t.string('added_by_rebuild').nullable().unique(),
  );

  Matcher stateError(Object message) =>
      throwsA(isA<StateError>().having((e) => e.message, 'message', message));

  /// Runs [change], which must fail as [matcher], and expects the schema
  /// and the rows of [table] exactly as they were.
  Future<void> expectRefused(
    String table,
    Future<void> Function() change,
    Matcher matcher,
  ) async {
    Future<Object?> state() async => [
      await db.select('SELECT type, name, sql FROM sqlite_master'),
      await db.select('SELECT * FROM "$table"'),
      await db.select('PRAGMA foreign_keys'),
    ];
    final before = await state();
    await expectLater(change(), matcher);
    expect(await state(), before, reason: 'the old table is whole');
    // No savepoint is left open.
    await db.transaction(() async {});
  }

  group('indexes', () {
    test('a partial unique index stays partial (#983)', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT, c TEXT)',
        'CREATE UNIQUE INDEX t_a_live ON t (a) WHERE b IS NULL',
        "INSERT INTO t VALUES (1, 'x', 'gone', ''), (2, 'x', 'gone', ''), "
            "(3, 'x', NULL, '')",
      ]);
      final before = await objects();
      await schema.table('t', (t) => t.string('c').nullable().change());
      expect(await objects(), before);
      await run(["INSERT INTO t VALUES (4, 'x', 'gone', '')"]);
      await expectLater(
        db.statement("INSERT INTO t VALUES (5, 'x', NULL, '')"),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });

    test('an expression index does not fail the rebuild (#983)', () async {
      await run([
        'CREATE TABLE u (id INTEGER PRIMARY KEY, a TEXT, c TEXT)',
        'CREATE UNIQUE INDEX u_lower_a ON u (lower(a), id)',
        "CREATE INDEX u_json ON u (json_extract(c, '\$.k')) "
            "WHERE json_extract(c, '\$.k') IS NOT NULL",
      ]);
      final before = await objects();
      await schema.table('u', (t) => t.string('a').nullable().change());
      expect(await objects(), before);
    });

    test('DESC and COLLATE in an index stay', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)',
        'CREATE UNIQUE INDEX t_ab ON t (a COLLATE NOCASE DESC, b ASC)',
      ]);
      final before = await objects();
      await rebuild('t');
      expect(await objects(), containsPair('index t_ab', before['index t_ab']));
      await run(["INSERT INTO t VALUES (1, 'A', 'b', NULL)"]);
      await expectLater(
        db.statement("INSERT INTO t VALUES (2, 'a', 'b', NULL)"),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });

    test('a renamed column is renamed in the indexes', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)',
        'CREATE INDEX t_live ON t (lower(a)) WHERE a IS NOT NULL',
      ]);
      await schema.table('t', (t) {
        t.renameColumn('a', 'title');
        t.string('c').nullable().unique();
      });
      expect(
        await sqlOf('t_live'),
        'CREATE INDEX t_live ON t (lower("title")) WHERE "title" IS NOT NULL',
      );
    });

    test('an index on a dropped column goes with it', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)',
        'CREATE INDEX t_a ON t (a) WHERE b IS NULL',
        'CREATE INDEX t_b ON t (b)',
      ]);
      await schema.table('t', (t) {
        t.dropColumn('a');
        t.string('c').nullable().unique();
      });
      expect((await objects()).keys, ['index t_b', 'index t_c_unique']);
    });

    for (final MapEntry(key: what, value: index) in const {
      'the WHERE': 'CREATE UNIQUE INDEX t_kept ON t (a) WHERE b IS NULL',
      'the WHERE, quoted': 'CREATE INDEX t_kept ON t (a) WHERE "b" IS NULL',
      'an expression': 'CREATE INDEX t_kept ON t (a, lower([B]))',
    }.entries) {
      test('a dropped column in $what of an index is refused by name, '
          'unless the index is dropped too', () async {
        await run([
          'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)',
          index,
          "INSERT INTO t VALUES (1, 'x', 'y')",
        ]);
        await expectRefused(
          't',
          () => schema.table('t', (t) {
            t.dropColumn('b');
            t.string('c').nullable().unique();
          }),
          stateError(allOf(contains('[t_kept]'), contains('[b]'))),
        );
        await schema.table('t', (t) {
          t.dropIndex('t_kept');
          t.dropColumn('b');
          t.string('c').nullable().unique();
        });
        expect((await objects()).keys, ['index t_c_unique']);
      });
    }

    test('a partial unique index is no reason to leave out unique()', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)',
        'CREATE UNIQUE INDEX t_live ON t (a) WHERE b IS NULL',
      ]);
      await schema.table('t', (t) => t.string('a').unique().change());
      expect((await objects()).keys, ['index t_a_unique', 'index t_live']);
    });

    test('the index of an inline UNIQUE is dropped by its name', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT UNIQUE, '
            'b TEXT CHECK (b <> a), CONSTRAINT ab UNIQUE (b, a) UNIQUE (b))',
        "INSERT INTO t VALUES (1, 'x', 'y')",
      ]);
      Future<void> drop(List<String> columns) async {
        for (final row in await db.select("PRAGMA index_list('t')")) {
          final info = await db.select("PRAGMA index_info('${row['name']}')");
          if ('${[for (final c in info) c['name']]}' == '$columns') {
            await SqliteTableRebuilder(await db.executor()).rebuild(
              Blueprint('t', alter: true)..dropUnique(row['name']! as String),
            );
            return;
          }
        }
        fail('no index on $columns');
      }

      await drop(['b', 'a']);
      await drop(['a']);
      expect(
        await sqlOf('t'),
        allOf(
          contains('CHECK (b <> a)'),
          contains('UNIQUE (b)'),
          isNot(contains('CONSTRAINT ab')),
          isNot(contains('a TEXT UNIQUE')),
        ),
      );
      await run(["INSERT INTO t VALUES (2, 'x', 'z')"]);
      await expectLater(
        db.statement("INSERT INTO t VALUES (3, 'w', 'z')"),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });
  });

  group('the CREATE TABLE', () {
    test('CHECK, COLLATE, conflict clauses, names, comments and types '
        'stay as written', () async {
      const columns = '''

  id INTEGER PRIMARY KEY AUTOINCREMENT, -- the key, "quoted" (and more
  [my name] VARCHAR(20) COLLATE NOCASE NOT NULL ON CONFLICT IGNORE UNIQUE,
  `status` TEXT CONSTRAINT known CHECK (status IN ('a,b', 'c)')) DEFAULT 'c)',
  "at" DATETIME NOT NULL DEFAULT (datetime('now', '-1 day')),
  amount NUMERIC(8, 2) DEFAULT -1.5 CHECK (amount > -2 /* , */),
  untyped,
  total GENERATED ALWAYS AS (amount * 2) STORED,
  CONSTRAINT both UNIQUE (status, "at" COLLATE NOCASE) ON CONFLICT REPLACE
  CHECK (length([my name]) > 1)
''';
      await run([
        'CREATE TABLE t ($columns)',
        "INSERT INTO t (\"my name\", status) VALUES ('Ann', 'a,b')",
      ]);
      final before = await db.select('SELECT * FROM t');
      await rebuild('t');
      final sql = (await sqlOf('t'))!;
      for (final line in columns.trim().split('\n')) {
        expect(sql, contains(line.trim().replaceFirst(RegExp(r',$'), '')));
      }
      expect(await db.select('SELECT * FROM t'), [
        {...before.single, 'added_by_rebuild': null},
      ]);
      await expectLater(
        db.statement("INSERT INTO t (\"my name\", status) VALUES ('Bo', 'x')"),
        throwsA(isA<QueryException>()),
      );
      await expectLater(
        db.statement("INSERT INTO t (\"my name\") VALUES ('ANN')"),
        throwsA(isA<UniqueConstraintViolationException>()),
        reason: 'NOCASE',
      );
      await run(['INSERT INTO t ("my name") VALUES (NULL)']);
      expect(await db.table('t').count(), 1, reason: 'NOT NULL, IGNORE');
    });

    test('a composite primary key stays one', () async {
      await run([
        'CREATE TABLE t (a INTEGER, b INTEGER, c TEXT, PRIMARY KEY (b, a))',
        "INSERT INTO t VALUES (1, 2, 'x')",
      ]);
      await schema.table('t', (t) => t.integer('a').change());
      expect(await sqlOf('t'), contains('PRIMARY KEY (b, a)'));
      await expectLater(
        db.statement("INSERT INTO t VALUES (1, 2, 'y')"),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      await expectRefused(
        't',
        () => schema.table('t', (t) {
          t.dropColumn('a');
          t.string('d').nullable().unique();
        }),
        stateError(allOf(contains('[a]'), contains('primary key'))),
      );
    });

    test('STRICT and WITHOUT ROWID stay', () async {
      await run([
        'CREATE TABLE t (code TEXT PRIMARY KEY, n INT, any_of ANY) '
            'STRICT, WITHOUT ROWID',
        "INSERT INTO t VALUES ('b', 1, '1'), ('a', 2, 1)",
      ]);
      await schema.table('t', (t) {
        t.string('n').nullable().change();
        t.dateTime('at').nullable();
        t.boolean('ok').defaultTo(true);
        t.decimal('price').nullable();
        t.enumeration('kind', ['x', 'y']).defaultTo('x');
        t.unique(['n']);
      });
      expect(await sqlOf('t'), endsWith('STRICT, WITHOUT ROWID'));
      expect(
        await db.select('SELECT code, n, typeof(any_of) AS t, ok, kind FROM t'),
        [
          {'code': 'a', 'n': '2', 't': 'integer', 'ok': 1, 'kind': 'x'},
          {'code': 'b', 'n': '1', 't': 'text', 'ok': 1, 'kind': 'x'},
        ],
      );
      await expectLater(
        db.statement("INSERT INTO t (code, ok) VALUES ('c', 'no')"),
        throwsA(isA<QueryException>()),
        reason: 'STRICT',
      );
    });

    test('a changed column keeps its key, its other constraints and its '
        'collation, and gets the new enum list', () async {
      await run([
        'CREATE TABLE parents (id INTEGER PRIMARY KEY)',
        'CREATE TABLE t (id INTEGER PRIMARY KEY -- the key\n, '
            "status VARCHAR(255) CHECK (\"status\" IN ('a', 'b')) "
            "CHECK (status <> 'z') NOT NULL, "
            'email TEXT COLLATE NOCASE UNIQUE ON CONFLICT ABORT, '
            'parent_id INTEGER NOT NULL CONSTRAINT up REFERENCES parents '
            'ON DELETE SET NULL ON UPDATE CASCADE DEFERRABLE INITIALLY '
            'DEFERRED)',
        "INSERT INTO parents VALUES (7)",
        "INSERT INTO t VALUES (3, 'a', 'x@y', 7)",
      ]);
      await schema.table('t', (t) {
        t.bigInteger('id').change();
        t.enumeration('status', ['a', 'c']).change();
        t.string('email').nullable().change();
        t.integer('parent_id').nullable().change();
      });
      final sql = (await sqlOf('t'))!;
      expect(sql, contains("CHECK (status <> 'z')"));
      expect(sql, isNot(contains("'b'")));
      expect(sql, contains('COLLATE NOCASE'));
      expect(
        sql,
        contains(
          'CONSTRAINT up REFERENCES parents ON DELETE SET NULL ON UPDATE '
          'CASCADE DEFERRABLE INITIALLY DEFERRED',
        ),
      );
      await run(["INSERT INTO t (status, email) VALUES ('c', 'z@y')"]);
      expect(await values('SELECT id FROM t ORDER BY id'), [3, 4]);
      await expectLater(
        db.statement("INSERT INTO t (status, email) VALUES ('c', 'X@Y')"),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      await schema.table('t', (t) => t.string('status').change());
      await run(["INSERT INTO t (status) VALUES ('free')"]);
      await expectLater(
        db.statement("INSERT INTO t (status) VALUES ('z')"),
        throwsA(isA<QueryException>()),
      );
    });

    group('a CHECK the application wrote stays:', () {
      for (final (name, column, change, bad) in [
        (
          'one with a name',
          'status INTEGER CONSTRAINT valid CHECK (status IN (0, 1))',
          (Blueprint t) => t.integer('status').change(),
          '2',
        ),
        (
          'a list of numbers',
          'status INTEGER CHECK (status IN (0, 1))',
          (Blueprint t) => t.bigInteger('status').change(),
          '2',
        ),
        (
          'a named list of an enumeration column',
          "status VARCHAR(255) CONSTRAINT known CHECK (status IN ('a', 'b'))",
          (Blueprint t) => t.string('status').change(),
          "'c'",
        ),
        (
          'a list on a type no enumeration has',
          "status TEXT CHECK (status IN ('a', 'b'))",
          (Blueprint t) => t.string('status').change(),
          "'c'",
        ),
        (
          'beside the list of the enumeration',
          "status VARCHAR(255) CHECK (status IN ('a', 'b')) "
              "CHECK (\"status\" IN ('a', 'b', 'c'))",
          (Blueprint t) => t.string('status').change(),
          "'c'",
        ),
      ]) {
        test(name, () async {
          await run(['CREATE TABLE t (id INTEGER PRIMARY KEY, $column)']);
          await schema.table('t', change);
          // Again: the type is that of an enumeration now.
          await schema.table('t', change);
          await expectLater(
            db.statement('INSERT INTO t (status) VALUES ($bad)'),
            throwsA(isA<QueryException>()),
          );
        });
      }

      test('the list that an enumeration of Daravel or Laravel wrote goes, '
          'and is told when none takes its place', () async {
        for (final column in [
          "\"status\" VARCHAR(255) NOT NULL CHECK (\"status\" IN ('a', 'b'))",
          "\"status\" varchar check (\"status\" in ('a', 'b')) not null",
        ]) {
          final told = <String>[];
          await IOOverrides.runZoned(() async {
            await run(['DROP TABLE IF EXISTS t', 'CREATE TABLE t ($column)']);
            await schema.table(
              't',
              (t) => t.enumeration('status', ['a', 'c']).change(),
            );
            expect(told, isEmpty);
            await run(["INSERT INTO t VALUES ('c')"]);
            await schema.table('t', (t) => t.string('status').change());
            await run(["INSERT INTO t VALUES ('free')"]);
          }, stderr: () => _Stderr(told));
          expect(told.single, startsWith('SQLite: change() of t.status '));
          expect(told.single, contains("IN ('a', 'c')"));
        }
      });
    });

    test('the enum list of another column is still checked', () async {
      await schema.create('t', (t) {
        t.id();
        t.enumeration('status', ['a', 'b']);
        t.string('note');
      });
      await schema.table('t', (t) => t.string('note').nullable().change());
      await expectLater(
        db.table('t').insert({'status': 'c'}),
        throwsA(isA<QueryException>()),
      );
    });

    test('AUTOINCREMENT keeps its counter', () async {
      await schema.create('t', (t) {
        t.id();
        t.string('a');
      });
      await run([
        "INSERT INTO t (a) VALUES ('1'), ('2'), ('3')",
        'DELETE FROM t WHERE id > 1',
      ]);
      await schema.table('t', (t) => t.string('a').nullable().change());
      expect(await db.table('t').insertGetId({'a': '4'}), 4);
      // An emptied table as well.
      await run(['DELETE FROM t']);
      await schema.table('t', (t) => t.string('a').nullable().change());
      expect(await db.table('t').insertGetId({'a': '5'}), 5);
      expect(await values('SELECT count(*) FROM sqlite_sequence'), [1]);
    });

    test('a changed auto-increment key keeps counting', () async {
      await run([
        'CREATE TABLE t (id INTEGER, a TEXT, PRIMARY KEY (id))',
        "INSERT INTO t VALUES (4, 'x')",
      ]);
      await schema.table('t', (t) => t.id().change());
      expect(await db.table('t').insertGetId({'a': 'y'}), 5);
      expect(await sqlOf('t'), contains('PRIMARY KEY AUTOINCREMENT'));
    });

    test('rowid values stay, also beside a column named rowid', () async {
      await run([
        'CREATE TABLE t (rowid TEXT, a TEXT)',
        'CREATE INDEX t_all ON t (a, rowid)',
        "INSERT INTO t (_rowid_, rowid, a) VALUES (30, 'r', 'a'), "
            "(10, 's', 'c'), (20, 't', 'b')",
      ]);
      await rebuild('t');
      expect(
        await db.select('SELECT _rowid_ AS n, rowid, a FROM t ORDER BY 1'),
        [
          {'n': 10, 'rowid': 's', 'a': 'c'},
          {'n': 20, 'rowid': 't', 'a': 'b'},
          {'n': 30, 'rowid': 'r', 'a': 'a'},
        ],
      );
    });

    test('a column named as the rebuild names the saved rowid keeps its '
        'values', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY, __daravel_rowid TEXT)',
        "INSERT INTO t VALUES (1, 'hello')",
      ]);
      await rebuild('t');
      expect(await values('SELECT __daravel_rowid FROM t'), ['hello']);
    });

    test('quoted and odd names', () async {
      await run([
        'CREATE TABLE "a ""b"" (c), d" (id INTEGER PRIMARY KEY)',
        'CREATE TABLE "Odd Kid" ("my id" INTEGER PRIMARY KEY, '
            '"p,q" INTEGER REFERENCES parent, "check" TEXT, '
            '"it\'s" TEXT, [select] TEXT, "ünï" TEXT)',
        'CREATE INDEX "an ""index""" ON "Odd Kid" ("p,q", [select])',
        'CREATE TABLE parent (id INTEGER PRIMARY KEY, a TEXT)',
        "INSERT INTO parent VALUES (1, 'x')",
        'INSERT INTO "Odd Kid" VALUES (5, 1, \'c\', \'i\', \'s\', \'u\')',
      ]);
      final before = await db.select('SELECT * FROM "Odd Kid"');
      await schema.table('parent', (t) => t.string('a').nullable().change());
      await schema.table('Odd Kid', (t) => t.text('check').change());
      expect(await db.select('SELECT * FROM "Odd Kid"'), [before.single]);
      expect(await objects(), contains('index an "index"'));
      await schema.table('a "b" (c), d', (t) => t.id().change());
      // SQLite compares names without case.
      await schema.table('PARENT', (t) => t.string('A').nullable().change());
      expect(await sqlOf('parent'), isNotNull);
      expect(await db.table('parent').count(), 1);
    });

    test('a column a CHECK reads is not dropped under it', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT, '
            'CHECK ("b" <> a))',
        "INSERT INTO t VALUES (1, 'x', 'y')",
      ]);
      await expectRefused(
        't',
        () => schema.table('t', (t) {
          t.dropColumn('b');
          t.string('c').nullable().unique();
        }),
        throwsA(anything),
      );
    });

    test(
      'double-quoted strings of a legacy schema are still strings',
      () async {
        // As PDO wrote them: such a schema is still read, but the SQLite
        // that is bundled refuses to create it.
        await run([
          "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT CHECK (a IN ('x', "
              "'it''s \"y\"')), b TEXT)",
          "CREATE INDEX t_x ON t (b) WHERE a = 'x'",
          'PRAGMA writable_schema = ON',
          "UPDATE sqlite_master SET sql = replace(replace(sql, '''x''', "
              "'\"x\"'), '''it''''s \"y\"''', '\"it''s \"\"y\"\"\"')",
          'PRAGMA writable_schema = RESET',
        ]);
        expect(await sqlOf('t'), contains('IN ("x", "it\'s ""y""")'));
        await rebuild('t');
        expect(await sqlOf('t'), contains("IN ('x', 'it''s \"y\"')"));
        expect(await sqlOf('t_x'), endsWith("WHERE a = 'x'"));
      },
    );

    test('a virtual table is refused, not turned into a plain one', () async {
      await run(['CREATE VIRTUAL TABLE search USING fts5(title)']);
      await expectRefused(
        'search',
        () => rebuild('search'),
        stateError(contains('[search]')),
      );
    });

    test('a temporary table of the same name is not mistaken for it', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY)',
        'CREATE TEMP TABLE t (id INTEGER PRIMARY KEY, other TEXT)',
      ]);
      await expectRefused(
        't',
        () => rebuild('t'),
        stateError(allOf(contains('[t]'), contains('temporary'))),
      );
    });
  });

  group('triggers and views', () {
    setUp(
      () => run([
        'CREATE TABLE log (line TEXT)',
        'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)',
        'CREATE TRIGGER t_ins AFTER INSERT ON t BEGIN '
            "INSERT INTO log VALUES ('ins;' || new.a); END",
        'CREATE TRIGGER t_upd BEFORE UPDATE OF a ON t WHEN old.a <> new.a '
            "BEGIN INSERT INTO log VALUES ('upd ' || new.a); END",
        'CREATE TABLE other (x TEXT)',
        'CREATE TRIGGER other_ins AFTER INSERT ON other BEGIN '
            'INSERT INTO t (a, b) VALUES (new.x, new.x); END',
        'CREATE VIEW v AS SELECT id, a FROM t',
        'CREATE VIEW v2 AS SELECT a FROM v',
        'CREATE TRIGGER v_ins INSTEAD OF INSERT ON v BEGIN '
            'INSERT INTO t (a) VALUES (new.a); END',
        "INSERT INTO t VALUES (1, 'one', NULL)",
      ]),
    );

    test('stay, and do not run for the copied rows', () async {
      final before = await objects();
      await schema.table('t', (t) => t.string('b').nullable().change());
      expect(await objects(), before);
      expect(await values('SELECT line FROM log'), ['ins;one']);
      await run([
        "INSERT INTO other VALUES ('two')",
        "INSERT INTO v (a) VALUES ('three')",
        "UPDATE t SET a = 'uno' WHERE id = 1",
      ]);
      expect(await values('SELECT line FROM log'), [
        'ins;one',
        'ins;two',
        'ins;three',
        'upd uno',
      ]);
      expect(await values('SELECT a FROM v2'), ['uno', 'two', 'three']);
    });

    test('a temporary trigger stays temporary', () async {
      await run([
        'CREATE TEMP TABLE seen (a TEXT)',
        'CREATE TEMP TRIGGER t_seen AFTER INSERT ON main.t BEGIN '
            'INSERT INTO seen VALUES (new.a); END',
      ]);
      await rebuild('t');
      await run(["INSERT INTO t (a) VALUES ('two')"]);
      expect(await values('SELECT a FROM seen'), ['two']);
      expect(await sqlOf('t_seen'), isNull, reason: 'not in the database');
    });

    test('a renamed column is renamed in them', () async {
      Future<void> rename() => schema.table('t', (t) {
        t.renameColumn('a', 'title');
        t.string('b').nullable().change();
      });
      // The column of v is named title then, and v2 reads its a.
      await expectRefused(
        't',
        rename,
        throwsA(
          isA<QueryException>().having((e) => '$e', 'message', contains('v2')),
        ),
      );
      await run(['DROP VIEW v2', 'DROP TRIGGER v_ins']);
      await rename();
      await run([
        "INSERT INTO other VALUES ('two')",
        "UPDATE t SET title = 'uno' WHERE id = 1",
      ]);
      expect(await values('SELECT line FROM log'), [
        'ins;one',
        'ins;two',
        'upd uno',
      ]);
      expect(await values('SELECT title FROM v'), ['uno', 'two']);
    });

    Future<void> dropA() => schema.table('t', (t) {
      t.dropColumn('a');
      t.string('b').nullable().change();
    });

    test(
      'a dropped column that one of them reads is refused by name',
      () async {
        await expectRefused('t', dropA, stateError(contains('no such column')));
        await run(['DROP TRIGGER t_ins', 'DROP TRIGGER t_upd', 'DROP VIEW v2']);
        await expectRefused(
          't',
          dropA,
          stateError(allOf(contains('[t]'), contains('view [v]'))),
        );
        await run(['DROP VIEW v']);
        await expectRefused(
          't',
          dropA,
          stateError(contains('trigger [other_ins]')),
        );
        await run(['DROP TRIGGER other_ins']);
        await dropA();
        expect(await schema.hasColumn('t', 'a'), isFalse);
      },
    );

    for (final (where, broken) in [
      (
        'of the table',
        'CREATE TRIGGER t_broken AFTER INSERT ON t BEGIN '
            'INSERT INTO nowhere VALUES (1); END',
      ),
      (
        'that is temporary',
        'CREATE TEMP TRIGGER t_broken AFTER INSERT ON main.t BEGIN '
            'INSERT INTO nowhere VALUES (1); END',
      ),
      (
        'that does not name the table',
        'CREATE TRIGGER other_broken AFTER INSERT ON other BEGIN '
            'INSERT INTO nowhere VALUES (1); END',
      ),
    ]) {
      test('a broken trigger $where does not hide one the change '
          'breaks', () async {
        await run([
          'DROP VIEW v2',
          'DROP VIEW v',
          'DROP TRIGGER t_upd',
          if (where == 'that does not name the table')
            'DROP TRIGGER t_ins'
          else
            'DROP TRIGGER other_ins',
          broken,
        ]);
        await expectRefused(
          't',
          dropA,
          stateError(
            contains(
              where == 'that does not name the table'
                  ? 'the trigger [other_ins]: '
                  : 'the trigger [t_ins]: ',
            ),
          ),
        );
        // The probe took no trigger away.
        final before = await objects();
        await schema.table('t', (t) => t.string('b').nullable().change());
        expect(await objects(), before);
      });
    }

    test('one that was broken before does not fail the rebuild', () async {
      await run([
        'CREATE VIEW broken AS SELECT gone FROM t',
        'CREATE TRIGGER t_broken AFTER DELETE ON t BEGIN '
            'INSERT INTO nowhere VALUES (1); END',
      ]);
      final before = await objects();
      await schema.table('t', (t) => t.string('b').nullable().change());
      expect(await objects(), before);
    });
  });

  group('foreign keys', () {
    test('of this and other tables stay, with their actions', () async {
      await run([
        'CREATE TABLE a (id INTEGER PRIMARY KEY, code TEXT UNIQUE, n TEXT)',
        'CREATE TABLE b (id INTEGER PRIMARY KEY, '
            'a_id INTEGER REFERENCES a ON DELETE CASCADE, '
            'code TEXT, n TEXT, '
            'up INTEGER CONSTRAINT b_up REFERENCES b (id) ON DELETE SET NULL, '
            'CONSTRAINT by_code FOREIGN KEY (code) REFERENCES a (code) '
            'ON UPDATE CASCADE ON DELETE SET DEFAULT DEFERRABLE INITIALLY '
            'DEFERRED)',
        "INSERT INTO a VALUES (1, 'x', '')",
        "INSERT INTO b VALUES (1, 1, 'x', '', NULL), (2, 1, 'x', '', 1)",
      ]);
      final kept = [
        await db.select("PRAGMA foreign_key_list('b')"),
        await sqlOf('b'),
      ];
      await schema.table('a', (t) => t.string('n').nullable().change());
      expect([
        await db.select("PRAGMA foreign_key_list('b')"),
        await sqlOf('b'),
      ], kept);
      await schema.table('b', (t) => t.string('n').nullable().change());
      expect(await db.select("PRAGMA foreign_key_list('b')"), kept.first);
      expect(await sqlOf('b'), contains('DEFERRABLE INITIALLY DEFERRED'));
      // A renamed parent key follows in the child.
      await schema.table('a', (t) {
        t.renameColumn('code', 'ref');
        t.string('n').nullable().change();
      });
      await run(["UPDATE a SET ref = 'y'"]);
      expect(await values('SELECT code FROM b'), ['y', 'y']);
      await run(['DELETE FROM b WHERE id = 1']);
      expect(await values('SELECT up FROM b'), [null]);
      await run(['DELETE FROM a']);
      expect(await db.table('b').count(), 0);
    });

    test('a violation that was there before does not count as new when '
        'another key is dropped or added', () async {
      await run([
        'CREATE TABLE a (id INTEGER PRIMARY KEY)',
        'CREATE TABLE b (id INTEGER PRIMARY KEY, x INTEGER REFERENCES a, '
            'y INTEGER REFERENCES a, z INTEGER)',
        'PRAGMA foreign_keys = OFF',
        'INSERT INTO b VALUES (1, 9, NULL, NULL)',
        'PRAGMA foreign_keys = ON',
      ]);
      await schema.table('b', (t) => t.dropForeign(['y']));
      await schema.table(
        'b',
        (t) => t.foreign(['z']).references(['id']).on('a'),
      );
      expect(await db.select("PRAGMA foreign_key_list('b')"), hasLength(2));
      // One new violation is not hidden by the one that is dropped.
      await run(['UPDATE b SET y = 8']);
      await expectRefused(
        'b',
        () => schema.table('b', (t) {
          t.dropForeign(['x']);
          t.foreign(['y']).references(['id']).on('a');
        }),
        stateError(contains('b -> a (y): 1 new')),
      );
    });

    test('an inline and a named one are dropped', () async {
      await run([
        'CREATE TABLE a (id INTEGER PRIMARY KEY)',
        'CREATE TABLE b (id INTEGER PRIMARY KEY, '
            'a_id INTEGER REFERENCES a NOT DEFERRABLE CHECK (a_id > 0), '
            'c_id INTEGER, CONSTRAINT to_a FOREIGN KEY (c_id) REFERENCES a)',
      ]);
      await schema.table('b', (t) => t.dropForeign(['a_id']));
      expect(
        await sqlOf('b'),
        allOf(contains('CHECK (a_id > 0)'), isNot(contains('DEFERRABLE'))),
      );
      expect(await db.select("PRAGMA foreign_key_list('b')"), hasLength(1));
      await schema.table('b', (t) => t.dropForeign('to_a'));
      expect(await db.select("PRAGMA foreign_key_list('b')"), isEmpty);
    });
  });

  group('inside a transaction', () {
    test('rows written before it are kept, and a rollback takes the '
        'rebuild back whole', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, a TEXT)',
        'CREATE UNIQUE INDEX t_a ON t (a) WHERE id > 1',
        "INSERT INTO t (a) VALUES ('x')",
      ]);
      Future<Object?> state() async => [
        await db.select('SELECT type, name, sql FROM sqlite_master'),
        await db.select('SELECT * FROM t'),
        await db.select('SELECT * FROM sqlite_sequence'),
      ];
      Future<void> change() async {
        final tx = await db.executor();
        await tx.execute("INSERT INTO t (a) VALUES ('y'), ('z')");
        await tx.execute('DELETE FROM t WHERE id = 3');
        await SchemaBuilder(tx)
            .table('t', (t) => t.string('a').nullable().change());
        await tx.execute("INSERT INTO t (a) VALUES ('w')");
      }

      final before = await state();
      await expectLater(
        db.transaction(() async {
          await change();
          throw const FormatException('stop');
        }),
        throwsFormatException,
      );
      expect(await state(), before);
      await db.transaction(change);
      expect(await db.select('SELECT id, a FROM t'), [
        {'id': 1, 'a': 'x'},
        {'id': 2, 'a': 'y'},
        {'id': 4, 'a': 'w'},
      ]);
      expect(await sqlOf('t_a'), endsWith('WHERE id > 1'));
    });

    test('a rebuild that fails leaves what the transaction did', () async {
      await run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT)',
        'CREATE TRIGGER t_ins AFTER INSERT ON t BEGIN SELECT 1; END',
      ]);
      await db.transaction(() async {
        final tx = await db.executor();
        await tx.execute('INSERT INTO t VALUES (1, NULL)');
        await expectLater(
          SchemaBuilder(tx).table('t', (t) => t.string('a').change()),
          throwsA(isA<QueryException>()),
        );
      });
      expect(await db.table('t').count(), 1);
      expect((await objects()).keys, ['trigger t_ins']);
    });
  });

  group('a failure halfway', () {
    setUp(
      () => run([
        'CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, a TEXT, '
            'b TEXT UNIQUE ON CONFLICT REPLACE)',
        'CREATE INDEX t_live ON t (lower(a)) WHERE b IS NULL',
        'CREATE TRIGGER t_ins AFTER INSERT ON t BEGIN SELECT 1; END',
        "INSERT INTO t (a, b) VALUES ('x', '1'), ('x', '01'), (NULL, '2')",
      ]),
    );

    test('a cancel after any of its statements leaves the old table or the '
        'new one, whole', () async {
      Future<Object?> state() async => [
        await db.select('SELECT type, name, sql FROM sqlite_master'),
        await db.select('SELECT * FROM t'),
      ];
      final before = await state();
      for (var after = 1; ; after++) {
        final token = CancellationToken();
        var ran = 0;
        final stop = db.listen((event) {
          if (++ran == after) {
            token.cancel('timeout');
          }
        });
        Object? error;
        try {
          await token.run(
            () async =>
                SchemaBuilder(await db.executor())
                    .table('t', (t) => t.string('a').nullable().change()),
          );
        } on Object catch (e) {
          error = e;
        }
        stop();
        // No savepoint is left open: a transaction can begin.
        await db.transaction(() async {});
        expect(await db.select('PRAGMA foreign_keys'), [
          {'foreign_keys': 1},
        ]);
        if (error == null) {
          expect(after, greaterThan(20));
          break;
        }
        expect(error, isA<OperationCancelledException>());
        expect(await state(), before, reason: 'cancelled after $after');
      }
      expect(await sqlOf('t'), contains('"a" VARCHAR(255)'));
      expect(await db.table('t').count(), 3);
      expect((await objects()).keys, ['trigger t_ins', 'index t_live']);
    });

    for (final keys in ['ON', 'OFF']) {
      test('leaves the old table whole, foreign keys $keys', () async {
        await run(['PRAGMA foreign_keys = $keys']);
        // The copy: a NULL in a NOT NULL column.
        await expectRefused(
          't',
          () => schema.table('t', (t) => t.string('a').change()),
          throwsA(isA<QueryException>()),
        );
        // The indexes, after the copy.
        await expectRefused(
          't',
          () => schema.table('t', (t) {
            t.string('c').nullable().change();
          }),
          stateError(contains('[c]')),
        );
        await expectRefused(
          't',
          () => schema.table('t', (t) {
            t.string('b').nullable().change();
            t.unique(['a']);
          }),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
        // '1' and '01' are one integer: ON CONFLICT REPLACE must not
        // take a row away in the copy.
        await expectRefused(
          't',
          () => schema.table('t', (t) => t.integer('b').nullable().change()),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
      });
    }

    test('a full disk leaves the old table whole and is what is '
        'reported', () async {
      await db.transaction(() async {
        for (var i = 0; i < 200; i++) {
          await db.statement(
            "INSERT INTO t (a, b) VALUES ('${'x' * 500}', 'n$i')",
          );
        }
      });
      final pages = (await values('PRAGMA page_count')).single;
      await run(['PRAGMA max_page_count = $pages']);
      await expectRefused(
        't',
        () => schema.table('t', (t) => t.string('a').nullable().change()),
        throwsA(
          isA<QueryException>().having(
            (e) => '$e',
            'message',
            contains('full'),
          ),
        ),
      );
      await run(['PRAGMA max_page_count = 1000000']);
      await schema.table('t', (t) => t.string('a').nullable().change());
      expect(await db.table('t').count(), 203);
    });

    test('an error after which SQLite rolled the transaction back itself '
        'is what is reported', () async {
      await expectRefused(
        't',
        () async =>
            SchemaBuilder(_RollsBack(await db.executor()))
                .table('t', (t) => t.string('a').nullable().change()),
        throwsA(isA<StateError>().having((e) => e.message, 'message', 'I/O')),
      );
    });
  });
}

/// Fails the copy as an I/O error does: with the transaction gone.
final class _RollsBack implements QueryExecutor {
  _RollsBack(this._inner);

  final QueryExecutor _inner;

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    if (sql.startsWith('INSERT OR ABORT')) {
      await _inner.execute('ROLLBACK');
      throw StateError('I/O');
    }
    return _inner.execute(sql, bindings);
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);

  @override
  SqlDialect get dialect => _inner.dialect;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.select(sql, bindings);
}

final class _Stderr implements Stdout {
  _Stderr(this.lines);

  final List<String> lines;

  @override
  void writeln([Object? object = '']) => lines.add('$object');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
