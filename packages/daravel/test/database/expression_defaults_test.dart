import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Expression defaults per database (#540): `defaultRaw` with a default of
/// its own for SQLite, PostgreSQL, MySQL or MariaDB, and the parentheses
/// SQLite and MySQL want around an expression. [expressionDefaultTests]
/// runs on every driver (`daravel_mysql/test/orm_matrix_test.dart` for
/// MySQL and MariaDB).
void main() {
  forEachDatabase(expressionDefaultTests);

  group('needsDefaultParentheses', () {
    for (final (expression, sqlite, mysql) in [
      ('0', false, false),
      ('-1.5', false, false),
      ('1e3', false, false),
      ("'draft'", false, false),
      ("'it''s'", false, false),
      ("X'00ff'", false, false),
      ('NULL', false, false),
      ('TRUE', false, false),
      ('FALSE', false, false),
      ('null', false, false),
      ('CURRENT_TIMESTAMP', false, false),
      ('LOCALTIME', false, false),
      ('LOCALTIMESTAMP', false, false),
      ('CURRENT_DATE', false, true),
      ('current_time', false, true),
      ('"abc"', false, true),
      ('""', false, true),
      ('"a" || "b"', true, true),
      ('(1 + 2)', false, false),
      ("(strftime('%s', 'now'))", false, false),
      ("('(' || ')')", false, false),
      ('unix_timestamp()', true, true),
      ("lower('ABC')", true, true),
      ('1 + 2', true, true),
      ('(1) + (2)', true, true),
      ("'a' || 'b'", true, true),
      ('CURRENT_TIMESTAMP(6)', true, false),
      ('now()', true, false),
      ('CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP', true, false),
      ('current_timestamp(3) on update current_timestamp(3)', true, false),
      ('uuid()', true, true),
    ]) {
      test(expression, () {
        expect(
          SchemaGrammar.needsDefaultParentheses(expression),
          sqlite,
          reason: 'SQLite',
        );
        expect(
          SchemaGrammar.needsDefaultParentheses(expression, mysql: true),
          mysql,
          reason: 'MySQL',
        );
      });
    }
  });

  group('ColumnInfo.defaultIsExpression', () {
    void expectKinds(
      ColumnInfo Function(String? dflt) info,
      Map<String?, bool> defaults,
    ) {
      for (final MapEntry(key: dflt, value: expression) in defaults.entries) {
        expect(info(dflt).defaultIsExpression, expression, reason: '$dflt');
      }
    }

    test('SQLite: a quoted string, a number, NULL, TRUE, FALSE or a blob '
        'is a literal; anything else an expression', () {
      expectKinds(
        (dflt) => const SqliteSchemaGrammar().columnInfo({
          'name': 'c',
          'type': 'TEXT',
          'notnull': 0,
          'pk': 0,
          'dflt_value': dflt,
        }),
        {
          null: false,
          "'x'": false,
          "'it''s'": false,
          "''": false,
          '"dq"': false,
          '0': false,
          '-1': false,
          '+3': false,
          '1.5': false,
          '1e3': false,
          "x'00ff'": false,
          'null': false,
          'NULL': false,
          'true': false,
          'FALSE': false,
          // A bare word is a string to SQLite, a hex number a number.
          'draft': false,
          '0x10': false,
          '0XfF': false,
          'CURRENT_TIMESTAMP': true,
          'current_time': true,
          'current_date': true,
          "lower('X')": true,
          '1+1': true,
          "CAST(strftime('%s', 'now') AS INTEGER)": true,
          "'a' || 'b'": true,
          '"a" || "b"': true,
        },
      );
    });

    test('PostgreSQL: a quoted string with its casts, a number, a boolean '
        'or NULL is a literal; anything else an expression', () {
      expectKinds(
        (dflt) => const PostgresSchemaGrammar().columnInfo({
          'name': 'c',
          'type': 'text',
          'nullable': 'YES',
          'dflt': dflt,
          'generated': 'NEVER',
        }),
        {
          null: false,
          "'abc'::character varying": false,
          "'it''s'::text": false,
          "'-1'::integer": false,
          "'{}'::jsonb": false,
          "'{}'::text[]": false,
          "'2024-01-01 00:00:00'::timestamp without time zone": false,
          "'a'::character varying(10)": false,
          '0': false,
          '1.5': false,
          '(-1)': false,
          '(-1.5)': false,
          'true': false,
          'false': false,
          'NULL::character varying': false,
          "nextval('users_id_seq'::regclass)": true,
          'now()': true,
          'CURRENT_TIMESTAMP': true,
          'CURRENT_DATE': true,
          '(EXTRACT(epoch FROM now()))::integer': true,
          "lower('ABC'::text)": true,
          '(1 + 2)': true,
          'gen_random_uuid()': true,
          "('a'::text || 'b'::text)": true,
          "'a'::text || 'b'::text": true,
        },
      );
    });

    test('MySQL: DEFAULT_GENERATED marks an expression, whatever the '
        'default reads', () {
      for (final (dflt, extra, expression) in [
        (null, '', false),
        ('abc', '', false),
        ('0', '', false),
        ('CURRENT_TIMESTAMP', 'DEFAULT_GENERATED', true),
        (
          'CURRENT_TIMESTAMP',
          'DEFAULT_GENERATED on update CURRENT_TIMESTAMP',
          true,
        ),
        ('unix_timestamp()', 'DEFAULT_GENERATED', true),
        ('(1 + 2)', 'default_generated', true),
        ('unix_timestamp()', '', false),
      ]) {
        final info = const MySqlSchemaGrammar().columnInfo({
          'name': 'c',
          'type': 'int',
          'nullable': 'YES',
          'dflt': dflt,
          'extra': extra,
          'ckey': '',
        });
        expect(info.defaultIsExpression, expression, reason: '$dflt $extra');
      }
    });

    test('MariaDB behind a mysql connection: the server it reports '
        'decides', () {
      ColumnInfo info(String dflt, String server) =>
          const MySqlSchemaGrammar().columnInfo({
            'name': 'c',
            'type': 'int(11)',
            'nullable': 'YES',
            'dflt': dflt,
            'extra': '',
            'ckey': '',
            'server': server,
          });
      expect(
        info('unix_timestamp()', '11.4.5-MariaDB').defaultIsExpression,
        isTrue,
      );
      expect(info("'abc'", '11.4.5-MariaDB').defaultIsExpression, isFalse);
      expect(info('unix_timestamp()', '8.4.3').defaultIsExpression, isFalse);
    });

    test('MariaDB: a quoted string, a number or NULL is a literal; a bare '
        'default an expression', () {
      expectKinds(
        (dflt) => const MySqlSchemaGrammar(SqlDialect.mariadb).columnInfo({
          'name': 'c',
          'type': 'int(11)',
          'nullable': 'YES',
          'dflt': dflt,
          'extra': '',
          'ckey': '',
        }),
        {
          null: false,
          'NULL': false,
          "'abc'": false,
          "'it''s'": false,
          "''": false,
          '0': false,
          '-1': false,
          '1.5': false,
          "b'1'": false,
          "x'00'": false,
          'unix_timestamp()': true,
          'current_timestamp()': true,
          'curdate()': true,
          'uuid_short()': true,
          '1 + 2': true,
          "concat('a','b')": true,
        },
      );
    });
  });

  test('SQLite: a change() that rebuilds the table keeps an expression '
      'default, in parentheses', () async {
    final db = sqliteInMemory();
    addTearDown(db.closeAll);
    final schema = SchemaBuilder(await db.executor());
    await schema.create('users', (table) {
      table.id();
      table.integer('ts_created_at').nullable();
    });
    await db.table('users').insert({'ts_created_at': null});
    // The fix of the issue, as a migration: the column gains its default.
    await schema.table('users', (table) {
      table
          .integer('ts_created_at')
          .nullable()
          .defaultRaw(
            'unix_timestamp()',
            sqlite: "CAST(strftime('%s', 'now') AS INTEGER)",
          )
          .change();
    });
    await db.statement('INSERT INTO "users" DEFAULT VALUES');
    final rows = await db.table('users').orderBy('id').get();
    expect(rows.first['ts_created_at'], isNull, reason: 'kept as it was');
    expect(rows.last['ts_created_at'], isA<int>());
    // SQLite reports the default without its parentheses.
    final column = (await schema.getColumns('users')).last;
    expect(column.defaultValue, "CAST(strftime('%s', 'now') AS INTEGER)");
    // A later rebuild for another column writes it back from there, in
    // parentheses again.
    await schema.table('users', (table) {
      table.string('email').nullable().unique();
    });
    await db.statement('INSERT INTO "users" DEFAULT VALUES');
    final last = (await db.table('users').orderBy('id').get()).last;
    expect(last['ts_created_at'], isA<int>());
  });

  test('SQLite: a rebuild keeps a double-quoted default of a legacy '
      'schema as a literal', () async {
    final db = sqliteInMemory();
    addTearDown(db.closeAll);
    final schema = SchemaBuilder(await db.executor());
    await db.statement(
      'CREATE TABLE "legacy" ("id" INTEGER PRIMARY KEY, '
      '"status" VARCHAR(255) NOT NULL DEFAULT "abc")',
    );
    final column = (await schema.getColumns('legacy')).last;
    expect(column.defaultValue, '"abc"', reason: 'as PRAGMA reports it');
    // Adding a unique column rebuilds the table from PRAGMA's defaults.
    await schema.table('legacy', (table) {
      table.string('email').nullable().unique();
    });
    final sql =
        (await db.select("SELECT sql FROM sqlite_master WHERE name = 'legacy'"))
                .single['sql']!
            as String;
    expect(sql, contains('DEFAULT "abc"'));
    expect(sql, isNot(contains('("abc")')));
    await db.statement('INSERT INTO "legacy" DEFAULT VALUES');
    expect((await db.table('legacy').first())!['status'], 'abc');
  });

  test('each grammar writes the default named for it, in parentheses where '
      'it needs them', () {
    Blueprint table() => Blueprint('users')
      ..integer('ts_created_at').nullable().defaultRaw(
        'unix_timestamp()',
        sqlite: "CAST(strftime('%s', 'now') AS INTEGER)",
        postgres: 'extract(epoch from now())::integer',
      )
      ..string('status').defaultRaw("'draft'")
      ..timestamp('touched_at').nullable().defaultRaw(
        'CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP',
        sqlite: 'CURRENT_TIMESTAMP',
        postgres: 'CURRENT_TIMESTAMP',
      )
      ..string('code').defaultRaw(
        'uuid()',
        mariadb: 'uuid_short()',
        postgres: 'gen_random_uuid()::text',
        sqlite: 'lower(hex(randomblob(16)))',
      );
    final sqlite = const SqliteSchemaGrammar().compileCreate(table()).first;
    expect(
      sqlite,
      allOf(
        contains(
          '"ts_created_at" INTEGER NULL '
          "DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))",
        ),
        contains("\"status\" VARCHAR(255) NOT NULL DEFAULT 'draft'"),
        contains('"touched_at" DATETIME NULL DEFAULT CURRENT_TIMESTAMP'),
        contains('DEFAULT (lower(hex(randomblob(16))))'),
      ),
    );
    final pg = const PostgresSchemaGrammar().compileCreate(table()).first;
    expect(
      pg,
      allOf(
        contains('DEFAULT extract(epoch from now())::integer'),
        contains("DEFAULT 'draft'"),
        contains('DEFAULT gen_random_uuid()::text'),
      ),
    );
    final my = const MySqlSchemaGrammar().compileCreate(table()).first;
    expect(
      my,
      allOf(
        contains('`ts_created_at` INT NULL DEFAULT (unix_timestamp())'),
        contains("DEFAULT 'draft'"),
        contains('DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP'),
        contains('DEFAULT (uuid())'),
      ),
    );
    // MariaDB takes an expression bare, as Laravel's own tables have it;
    // mysql: serves it unless mariadb: is given.
    final maria = const MySqlSchemaGrammar(SqlDialect.mariadb)
        .compileCreate(table())
        .first;
    expect(
      maria,
      allOf(
        contains('`ts_created_at` INT NULL DEFAULT unix_timestamp()'),
        contains('DEFAULT uuid_short()'),
      ),
    );
    final mysqlOnly = Blueprint('t')..integer('n').defaultRaw('1', mysql: '2');
    expect(
      const MySqlSchemaGrammar(SqlDialect.mariadb)
          .compileCreate(mysqlOnly)
          .first,
      contains('DEFAULT 2'),
    );
    expect(
      const SqliteSchemaGrammar().compileCreate(mysqlOnly).first,
      contains('DEFAULT 1'),
    );
    // A change keeps the default of its database.
    final change = Blueprint('users', alter: true)
      ..integer('ts_created_at')
          .nullable()
          .defaultRaw(
            'unix_timestamp()',
            postgres: 'extract(epoch from now())::integer',
          )
          .change();
    expect(
      const PostgresSchemaGrammar().compileAlter(change),
      contains(
        'ALTER TABLE "users" ALTER COLUMN "ts_created_at" '
        'SET DEFAULT extract(epoch from now())::integer',
      ),
    );
  });
}

/// The issue's table on [open]'s database: a row inserted without the
/// columns gets their defaults from the database, each written its own
/// way.
void expressionDefaultTests(DatabaseOpener open) {
  late DatabaseManager db;
  late SchemaBuilder schema;
  setUp(() async {
    db = open();
    schema = await freshSchema(db, ['expression_defaults']);
  });
  tearDown(() async {
    await schema.dropIfExists('expression_defaults');
    await db.closeAll();
  });

  test('getTables lists a table whose name only looks like the system '
      "tables' prefix", () async {
    final postgres = db.config.connections.values.first.driver == 'pgsql';
    final names = [
      'pgpayments',
      'sqlitedata',
      // PostgreSQL reserves pg_ for schemas, not tables.
      if (postgres) ...['sqlite_imports', 'pg_orders'],
    ];
    for (final name in names) {
      await schema.dropIfExists(name);
      await schema.create(name, (table) => table.id());
    }
    addTearDown(() async {
      for (final name in names) {
        await schema.dropIfExists(name);
      }
    });
    final tables = await schema.getTables();
    expect(tables, containsAll(names));
    expect(
      tables.where((t) => t.startsWith('sqlite_') && !postgres),
      isEmpty,
      reason: "SQLite's own (sqlite_sequence) stay out",
    );
  });

  test('PostgreSQL: getTables does not depend on '
      'standard_conforming_strings', () async {
    if (db.config.connections.values.first.driver != 'pgsql') {
      markTestSkipped('PostgreSQL only');
      return;
    }
    await schema.dropIfExists('conforming_orders');
    await schema.create('conforming_orders', (table) => table.id());
    addTearDown(() => schema.dropIfExists('conforming_orders'));
    final tables = await db.transaction(() async {
      await db.statement('SET LOCAL standard_conforming_strings = off');
      return SchemaBuilder(await db.executor()).getTables();
    });
    expect(tables, contains('conforming_orders'));
  });

  test('PostgreSQL: an identity column auto-increments', () async {
    if (db.config.connections.values.first.driver != 'pgsql') {
      markTestSkipped('PostgreSQL only');
      return;
    }
    await schema.dropIfExists('identity_ids');
    addTearDown(() => schema.dropIfExists('identity_ids'));
    await db.statement(
      'CREATE TABLE identity_ids (id integer GENERATED ALWAYS AS IDENTITY, '
      'by_default bigint GENERATED BY DEFAULT AS IDENTITY, plain integer)',
    );
    final columns = {
      for (final c in await schema.getColumns('identity_ids')) c.name: c,
    };
    expect(columns['id']!.autoIncrement, isTrue);
    expect(columns['by_default']!.autoIncrement, isTrue);
    expect(columns['plain']!.autoIncrement, isFalse);
  });

  test('a row gets each database\'s expression default', () async {
    await schema.create('expression_defaults', (table) {
      table.id();
      table.string('name');
      table
          .integer('ts_created_at')
          .nullable()
          .defaultRaw(
            'unix_timestamp()',
            sqlite: "CAST(strftime('%s', 'now') AS INTEGER)",
            postgres: 'extract(epoch from now())::integer',
          );
      table.string('label').defaultRaw("lower('ABC')");
      table.integer('total').defaultRaw('(1 + 2)');
      table.string('status').defaultRaw("'draft'");
      table.date('created_on').nullable().defaultRaw('CURRENT_DATE');
      table.integer('visits').defaultTo(0);
      table.string('note').nullable();
    });
    await db.table('expression_defaults').insert({'name': 'Ana'});
    final row = (await db.table('expression_defaults').first())!;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    expect(row['ts_created_at'], isA<int>());
    expect(((row['ts_created_at']! as int) - now).abs(), lessThan(120));
    expect(row['label'], 'abc');
    expect(row['total'], 3);
    expect(row['status'], 'draft');
    expect(row['created_on'], isNotNull);
    final columns = {
      for (final column in await schema.getColumns('expression_defaults'))
        column.name: column,
    };
    expect(columns['ts_created_at']!.defaultValue, isNotNull);
    expect(columns['label']!.defaultValue, isNotNull);
    // What defaultRaw wrote is an expression, what defaultTo wrote and no
    // default at all are not.
    expect(
      {
        for (final MapEntry(:key, :value) in columns.entries)
          // PostgreSQL's id defaults to nextval(...), an expression.
          if (key != 'id') key: value.defaultIsExpression,
      },
      {
        'name': false,
        'ts_created_at': true,
        'label': true,
        'total': true,
        'status': false,
        'created_on': true,
        'visits': false,
        'note': false,
      },
    );
  });
}
