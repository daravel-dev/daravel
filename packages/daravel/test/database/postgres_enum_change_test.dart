@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/schema/postgres_value_checks.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// `change()` on an `enumeration` column of PostgreSQL, where the values
/// are a `CHECK` beside the column. The parts that read a definition run
/// everywhere; the others need `DARAVEL_TEST_PG` (see
/// postgres_integration_test.dart).
void main() {
  group('the list of values in a definition', () {
    const lists = {
      // PostgreSQL 16 and 17, as written by create() and after a restore of
      // pg_dump, for a VARCHAR, a TEXT and a CHAR column.
      "CHECK (((status)::text = ANY ((ARRAY['a'::character varying, "
          "'b'::character varying])::text[])))": [
        'a',
        'b',
      ],
      "CHECK (((status)::text = ANY (ARRAY[('a'::character varying)::text, "
          "('b'::character varying)::text])))": [
        'a',
        'b',
      ],
      "CHECK ((status = ANY (ARRAY['a'::text, 'b'::text])))": ['a', 'b'],
      "CHECK ((status = ANY (ARRAY['a'::bpchar, 'b'::bpchar])))": ['a', 'b'],
      "CHECK (((status)::text = 'a'::text))": ['a'],
      r"CHECK (((status)::text = ANY ((ARRAY['it''s'::character varying, "
          r"E'a\\b'::character varying, "
          "'x, ''y'') OR ('::character varying])::text[])))": [
        "it's",
        r'a\b',
        "x, 'y') OR (",
      ],
    };
    for (final MapEntry(key: definition, value: values) in lists.entries) {
      test('is read from $definition', () {
        expect(PostgresValueChecks.listedValues(definition, 'status'), values);
      });
    }

    for (final definition in const [
      "CHECK (((status)::text <> ''::text))",
      'CHECK ((length((status)::text) > 2))',
      "CHECK (((lower((status)::text) = ANY (ARRAY['a'::text, 'b'::text]))))",
      "CHECK (((status IS NULL) OR ((status)::text = 'a'::text)))",
      "CHECK ((((status)::text = 'a'::text) OR ((status)::text = 'b'::text)))",
      "CHECK (((status)::text <> ALL (ARRAY['a'::text, 'b'::text])))",
      "CHECK (((status)::text = ANY (ARRAY['a'::text, 'b'::text]))) NOT VALID",
      "CHECK (((status)::text = 'a'::text)) NO INHERIT",
      "CHECK (((state)::text = 'a'::text))",
    ]) {
      test('is not seen in $definition', () {
        expect(PostgresValueChecks.listedValues(definition, 'status'), isNull);
      });
    }
  });

  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('change() on PostgreSQL (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = postgresFromUrl(url);
    schema = SchemaBuilder(await db.executor());
  });

  tearDown(() => db.closeAll());

  /// A table with an enumeration [column], dropped after the test.
  Future<void> posts({
    String table = 'enum_posts',
    String column = 'status',
  }) async {
    await schema.dropIfExists(table);
    addTearDown(
      () async => SchemaBuilder(await db.executor()).dropIfExists(table),
    );
    await schema.create(table, (t) {
      t.id();
      t.enumeration(column, ['draft', 'published']).defaultTo('draft');
    });
  }

  /// The checks of [table], name → definition without its casts and
  /// parentheses, which PostgreSQL writes anew when a column's type is set.
  Future<Map<String, String>> checks([String table = 'enum_posts']) async => {
    for (final row in await (await db.executor()).select(
      'SELECT conname::text AS name, pg_get_constraintdef(oid) AS def '
      r"FROM pg_constraint WHERE contype = 'c' "
      r'AND conrelid = to_regclass($1::text) ORDER BY conname',
      ['"$table"'],
    ))
      '${row['name']}': '${row['def']}'.replaceAll(
        RegExp(r'::[a-z ]+(\[\])?|[()]'),
        '',
      ),
  };

  Future<void> insert(
    String value, {
    String table = 'enum_posts',
    String column = 'status',
  }) => db.table(table).insert({column: value});

  final refused = throwsA(
    isA<QueryException>().having((e) => '$e', 'message', contains('23514')),
  );

  test('a new list replaces the old one, under the same name', () async {
    await posts();
    await insert('draft');
    await schema.table('enum_posts', (t) {
      t
          .enumeration('status', ['draft', "it's", r'a\b', 'x, y'])
          .defaultTo('draft')
          .change();
    });
    for (final value in ["it's", r'a\b', 'x, y']) {
      await insert(value);
    }
    await expectLater(insert('published'), refused);
    expect((await checks()).keys, ['enum_posts_status_check']);

    // What was written once is recognised the next time.
    await schema.table('enum_posts', (t) {
      t.enumeration('status', [
        'draft',
        "it's",
        r'a\b',
        'x, y',
        'new',
      ]).change();
    });
    await insert('new');
    expect((await checks()).keys, ['enum_posts_status_check']);
  });

  test('a list of one value, and back', () async {
    await posts();
    await schema.table('enum_posts', (t) {
      t.enumeration('status', ['draft']).change();
    });
    await expectLater(insert('published'), refused);
    await schema.table('enum_posts', (t) {
      t.enumeration('status', ['draft', 'published']).change();
    });
    await insert('published');
    expect(await checks(), hasLength(1));
  });

  for (final (name, define) in <(String, void Function(Blueprint))>[
    ('string()', (t) => t.string('status').change()),
    ('text()', (t) => t.text('status').change()),
  ]) {
    test('$name drops the list, and enumeration() writes it again', () async {
      await posts();
      await schema.table('enum_posts', define);
      expect(await checks(), isEmpty);
      await insert('anything');
      await db.table('enum_posts').delete();
      await schema.table('enum_posts', (t) {
        t.enumeration('status', ['a', 'b']).change();
      });
      await insert('a');
      await expectLater(insert('anything'), refused);
      expect((await checks()).keys, ['enum_posts_status_check']);
    });
  }

  test('a list dropped with none in its place is told, with the statement '
      'that puts it back', () async {
    await posts();
    await (await db.executor()).execute(
      'ALTER TABLE enum_posts ADD COLUMN kind VARCHAR(255) '
      "CHECK (kind IN ('it''s', 'x'))",
    );
    final told = <String>[];
    await IOOverrides.runZoned(() async {
      // Replaced, or none there: nothing to tell.
      await schema.table('enum_posts', (t) {
        t.enumeration('status', ['draft', 'archived']).change();
        t.string('note').nullable();
      });
      await schema.table('enum_posts', (t) => t.string('note').change());
      expect(told, isEmpty);
      await schema.table('enum_posts', (t) => t.string('kind').change());
    }, stderr: () => _Stderr(told));
    expect(told, [
      'PostgreSQL: change() of enum_posts.kind dropped the constraint '
          '"enum_posts_kind_check", CHECK ("kind" IN (\'it\'\'s\', \'x\')). To '
          'keep it, put it back in a new migration after this one, not in '
          'one that has run: '
          'ALTER TABLE "enum_posts" ADD CONSTRAINT "enum_posts_kind_values" '
          'CHECK ("kind" IN (\'it\'\'s\', \'x\'));',
    ]);

    // The statement works, and what it adds stays from then on.
    await (await db.executor()).execute(told.single.split('has run: ').last);
    await schema.table('enum_posts', (t) => t.string('kind').change());
    expect(await checks(), contains('enum_posts_kind_values'));
    await expectLater(
      db.table('enum_posts').insert({
        'status': 'draft',
        'note': '',
        'kind': 'other',
      }),
      refused,
    );
  });

  /// What [change] of [table] writes to standard error.
  Future<List<String>> told(
    void Function(Blueprint) change, {
    String table = 'enum_posts',
  }) async {
    final lines = <String>[];
    await IOOverrides.runZoned(
      () => schema.table(table, change),
      stderr: () => _Stderr(lines),
    );
    return lines;
  }

  /// Runs the statement that a line of [told] ends in.
  Future<void> putBack(String line) async =>
      (await db.executor()).execute(line.split('has run: ').last);

  test('a second list on an enumeration goes with the first, and is '
      'told', () async {
    await posts();
    await (await db.executor()).execute(
      "ALTER TABLE enum_posts ADD CHECK (status IN ('draft', 'x'))",
    );
    expect((await checks()).keys, [
      'enum_posts_status_check',
      'enum_posts_status_check1',
    ]);
    final lines = await told((t) {
      t.enumeration('status', ['draft', 'archived', 'x']).change();
    });
    expect((await checks()).keys, ['enum_posts_status_check']);
    await insert('archived');
    await db.table('enum_posts').delete();
    expect(lines, [
      allOf(
        contains('dropped the constraint "enum_posts_status_check1"'),
        contains("'draft', 'x'"),
      ),
    ]);

    await putBack(lines.single);
    await expectLater(insert('archived'), refused);
    await insert('x');
    // It has a name of its own now, and stays.
    await db.table('enum_posts').delete();
    expect(
      await told((t) => t.enumeration('status', ['draft', 'y']).change()),
      isEmpty,
    );
    expect((await checks()).keys, [
      'enum_posts_status_check',
      'enum_posts_status_values',
    ]);
  });

  test('a second list that says the same as the new one is not told', () async {
    await posts();
    await (await db.executor()).execute(
      "ALTER TABLE enum_posts ADD CHECK (status IN ('draft', 'x'))",
    );
    expect(
      await told((t) => t.enumeration('status', ['x', 'draft']).change()),
      isEmpty,
    );
    expect((await checks()).values, hasLength(1));
    await insert('x');
    await expectLater(insert('published'), refused);
  });

  test('two lists dropped from one column can both be put back', () async {
    await posts();
    await (await db.executor()).execute(
      "ALTER TABLE enum_posts ADD CHECK (status IN ('draft', 'x'))",
    );
    final lines = await told((t) => t.string('status').change());
    expect(lines, hasLength(2));
    expect(await checks(), isEmpty);
    await putBack(lines.first);
    await putBack(lines.last);
    expect(await checks(), hasLength(2));
    await insert('draft');
    await expectLater(insert('published'), refused);
  });

  test('a list can be put back beside a constraint that has the '
      'name', () async {
    await posts();
    await (await db.executor()).execute(
      'ALTER TABLE enum_posts ADD CONSTRAINT enum_posts_status_values '
      "CHECK (status <> 'secret')",
    );
    await putBack((await told((t) => t.string('status').change())).single);
    expect(await checks(), hasLength(2));
  });

  test('lists of columns whose names are cut to the same 63 bytes can be '
      'put back, dropped in one change or in two', () async {
    final table = 'enum_${'t' * 30}';
    final columns = [
      for (final n in [1, 2, 3]) 'status_${'c' * 40}_$n',
    ];
    await posts(table: table, column: columns.first);
    await schema.table(table, (t) {
      for (final column in columns.skip(1)) {
        t.enumeration(column, ['draft', 'published']).nullable();
      }
    });
    expect(await checks(table), hasLength(3));
    final lines = [
      ...await told(table: table, (t) {
        t.string(columns[0]).change();
        t.string(columns[1]).nullable().change();
      }),
      ...await told(
        table: table,
        (t) => t.string(columns[2]).nullable().change(),
      ),
    ];
    expect(lines, hasLength(3));
    expect(await checks(table), isEmpty);
    for (final line in lines) {
      await putBack(line);
    }
    final names = (await checks(table)).keys;
    expect(names, hasLength(3));
    for (final column in columns) {
      expect(
        names.toSet().intersection(
          PostgresValueChecks.automaticNames(table, column),
        ),
        isEmpty,
      );
      await expectLater(
        db.table(table).insert({columns.first: 'draft', column: 'other'}),
        refused,
      );
    }
  });

  for (final (what, names, define)
      in <(String, List<String>, void Function(Blueprint))>[
        (
          'a chain of renames',
          ['status', 'state', 'phase'],
          (t) => t
            ..renameColumn('status', 'state')
            ..renameColumn('state', 'phase'),
        ),
        (
          'names that change places',
          ['status', 'kind'],
          (t) => t
            ..renameColumn('status', 'tmp')
            ..renameColumn('kind', 'status')
            ..renameColumn('tmp', 'kind'),
        ),
      ]) {
    test('the list is found through $what', () async {
      await posts();
      await schema.table('enum_posts', (t) => t.string('kind').nullable());
      if (names.last != 'kind') {
        await schema.table('enum_posts', (t) => t.dropColumn('kind'));
      }
      final lines = await told((t) {
        define(t);
        t.enumeration(names.last, ['draft', 'archived']).change();
      });
      expect(lines, isEmpty);
      await insert('archived', column: names.last);
      await expectLater(insert('published', column: names.last), refused);
      expect((await checks()).keys, ['enum_posts_${names.last}_check']);
    });
  }

  test('the list is found after a rename in a migration before', () async {
    await posts();
    await schema.table('enum_posts', (t) => t.renameColumn('status', 'state'));
    expect((await checks()).keys, ['enum_posts_state_check']);
    await expectLater(insert('archived', column: 'state'), refused);
    await schema.table(
      'enum_posts',
      (t) => t.enumeration('state', ['draft', 'archived']).change(),
    );
    await insert('archived', column: 'state');
    expect((await checks()).keys, ['enum_posts_state_check']);
  });

  test('the list is found after its table was renamed', () async {
    await posts();
    await db.statement(
      'ALTER TABLE enum_posts ADD CONSTRAINT enum_articles_status_check '
      'CHECK (id > 0)',
    );
    await schema.dropIfExists('enum_articles');
    addTearDown(
      () async =>
          SchemaBuilder(await db.executor()).dropIfExists('enum_articles'),
    );
    await schema.rename('enum_posts', 'enum_articles');
    await schema.table(
      'enum_articles',
      (t) => t.enumeration('status', ['draft', 'archived']).change(),
    );
    await insert('archived', table: 'enum_articles');
    await expectLater(insert('published', table: 'enum_articles'), refused);
    expect((await checks('enum_articles')).keys, [
      'enum_articles_status_check',
      'enum_articles_status_check1',
    ]);
  });

  test('a column renamed there and back keeps the name of its list', () async {
    await posts();
    await schema.table('enum_posts', (t) {
      t.renameColumn('status', 'state');
      t.renameColumn('state', 'status');
      t.enumeration('status', ['draft', 'archived']).change();
    });
    await insert('archived');
    expect((await checks()).keys, ['enum_posts_status_check']);
  });

  test('a list dropped with a rename is told under the name the database '
      'knew', () async {
    await posts();
    final lines = await told((t) {
      t.renameColumn('status', 'state');
      t.string('state').change();
    });
    expect(
      lines.single,
      contains(
        'change() of enum_posts.state (renamed from status) dropped the '
        'constraint "enum_posts_status_check", '
        "CHECK (\"state\" IN ('draft', 'published'))",
      ),
    );
    await putBack(lines.single);
    expect((await checks()).keys, ['enum_posts_state_values']);
  });

  test('a list dropped with a rename is told under the new names', () async {
    await posts();
    final told = <String>[];
    await IOOverrides.runZoned(
      () => schema.table('enum_posts', (t) {
        t.renameColumn('status', 'state');
        t.string('state').change();
      }),
      stderr: () => _Stderr(told),
    );
    expect(await checks(), isEmpty);
    await (await db.executor()).execute(told.single.split('has run: ').last);
    await expectLater(insert('other', column: 'state'), refused);
  });

  test('a row outside the new list refuses the change, and the old list '
      'stays in force, in a transaction and without one', () async {
    await posts();
    await insert('published');
    final before = await checks();
    void change(Blueprint t) => t.enumeration('status', ['draft']).change();
    await expectLater(schema.table('enum_posts', change), refused);
    expect(await checks(), before);
    await expectLater(
      db.transaction(
        () async =>
            SchemaBuilder(await db.executor()).table('enum_posts', change),
      ),
      refused,
    );
    expect(await checks(), before);
    await expectLater(insert('other'), refused);
  });

  test('a constraint of the application stays: by its name, by what it says, '
      'and by the columns it reads', () async {
    await posts();
    final executor = await db.executor();
    for (final sql in [
      'ADD COLUMN "kind" VARCHAR(20) NOT NULL DEFAULT \'x\'',
      // A list of values under a name the application chose.
      'ADD CONSTRAINT status_known '
          "CHECK (status IN ('draft', 'published', 'archived'))",
      // Names of PostgreSQL's making for checks that are no list.
      "ADD CHECK (status <> 'secret')",
      'ADD CHECK (length(status) < 12)',
      // A list of values of another column, and one of two columns.
      "ADD CHECK (kind IN ('x', 'y'))",
      "ADD CHECK (status IN ('draft', 'published', 'archived') "
          "OR kind = 'y')",
    ]) {
      await executor.execute('ALTER TABLE enum_posts $sql');
    }
    final before = await checks();
    expect(before, hasLength(6));
    final own = {...before}..remove('enum_posts_status_check');
    expect(own, contains('enum_posts_status_check1'));

    await schema.table('enum_posts', (t) => t.string('status').change());
    expect(await checks(), own);

    await schema.table('enum_posts', (t) {
      t.enumeration('status', ['draft', 'archived']).change();
    });
    final after = await checks();
    expect({for (final name in own.keys) name: after[name]}, own);
    expect(after, hasLength(6));
  });

  test('a list without a name stays on a column that has not the type of an '
      'enumeration', () async {
    await posts();
    await schema.table('enum_posts', (t) {
      t.string('kind', length: 20).nullable();
      t.text('note').nullable();
      t.date('day').nullable();
      t.integer('size').nullable();
    });
    for (final check in const [
      "kind IN ('x', 'y')",
      "note IN ('x', 'y')",
      "day IN ('2026-01-01', '2026-01-02')",
      'size IN (1, 2)',
    ]) {
      await (await db.executor()).execute(
        'ALTER TABLE enum_posts ADD CHECK ($check)',
      );
    }
    final before = (await checks()).keys;
    expect(before, hasLength(5));
    await schema.table('enum_posts', (t) {
      t.string('kind', length: 30).change();
      t.string('note').change();
      t.dateTime('day').change();
      t.bigInteger('size').change();
    });
    expect((await checks()).keys, before);
  });

  test('names that need quotes, and names PostgreSQL shortens', () async {
    for (final (table, column) in [
      ('Order', 'User'),
      ('order', 'select'),
      ('enum_${'t' * 50}', 'status_${'c' * 40}'),
      ('t', 'c' * 63),
    ]) {
      await posts(table: table, column: column);
      final name = (await checks(table)).keys.single;
      expect(PostgresValueChecks.automaticNames(table, column), contains(name));
      await schema.table(table, (t) {
        t.enumeration(column, ['draft', 'archived']).change();
      });
      await insert('archived', table: table, column: column);
      expect((await checks(table)).keys, [name]);
      await schema.table(table, (t) => t.string(column).change());
      expect(await checks(table), isEmpty);
    }
  });

  test('a column renamed in the same change', () async {
    await posts();
    await schema.table('enum_posts', (t) {
      t.renameColumn('status', 'state');
      t.enumeration('state', ['draft', 'archived']).change();
    });
    await insert('archived', column: 'state');
    expect((await checks()).keys, ['enum_posts_state_check']);
  });

  test('a column renamed with the list it has, then changed', () async {
    await posts();
    await schema.table('enum_posts', (t) {
      t.renameColumn('status', 'state');
      t.enumeration('state', ['draft', 'published']).change();
    });
    expect((await checks()).keys, ['enum_posts_state_check']);
    await schema.table('enum_posts', (t) {
      t.enumeration('state', ['draft', 'archived']).change();
    });
    await insert('archived', column: 'state');
    expect(await checks(), hasLength(1));
  });

  test('a rename whose new list a row refuses can be finished without a '
      'transaction, beside a constraint that has the name', () async {
    await posts();
    await (await db.executor()).execute(
      'ALTER TABLE enum_posts ADD CONSTRAINT enum_posts_state_check '
      "CHECK (status <> 'secret')",
    );
    await insert('published');
    await expectLater(
      schema.table('enum_posts', (t) {
        t.renameColumn('status', 'state');
        t.enumeration('state', ['draft', 'archived']).change();
      }),
      refused,
    );
    await db.table('enum_posts').delete();
    await schema.table('enum_posts', (t) {
      t.enumeration('state', ['draft', 'archived']).change();
    });
    await insert('archived', column: 'state');
    expect((await checks()).keys, [
      'enum_posts_state_check',
      'enum_posts_state_check1',
    ]);
  });

  test('a rename whose change is refused before the list is reached can be '
      'run again without the rename', () async {
    await (await db.executor()).execute(
      'CREATE TABLE enum_posts (id BIGSERIAL PRIMARY KEY, old INT, '
      "status VARCHAR(255) CHECK (status IN ('draft', 'published')))",
    );
    await db.table('enum_posts').insert({'status': null});
    await expectLater(
      schema.table('enum_posts', (t) {
        t.dropColumn('old');
        t.renameColumn('status', 'state');
        t.enumeration('state', ['draft', 'archived']).change();
      }),
      throwsA(isA<QueryException>()),
    );
    await db.table('enum_posts').delete();
    await schema.table('enum_posts', (t) {
      t.enumeration('state', ['draft', 'archived']).change();
    });
    await insert('archived', column: 'state');
    expect((await checks()).keys, ['enum_posts_state_check']);
  });

  test('the same list in another order stays in force', () async {
    await posts();
    await schema.table('enum_posts', (t) {
      t.enumeration('status', ['published', 'draft']).nullable().change();
    });
    expect((await checks()).keys, ['enum_posts_status_check']);
    await insert('published');
    await expectLater(insert('other'), refused);
  });
}

/// Keeps the lines written to standard error.
final class _Stderr implements Stdout {
  _Stderr(this.lines);

  final List<String> lines;

  @override
  void writeln([Object? object = '']) => lines.add('$object');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
