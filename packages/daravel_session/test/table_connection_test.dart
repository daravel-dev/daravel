import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('session_connection_');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> within(
    Map<String, String> env,
    Future<void> Function(MemoryHandler logs) body,
  ) async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'LOG_CHANNEL': 'null',
          'SESSION_DRIVER': 'database',
          ...env,
        })
        .withDatabaseConnection(
          'visitors',
          (env) => ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}/visitors.sqlite',
          ),
        )
        .withSession()
        .withMigrations(const [CreateSessionsTable()])
        .create();
    await app.boot();
    try {
      await app.run(() async => body(Log.spy()));
    } finally {
      await app.shutdown();
    }
  }

  Future<bool> tableOn(String? connection) async =>
      SchemaBuilder(await App.make<DatabaseManager>().executor(connection))
          .hasTable('sessions');

  SessionHandler handler() => App.make<SessionManager>().handler;

  const second = {'SESSION_CONNECTION': 'visitors'};

  test('the migration makes the table on SESSION_CONNECTION, where the '
      'sessions are, and takes it back there', () async {
    await within(second, (logs) async {
      await App.make<Migrator>().run();
      expect(await tableOn('visitors'), isTrue);
      expect(await tableOn(null), isFalse);
      await handler().write('one', 'payload');
      expect(await handler().read('one'), 'payload');
      await handler().destroy('one');
      await App.make<Migrator>().rollback();
      expect(await tableOn('visitors'), isFalse);
    });
  });

  test('a rollback on the default connection leaves a table with rows, which '
      'may be Laravel\'s', () async {
    await within(const {}, (logs) async {
      await App.make<Migrator>().run();
      await handler().write('one', 'payload');
      final told = StringBuffer();
      await IOOverrides.runZoned(
        App.make<Migrator>().rollback,
        stderr: () => _Told(told),
      );
      expect(await handler().read('one'), 'payload');
      // A new table of users begins at 1 again, and so would its sessions.
      expect('$told', allOf(contains('[sessions]'), contains('users')));

      await App.make<Migrator>().run();
      await handler().destroy('one');
      await App.make<Migrator>().rollback();
      expect(await tableOn(null), isFalse);
    });
  });

  test('a table an earlier release made on the default connection stays, and '
      'the log says once what to run', () async {
    await within(const {}, (_) => App.make<Migrator>().run());
    await within(second, (logs) async {
      expect(await App.make<Migrator>().run(), isEmpty);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          handler().read('one'),
          throwsA(isA<QueryException>()),
        );
      }
      final said = logs.matching(LogLevel.error, 'connection [visitors]');
      expect(said, hasLength(1));
      final sql = RegExp('`(delete from migrations [^`]*)`')
          .firstMatch(said.single.message);
      expect(sql, isNotNull, reason: said.single.message);

      await DB.statement(sql![1]!);
      await App.make<Migrator>().run();
      expect(await tableOn(null), isTrue);
      expect(await handler().read('one'), isNull);
    });
  });

  test(
    'SESSION_CONNECTION of another driver is no database connection',
    () async {
      await within({'SESSION_DRIVER': 'array', 'SESSION_CONNECTION': 'cache'}, (
        logs,
      ) async {
        await App.make<Migrator>().run();
        expect(await tableOn(null), isTrue);
      });
    },
  );

  test(
    'without an application the migration runs on the schema it is given',
    () async {
      final db = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(
              driver: 'sqlite',
              database: '${dir.path}/plain.sqlite',
            ),
          },
        ),
      );
      addTearDown(db.closeAll);
      final schema = SchemaBuilder(await db.executor());
      await const CreateSessionsTable().up(schema);
      expect(await schema.hasTable('sessions'), isTrue);
      await const CreateSessionsTable().down(schema);
      expect(await schema.hasTable('sessions'), isFalse);
    },
  );

  // Since Laravel 11 its migration of `users` makes `sessions` too.
  for (final (where, env, connection) in [
    ('the default connection', const <String, String>{}, null),
    ('SESSION_CONNECTION', second, 'visitors'),
  ]) {
    test("a rollback on $where leaves the empty table that Laravel's migration "
        'of users made', () async {
      await within(env, (logs) async {
        final db = App.make<DatabaseManager>();
        final schema = SchemaBuilder(await db.executor(connection));
        await schema.create('migrations', (table) {
          table.id();
          table.string('migration');
          table.integer('batch');
        });
        await db.table('migrations', connection: connection).insert({
          'migration': '0001_01_01_000000_create_users_table',
          'batch': 1,
        });
        await schema.create(
          'sessions',
          (table) => table.string('id').primary(),
        );
        final migrator = App.make<Migrator>();
        await migrator.run();

        expect(await migrator.rollback(), hasLength(1));

        // Laravel does not make it again: its migration is recorded.
        expect(await tableOn(connection), isTrue);
      });
    });
  }

  test('SESSION_CONNECTION= is the default connection', () async {
    await within({'SESSION_CONNECTION': ''}, (logs) async {
      await App.make<Migrator>().run();
      await handler().write('one', 'payload');
      expect(await handler().read('one'), 'payload');
    });
  });
}

/// A `stderr` that keeps what is written to it.
final class _Told implements Stdout {
  _Told(this.text);

  final StringBuffer text;

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
