import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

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

DatabaseManager manager(ConnectionConfig connection) => DatabaseManager(
  DatabaseConfig(defaultConnection: 'main', connections: {'main': connection}),
  drivers: const {
    'mysql': MySqlDriver.fromConfig,
    'mariadb': MySqlDriver.fromConfig,
  },
);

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
      dir.deleteSync(recursive: true);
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

  group('schema:diff', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('dartisan_schema_diff_cmd');
      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
      Directory(p.join(root.path, 'bootstrap')).createSync();
    });
    tearDown(() => root.deleteSync(recursive: true));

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
      expect(root.listSync().map((e) => p.basename(e.path)).toSet(), {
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
        'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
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
              goneAtExit = !File(SignalledMigration.ranIn!).existsSync();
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

    test('a migration that throws: exit 2 with its error; the temporary '
        'database is gone, and so is a given scratch\'s every table', () async {
      await onApp(createLiveUsers);
      appMigrations = const [...migrations, ThrowingMigration()];
      final (code, _, err) = await run(['schema:diff']);
      expect(code, 2);
      expect(err, contains('migration boom'));
      expect(File(ThrowingMigration.ranIn!).existsSync(), isFalse);

      final scratch = p.join(root.path, 'scratch.sqlite');
      final (given, _, givenErr) = await run([
        'schema:diff',
        '--scratch=sqlite:$scratch',
      ]);
      expect(given, 2);
      expect(givenErr, contains('migration boom'));
      final db = manager(ConnectionConfig(driver: 'sqlite', database: scratch));
      addTearDown(db.closeAll);
      expect(await SchemaBuilder(await db.executor()).getTables(), isEmpty);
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
      expect(busyErr, contains('keep'));
    });
  });

  final pgUrl = Platform.environment['DARAVEL_TEST_PG'];
  test('PostgreSQL: the temporary database is dropped while a session of '
      'its own is still open', () async {
    final config = ConnectionConfig.fromUrl(pgUrl!);
    final target = manager(config);
    addTearDown(target.closeAll);
    final (scratchConfig, drop) = await temporaryDatabase(target, config);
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
    final (scratchConfig, drop) = await temporaryDatabase(target, config);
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
      final (scratchConfig, drop) = await temporaryDatabase(target, config);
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
        final (scratchConfig, drop) = await temporaryDatabase(target, config);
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
