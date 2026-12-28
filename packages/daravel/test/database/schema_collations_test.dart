import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// `charset()` and `collation()` of a column and of a table, as Laravel's
/// `ColumnDefinition` and `Blueprint` have them (#967). On MySQL and MariaDB:
/// `daravel_mysql/test/schema_collations_test.dart`.
void main() {
  const sqlite = SqliteSchemaGrammar();
  const postgres = PostgresSchemaGrammar();
  const mysql = MySqlSchemaGrammar();
  const mariadb = MySqlSchemaGrammar(.mariadb);
  const tableDefault =
      ' DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci';

  group('of a column', () {
    Blueprint names(String collation) => Blueprint('t')
      ..string('a', length: 20).charset('latin1').collation(collation)
      ..string('b', length: 20).nullable().collation(collation).defaultTo('x')
      ..string('c', length: 20).charset('latin1');

    test('MySQL and MariaDB: CHARACTER SET and COLLATE after the type', () {
      for (final grammar in [mysql, mariadb]) {
        expect(
          grammar.compileCreate(names('latin1_bin')).single,
          'CREATE TABLE `t` ('
          '`a` VARCHAR(20) CHARACTER SET `latin1` COLLATE `latin1_bin` '
          'NOT NULL, '
          "`b` VARCHAR(20) COLLATE `latin1_bin` NULL DEFAULT 'x', "
          '`c` VARCHAR(20) CHARACTER SET `latin1` NOT NULL)$tableDefault',
        );
      }
    });

    test('MySQL: before the expression of a generated column', () {
      final blueprint = Blueprint('t')
        ..string(
          'hash',
          length: 64,
        ).charset('ascii').nullable().storedAs('sha2(url, 256)');
      expect(
        mysql.compileCreate(blueprint).single,
        'CREATE TABLE `t` (`hash` VARCHAR(64) CHARACTER SET `ascii` '
        'GENERATED ALWAYS AS (sha2(url, 256)) STORED)$tableDefault',
      );
    });

    test('PostgreSQL: the collation only, with the names of its locales', () {
      expect(
        postgres.compileCreate(names('nb_NO.utf8')).single,
        'CREATE TABLE "t" ('
        '"a" VARCHAR(20) COLLATE "nb_NO.utf8" NOT NULL, '
        '"b" VARCHAR(20) COLLATE "nb_NO.utf8" NULL DEFAULT \'x\', '
        '"c" VARCHAR(20) NOT NULL)',
      );
      for (final name in [
        'C',
        'und-x-icu',
        'ca_ES.utf8@valencia',
        'English_United States.1252',
      ]) {
        expect(
          postgres.compileCreate(names(name)).single,
          contains('COLLATE "$name"'),
        );
      }
    });

    test('SQLite: the collation only', () {
      expect(
        sqlite.compileCreate(names('NOCASE')).single,
        'CREATE TABLE "t" ('
        '"a" VARCHAR(20) COLLATE "NOCASE" NOT NULL, '
        '"b" VARCHAR(20) COLLATE "NOCASE" NULL DEFAULT \'x\', '
        '"c" VARCHAR(20) NOT NULL)',
      );
    });

    test('a changed column has them only when they are named again', () {
      Blueprint change({required bool again}) {
        final blueprint = Blueprint('t', alter: true);
        final column = blueprint.string('a', length: 20);
        if (again) {
          column.charset('latin1').collation('latin1_bin');
        }
        column.change();
        return blueprint;
      }

      expect(mysql.compileAlter(change(again: true)), [
        'ALTER TABLE `t` MODIFY `a` VARCHAR(20) CHARACTER SET `latin1` '
            'COLLATE `latin1_bin` NOT NULL',
      ]);
      expect(mysql.compileAlter(change(again: false)), [
        'ALTER TABLE `t` MODIFY `a` VARCHAR(20) NOT NULL',
      ]);
      expect(
        postgres.compileAlter(change(again: true)).first,
        'ALTER TABLE "t" ALTER COLUMN "a" TYPE VARCHAR(20) '
        'COLLATE "latin1_bin"',
      );
      expect(
        postgres.compileAlter(change(again: false)).first,
        'ALTER TABLE "t" ALTER COLUMN "a" TYPE VARCHAR(20)',
      );
    });
  });

  group('of a table', () {
    String create(SchemaGrammar grammar, {String? charset, String? collation}) {
      final blueprint = Blueprint('t')..string('a', length: 20);
      if (charset != null) {
        blueprint.charset(charset);
      }
      if (collation != null) {
        blueprint.collation(collation);
      }
      return grammar.compileCreate(blueprint).single;
    }

    const table = 'CREATE TABLE `t` (`a` VARCHAR(20) NOT NULL)';

    test('MySQL and MariaDB: in place of the default of both, so that one '
        'named alone brings its own other', () {
      for (final grammar in [mysql, mariadb]) {
        expect(create(grammar), '$table$tableDefault');
        expect(
          create(grammar, charset: 'latin1', collation: 'latin1_bin'),
          '$table DEFAULT CHARACTER SET `latin1` COLLATE `latin1_bin`',
        );
        expect(
          create(grammar, charset: 'latin1'),
          '$table DEFAULT CHARACTER SET `latin1`',
        );
        expect(
          create(grammar, collation: 'utf8mb4_bin'),
          '$table COLLATE `utf8mb4_bin`',
        );
      }
    });

    test('PostgreSQL and SQLite: ignored', () {
      for (final grammar in const <SchemaGrammar>[postgres, sqlite]) {
        expect(
          create(grammar, charset: 'latin1', collation: 'latin1_bin'),
          create(grammar),
        );
      }
    });
  });

  test('a name with anything but its letters never reaches the SQL', () {
    const names = [
      '',
      'latin1 NOT NULL',
      'latin1`',
      "latin1'",
      'latin1"',
      'latin1;',
      'latin1\n',
      'latin1\u0000',
      r'latin1\',
      'latin1/*',
      'lätin1',
    ];
    for (final name in names) {
      Blueprint column({required bool charset}) {
        final blueprint = Blueprint('t');
        final a = blueprint.string('a');
        charset ? a.charset(name) : a.collation(name);
        return blueprint;
      }

      void refused(SchemaGrammar grammar, Blueprint blueprint) => expect(
        () => grammar.compileCreate(blueprint),
        throwsArgumentError,
        reason: '${grammar.dialect.name}: [$name]',
      );

      for (final grammar in [mysql, mariadb]) {
        refused(grammar, column(charset: true));
        refused(grammar, column(charset: false));
        refused(grammar, Blueprint('t')..charset(name));
        refused(grammar, Blueprint('t')..collation(name));
      }
      refused(sqlite, column(charset: false));
      if (name != 'latin1 NOT NULL') {
        // A space is part of a name there ("English_United States.1252"),
        // and stays inside its quotes.
        refused(postgres, column(charset: false));
      }
    }
  });

  forEachDatabase(_live);
}

/// On a server: the collation decides how the column compares.
void _live(DatabaseOpener open) {
  late DatabaseManager db;
  late SchemaBuilder schema;
  late String collation;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    schema = await freshSchema(db, const ['collated']);
    addTearDown(() => schema.dropIfExists('collated'));
    collation = db.dialectOf() == SqlDialect.sqlite ? 'NOCASE' : 'C';
  });

  Future<List<Object?>> sorted(String column) async => [
    for (final row in await db.select(
      'SELECT $column AS name FROM collated ORDER BY $column',
    ))
      row['name'],
  ];

  // NOCASE has `a` before `B`, and C, which compares bytes, after it.
  List<String> inOrder() => collation == 'NOCASE' ? ['a', 'B'] : ['B', 'a'];

  test('a created, an added and a changed column sort by it', () async {
    await schema.create('collated', (t) {
      t.id();
      t.string('made').collation(collation);
      t.string('changed');
    });
    await schema.table('collated', (t) {
      t.string('added').nullable().collation(collation);
    });
    for (final name in ['a', 'B']) {
      await db.table('collated').insert({
        'made': name,
        'added': name,
        'changed': name,
      });
    }
    expect(await sorted('made'), inOrder());
    expect(await sorted('added'), inOrder());

    await schema.table('collated', (t) {
      t.string('changed').collation(collation).change();
    });
    expect(await sorted('changed'), inOrder());
  });

  test('a change that does not name it: SQLite keeps it, as the rest of '
      'the column; PostgreSQL takes the default', () async {
    await schema.create('collated', (t) {
      t.id();
      t.string('name').collation(collation);
    });
    await schema.table('collated', (t) {
      t.string('name', length: 50).change();
    });
    if (db.dialectOf() == SqlDialect.sqlite) {
      Future<String> sql() async =>
          '${(await db.select("SELECT sql FROM sqlite_master WHERE name = 'collated'")).single['sql']}';
      expect(await sql(), contains('COLLATE "NOCASE"'));
      // Another one takes its place; two would be the last one's.
      await schema.table('collated', (t) {
        t.string('name', length: 50).collation('RTRIM').change();
      });
      expect(await sql(), contains('COLLATE "RTRIM"'));
      expect(await sql(), isNot(contains('NOCASE')));
    } else {
      final rows = await db.select(
        'SELECT collation_name AS name FROM information_schema.columns '
        "WHERE table_schema = current_schema() AND table_name = 'collated' "
        "AND column_name = 'name'",
      );
      expect(rows.single['name'], isNull);
    }
  });
}
