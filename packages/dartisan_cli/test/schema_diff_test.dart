import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/schema_keys.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as raw;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// The issue's table, as the migrations write it: `ts_created_at` without
/// the default the live table has.
final class CreateDiffUsers extends Migration {
  const CreateDiffUsers();

  @override
  String get name => '2026_01_01_000000_create_diff_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('diff_users', (t) {
    t.id();
    t.string('name');
    t.integer('ts_created_at').nullable();
    t.string('status').defaultTo('draft');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('diff_users');
}

final class CreateDiffPosts extends Migration {
  const CreateDiffPosts();

  @override
  String get name => '2026_01_01_000001_create_diff_posts';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('diff_posts', (t) {
    t.id();
    t.string('title');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('diff_posts');
}

/// A migration that only runs [action]: a change on disk while schema:diff
/// migrates the scratch database.
final class RunDuringMigration extends Migration {
  RunDuringMigration(this.action);

  final void Function() action;

  @override
  String get name => '2026_01_01_000009_run_during_migration';

  @override
  Future<void> up(SchemaBuilder schema) async => action();

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

/// A migration that writes through the `DB` facade, as a data migration
/// does.
final class CreateViaFacade extends Migration {
  const CreateViaFacade();

  @override
  String get name => '2026_01_01_000002_create_via_facade';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await DB.statement('CREATE TABLE "via_facade" ("id" INTEGER)');
  }

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('via_facade');
}

const List<Migration> migrations = [CreateDiffUsers(), CreateDiffPosts()];

/// The SQLite file of the database the migrations run in.
Future<String> scratchFile() async =>
    '${(await DB.select('PRAGMA database_list')).first['file']}';

/// A migration that fails, after noting where it ran.
final class ThrowingMigration extends Migration {
  const ThrowingMigration();

  static String? ranIn;

  @override
  String get name => '2026_01_01_000003_throwing';

  @override
  Future<void> up(SchemaBuilder schema) async {
    if (schema.grammar.dialect == SqlDialect.sqlite) {
      ranIn = await scratchFile();
    }
    throw StateError('migration boom');
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

/// A migration during which a stop signal comes.
final class SignalledMigration extends Migration {
  const SignalledMigration();

  static ProcessSignal signal = ProcessSignal.sigint;
  static void Function(ProcessSignal signal)? fire;
  static String? ranIn;
  static Completer<int> exited = Completer<int>();

  @override
  String get name => '2026_01_01_000004_signalled';

  @override
  Future<void> up(SchemaBuilder schema) async {
    ranIn = schema.grammar.dialect == SqlDialect.sqlite
        ? await scratchFile()
        : null;
    fire!(signal);
    await exited.future.timeout(const Duration(seconds: 10));
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

final class NoteJob extends Job {
  const NoteJob();
  @override
  String get jobName => 'note';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

/// Resolves the queue while the application boots, as an application
/// whose provider uses it does: the queue then holds the database manager
/// of that moment.
final class EagerQueueProvider extends ServiceProvider {
  const EagerQueueProvider();

  @override
  void boot(Container container) => container.make<QueueManager>();
}

/// A provider whose boot fails.
final class FailingProvider extends ServiceProvider {
  const FailingProvider();

  @override
  void boot(Container container) => throw StateError('provider boom');
}

final class Audited {
  const Audited();
}

/// A migration that pushes a job on the database queue and fires an event
/// whose listener writes: both reach a database through what the
/// application built when it booted.
final class DispatchingMigration extends Migration {
  const DispatchingMigration();

  @override
  String get name => '2026_01_01_000005_dispatching';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('audit', (t) {
      t.id();
      t.string('note');
    });
    await App.make<QueueManager>().connection().push(
      JobPayload.forJob(const NoteJob(), uuid: 'uuid-schema-diff'),
      queue: 'default',
    );
    await App.make<EventDispatcher>().dispatch(const Audited());
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

/// A migration that names the application's own connection.
final class TargetConnectionMigration extends Migration {
  const TargetConnectionMigration();

  @override
  String get name => '2026_01_01_000006_target_connection';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await DB.table('diff_users', connection: 'sqlite').insert({
      'name': 'leaked',
      'status': 'x',
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

ColumnInfo column(
  String name, {
  String type = 'INTEGER',
  bool nullable = false,
  String? dflt,
  bool expression = false,
  bool autoIncrement = false,
  ColumnGeneration? generation,
}) => ColumnInfo(
  name: name,
  type: type,
  nullable: nullable,
  defaultValue: dflt,
  defaultIsExpression: expression,
  autoIncrement: autoIncrement,
  generation: generation,
);

/// The column `at` of which MySQL or MariaDB says [extra] in
/// `information_schema.columns`.
ColumnInfo mysqlColumn(String extra) => const MySqlSchemaGrammar().columnInfo({
  'name': 'at',
  'type': 'timestamp',
  'nullable': 'NO',
  'dflt': 'CURRENT_TIMESTAMP',
  'extra': extra,
  'ckey': '',
  'expression': '',
  'server': '8.4.10',
});

DatabaseManager manager(ConnectionConfig connection) => DatabaseManager(
  DatabaseConfig(defaultConnection: 'main', connections: {'main': connection}),
  drivers: const {
    'mysql': MySqlDriver.fromConfig,
    'mariadb': MySqlDriver.fromConfig,
  },
);

/// A [temporaryDatabase] that is gone after the test, also after one that
/// failed or timed out before it dropped the database itself: its name is a
/// new one each time, so no later run would. Dropping it twice does no harm.
Future<(ConnectionConfig, Future<void> Function())> testDatabase(
  DatabaseManager target,
  ConnectionConfig config,
) async {
  final (database, drop) = await temporaryDatabase(target, config);
  addTearDown(drop);
  return (database, drop);
}

/// Makes [db]'s `diff_users` the issue's live table: `ts_created_at` with
/// an expression default, and `status` of another length.
Future<void> createLiveUsers(DatabaseManager db) async {
  final schema = SchemaBuilder(await db.executor());
  await schema.dropIfExists('diff_users');
  await schema.create('diff_users', (t) {
    t.id();
    t.string('name');
    t
        .integer('ts_created_at')
        .nullable()
        .defaultRaw(
          'unix_timestamp()',
          sqlite: "CAST(strftime('%s', 'now') AS INTEGER)",
          postgres: 'extract(epoch from now())::integer',
        );
    t.string('status').defaultTo('draft');
    t.string('legacy').nullable();
  });
}

void main() {
  test('MySQL scratch names follow lower_case_table_names', () {
    for (final mode in [0, 1, 2]) {
      expect(matchesMySqlDatabase('Scratch', 'Scratch', mode), isTrue);
      expect(matchesMySqlDatabase('scratch', 'Scratch', mode), mode != 0);
      expect(matchesMySqlDatabase('other', 'Scratch', mode), isFalse);
    }
  });

  group('sameDatabase', () {
    ConnectionConfig server(
      String driver,
      String host,
      String database, {
      int? port,
    }) => ConnectionConfig(
      driver: driver,
      database: database,
      host: host,
      port: port,
    );

    test('localhost, 127.0.0.1 and ::1 are one host, and a port left out '
        'is the default one', () {
      for (final host in ['localhost', '127.0.0.1', '::1', '[::1]']) {
        expect(
          sameDatabase(
            server('pgsql', host, 'app'),
            server('pgsql', '127.0.0.1', 'app', port: 5432),
          ),
          isTrue,
          reason: host,
        );
      }
      expect(
        sameDatabase(
          server('mysql', 'localhost', 'app'),
          server('mysql', 'localhost', 'app', port: 3306),
        ),
        isTrue,
      );
      expect(
        sameDatabase(
          server('pgsql', 'localhost', 'app'),
          server('pgsql', 'localhost', 'app', port: 5433),
        ),
        isFalse,
      );
      expect(
        sameDatabase(
          server('pgsql', 'db.internal', 'app'),
          server('pgsql', '127.0.0.1', 'app'),
        ),
        isFalse,
      );
    });

    test('MySQL and MariaDB names compare without case; PostgreSQL ones '
        'with it', () {
      expect(
        sameDatabase(
          server('mysql', 'localhost', 'App'),
          server('mysql', 'localhost', 'app'),
        ),
        isTrue,
      );
      expect(
        sameDatabase(
          server('mariadb', 'localhost', 'App'),
          server('mariadb', 'localhost', 'app'),
        ),
        isTrue,
      );
      expect(
        sameDatabase(
          server('pgsql', 'localhost', 'App'),
          server('pgsql', 'localhost', 'app'),
        ),
        isFalse,
      );
    });
  });

  group('diffSchemas', () {
    test('on MySQL a literal default is compared as the server stores '
        "it: 'true' and 'TRUE' are two strings", () {
      List<SchemaDifference> diff(
        ColumnInfo want,
        ColumnInfo have, {
        bool exact = true,
      }) => diffSchemas(
        {
          't': [want],
        },
        {
          't': [have],
        },
        exactLiteralDefaults: exact,
      );
      expect(diff(column('a', dflt: 'true'), column('a', dflt: 'TRUE')), [
        isA<SchemaDifference>().having(
          (d) => d.kind,
          'kind',
          SchemaDifferenceKind.defaultValue,
        ),
      ]);
      expect(
        diff(column('a', dflt: 'true'), column('a', dflt: 'true')),
        isEmpty,
      );
      // An expression is still SQL: its keywords match in any case.
      expect(
        diff(
          column('a', dflt: 'current_timestamp()', expression: true),
          column('a', dflt: 'CURRENT_TIMESTAMP()', expression: true),
        ),
        isEmpty,
      );
    });

    test('a default is compared as a value and a kind, not as the text '
        'shown', () {
      List<SchemaDifference> diff(ColumnInfo want, ColumnInfo have) =>
          diffSchemas(
            {
              't': [want],
            },
            {
              't': [have],
            },
          );
      // No default against the literal 'none'.
      expect(diff(column('a'), column('a', dflt: 'none')), hasLength(1));
      // A literal that reads like an expression against that expression.
      expect(
        diff(
          column('a', dflt: 'now() (expression)'),
          column('a', dflt: 'now()', expression: true),
        ),
        hasLength(1),
      );
      expect(
        diff(
          column('a', dflt: 'now()', expression: true),
          column('a', dflt: 'now()', expression: true),
        ),
        isEmpty,
      );
    });

    test('a string that comes without its quotes, a bare word of SQLite, is '
        'shown with them', () {
      String shown(String? dflt) => diffSchemas(
        {
          't': [column('a', dflt: dflt)],
        },
        {
          't': [column('a', dflt: '7')],
        },
      ).single.expected;
      expect(shown(null), 'none');
      expect(shown('none'), "'none'");
      expect(shown(''), "''");
      expect(shown('now() (expression)'), "'now() (expression)'");
      expect(shown('draft'), "'draft'");
      expect(shown('0'), '0');
      expect(shown('-1.50'), '-1.50');
      expect(shown("'quoted'"), "'quoted'");
      expect(shown("b'1'"), "b'1'");
      expect(shown('NULL::character varying'), 'NULL::character varying');
      expect(shown('(-1)'), '(-1)');
    });

    test("on PostgreSQL a literal is compared without the cast that the "
        "server writes for Laravel's quoted default", () {
      List<SchemaDifference> diff(String type, String? want, String? have) =>
          diffSchemas(
            {
              't': [column('a', type: type, dflt: want)],
            },
            {
              't': [column('a', type: type, dflt: have)],
            },
          );
      for (final (type, one, other) in [
        ('smallint', '0', "'0'::smallint"),
        ('smallint', "'-1'::integer", "'-1'::smallint"),
        ('smallint', '(-1)', "'-1'::smallint"),
        ('bigint', '0', "'0'::bigint"),
        ('numeric(10,2)', '0', "'0'::numeric"),
        ('numeric(10,2)', '1.5', "'1.50'::numeric"),
        ('double precision', '1.5', "'1.5'::double precision"),
        ('integer', '7', "'7'::integer"),
        ('double precision', "'-1.5'::numeric", "'-1.5'::double precision"),
        (
          'timestamp(0) without time zone',
          "'x'::timestamp without time zone",
          "'x'",
        ),
        ('character varying(9)', "'x'::character varying", "'x'"),
        ('character varying(9)', 'NULL::character varying', null),
      ]) {
        expect(diff(type, one, other), isEmpty, reason: '$one = $other');
      }
      for (final (type, one, other) in [
        ('bigint', '0', "'10'::bigint"),
        ('numeric(10,2)', '10', "'1'::numeric"),
        ('double precision', "'1.5e+30'::real", "'1.5e+3'::real"),
        // Through a cast that is not the column's own type: 0.100000001.
        ('double precision', "'0.1'::real", "'0.1'::double precision"),
        ('double precision', "'0.1'::real", '0.1'),
        ('numeric(9,2)', "'1.5'::numeric(9,0)", "'1.5'::numeric"),
        ('text', "'x '::character(2)", "'x '::text"),
        ('text', "'x '::bpchar", "'x '::text"),
        ('numeric(30,20)', '0.10000000000000000001', '0.10000000000000000002'),
        ('text', "'1.5'::text", "'1.50'::text"),
        ('text', "'NULL'::text", 'NULL::text'),
        ('text', "'x'::text", "'X'::text"),
        ('boolean', 'true', 'false'),
      ]) {
        expect(diff(type, one, other), hasLength(1), reason: '$one, $other');
      }
    });

    test('the current time as SQL keywords matches in any case; literal '
        'strings keep theirs', () {
      List<SchemaDifference> diff(ColumnInfo want, ColumnInfo have) =>
          diffSchemas(
            {
              't': [want],
            },
            {
              't': [have],
            },
          );
      expect(
        diff(
          column('a', dflt: 'CURRENT_TIMESTAMP', expression: true),
          column('a', dflt: 'current_timestamp', expression: true),
        ),
        isEmpty,
      );
      expect(
        diff(
          column('a', dflt: 'current_date', expression: true),
          column('a', dflt: 'CURRENT_DATE', expression: true),
        ),
        isEmpty,
      );
      expect(
        diff(column('a', dflt: "'abc'"), column('a', dflt: "'ABC'")),
        hasLength(1),
      );
    });

    test('ignoreTypeCase: types that differ only in case match', () {
      final expected = {
        't': [column('a', type: 'VARCHAR(255)')],
      };
      final actual = {
        't': [column('a', type: 'varchar(255)')],
      };
      expect(diffSchemas(expected, actual), hasLength(1));
      expect(diffSchemas(expected, actual, ignoreTypeCase: true), isEmpty);
    });

    test('ignoreTypeCase: of the lengths only the one of tinyint(1) '
        'counts', () {
      int differences(String want, String have) => diffSchemas(
        {
          't': [column('a', type: want)],
        },
        {
          't': [column('a', type: have)],
        },
        ignoreTypeCase: true,
      ).length;
      expect(differences('tinyint', 'TINYINT(4)'), 0);
      expect(differences('tinyint(2)', 'tinyint(4)'), 0);
      expect(differences('tinyint(1)', 'TINYINT ( 1 )'), 0);
      expect(differences('tinyint(1)', 'tinyint'), 1);
      expect(differences('tinyint(1)', 'tinyint(4)'), 1);
    });

    test('ignoreTypeCase: a primary key has no length either: whether it is '
        'the rowid is a matter of the key', () {
      int differences(String want, String have, {bool primary = true}) =>
          diffSchemas(
            {
              't': [
                ColumnInfo(
                  name: 'a',
                  type: want,
                  nullable: false,
                  primary: primary,
                ),
              ],
            },
            {
              't': [
                ColumnInfo(
                  name: 'a',
                  type: have,
                  nullable: false,
                  primary: primary,
                ),
              ],
            },
            ignoreTypeCase: true,
          ).length;
      expect(differences('INTEGER', 'integer(8)'), 0);
      expect(differences('INTEGER', 'integer'), 0);
      expect(differences('INTEGER', 'integer(8)', primary: false), 0);
      expect(differences('VARCHAR(255)', 'varchar'), 0);
    });

    test('PostgreSQL: a numeric without a scale of its own keeps the one of '
        'its default', () {
      int differences(String type, String want, String have) => diffSchemas(
        {
          't': [
            ColumnInfo(
              name: 'a',
              type: type,
              nullable: true,
              defaultValue: want,
            ),
          ],
        },
        {
          't': [
            ColumnInfo(
              name: 'a',
              type: type,
              nullable: true,
              defaultValue: have,
            ),
          ],
        },
      ).length;
      expect(differences('numeric', '1.0', '1.00'), 1);
      expect(differences('numeric', "'0'::numeric", '0'), 0);
      expect(differences('numeric(8,2)', '1.0', '1.00'), 0);
      expect(differences('real', '1.0', '1.00'), 0);
    });

    test('nothing when the schemas match', () {
      final schema = {
        'users': [column('id', autoIncrement: true), column('name')],
      };
      expect(diffSchemas(schema, schema), isEmpty);
    });

    test('lists missing and extra tables and columns, and each column '
        'difference, in the order of the migrations', () {
      final expected = {
        'users': [
          column('id', autoIncrement: true),
          column('name', type: 'VARCHAR(255)'),
          column('ts_created_at', nullable: true),
          column('status', type: 'VARCHAR(255)', dflt: "'draft'"),
          column('score', dflt: '0'),
          column(
            'total',
            generation: const ColumnGeneration(
              type: ColumnGenerationType.stored,
              expression: 'a + b',
            ),
          ),
          column('email', type: 'VARCHAR(255)'),
        ],
        'posts': [column('id')],
      };
      final actual = {
        'users': [
          column('id'),
          column('name', type: 'VARCHAR(100)'),
          column(
            'ts_created_at',
            nullable: true,
            dflt: 'unix_timestamp()',
            expression: true,
          ),
          column('legacy', nullable: true),
          column('status', type: 'VARCHAR(255)', dflt: "'draft'"),
          column('score', dflt: '0', expression: true),
          column(
            'total',
            generation: const ColumnGeneration(
              type: ColumnGenerationType.virtual,
              expression: 'a + b',
            ),
          ),
        ],
        'audit': [column('id')],
      };
      expect(diffSchemas(expected, actual), [
        const SchemaDifference(
          'users',
          'id',
          SchemaDifferenceKind.autoIncrement,
          expected: 'yes',
          actual: 'no',
        ),
        const SchemaDifference(
          'users',
          'name',
          SchemaDifferenceKind.type,
          expected: 'VARCHAR(255)',
          actual: 'VARCHAR(100)',
        ),
        const SchemaDifference(
          'users',
          'ts_created_at',
          SchemaDifferenceKind.defaultValue,
          expected: 'none',
          actual: 'unix_timestamp() (expression)',
        ),
        const SchemaDifference(
          'users',
          'score',
          SchemaDifferenceKind.defaultValue,
          expected: '0',
          actual: '0 (expression)',
        ),
        const SchemaDifference(
          'users',
          'total',
          SchemaDifferenceKind.generation,
          expected: 'stored a + b',
          actual: 'virtual a + b',
        ),
        const SchemaDifference(
          'users',
          'email',
          SchemaDifferenceKind.missingColumn,
          expected: 'VARCHAR(255)',
        ),
        const SchemaDifference(
          'users',
          'legacy',
          SchemaDifferenceKind.extraColumn,
          actual: 'INTEGER',
        ),
        const SchemaDifference(
          'posts',
          null,
          SchemaDifferenceKind.missingTable,
        ),
        const SchemaDifference('audit', null, SchemaDifferenceKind.extraTable),
      ]);
    });

    test('a column the server sets at each update, against one it does not, '
        'however the server spells it', () {
      List<String> differences(String expected, String actual) => [
        for (final difference in diffSchemas(
          {
            't': [mysqlColumn(expected)],
          },
          {
            't': [mysqlColumn(actual)],
          },
        ))
          '$difference',
      ];

      const plain = 'DEFAULT_GENERATED';
      const mysql = 'DEFAULT_GENERATED on update CURRENT_TIMESTAMP';
      expect(differences(plain, mysql), [
        'SchemaDifference(t.at on update: none -> CURRENT_TIMESTAMP)',
      ]);
      expect(differences('$mysql(6)', plain), [
        'SchemaDifference(t.at on update: CURRENT_TIMESTAMP(6) -> none)',
      ]);
      expect(differences('$mysql(3)', '$mysql(6)'), hasLength(1));
      for (final (one, other) in [
        (mysql, 'on update CURRENT_TIMESTAMP DEFAULT_GENERATED'),
        (mysql, 'DEFAULT_GENERATED on update current_timestamp()'),
        (mysql, 'DEFAULT_GENERATED on update CURRENT_TIMESTAMP INVISIBLE'),
        ('$mysql(6)', 'DEFAULT_GENERATED on update current_timestamp(6)'),
      ]) {
        expect(differences(one, other), isEmpty, reason: '$one = $other');
      }
    });

    test('nullability, and a default against none', () {
      expect(
        diffSchemas(
          {
            't': [column('a', nullable: true), column('b', dflt: '1')],
          },
          {
            't': [column('a'), column('b')],
          },
        ),
        [
          const SchemaDifference(
            't',
            'a',
            SchemaDifferenceKind.nullable,
            expected: 'yes',
            actual: 'no',
          ),
          const SchemaDifference(
            't',
            'b',
            SchemaDifferenceKind.defaultValue,
            expected: '1',
            actual: 'none',
          ),
        ],
      );
    });
  });

  group('SQLite', () {
    late Directory dir;
    late DatabaseManager scratch;
    late DatabaseManager target;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('dartisan_schema_diff');
      scratch = manager(
        ConnectionConfig(
          driver: 'sqlite',
          database: p.join(dir.path, 'scratch.sqlite'),
        ),
      );
      target = manager(
        ConnectionConfig(
          driver: 'sqlite',
          database: p.join(dir.path, 'target.sqlite'),
        ),
      );
    });
    tearDown(() async {
      await scratch.closeAll();
      await target.closeAll();
      await deleteTempDirectory(dir);
    });

    test('readSchema leaves out the migrations ledger and SQLite\'s own '
        'tables; tables limits it', () async {
      await Migrator(target, migrations).run();
      final schema = await readSchema(target);
      expect(schema.keys.toSet(), {'diff_users', 'diff_posts'});
      expect(schema['diff_posts']!.map((c) => c.name), ['id', 'title']);
      expect((await readSchema(target, tables: {'diff_posts'})).keys, [
        'diff_posts',
      ]);
    });

    test('the issue\'s table: an expression default the migrations do not '
        'have, a column they do not create, a table missing', () async {
      await createLiveUsers(target);
      final differences = await SchemaDiff(
        scratch: scratch,
        target: target,
        migrations: migrations,
      ).run();
      // Tables in name order.
      expect(differences, [
        const SchemaDifference(
          'diff_posts',
          null,
          SchemaDifferenceKind.missingTable,
        ),
        const SchemaDifference(
          'diff_users',
          'ts_created_at',
          SchemaDifferenceKind.defaultValue,
          expected: 'none',
          actual: "CAST(strftime('%s', 'now') AS INTEGER) (expression)",
        ),
        const SchemaDifference(
          'diff_users',
          'legacy',
          SchemaDifferenceKind.extraColumn,
          actual: 'VARCHAR(255)',
        ),
      ]);
      expect(
        await SchemaBuilder(await scratch.executor()).getTables(),
        isEmpty,
        reason: 'the scratch database is emptied again',
      );
      expect(
        await SchemaDiff(
          scratch: scratch,
          target: target,
          migrations: migrations,
          tables: {'diff_posts'},
        ).run(),
        [
          const SchemaDifference(
            'diff_posts',
            null,
            SchemaDifferenceKind.missingTable,
          ),
        ],
      );
    });

    /// What is shown of the defaults of [one] and [other], two column
    /// definitions of SQLite, or nothing when they are one.
    Future<String> defaults(String one, String other) async {
      for (final (table, definition) in [('one', one), ('other', other)]) {
        await target.statement('DROP TABLE IF EXISTS $table');
        await target.statement('CREATE TABLE $table (v $definition)');
      }
      final read = await readSchema(target);
      return [
        for (final d in diffSchemas(
          {'t': read['one']!},
          {'t': read['other']!},
          ignoreTypeCase: true,
        ))
          '${d.kind.label}: ${d.expected} -> ${d.actual}',
      ].join('; ');
    }

    test('one default in two spellings is one default', () async {
      for (final (one, other) in [
        ("TEXT DEFAULT 'draft'", 'TEXT DEFAULT draft'),
        ("TEXT DEFAULT 'draft'", 'TEXT DEFAULT "draft"'),
        ("TEXT DEFAULT 'it''s \"x\"'", 'TEXT DEFAULT "it\'s ""x"""'),
        ('INTEGER DEFAULT 16', 'INTEGER DEFAULT 0x10'),
        ('INTEGER DEFAULT -16', 'INTEGER DEFAULT -0X10'),
        // Words to SQLite, which Dart reads as numbers.
        ('INTEGER DEFAULT NaN', 'INTEGER DEFAULT NaN'),
        ('INTEGER DEFAULT NaN', "INTEGER DEFAULT 'NaN'"),
        ("REAL DEFAULT 'Infinity'", 'REAL DEFAULT Infinity'),
        // As Laravel's `Grammar::getDefaultValue` writes a number and a
        // boolean, into a column that makes numbers of them.
        ('INTEGER DEFAULT 0', "integer DEFAULT '0'"),
        ('BOOLEAN DEFAULT 1', "BOOLEAN DEFAULT '1'"),
        ('BOOLEAN DEFAULT TRUE', "BOOLEAN DEFAULT '1'"),
        ('NUMERIC DEFAULT 1.5', "numeric DEFAULT '1.50'"),
        // A text column makes a text of a number.
        ('TEXT DEFAULT 5', "TEXT DEFAULT '5'"),
        // A column without a default has the default NULL.
        ('TEXT DEFAULT NULL', 'TEXT'),
        ('TEXT DEFAULT NULL', 'TEXT DEFAULT null'),
      ]) {
        expect(await defaults(one, other), '', reason: '$one = $other');
        expect(await defaults(other, one), '', reason: '$other = $one');
      }
    });

    test('two defaults that look alike are two', () async {
      for (final (one, other, shown) in [
        ("TEXT DEFAULT 'null'", 'TEXT DEFAULT NULL', "'null' -> NULL"),
        ('TEXT DEFAULT "null"', 'TEXT DEFAULT "NULL"', '"null" -> "NULL"'),
        ('TEXT DEFAULT "null"', 'TEXT', '"null" -> none'),
        // SQLite has no keyword LOCALTIME: two strings.
        (
          'TEXT DEFAULT localtime',
          'TEXT DEFAULT LOCALTIME',
          "'localtime' -> 'LOCALTIME'",
        ),
        // The bare word is the string none, and is shown as one.
        ('TEXT DEFAULT none', 'TEXT', "'none' -> none"),
        ('TEXT DEFAULT draft', 'TEXT DEFAULT Draft', "'draft' -> 'Draft'"),
        // Text in a hexadecimal spelling stays text in every column.
        ('INTEGER DEFAULT 16', "INTEGER DEFAULT '0x10'", "16 -> '0x10'"),
        ('BLOB DEFAULT 5', "BLOB DEFAULT '5'", "5 -> '5'"),
        ("TEXT DEFAULT ''", 'TEXT', "'' -> none"),
        (
          'TEXT DEFAULT CURRENT_TIMESTAMP',
          "TEXT DEFAULT 'CURRENT_TIMESTAMP'",
          "CURRENT_TIMESTAMP (expression) -> 'CURRENT_TIMESTAMP'",
        ),
      ]) {
        expect(
          await defaults(one, other),
          'default: $shown',
          reason: '$one, $other',
        );
      }
    });

    test('keys, indexes and foreign keys are read by what they are, of any '
        'name', () async {
      for (final sql in [
        'CREATE TABLE p (a INT, b INT, PRIMARY KEY (b, a))',
        'CREATE TABLE "odd on (x)" (id INTEGER PRIMARY KEY, '
            'a TEXT COLLATE nocase, "b c" TEXT UNIQUE, p_id INT REFERENCES p, '
            'FOREIGN KEY (a, id) REFERENCES p (b, a) ON DELETE SET NULL '
            'ON UPDATE CASCADE)',
        'CREATE INDEX "i on (z)" ON "odd on (x)" (a, "b c" DESC)',
        'CREATE INDEX "bin" ON "odd on (x)" (a COLLATE binary)',
        'CREATE UNIQUE INDEX low ON "odd on (x)"(lower(a)) WHERE id > 1',
      ]) {
        await target.statement(sql);
      }
      final keys = await readKeys(target, ['p', 'odd on (x)']);
      expect(keys['p'], ['PRIMARY KEY (b, a)']);
      expect(
        keys['odd on (x)'],
        unorderedEquals([
          'PRIMARY KEY (id)',
          'UNIQUE ("b c")',
          'INDEX (a COLLATE NOCASE, "b c" DESC)',
          'INDEX (a)',
          'UNIQUE (lower(a)) WHERE id > 1',
          'FOREIGN KEY (p_id) REFERENCES p',
          'FOREIGN KEY (a, id) REFERENCES p (b, a) ON UPDATE CASCADE '
              'ON DELETE SET NULL',
        ]),
      );
    });

    test('a primary key that is the rowid, which SQLite fills in, is told '
        'from one that is not', () async {
      Future<List<String>?> key(String columns, [String options = '']) async {
        await target.statement('CREATE TABLE t ($columns) $options');
        final keys = await readKeys(target, ['t']);
        await target.statement('DROP TABLE t');
        return keys['t'];
      }

      for (final columns in [
        'id INTEGER PRIMARY KEY',
        'id integer primary key autoincrement not null',
        'id INTEGER, PRIMARY KEY (id DESC)',
      ]) {
        expect(await key(columns), ['PRIMARY KEY (id)'], reason: columns);
      }
      for (final (columns, options) in [
        ('id INTEGER(8) PRIMARY KEY', ''),
        ('id INTEGER PRIMARY KEY DESC', ''),
        ('id INTEGER PRIMARY KEY', 'WITHOUT ROWID'),
      ]) {
        expect(await key(columns, options), [
          'PRIMARY KEY (id) (not the rowid)',
        ], reason: '$columns $options');
      }
      // Nobody takes these for it.
      expect(await key('id TEXT PRIMARY KEY'), ['PRIMARY KEY (id)']);
      expect(await key('id INTEGER(8), b TEXT, PRIMARY KEY (id, b)'), [
        'PRIMARY KEY (id, b)',
      ]);
    });

    test('a column that has a comma in its name is told from two', () async {
      for (final sql in [
        'CREATE TABLE p (a INT, b INT, "a, b" INT, PRIMARY KEY (a, b))',
        'CREATE TABLE q (a INT, b INT, "a, b" INT, PRIMARY KEY ("a, b"))',
        'CREATE UNIQUE INDEX pu ON p (a, b)',
        'CREATE UNIQUE INDEX qu ON q ("a, b")',
        'CREATE TABLE r (a INT, b INT, "say ""a b""" INT, '
            'FOREIGN KEY (a, b) REFERENCES p (a, b), '
            'FOREIGN KEY ("say ""a b""") REFERENCES "p (a)" ("a b"))',
      ]) {
        await target.statement(sql);
      }
      final keys = await readKeys(target, ['p', 'q', 'r']);
      expect(keys['p'], ['PRIMARY KEY (a, b)', 'UNIQUE (a, b)']);
      expect(keys['q'], ['PRIMARY KEY ("a, b")', 'UNIQUE ("a, b")']);
      expect(
        keys['r'],
        unorderedEquals([
          'FOREIGN KEY (a, b) REFERENCES p (a, b)',
          'FOREIGN KEY ("say ""a b""") REFERENCES "p (a)" ("a b")',
        ]),
      );
    });

    test('an index with a condition is one whatever stands before WHERE, a '
        'comment too', () async {
      await target.statement('CREATE TABLE u (email TEXT, gone TEXT)');
      await target.statement(
        'CREATE UNIQUE INDEX live ON u(email) /* active */ WHERE gone IS NULL',
      );
      expect((await readKeys(target, ['u']))['u'], [
        'UNIQUE (email) /* active */ WHERE gone IS NULL',
      ]);
    });

    test('an index is read past its name and the one of its table, whatever '
        'they are', () async {
      for (final table in ['t', '"t on u(v)"', "'t ''2'", '[t (3)]', '`t"4`']) {
        for (final sql in [
          'CREATE TABLE $table (x TEXT, y INT)',
          'CREATE INDEX "a on b(c)" ON $table (lower(x))',
          'CREATE INDEX "a on b(c) where d" ON $table (x)',
          'CREATE INDEX "a "" on b(c)"ON $table(y) WHERE y > 1',
          "create index 'e on f(g)' on $table (upper(x))",
          'CREATE UNIQUE INDEX IF NOT EXISTS [h on i(j)]\nON $table\n(abs(y))',
          'CREATE INDEX `k on l(m)` ON $table (-y)',
          'CREATE INDEX salon ON $table (x || y)',
          'CREATE INDEX /* on z(z) */ n ON $table (y) WHERE y > 2',
        ]) {
          await target.statement(sql);
        }
        final schema = await readSchema(target);
        expect((await readKeys(target, schema.keys)).values.single, [
          'INDEX (y) WHERE y > 1',
          'INDEX (lower(x))',
          'INDEX (x)',
          'INDEX (upper(x))',
          'UNIQUE (abs(y))',
          'INDEX (-y)',
          'INDEX (y) WHERE y > 2',
          'INDEX (x || y)',
        ], reason: table);
        await target.statement('DROP TABLE $table');
      }
    });

    test('a Laravel-built table, its types in lower case, matches', () async {
      await target.statement(
        'CREATE TABLE "diff_posts" ("id" integer primary key autoincrement '
        'not null, "title" varchar(255) not null)',
      );
      expect(
        await SchemaDiff(
          scratch: scratch,
          target: target,
          migrations: migrations,
          tables: {'diff_posts'},
        ).run(),
        isEmpty,
      );
    });

    test('nothing when the database has the migrations\' schema', () async {
      await Migrator(target, migrations).run();
      expect(
        await SchemaDiff(
          scratch: scratch,
          target: target,
          migrations: migrations,
        ).run(),
        isEmpty,
      );
    });

    test(
      'a scratch database with tables is refused and left as it is',
      () async {
        await scratch.statement('CREATE TABLE "keep" ("id" INTEGER)');
        await expectLater(
          SchemaDiff(
            scratch: scratch,
            target: target,
            migrations: migrations,
          ).run(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('keep'),
            ),
          ),
        );
        expect(await SchemaBuilder(await scratch.executor()).getTables(), [
          'keep',
        ]);
      },
    );
  });

  group('copySqlite', () {
    late Directory dir;
    late raw.Database source;
    late raw.Database target;
    late raw.Database other;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('dartisan_copy_sqlite');
      source = raw.sqlite3.open(p.join(dir.path, 'source.sqlite'))
        ..execute('CREATE TABLE t (x BLOB)')
        ..execute('INSERT INTO t VALUES (zeroblob(20000))');
      target = raw.sqlite3.open(p.join(dir.path, 'target.sqlite'));
      other = raw.sqlite3.open(p.join(dir.path, 'target.sqlite'));
    });
    tearDown(() async {
      for (final database in [source, target, other]) {
        database.close();
      }
      await deleteTempDirectory(dir);
    });

    Future<void> copy({
      Duration standstill = const Duration(milliseconds: 600),
      int pages = 25600,
      bool Function()? stopped,
    }) =>
        copySqlite(
          source,
          target,
          standstill: standstill,
          pages: pages,
          stopped: stopped,
        ).timeout(
          const Duration(seconds: 8),
          onTimeout: () => fail('the copy goes on'),
        );
    int rows() =>
        target.select('SELECT count(*) AS n FROM t').single['n'] as int;

    test('ends when a lock lets it copy nothing for the time given, and '
        'leaves both databases usable', () async {
      other.execute('BEGIN EXCLUSIVE');
      await expectLater(copy(), throwsA(isA<TimeoutException>()));
      other.execute('ROLLBACK');
      // The backup is finished: its target is free, and can be copied to.
      await copy();
      expect(rows(), 1);
    });

    test('goes on when the lock is gone in time', () async {
      other.execute('BEGIN EXCLUSIVE');
      Timer(const Duration(milliseconds: 300), () => other.execute('ROLLBACK'));
      await copy(standstill: const Duration(seconds: 3));
      expect(rows(), 1);
    });

    test('may take longer than that while it copies', () async {
      final watch = Stopwatch()..start();
      await copy(
        standstill: const Duration(milliseconds: 300),
        pages: 1,
        stopped: () {
          sleep(const Duration(milliseconds: 100));
          return false;
        },
      );
      expect(watch.elapsed, greaterThan(const Duration(milliseconds: 500)));
      expect(rows(), 1);
    });

    test('does not wait between two steps, but lets the event loop '
        'turn', () async {
      // 50 pages: 12 seconds with a wait after each, and copy() has 8.
      source.execute('INSERT INTO t VALUES (zeroblob(200000))');
      await copy(pages: 1);
      expect(rows(), 2);
      var turned = false;
      Timer.run(() => turned = true);
      await expectLater(
        copy(pages: 1, stopped: () => turned),
        throwsStateError,
      );
    });

    test('ends when asked to', () async {
      var steps = 0;
      await expectLater(
        copy(pages: 1, stopped: () => ++steps == 2),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'stopped by a signal',
          ),
        ),
      );
      expect(steps, 2);
    });

    test('copies nothing when it is asked to before it begins', () async {
      await expectLater(copy(stopped: () => true), throwsStateError);
      expect(target.select('SELECT name FROM sqlite_master'), isEmpty);
    });
  });

  group('schema:diff', () {
    late Directory root;

    setUp(() {
      // Resolved, as the command resolves a scratch file's directory: a
      // Windows 8.3 name (RUNNER~1) or macOS's /var link would otherwise
      // differ from the paths it reports.
      root = Directory(
        Directory.systemTemp
            .createTempSync('dartisan_schema_diff_cmd')
            .resolveSymbolicLinksSync(),
      );
      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
      Directory(p.join(root.path, 'bootstrap')).createSync();
    });
    tearDown(() => deleteTempDirectory(root));

    var appMigrations = migrations;
    var appEnv = const <String, String>{};
    // The tables of the scratch database when its application shut down.
    List<String>? scratchTablesAtShutdown;
    var scratchShutdowns = 0;
    setUp(() {
      scratchShutdowns = 0;
      appMigrations = migrations;
      appEnv = const {};
    });
    Application createApp() => Application.configure(basePath: root.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': p.join(root.path, 'database.sqlite'),
          'QUEUE_CONNECTION': 'database',
          ...appEnv,
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(appMigrations)
        .withJobs([JobDefinition('note', (_) => const NoteJob())])
        .withProviders([
          const EagerQueueProvider(),
          if (appEnv['TEST_BOOT_FAILS'] == '1') const FailingProvider(),
        ])
        .withShutdown((c) async {
          final db = c.resolved<DatabaseManager>();
          if (db != null && db.config.defaultConnection == 'scratch') {
            scratchShutdowns++;
            scratchTablesAtShutdown = await SchemaBuilder(await db.executor())
                .getTables();
          }
        })
        .withEvents(
          (events) => events.listen<Audited>(
            (_) => DB.table('audit').insert({'note': 'listened'}),
          ),
        )
        .create();

    Future<(int, String, String)> run(
      List<String> args, {
      SchemaDiffCommand Function()? command,
    }) async {
      // ignore: close_sinks (stdout of the zone, never opened)
      final out = _Capture();
      // ignore: close_sinks (stderr of the zone, never opened)
      final err = _Capture();
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(command?.call() ?? SchemaDiffCommand(createApp));
      final code =
          await IOOverrides.runZoned<Future<int?>>(
            () => runner.run(args),
            getCurrentDirectory: () => root,
            getSystemTempDirectory: () => root,
            stdout: () => out,
            stderr: () => err,
          ) ??
          0;
      return (code, out.text, err.text);
    }

    Future<void> onApp(Future<void> Function(DatabaseManager db) body) async {
      final app = createApp();
      await app.boot();
      try {
        await app.run(() => body(DB.manager));
      } finally {
        await app.shutdown();
      }
    }

    test('lists the differences and exits 1; exits 0 once the database '
        'matches, in a temporary SQLite database each time', () async {
      await onApp(createLiveUsers);
      final (code, out, _) = await run(['schema:diff']);
      expect(code, 1);
      expect(out, contains('ts_created_at'));
      expect(out, contains('(expression)'));
      expect(out, contains('table missing'));
      expect(out, contains('3 difference(s)'));
      // A read-only SQLite connection may create WAL sidecars.
      final files = root.listSync().map((e) => p.basename(e.path)).toSet()
        ..removeAll(['database.sqlite-wal', 'database.sqlite-shm']);
      expect(files, {
        'pubspec.yaml',
        'bootstrap',
        'database.sqlite',
      }, reason: 'no scratch file left behind');

      await onApp((db) async {
        final schema = SchemaBuilder(await db.executor());
        await schema.dropIfExists('diff_users');
        await Migrator(db, migrations).run();
      });
      final (matched, matchedOut, _) = await run(['schema:diff']);
      expect(matched, 0);
      expect(matchedOut, contains("matches the migrations' schema"));
    });

    test('a key that is gone is a difference; what is not looked at is named, '
        'also where nothing differs, and in the help', () async {
      final db = p.join(root.path, 'database.sqlite');
      await onApp((db) => Migrator(db, migrations).run());
      const left = 'Not compared: ';
      var (code, out, _) = await run(['schema:diff']);
      expect(code, 0);
      expect(out, contains("The database matches the migrations' schema"));
      expect(out, contains(left));
      raw.sqlite3.open(db)
        ..execute('CREATE UNIQUE INDEX by_title ON diff_posts (title)')
        ..execute('CREATE VIEW titles AS SELECT title FROM diff_posts')
        ..close();
      (code, out, _) = await run(['schema:diff']);
      expect(code, 1);
      expect(out, contains('key not in migrations'));
      expect(out, contains('UNIQUE (title)'));
      expect(out, contains('1 difference(s).'));
      final line = out.split('\n').singleWhere((l) => l.startsWith(left));
      for (final what in ['views', 'triggers', 'collations', 'comments']) {
        expect(line, contains(what));
      }
      expect(line, contains('checks'), reason: 'SQLite keeps them in its SQL');
      expect(line, contains('compared as it is written'));
      final command = SchemaDiffCommand(createApp);
      CommandRunner<int>('dartisan', 'test').addCommand(command);
      final help = command.usage;
      expect(help, contains(left));
      expect(help, contains('triggers'));
    });

    test('a SQLite database compared is only read: its journal mode stays, '
        'and a path that does not exist is refused, not made', () async {
      await onApp(createLiveUsers);
      final file = p.join(root.path, 'database.sqlite');
      // Back to a rollback journal, as a database Laravel made has.
      final db = manager(ConnectionConfig(driver: 'sqlite', database: file));
      await db.select('PRAGMA journal_mode = DELETE');
      await db.closeAll();
      int journal() => File(file).readAsBytesSync()[18];
      expect(journal(), 1, reason: 'rollback journal');
      final (code, _, err) = await run(['schema:diff']);
      expect(code, 1, reason: err);
      expect(journal(), 1, reason: 'not switched to WAL');

      final missing = p.join(root.path, 'missing.sqlite');
      final (absent, _, absentErr) = await run([
        'schema:diff',
        '--connection=sqlite:$missing',
      ]);
      expect(absent, 2);
      expect(absentErr, contains('missing.sqlite'));
      expect(File(missing).existsSync(), isFalse);
    });

    test('SQLite refuses a hot journal and reads committed WAL frames '
        'without changing the database, journal or WAL', () async {
      await onApp(createLiveUsers);
      final live = p.join(root.path, 'database.sqlite');
      final states = Directory(p.join(root.path, 'states'))..createSync();
      // What a process that died in a transaction leaves: pages of the
      // transaction already in the file, the journal that undoes them.
      final hot = Directory(p.join(states.path, 'hot'))..createSync();
      final hotSource = p.join(states.path, 'hot-source.sqlite');
      File(live).copySync(hotSource);
      final writer = raw.sqlite3.open(hotSource)
        ..execute('PRAGMA journal_mode = DELETE')
        ..execute('CREATE TABLE filler (x BLOB)')
        ..execute('BEGIN');
      for (var i = 0; i < 200; i++) {
        writer.execute('INSERT INTO filler VALUES (zeroblob(4000))');
      }
      writer
        ..execute('COMMIT')
        ..execute('PRAGMA cache_size = 2')
        ..execute('BEGIN')
        ..execute('UPDATE filler SET x = randomblob(4000)');
      for (final suffix in ['', '-journal']) {
        File('$hotSource$suffix')
            .copySync(p.join(hot.path, 'database.sqlite$suffix'));
      }
      writer
        ..execute('ROLLBACK')
        ..close();
      expect(
        File(p.join(hot.path, 'database.sqlite-journal')).lengthSync(),
        greaterThan(0),
      );
      // What a process in WAL mode that died leaves: committed frames in
      // the -wal file, not yet in the database file.
      final wal = Directory(p.join(states.path, 'wal'))..createSync();
      final walSource = p.join(states.path, 'wal-source.sqlite');
      File(live).copySync(walSource);
      final walWriter = raw.sqlite3.open(walSource)
        ..execute('PRAGMA journal_mode = WAL')
        ..execute('PRAGMA wal_autocheckpoint = 0')
        ..execute('CREATE TABLE in_wal (id INTEGER)');
      for (final suffix in ['', '-wal']) {
        File('$walSource$suffix')
            .copySync(p.join(wal.path, 'database.sqlite$suffix'));
      }
      walWriter.close();

      Map<String, List<int>> files(Directory dir) => {
        for (final file in dir.listSync().whereType<File>())
          // SQLite may build a shared memory index to read the WAL.
          if (!file.path.endsWith('-shm'))
            p.basename(file.path): file.readAsBytesSync(),
      };
      for (final dir in [wal, hot]) {
        final before = files(dir);
        final (code, out, err) = await run([
          'schema:diff',
          '--connection=sqlite:${p.join(dir.path, 'database.sqlite')}',
        ]);
        expect(files(dir), before, reason: '${dir.path} unchanged');
        if (dir == hot) {
          expect(code, 2, reason: 'recovery would write the database');
          expect(err, contains(hot.path));
        } else {
          expect(code, 1, reason: err);
          expect(out, contains('in_wal'));
        }
      }
    });

    test(
      'a SQLite scratch path where something exists is refused: a file, '
      'a link to the database compared, a hard link, a dangling link',
      () async {
        await onApp(createLiveUsers);
        final live = p.join(root.path, 'database.sqlite');
        final before = File(live).readAsBytesSync();
        final empty = p.join(root.path, 'empty.sqlite');
        File(empty).writeAsBytesSync(const []);
        final linked = p.join(root.path, 'linked.sqlite');
        Link(linked).createSync(live);
        final hard = p.join(root.path, 'hard.sqlite');
        final linking = Platform.isWindows
            ? await Process.run('cmd', ['/c', 'mklink', '/H', hard, live])
            : await Process.run('ln', [live, hard]);
        expect(linking.exitCode, 0, reason: 'hard link: ${linking.stderr}');
        final dangling = p.join(root.path, 'dangling.sqlite');
        Link(dangling).createSync(p.join(root.path, 'nowhere.sqlite'));
        // A journal SQLite would take as the new file's.
        final journaled = p.join(root.path, 'journaled.sqlite');
        File('$journaled-journal').writeAsBytesSync(const [1]);
        final logged = p.join(root.path, 'logged.sqlite');
        File('$logged-wal').writeAsBytesSync(const [1]);
        for (final path in [empty, linked, hard, dangling, journaled, logged]) {
          final (code, _, err) = await run([
            'schema:diff',
            '--scratch=sqlite:$path',
          ]);
          expect(code, 2, reason: path);
          expect(err, contains('already exists'), reason: path);
        }
        expect(File(live).readAsBytesSync(), before);
        expect(File(p.join(root.path, 'nowhere.sqlite')).existsSync(), isFalse);
      },
    );

    test('a symlinked SQLite target sees only committed WAL changes', () async {
      final live = p.join(root.path, 'live.sqlite');
      final link = Link(p.join(root.path, 'linked.sqlite'))..createSync(live);
      final writer = raw.sqlite3.open(live);
      addTearDown(writer.close);
      writer
        ..execute('PRAGMA journal_mode = WAL')
        ..execute('PRAGMA wal_autocheckpoint = 0')
        ..execute('CREATE TABLE committed (id INTEGER)')
        ..execute('BEGIN')
        ..execute('CREATE TABLE pending (id INTEGER)');
      final (code, out, err) = await run([
        'schema:diff',
        '--connection=sqlite:${link.path}',
      ]);
      expect(code, 1, reason: err);
      expect(out, contains('committed'));
      expect(out, isNot(contains('pending')));
      writer.execute('COMMIT');
    });

    test(
      'a target that vanishes before the snapshot is never recreated',
      () async {
        await onApp(createLiveUsers);
        final live = File(p.join(root.path, 'database.sqlite'));
        final (code, _, err) = await run(
          ['schema:diff'],
          command: () => SchemaDiffCommand(
            createApp,
            watchSignals: (_) {
              live.deleteSync();
              return () async {};
            },
          ),
        );
        expect(code, 2);
        expect(err, contains(live.path));
        expect(live.existsSync(), isFalse);
      },
    );

    test('an invalid SQLite target fails and leaves no snapshot', () async {
      final live = File(p.join(root.path, 'database.sqlite'))
        ..writeAsStringSync('not a database');
      final (code, _, err) = await run(['schema:diff']);
      expect(code, 2);
      expect(err, contains(live.path));
      expect(err, isNot(contains('could not boot')));
      expect(
        root.listSync().whereType<Directory>().map((d) => p.basename(d.path)),
        ['bootstrap'],
      );
    });

    test('a SQLite scratch path with only a -shm file is refused', () async {
      await onApp(createLiveUsers);
      final scratch = p.join(root.path, 'work.db');
      final shm = File('$scratch-shm')..writeAsStringSync('keep');
      final (code, _, err) = await run([
        'schema:diff',
        '--scratch=sqlite:$scratch',
      ]);
      expect(code, 2);
      expect(err, contains(shm.path));
      expect(shm.readAsStringSync(), 'keep');
      expect(File(scratch).existsSync(), isFalse);
    });

    test('a file appearing during scratch validation is refused', () async {
      await onApp(createLiveUsers);
      final scratch = File(p.join(root.path, 'work.db'));
      final outside = Zone.current;
      final (code, _, err) = await IOOverrides.runZoned(
        () => run(['schema:diff', '--scratch=sqlite:${scratch.path}']),
        fseGetTypeSync: (path, followLinks) {
          if (path == '${scratch.path}-wal') {
            scratch.createSync(exclusive: true);
          }
          return outside.run(
            () => FileSystemEntity.typeSync(path, followLinks: followLinks),
          );
        },
      );
      expect(code, 2);
      expect(err, contains('already exists'));
      expect(scratch.lengthSync(), 0);
    });

    test(
      'a successful comparison removes the reserved SQLite scratch file',
      () async {
        await onApp((db) async => Migrator(db, migrations).run());
        final scratch = p.join(root.path, 'work.db');
        final (code, _, err) = await run([
          'schema:diff',
          '--scratch=sqlite:$scratch',
        ]);
        expect(code, 0, reason: err);
        expect(
          root.listSync().where((file) => file.path.startsWith(scratch)),
          isEmpty,
        );
      },
    );

    test('a scratch path through a link that moves during the run: the '
        'file reserved is the one used and removed, never the one the link '
        'leads to afterwards', () async {
      await onApp((db) async => Migrator(db, migrations).run());
      final first = Directory(p.join(root.path, 'release_a'))..createSync();
      final second = Directory(p.join(root.path, 'release_b'))..createSync();
      final other = File(p.join(second.path, 'work.db'))
        ..writeAsStringSync('keep');
      final current = Link(p.join(root.path, 'current'))
        ..createSync(first.path);
      appMigrations = [
        ...migrations,
        RunDuringMigration(() => current.updateSync(second.path)),
      ];
      final (code, _, err) = await run([
        'schema:diff',
        '--scratch=sqlite:${p.join(current.path, 'work.db')}',
      ]);
      expect(code, 0, reason: err);
      expect(other.readAsStringSync(), 'keep');
      expect(second.listSync(), hasLength(1));
      expect(first.listSync(), isEmpty);
    });

    test('a scratch path through a link that moves between its resolution '
        "and the file's creation: the file made, used and removed is the "
        'first one', () async {
      await onApp((db) async => Migrator(db, migrations).run());
      final first = Directory(p.join(root.path, 'release_a'))..createSync();
      final second = Directory(p.join(root.path, 'release_b'))..createSync();
      final other = File(p.join(second.path, 'work.db'))
        ..writeAsStringSync('keep');
      final current = Link(p.join(root.path, 'current'))
        ..createSync(first.path);
      final reserved = <String>[];
      SchemaDiffCommand.debugScratchResolved = (path) {
        reserved.add(path);
        current.updateSync(second.path);
      };
      addTearDown(() => SchemaDiffCommand.debugScratchResolved = null);
      final (code, _, err) = await run([
        'schema:diff',
        '--scratch=sqlite:${p.join(current.path, 'work.db')}',
      ]);
      expect(code, 0, reason: err);
      expect(reserved, [p.join(first.resolveSymbolicLinksSync(), 'work.db')]);
      expect(other.readAsStringSync(), 'keep');
      expect(second.listSync(), hasLength(1));
      expect(first.listSync(), isEmpty);
    });

    test('a sidecar that cannot be removed is named and fails the run; '
        'the scratch file is removed all the same', () async {
      await onApp((db) async => Migrator(db, migrations).run());
      final scratch = p.join(root.path, 'work.db');
      // The scratch database is in WAL mode: no journal is written there.
      final journal = Directory('$scratch-journal');
      addTearDown(() {
        if (journal.existsSync()) {
          journal.deleteSync(recursive: true);
        }
      });
      appMigrations = [
        ...migrations,
        RunDuringMigration(() {
          journal.createSync();
          File(p.join(journal.path, 'inside')).writeAsStringSync('x');
        }),
      ];
      final (code, _, err) = await run([
        'schema:diff',
        '--scratch=sqlite:$scratch',
      ]);
      expect(code, 2);
      expect(err, contains(journal.path));
      expect(File(scratch).existsSync(), isFalse);
      expect(File('$scratch-wal').existsSync(), isFalse);
      expect(File('$scratch-shm').existsSync(), isFalse);
    });

    test('a database compared with a collation of the application is '
        'snapshotted page by page, without the collation', () async {
      await onApp((db) async => Migrator(db, migrations).run());
      final live = raw.sqlite3.open(p.join(root.path, 'database.sqlite'));
      live.createCollation(
        name: 'special',
        function: (a, b) => (a ?? '').compareTo(b ?? ''),
      );
      live.execute(
        'CREATE TABLE special_names (name TEXT UNIQUE COLLATE special)',
      );
      live.execute("INSERT INTO special_names VALUES ('a')");
      live.close();
      final (code, out, err) = await run([
        'schema:diff',
        '--tables=diff_users,diff_posts',
      ]);
      expect(code, 0, reason: err);
      expect(out, contains("matches the migrations' schema"));
    });

    test(
      'a snapshot directory left behind fails a matching comparison',
      () async {
        await onApp((db) async => Migrator(db, migrations).run());
        late Directory left;
        final (code, out, err) = await run(
          ['schema:diff'],
          command: () => SchemaDiffCommand(
            createApp,
            removeSnapshot: (dir) {
              left = dir;
              addTearDown(() => deleteTempDirectory(dir));
              throw const FileSystemException('delete denied');
            },
          ),
        );
        expect(out, contains("matches the migrations' schema"));
        expect(code, 2);
        expect(err, contains('delete denied'));
        expect(err, contains(left.path));
      },
    );

    test(
      'a signal removes the SQLite scratch file and private snapshot',
      () async {
        await onApp(createLiveUsers);
        appMigrations = const [...migrations, SignalledMigration()];
        SignalledMigration.signal = ProcessSignal.sigint;
        SignalledMigration.exited = Completer<int>();
        final scratch = File(p.join(root.path, 'new.sqlite'));
        late Directory snapshot;
        int? mode;
        bool? goneAtExit;
        await run(
          ['schema:diff', '--scratch=sqlite:${scratch.path}'],
          command: () => SchemaDiffCommand(
            createApp,
            watchSignals: (onSignal) {
              SignalledMigration.fire = (signal) {
                snapshot = root.listSync().whereType<Directory>().singleWhere(
                  (dir) => p.basename(dir.path) != 'bootstrap',
                );
                mode = snapshot.statSync().mode & 0x1ff;
                onSignal(signal);
              };
              return () async {};
            },
            exitProcess: (code) {
              goneAtExit = !snapshot.existsSync() && !scratch.existsSync();
              SignalledMigration.exited.complete(code);
            },
          ),
        );
        expect(await SignalledMigration.exited.future, 130);
        expect(goneAtExit, isTrue);
        if (!Platform.isWindows) {
          // Windows keeps the user's temporary directory private by its
          // access list; there is no mode to read.
          expect(mode, 0x1c0, reason: 'rwx------');
        }
      },
    );

    test('an in-memory SQLite scratch database is refused', () async {
      await onApp(createLiveUsers);
      final (code, _, err) = await run([
        'schema:diff',
        '--scratch=sqlite::memory:',
      ]);
      expect(code, 2);
      expect(err, contains(':memory:'));
    });

    test('a temporary database that cannot be dropped fails the command '
        'and is named, whatever the comparison found', () async {
      await onApp(createLiveUsers);
      String? left;
      final (code, _, err) = await run(
        ['schema:diff'],
        command: () => SchemaDiffCommand(
          createApp,
          createTemporary: (target, config) async {
            final (scratch, drop) = await temporaryDatabase(target, config);
            left = scratch.database;
            return (
              scratch,
              () async {
                await drop();
                throw StateError('DROP denied');
              },
            );
          },
        ),
      );
      expect(code, 2);
      expect(err, contains('DROP denied'));
      expect(err, contains(left));
    });

    test('an application that fails to boot exits 2, not 1', () async {
      appEnv = const {'TEST_BOOT_FAILS': '1'};
      final (code, _, err) = await run(['schema:diff']);
      expect(code, 2);
      expect(err, contains('provider boom'));
    });

    test('APP_ENV=production refuses it without --force', () async {
      await onApp(createLiveUsers);
      appEnv = const {
        'APP_ENV': 'production',
        'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
      };
      final (refused, _, err) = await run(['schema:diff']);
      expect(refused, 2);
      expect(err, contains('--force'));
      final (forced, out, _) = await run(['schema:diff', '--force']);
      expect(forced, 1);
      expect(out, contains('3 difference(s)'));
    });

    for (final (signal, code) in [
      (ProcessSignal.sigint, 130),
      (ProcessSignal.sigterm, 143),
    ]) {
      test('$signal during the migrations drops the temporary database, '
          'then exits $code; the handlers go with the command', () async {
        await onApp(createLiveUsers);
        appMigrations = const [...migrations, SignalledMigration()];
        SignalledMigration.signal = signal;
        SignalledMigration.exited = Completer<int>();
        var watching = 0;
        bool? goneAtExit;
        final (result, _, _) = await run(
          ['schema:diff'],
          command: () => SchemaDiffCommand(
            createApp,
            watchSignals: (onSignal) {
              watching++;
              SignalledMigration.fire = onSignal;
              return () async => watching--;
            },
            exitProcess: (code) {
              // Its directory: Windows can delete the database and still
              // refuse another file beside it.
              goneAtExit = !File(SignalledMigration.ranIn!).parent.existsSync();
              SignalledMigration.exited.complete(code);
            },
          ),
        );
        expect(await SignalledMigration.exited.future, code);
        expect(goneAtExit, isTrue, reason: 'dropped before the exit');
        expect(watching, 0, reason: 'the handlers are removed');
        expect(scratchShutdowns, 1, reason: 'its application shut down once');
        expect(result, isNot(0));
      });
    }

    test('a signal during the migrations with a drop that fails names the '
        'temporary database before the exit', () async {
      await onApp(createLiveUsers);
      appMigrations = const [...migrations, SignalledMigration()];
      SignalledMigration.signal = ProcessSignal.sigterm;
      SignalledMigration.exited = Completer<int>();
      late List<String> files;
      String? temporary;
      String? errAtExit;
      await run(
        ['schema:diff'],
        command: () => SchemaDiffCommand(
          createApp,
          watchSignals: (onSignal) {
            SignalledMigration.fire = (signal) {
              files = [
                for (final file in File(
                  SignalledMigration.ranIn!,
                ).parent.listSync())
                  p.basename(file.path),
              ];
              onSignal(signal);
            };
            return () async {};
          },
          createTemporary: (target, config) async {
            final (scratch, drop) = await temporaryDatabase(target, config);
            temporary = scratch.database;
            return (
              scratch,
              () async {
                await drop();
                throw StateError('drop refused');
              },
            );
          },
          exitProcess: (code) {
            final err = stderr;
            errAtExit = err is _Capture ? err.text : null;
            SignalledMigration.exited.complete(code);
          },
        ),
      );
      expect(await SignalledMigration.exited.future, 143);
      expect(
        files,
        isNot(contains(endsWith('-migrate'))),
        reason: 'no lock, whose open file Windows would not delete',
      );
      expect(errAtExit, contains('drop refused'));
      expect(errAtExit, contains('$temporary was left behind'));
    });

    test('a migration that throws: exit 2 with its error; the temporary '
        'database and a given scratch file are gone', () async {
      await onApp(createLiveUsers);
      appMigrations = const [...migrations, ThrowingMigration()];
      final (code, _, err) = await run(['schema:diff']);
      expect(code, 2);
      expect(err, contains('migration boom'));
      expect(File(ThrowingMigration.ranIn!).parent.existsSync(), isFalse);

      final scratch = p.join(root.path, 'scratch.sqlite');
      final (given, _, givenErr) = await run([
        'schema:diff',
        '--scratch=sqlite:$scratch',
      ]);
      expect(given, 2);
      expect(givenErr, contains('migration boom'));
      expect(
        [
          for (final entity in root.listSync())
            if (p.basename(entity.path).startsWith('scratch.sqlite'))
              p.basename(entity.path),
        ],
        isEmpty,
        reason: 'the files beside it as well',
      );
    });

    test('a migration that throws: its application is shut down before the '
        'scratch database is emptied', () async {
      await onApp(createLiveUsers);
      appMigrations = const [...migrations, ThrowingMigration()];
      scratchTablesAtShutdown = null;
      final (code, _, err) = await run(['schema:diff']);
      expect(code, 2);
      expect(err, contains('migration boom'));
      expect(
        scratchTablesAtShutdown,
        containsAll(['diff_users', 'diff_posts']),
        reason: 'shut down while the tables were still there',
      );
    });

    test('a signal while the database compared is being copied ends the copy, '
        'and no temporary database is made', () async {
      await onApp(createLiveUsers);
      final exited = Completer<int>();
      Directory? snapshot;
      final (code, _, err) = await run(
        ['schema:diff'],
        command: () => SchemaDiffCommand(
          createApp,
          watchSignals: (onSignal) {
            onSignal(ProcessSignal.sigint);
            return () async {};
          },
          removeSnapshot: (dir) {
            snapshot = dir;
            dir.deleteSync(recursive: true);
          },
          exitProcess: (code) {
            if (!exited.isCompleted) {
              exited.complete(code);
            }
          },
          createTemporary: (_, _) => fail('went on to the scratch database'),
        ),
      );
      expect(code, 2);
      expect(err, contains('stopped by a signal'));
      expect(await exited.future.timeout(const Duration(seconds: 10)), 130);
      expect(snapshot?.existsSync(), isFalse, reason: 'removed');
    });

    test('a signal while the temporary database is being created drops it '
        'once it exists', () async {
      await onApp(createLiveUsers);
      void Function(ProcessSignal signal)? fire;
      var dropped = false;
      bool? droppedAtExit;
      final exited = Completer<int>();
      await run(
        ['schema:diff'],
        command: () => SchemaDiffCommand(
          createApp,
          watchSignals: (onSignal) {
            fire = onSignal;
            return () async {};
          },
          exitProcess: (code) {
            droppedAtExit = dropped;
            if (!exited.isCompleted) {
              exited.complete(code);
            }
          },
          createTemporary: (target, config) async {
            expect(fire, isNotNull, reason: 'watched before creating');
            fire!(ProcessSignal.sigint);
            final (scratch, drop) = await temporaryDatabase(target, config);
            return (
              scratch,
              () async {
                await drop();
                dropped = true;
              },
            );
          },
        ),
      );
      expect(await exited.future.timeout(const Duration(seconds: 10)), 130);
      expect(droppedAtExit, isTrue);
    });

    test('a drop that fails is reported, and the error of the migration '
        'stays the one the command fails with', () async {
      await onApp(createLiveUsers);
      appMigrations = const [...migrations, ThrowingMigration()];
      final (code, _, err) = await run(
        ['schema:diff'],
        command: () => SchemaDiffCommand(
          createApp,
          createTemporary: (target, config) async {
            final (scratch, drop) = await temporaryDatabase(target, config);
            return (
              scratch,
              () async {
                await drop();
                throw StateError('drop refused');
              },
            );
          },
        ),
      );
      expect(code, 2);
      expect(err, contains('migration boom'));
      expect(err, contains('drop refused'));
    });

    test('a migration that dispatches a database job and an event writes '
        'into the scratch database, never the one compared', () async {
      await onApp((db) async {
        await createLiveUsers(db);
        final schema = SchemaBuilder(await db.executor());
        await const CreateJobsTable().up(schema);
        await schema.create('audit', (t) {
          t.id();
          t.string('note');
        });
      });
      appMigrations = const [
        ...migrations,
        CreateJobsTable(),
        DispatchingMigration(),
      ];
      final (code, _, err) = await run(['schema:diff']);
      expect(code, 1, reason: err);
      await onApp((db) async {
        expect(await db.table('jobs').count(), 0, reason: 'no job leaked');
        expect(await db.table('audit').count(), 0, reason: 'no event leaked');
      });
    });

    test('a migration that names the application\'s connection fails '
        'closed: exit 2, and that database is untouched', () async {
      await onApp(createLiveUsers);
      appMigrations = const [...migrations, TargetConnectionMigration()];
      final (code, _, err) = await run(['schema:diff']);
      expect(code, 2);
      expect(err, contains('sqlite'));
      await onApp((db) async {
        expect(await db.table('diff_users').count(), 0);
      });
    });

    test('a scratch database of another driver is refused before any '
        'connection', () async {
      await onApp(createLiveUsers);
      final (code, _, err) = await run([
        'schema:diff',
        '--scratch=mysql://root:secret@127.0.0.1:1/scratch',
      ]);
      expect(code, 2);
      expect(err, contains('mysql'));
      expect(err, contains('sqlite'));
      expect(err, isNot(contains('refused (')));
      expect(err.toLowerCase(), isNot(contains('connection refused')));
    });

    test('a migration that writes through DB writes into the scratch '
        'database, not the one compared', () async {
      appMigrations = const [...migrations, CreateViaFacade()];
      addTearDown(() => appMigrations = migrations);
      await onApp(createLiveUsers);
      final (code, out, _) = await run(['schema:diff']);
      expect(code, 1);
      expect(out, contains('via_facade'));
      expect(out, contains('table missing'));
      await onApp((db) async {
        expect(
          await SchemaBuilder(await db.executor()).hasTable('via_facade'),
          isFalse,
        );
      });
    });

    final pgUrl = Platform.environment['DARAVEL_TEST_PG'];
    test('PostgreSQL: --connection takes a URL; the temporary database is '
        'dropped after', () async {
      final target = manager(ConnectionConfig.fromUrl(pgUrl!));
      addTearDown(() async {
        await SchemaBuilder(await target.executor()).dropIfExists('diff_users');
        await target.closeAll();
      });
      await createLiveUsers(target);
      Future<List<Object?>> databases() async => [
        for (final row in await target.select(
          "SELECT datname FROM pg_database WHERE datname LIKE '%schema_diff%'",
        ))
          row['datname'],
      ];
      final before = await databases();
      final (code, out, err) = await run([
        'schema:diff',
        '--connection=$pgUrl',
        '--tables=diff_users',
        '--tables=diff_posts',
      ]);
      expect(code, 1, reason: err);
      expect(out, contains('(expression)'));
      expect(out, contains('3 difference(s)'));
      expect(out, isNot(contains('secret')), reason: 'no password shown');
      expect(await databases(), before);

      // A scratch database of another kind is refused.
      final (other, _, otherErr) = await run([
        'schema:diff',
        '--connection=$pgUrl',
        '--scratch=sqlite:${p.join(root.path, 'scratch.sqlite')}',
      ]);
      expect(other, 2);
      expect(otherErr, contains('sqlite'));
      expect(otherErr, contains('pgsql'));

      // A migration that throws leaves no temporary database behind.
      appMigrations = const [...migrations, ThrowingMigration()];
      final (thrown, _, thrownErr) = await run([
        'schema:diff',
        '--connection=$pgUrl',
      ]);
      expect(thrown, 2);
      expect(thrownErr, contains('migration boom'));
      expect(await databases(), before);

      // A signal while the migrations hold a session on it: the temporary
      // database is dropped all the same.
      appMigrations = const [...migrations, SignalledMigration()];
      SignalledMigration.signal = ProcessSignal.sigterm;
      SignalledMigration.exited = Completer<int>();
      List<Object?>? atExit;
      await run(
        ['schema:diff', '--connection=$pgUrl'],
        command: () => SchemaDiffCommand(
          createApp,
          watchSignals: (onSignal) {
            SignalledMigration.fire = onSignal;
            return () async {};
          },
          exitProcess: (code) async {
            atExit = await databases();
            SignalledMigration.exited.complete(code);
          },
        ),
      );
      expect(await SignalledMigration.exited.future, 143);
      expect(atExit, before);
    }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

    test('a scratch that is the database compared, or has tables, is '
        'refused', () async {
      await onApp(createLiveUsers);
      final target = 'sqlite:${p.join(root.path, 'database.sqlite')}';
      final (same, _, sameErr) = await run([
        'schema:diff',
        '--scratch=$target',
      ]);
      expect(same, 2);
      expect(sameErr, contains('same database'));
      final (spelled, _, _) = await run([
        'schema:diff',
        '--scratch=sqlite:${p.join(root.path, '.', 'database.sqlite')}',
      ]);
      expect(spelled, 2, reason: 'the same file, written another way');
      final (used, _, usedErr) = await run([
        'schema:diff',
        '--connection=$target',
        '--scratch=sqlite',
      ]);
      expect(used, 2);
      expect(usedErr, contains('same database'));
      final other = p.join(root.path, 'other.sqlite');
      await onApp((_) async {
        final db = manager(ConnectionConfig(driver: 'sqlite', database: other));
        await db.statement('CREATE TABLE "keep" ("id" INTEGER)');
        await db.closeAll();
      });
      final (busy, _, busyErr) = await run([
        'schema:diff',
        '--scratch=sqlite:$other',
      ]);
      expect(busy, 2);
      expect(busyErr, contains('already exists'));
    });
  });

  final pgUrl = Platform.environment['DARAVEL_TEST_PG'];
  test('PostgreSQL: a role granted only some columns of a table cannot '
      'compare it: the columns it cannot see would never differ', () async {
    final config = ConnectionConfig.fromUrl(pgUrl!);
    final admin = manager(config);
    addTearDown(admin.closeAll);
    final role = 'schema_diff_cols_$pid';
    await admin.statement('DROP TABLE IF EXISTS diff_grants');
    await admin.statement(
      'CREATE TABLE diff_grants (id integer, name text, legacy_flag boolean)',
    );
    addTearDown(() => admin.statement('DROP TABLE IF EXISTS diff_grants'));
    await admin.statement('DROP ROLE IF EXISTS $role');
    await admin.statement("CREATE ROLE $role LOGIN PASSWORD 'secret'");
    // Before the grants: one that fails would leave the role on the server,
    // which has one more with every run (its name holds the process id).
    addTearDown(() async {
      await admin.statement('DROP OWNED BY $role');
      await admin.statement('DROP ROLE IF EXISTS $role');
    });
    await admin.statement(
      'GRANT CONNECT ON DATABASE "${config.database}" TO $role',
    );
    await admin.statement('GRANT USAGE ON SCHEMA public TO $role');
    await admin.statement('GRANT SELECT (id, name) ON diff_grants TO $role');
    final limited = manager(
      ConnectionConfig(
        driver: config.driver,
        database: config.database,
        host: config.host,
        port: config.port,
        username: role,
        password: 'secret',
      ),
    );
    addTearDown(limited.closeAll);
    expect(
      (await readSchema(admin, tables: {'diff_grants'}))['diff_grants'],
      hasLength(3),
    );
    // Any table name, also one that is no plain identifier.
    await admin.statement('DROP TABLE IF EXISTS "diff-grants"');
    await admin.statement('CREATE TABLE "diff-grants" (id integer)');
    addTearDown(() => admin.statement('DROP TABLE IF EXISTS "diff-grants"'));
    expect(
      (await readSchema(admin, tables: {'diff-grants'}))['diff-grants'],
      hasLength(1),
    );
    await expectLater(
      readSchema(limited, tables: {'diff_grants'}),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('2 of the 3 columns of diff_grants'),
        ),
      ),
    );
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  test('PostgreSQL: an index is read past its name and the one of its table, '
      'whatever they are, and says when it is checked', () async {
    final config = ConnectionConfig.fromUrl(pgUrl!);
    final server = manager(config);
    addTearDown(server.closeAll);
    final (own, drop) = await testDatabase(server, config);
    final db = manager(own);
    try {
      const table = '"t "" USING b (c)"';
      await db.transaction(() async {
        for (final sql in [
          'CREATE SCHEMA "s ON x.y USING btree (z"',
          'SET LOCAL search_path TO "s ON x.y USING btree (z"',
          'CREATE TABLE $table (id int PRIMARY KEY, a int, b int UNIQUE '
              'DEFERRABLE, c int UNIQUE DEFERRABLE INITIALLY DEFERRED, '
              'parent int REFERENCES $table DEFERRABLE INITIALLY DEFERRED, '
              "n numeric(10,2) DEFAULT '.50', z numeric(10,2) DEFAULT '.00', "
              "f float8 DEFAULT '.50')",
          'CREATE INDEX "a USING b" ON $table (a)',
          'CREATE INDEX "a "" ON x USING btree (b" ON $table USING hash (a)',
          'CREATE INDEX plain ON $table (a) WHERE a > 1',
        ]) {
          await db.statement(sql);
        }
        final schema = await readSchema(db);
        expect(
          (await readKeys(db, schema.keys)).values.single,
          unorderedEquals([
            'PRIMARY KEY (id)',
            'UNIQUE (b) DEFERRABLE',
            'UNIQUE (c) DEFERRABLE INITIALLY DEFERRED',
            'INDEX (a)',
            'INDEX hash (a)',
            'INDEX (a) WHERE (a > 1)',
            'FOREIGN KEY (parent) REFERENCES $table(id) DEFERRABLE '
                'INITIALLY DEFERRED',
          ]),
        );
        // The server writes a number itself, with a digit before the point.
        expect(
          [
            for (final column in schema.values.single)
              if (column.defaultValue != null)
                column.defaultValue!.split('::').first,
          ],
          ['0.50', '0.00', "'0.5'"],
        );
      });
    } finally {
      await db.closeAll();
      await drop();
    }
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  test('PostgreSQL: the temporary database is dropped while a session of '
      'its own is still open', () async {
    final config = ConnectionConfig.fromUrl(pgUrl!);
    final target = manager(config);
    addTearDown(target.closeAll);
    final (scratchConfig, drop) = await testDatabase(target, config);
    final scratch = manager(scratchConfig);
    await scratch.select('SELECT 1');
    await drop();
    final left = await target.select(
      'SELECT datname FROM pg_database WHERE datname = ?',
      [scratchConfig.database],
    );
    expect(left, isEmpty);
    try {
      await scratch.closeAll();
    } on Object {
      // Its session was ended by the drop.
    }
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  test('PostgreSQL: a lock the failed migrations left keeps the scratch '
      'from being emptied for cleanupTimeout at most; the migration\'s '
      'error stays the one thrown', () async {
    final config = ConnectionConfig.fromUrl(pgUrl!);
    final target = manager(config);
    addTearDown(target.closeAll);
    final (scratchConfig, drop) = await testDatabase(target, config);
    final scratch = manager(scratchConfig);
    final locker = manager(scratchConfig);
    final release = Completer<void>();
    final reports = <String>[];
    Future<void>? holding;
    try {
      final diff = SchemaDiff(
        scratch: scratch,
        target: target,
        migrations: const [],
        cleanupTimeout: const Duration(seconds: 1),
        report: reports.add,
        migrate: () async {
          await scratch.statement('CREATE TABLE "held" ("id" integer)');
          final locked = Completer<void>();
          holding = locker.transaction(() async {
            await locker.statement(
              'LOCK TABLE "held" IN ACCESS EXCLUSIVE MODE',
            );
            locked.complete();
            await release.future;
          });
          await locked.future;
          throw StateError('migration boom');
        },
      );
      final watch = Stopwatch()..start();
      await expectLater(
        diff.run(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'migration boom',
          ),
        ),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      expect(reports.join('\n'), contains('could not empty'));
    } finally {
      release.complete();
      await holding;
      await locker.closeAll();
      try {
        await scratch.closeAll();
      } on Object {
        // Its pending drop may hold the session.
      }
      await drop();
    }
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  // A temporary database on the compared database's server, as the
  // command makes one when --scratch is left out.
  // The server, not the scheme of its URL, says whether two databases are
  // alike: `mysql://` and `mariadb://` reach one MariaDB alike, and two
  // `mysql://` URLs may reach MySQL and MariaDB.
  final mysqlUrl = Platform.environment['DARAVEL_TEST_MYSQL'];
  test(
    'MySQL/MariaDB: the same server under mysql:// and mariadb:// is one '
    'kind',
    () async {
      final config = ConnectionConfig.fromUrl(mysqlUrl!);
      final target = manager(config);
      addTearDown(target.closeAll);
      final (scratchConfig, drop) = await testDatabase(target, config);
      final other = ConnectionConfig(
        driver: config.driver == 'mariadb' ? 'mysql' : 'mariadb',
        database: scratchConfig.database,
        host: scratchConfig.host,
        port: scratchConfig.port,
        username: scratchConfig.username,
        password: scratchConfig.password,
      );
      final scratch = manager(other);
      try {
        await SchemaDiff(
          scratch: scratch,
          target: target,
          migrations: migrations,
          tables: {'diff_posts'},
        ).run();
      } finally {
        await scratch.closeAll();
        await drop();
      }
    },
    skip: mysqlUrl == null || mysqlUrl.isEmpty
        ? 'DARAVEL_TEST_MYSQL not set'
        : false,
  );

  /// An empty database [name] on the server of [mysqlUrl], dropped after
  /// the test.
  Future<ConnectionConfig> emptyMySqlDatabase(String name) async {
    final base = ConnectionConfig.fromUrl(mysqlUrl!);
    final admin = manager(base);
    await admin.statement('DROP DATABASE IF EXISTS `$name`');
    await admin.statement('CREATE DATABASE `$name`');
    addTearDown(() async {
      await admin.statement('DROP DATABASE IF EXISTS `$name`');
      await admin.closeAll();
    });
    return ConnectionConfig(
      driver: base.driver,
      database: name,
      host: base.host,
      port: base.port,
      username: base.username,
      password: base.password,
    );
  }

  test(
    "MySQL/MariaDB: defaults 'true' and 'TRUE' of two tables differ",
    () async {
      final live = await emptyMySqlDatabase('schema_diff_dflt_$pid');
      final db = manager(live);
      addTearDown(db.closeAll);
      await db.statement(
        "CREATE TABLE lower_t (v varchar(20) NOT NULL DEFAULT 'true')",
      );
      await db.statement(
        "CREATE TABLE upper_t (v varchar(20) NOT NULL DEFAULT 'TRUE')",
      );
      final read = await readSchema(db);
      final differences = diffSchemas(
        {'t': read['lower_t']!},
        {'t': read['upper_t']!},
        exactLiteralDefaults: true,
      );
      expect(differences.map((d) => d.kind), [
        SchemaDifferenceKind.defaultValue,
      ]);
    },
    skip: mysqlUrl == null || mysqlUrl.isEmpty
        ? 'DARAVEL_TEST_MYSQL not set'
        : false,
  );

  test(
    'MySQL/MariaDB: a string default is shown in quotes, whatever it reads '
    'like, and a number without',
    () async {
      final db = manager(await emptyMySqlDatabase('schema_diff_shown_$pid'));
      addTearDown(db.closeAll);
      final strings = ['null', 'true', 'FALSE', '123abc', '(draft)', '0', ''];
      await db.statement(
        'CREATE TABLE had (${[for (final (i, value) in strings.indexed) "s$i varchar(20) DEFAULT '$value'"].join(', ')}, '
        "e enum('1', '2') DEFAULT '1', d date DEFAULT '2020-01-01', "
        "n int DEFAULT 5, f decimal(5,2) DEFAULT '1.5', b bit(1) DEFAULT b'1')",
      );
      final had = (await readSchema(db))['had']!;
      final shown = [
        for (final d in diffSchemas(
          {'t': had},
          {
            't': [
              for (final c in had)
                ColumnInfo(name: c.name, type: c.type, nullable: c.nullable),
            ],
          },
          exactLiteralDefaults: true,
        ))
          if (d.kind == SchemaDifferenceKind.defaultValue) d.expected,
      ];
      expect(shown, [
        for (final value in strings) "'$value'",
        "'1'",
        "'2020-01-01'",
        '5',
        '1.50',
        "b'1'",
      ]);
    },
    skip: mysqlUrl == null || mysqlUrl.isEmpty
        ? 'DARAVEL_TEST_MYSQL not set'
        : false,
  );

  test(
    'MySQL/MariaDB: a column of useCurrentOnUpdate() differs from one '
    'without it, and not from the same one of a migration',
    () async {
      final db = manager(ConnectionConfig.fromUrl(mysqlUrl!));
      final names = {
        for (final t in ['none', 'php', 'dart']) 'on_update_$t',
      };
      final schema = SchemaBuilder(await db.executor());
      addTearDown(() async {
        for (final name in names) {
          await schema.dropIfExists(name);
        }
        await db.closeAll();
      });
      const now = 'CURRENT_TIMESTAMP';
      // As Laravel's MySqlGrammar::typeTimestamp writes them.
      await db.statement(
        'create table on_update_php (a timestamp not null default $now on '
        'update $now, b timestamp(6) not null default $now(6) on update '
        '$now(6), c timestamp null on update $now)',
      );
      await db.statement(
        'create table on_update_none (a timestamp not null default $now, '
        'b timestamp(6) not null default $now(6), c timestamp null)',
      );
      await schema.create('on_update_dart', (t) {
        t.timestamp('a').useCurrent().useCurrentOnUpdate();
        t.timestamp('b', precision: 6).useCurrent().useCurrentOnUpdate();
        t.timestamp('c').nullable().useCurrentOnUpdate();
      });
      final read = await readSchema(db, tables: names);
      List<String> against(String name) => [
        for (final difference in diffSchemas(
          {'t': read[name]!},
          {'t': read['on_update_php']!},
          exactLiteralDefaults: true,
        ))
          '$difference',
      ];
      expect(against('on_update_none'), [
        'SchemaDifference(t.a on update: none -> $now)',
        'SchemaDifference(t.b on update: none -> $now(6))',
        'SchemaDifference(t.c on update: none -> $now)',
      ]);
      expect(against('on_update_dart'), isEmpty);

      // `change()` states the whole column anew, as Laravel's
      // MySqlGrammar::compileChange does: what is not named again goes.
      await schema.table('on_update_dart', (t) {
        t.timestamp('a').useCurrent().change();
        t.timestamp('c').nullable().useCurrentOnUpdate().change();
      });
      read.addAll(await readSchema(db, tables: names));
      expect(against('on_update_dart'), [
        'SchemaDifference(t.a on update: none -> $now)',
      ]);
    },
    skip: mysqlUrl == null || mysqlUrl.isEmpty
        ? 'DARAVEL_TEST_MYSQL not set'
        : false,
  );

  test(
    "MySQL/MariaDB: the compared connection's init_commands do not reach "
    'the temporary database',
    () async {
      final live = await emptyMySqlDatabase('schema_diff_live_$pid');
      final config = ConnectionConfig(
        driver: live.driver,
        database: live.database,
        host: live.host,
        port: live.port,
        username: live.username,
        password: live.password,
        options: {
          'init_commands': ['USE `${live.database}`'],
        },
      );
      final target = manager(config);
      addTearDown(target.closeAll);
      final (scratchConfig, drop) = await testDatabase(target, config);
      final scratch = manager(scratchConfig);
      late List<SchemaDifference> differences;
      try {
        differences = await SchemaDiff(
          scratch: scratch,
          target: target,
          migrations: migrations,
        ).run();
      } finally {
        await scratch.closeAll();
        await drop();
      }
      expect(
        differences.map((d) => (d.table, d.kind)),
        unorderedEquals([
          ('diff_users', SchemaDifferenceKind.missingTable),
          ('diff_posts', SchemaDifferenceKind.missingTable),
        ]),
      );
      expect(
        await SchemaBuilder(await target.executor()).getTables(),
        isEmpty,
        reason: 'nothing migrated in the database compared',
      );
    },
    skip: mysqlUrl == null || mysqlUrl.isEmpty
        ? 'DARAVEL_TEST_MYSQL not set'
        : false,
  );

  test(
    'MySQL/MariaDB: a scratch connection that is in another database than '
    'its own is refused before anything runs in it',
    () async {
      final live = await emptyMySqlDatabase('schema_diff_live_$pid');
      final own = await emptyMySqlDatabase('schema_diff_own_$pid');
      final target = manager(live);
      // Checked first: before the scratch is found to have this table.
      await target.statement('CREATE TABLE keep (id INTEGER)');
      final scratch = manager(
        ConnectionConfig(
          driver: own.driver,
          database: own.database,
          host: own.host,
          port: own.port,
          username: own.username,
          password: own.password,
          options: {
            'init_commands': ['USE `${live.database}`'],
          },
        ),
      );
      addTearDown(() async {
        await scratch.closeAll();
        await target.closeAll();
      });
      await expectLater(
        SchemaDiff(
          scratch: scratch,
          target: target,
          migrations: migrations,
        ).run(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(live.database), contains(own.database)),
          ),
        ),
      );
      expect(await SchemaBuilder(await target.executor()).getTables(), [
        'keep',
      ]);
    },
    skip: mysqlUrl == null || mysqlUrl.isEmpty
        ? 'DARAVEL_TEST_MYSQL not set'
        : false,
  );

  for (final (variable, label) in [
    ('DARAVEL_TEST_PG', 'PostgreSQL'),
    ('DARAVEL_TEST_MYSQL', 'MySQL/MariaDB'),
  ]) {
    final url = Platform.environment[variable];
    test('$label: a scratch that reaches the database compared under another '
        'name is refused, by what the server says it is', () async {
      final config = ConnectionConfig.fromUrl(url!);
      final admin = manager(config);
      addTearDown(admin.closeAll);
      // An empty database, reached twice, as two host names would.
      final (empty, drop) = await testDatabase(admin, config);
      final scratch = manager(empty);
      final target = manager(empty);
      try {
        await expectLater(
          SchemaDiff(
            scratch: scratch,
            target: target,
            migrations: migrations,
          ).run(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('same database'),
            ),
          ),
        );
        expect(
          await SchemaBuilder(await target.executor()).getTables(),
          isEmpty,
        );
      } finally {
        await scratch.closeAll();
        await target.closeAll();
        await drop();
      }
    }, skip: url == null || url.isEmpty ? '$variable not set' : false);
  }

  // What a query reads, what reads nothing on that server, and another
  // first identity.
  for (final (variable, label, primary, secondary, missing, other) in [
    (
      'DARAVEL_TEST_PG',
      'PostgreSQL',
      'pg_control_system()',
      'pg_postmaster_start_time()',
      'daravel_no_such_function()',
      '(SELECT 1::bigint AS system_identifier) AS other',
    ),
    (
      'DARAVEL_TEST_MYSQL',
      'MySQL/MariaDB',
      '@@server_uuid',
      '@@hostname',
      '@@daravel_no_such_variable',
      "'another server'",
    ),
  ]) {
    final url = Platform.environment[variable];
    group('$label, the identity read on one side only', () {
      late ConnectionConfig empty;
      late Future<void> Function() drop;
      late DatabaseManager admin;
      setUp(() async {
        final config = ConnectionConfig.fromUrl(url!);
        admin = manager(config);
        (empty, drop) = await temporaryDatabase(admin, config);
      });
      tearDown(() async {
        await drop();
        await admin.closeAll();
      });

      /// [empty] reached as the scratch database, whose server refuses
      /// identity queries (as one without the right would): their SQL is
      /// rewritten by [rewrites] before the server sees it.
      DatabaseManager scratchWhere(Map<String, String> rewrites) =>
          DatabaseManager(
            DatabaseConfig(
              defaultConnection: 'main',
              connections: {'main': empty},
            ),
            drivers: {
              for (final driver in ['pgsql', 'mysql', 'mariadb'])
                driver: (name, connection) => _Rewriting(
                  driver == 'pgsql'
                      ? PostgresDriver.fromConfig(name, connection)
                      : MySqlDriver.fromConfig(name, connection),
                  rewrites,
                ),
            },
          );

      Future<Object?> outcome(DatabaseManager scratch) async {
        final target = manager(empty);
        try {
          await SchemaDiff(
            scratch: scratch,
            target: target,
            migrations: migrations,
          ).run();
          return null;
        } on Object catch (error) {
          return error;
        } finally {
          await scratch.closeAll();
          await target.closeAll();
        }
      }

      test('a server that refuses the first is still the same', () async {
        expect(
          await outcome(scratchWhere({primary: missing})),
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('same database'),
          ),
        );
      });

      test('a server whose first identity differs and whose next agrees '
          'is the same', () async {
        expect(
          await outcome(scratchWhere({primary: other})),
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('same database'),
          ),
        );
      });

      test('an error that is not a missing right or name is not '
          'swallowed', () async {
        expect(
          await outcome(scratchWhere({primary: '((('})),
          isA<QueryException>(),
        );
      });

      test('a server that refuses every one is refused, naming them', () async {
        final refused = await outcome(
          scratchWhere({primary: missing, secondary: missing}),
        );
        expect(
          refused,
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('could not tell'), contains('scratch')),
          ),
        );
      });
    }, skip: url == null || url.isEmpty ? '$variable not set' : false);
  }

  test("PostgreSQL: the temporary database's connection has its own "
      'search_path', () async {
    final config = ConnectionConfig.fromUrl(pgUrl!);
    final withPath = ConnectionConfig(
      driver: config.driver,
      database: config.database,
      host: config.host,
      port: config.port,
      username: config.username,
      password: config.password,
      options: {...config.options, 'search_path': 'tenant,public'},
    );
    final admin = manager(config);
    addTearDown(admin.closeAll);
    final (scratch, drop) = await temporaryDatabase(admin, withPath);
    addTearDown(drop);
    expect(scratch.options['search_path'], 'public');
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  final mariadbUrl = Platform.environment['DARAVEL_TEST_MARIADB_URL'];
  test(
    'MySQL against MariaDB, both under mysql://, is refused',
    () async {
      final mysql = manager(ConnectionConfig.fromUrl(mysqlUrl!));
      final mariadb = manager(ConnectionConfig.fromUrl(mariadbUrl!));
      addTearDown(() async {
        await mysql.closeAll();
        await mariadb.closeAll();
      });
      for (final (scratch, target) in [(mysql, mariadb), (mariadb, mysql)]) {
        await expectLater(
          SchemaDiff(
            scratch: scratch,
            target: target,
            migrations: migrations,
            tables: {'diff_posts'},
          ).run(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(contains('mysql'), contains('mariadb')),
            ),
          ),
        );
      }
    },
    skip:
        mysqlUrl == null ||
            mysqlUrl.isEmpty ||
            mariadbUrl == null ||
            mariadbUrl.isEmpty
        ? 'DARAVEL_TEST_MYSQL (MySQL) and DARAVEL_TEST_MARIADB_URL not set'
        : false,
  );

  for (final (variable, label) in [
    (null, 'SQLite'),
    ('DARAVEL_TEST_PG', 'PostgreSQL'),
    ('DARAVEL_TEST_MYSQL', 'MySQL/MariaDB'),
  ]) {
    final url = variable == null ? '' : Platform.environment[variable];
    test('$label: tables of any name are read, and dropped', () async {
      final config = variable == null
          ? const ConnectionConfig(driver: 'sqlite', database: 'unused')
          : ConnectionConfig.fromUrl(url!);
      final server = manager(config);
      addTearDown(server.closeAll);
      final (own, _) = await testDatabase(server, config);
      final db = manager(own);
      addTearDown(db.closeAll);
      final schema = SchemaBuilder(await db.executor());
      // As the database quotes them, not `wrap`, which refuses them.
      final q = schema.grammar.quoteOpen;
      final (parent, child) = ('${q}old-users$q', '${q}old $q${q}posts$q');
      await db.statement(
        'CREATE TABLE $parent (${q}user-id$q INTEGER NOT NULL PRIMARY KEY)',
      );
      await db.statement(
        'CREATE TABLE $child (id INTEGER, ${q}user-id$q INTEGER, '
        'CONSTRAINT ${q}posts-users$q FOREIGN KEY (${q}user-id$q) '
        'REFERENCES $parent (${q}user-id$q))',
      );
      final read = await readSchema(db);
      expect(
        {
          for (final MapEntry(:key, :value) in read.entries)
            key: [for (final column in value) column.name],
        },
        {
          'old ${q}posts': ['id', 'user-id'],
          'old-users': ['user-id'],
        },
      );
      await schema.dropAllTables();
      expect(await schema.getTables(), isEmpty);
    }, skip: url == null ? '$variable not set' : false);

    test('$label: only the keys of the tables asked for are read', () async {
      final config = variable == null
          ? const ConnectionConfig(driver: 'sqlite', database: 'unused')
          : ConnectionConfig.fromUrl(url!);
      final server = manager(config);
      addTearDown(server.closeAll);
      final (own, _) = await testDatabase(server, config);
      final db = manager(own);
      addTearDown(db.closeAll);
      for (final (table, more) in [
        ('asked', ''),
        ('another', ', FOREIGN KEY (a) REFERENCES asked (id)'),
      ]) {
        await db.statement(
          'CREATE TABLE $table '
          '(id INTEGER NOT NULL PRIMARY KEY, a INTEGER$more)',
        );
        await db.statement('CREATE INDEX ${table}_a ON $table (a)');
      }
      final ran = <QueryExecuted>[];
      final stop = db.listen(ran.add);
      final keys = await readKeys(db, ['asked']);
      stop();
      expect(keys, {
        'asked': unorderedEquals(['PRIMARY KEY (id)', 'INDEX (a)']),
      });
      expect(await readKeys(db, const []), isEmpty);
      final executor = await db.executor();
      for (final query in ran) {
        expect(
          '${await executor.select(query.sql, query.bindings)}',
          isNot(contains('another')),
          reason: query.sql,
        );
      }
    }, skip: url == null ? '$variable not set' : false);
  }

  for (final (variable, label) in [
    ('DARAVEL_TEST_PG', 'PostgreSQL'),
    ('DARAVEL_TEST_MYSQL', 'MySQL/MariaDB'),
  ]) {
    final url = Platform.environment[variable];
    test(
      '$label: the issue\'s table in a temporary database, dropped after',
      () async {
        final config = ConnectionConfig.fromUrl(url!);
        final target = manager(config);
        addTearDown(() async {
          final schema = SchemaBuilder(await target.executor());
          await schema.dropIfExists('diff_users');
          await target.closeAll();
        });
        await createLiveUsers(target);
        final (scratchConfig, drop) = await testDatabase(target, config);
        final scratch = manager(scratchConfig);
        late List<SchemaDifference> differences;
        try {
          differences = await SchemaDiff(
            scratch: scratch,
            target: target,
            migrations: migrations,
            tables: {'diff_users', 'diff_posts'},
          ).run();
        } finally {
          await scratch.closeAll();
          await drop();
        }
        final ts = differences.firstWhere((d) => d.column == 'ts_created_at');
        expect(ts.kind, SchemaDifferenceKind.defaultValue);
        expect(ts.expected, anyOf('none', 'NULL'));
        expect(ts.actual, endsWith('(expression)'));
        expect(
          differences.map((d) => (d.column, d.kind)),
          containsAll([
            ('legacy', SchemaDifferenceKind.extraColumn),
            (null, SchemaDifferenceKind.missingTable),
          ]),
        );
        expect(differences, hasLength(3), reason: '$differences');
        final databases = await target.select(
          config.driver == 'pgsql'
              ? 'SELECT datname AS name FROM pg_database'
              : 'SELECT schema_name AS name FROM information_schema.schemata',
        );
        expect(
          databases.map((r) => r['name']),
          isNot(contains(scratchConfig.database)),
          reason: 'dropped',
        );
      },
      skip: url == null || url.isEmpty ? '$variable not set' : false,
    );
  }
}

final class _Capture implements Stdout {
  final StringBuffer _buffer = StringBuffer();

  String get text => '$_buffer';

  @override
  void write(Object? object) => _buffer.write(object);

  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A driver whose SQL is rewritten by [rewrites] before the server sees
/// it: a server error, for real, where the test wants one.
final class _Rewriting implements DatabaseDriver {
  _Rewriting(this._inner, this.rewrites);

  final DatabaseDriver _inner;
  final Map<String, String> rewrites;

  String _sql(String sql) => rewrites.entries.fold(
    sql,
    (sql, rewrite) => sql.replaceAll(rewrite.key, rewrite.value),
  );

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.select(_sql(sql), bindings);
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.execute(_sql(sql), bindings);
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(_sql(sql), bindings);
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction(body);
}
