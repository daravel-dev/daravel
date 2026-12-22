import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A `createApp` as `dartisan new` writes it, recording what it was given.
Map<String, String>? givenEnv;
String? givenBasePath;

Application createApp({String? basePath, Map<String, String>? env}) {
  givenEnv = env;
  givenBasePath = basePath;
  return Application.configure(basePath: basePath ?? Directory.current.path)
      .withEnv(env ?? const <String, String>{})
      .withLogLevel(LogLevel.critical)
      .create();
}

void main() {
  test('testEnv: testing, SQLite in memory, sessions in memory, overrides '
      'last', () {
    expect(testEnv(), {
      'APP_ENV': 'testing',
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': ':memory:',
      'DB_URL': '',
      'SESSION_DRIVER': 'array',
    });
    expect(
      testEnv({
        'APP_NAME': 'Starter',
        'DB_URL': 'sqlite:x.db',
        'SESSION_DRIVER': 'database',
      }),
      {
        'APP_ENV': 'testing',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': ':memory:',
        'DB_URL': 'sqlite:x.db',
        'SESSION_DRIVER': 'database',
        'APP_NAME': 'Starter',
      },
    );
  });

  group('testEnv: the database', () {
    const base = '/srv/app';

    /// The default connection [env] gives, as `DatabaseConfig.fromEnv`
    /// resolves it.
    (String, ConnectionConfig) resolve(Map<String, String> env) {
      final config = DatabaseConfig.fromEnv(Env.fromMap(env), basePath: base);
      return (
        config.defaultConnection,
        config.connections[config.defaultConnection]!,
      );
    }

    test('is SQLite in memory with no database overrides', () {
      final (name, connection) = resolve(testEnv({'APP_NAME': 'Starter'}));
      expect(name, 'sqlite');
      expect(connection.driver, 'sqlite');
      expect(connection.database, ':memory:');
    });

    test('DB_CONNECTION=mysql or pgsql with DB_* selects that server, not '
        'SQLite (#710)', () {
      for (final driver in ['mysql', 'mariadb', 'pgsql']) {
        final (name, connection) = resolve(
          testEnv({
            'DB_CONNECTION': driver,
            'DB_HOST': 'db.example.test',
            'DB_DATABASE': 'app_test',
          }),
        );
        expect(name, driver);
        expect(connection.driver, driver, reason: driver);
        expect(connection.host, 'db.example.test', reason: driver);
        expect(connection.database, 'app_test', reason: driver);
      }
    });

    test('DB_CONNECTION=mysql alone keeps the database name :memory: rather '
        'than staying on SQLite', () {
      final (_, connection) = resolve(testEnv({'DB_CONNECTION': 'mysql'}));
      expect(connection.driver, 'mysql');
      expect(connection.database, ':memory:');
    });

    test('DB_DATABASE selects a SQLite file', () {
      final (name, connection) = resolve(
        testEnv({'DB_DATABASE': 'database/testing.sqlite'}),
      );
      expect(name, 'sqlite');
      expect(connection.driver, 'sqlite');
      expect(connection.database, p.join(base, 'database/testing.sqlite'));
    });

    test('an explicit DB_URL wins', () {
      final (_, file) = resolve(testEnv({'DB_URL': 'sqlite:x.db'}));
      expect(file.driver, 'sqlite');
      expect(file.database, p.join(base, 'x.db'));

      final (name, server) = resolve(
        testEnv({
          'DB_CONNECTION': 'pgsql',
          'DB_URL': 'pgsql://app@db.example.test/app_test',
        }),
      );
      expect(name, 'pgsql');
      expect(server.driver, 'pgsql');
      expect(server.host, 'db.example.test');
      expect(server.database, 'app_test');
    });

    test('a DB_URL or DB_DATABASE in .env does not reach the test '
        'application', () async {
      final dir = Directory.systemTemp.createTempSync('test_env_db_');
      addTearDown(() => dir.deleteSync(recursive: true));
      File(p.join(dir.path, '.env')).writeAsStringSync(
        'DB_CONNECTION=pgsql\n'
        'DB_URL=pgsql://app:secret@db.example.test/app\n'
        'DB_DATABASE=app\n',
      );
      final env = await Env.load(
        basePath: dir.path,
        overrides: testEnv(),
        includePlatform: false,
      );
      final config = DatabaseConfig.fromEnv(env, basePath: dir.path);
      final connection = config.connections[config.defaultConnection]!;
      expect(config.defaultConnection, 'sqlite');
      expect(connection.driver, 'sqlite');
      expect(connection.database, ':memory:');
    });
  });

  group('bootTestApp: a server connection left on :memory:', () {
    /// Connection names the registered factories were asked for: none is
    /// expected, and none would open a socket.
    final called = <String>[];

    /// A `createApp` with a factory for every server driver, as
    /// `withDatabaseDriver('mysql', MySqlDriver.fromConfig)` registers one.
    Application createWithDrivers({
      String? basePath,
      Map<String, String>? env,
    }) {
      DatabaseDriver factory(String name, ConnectionConfig connection) {
        called.add(name);
        throw StateError('the $name factory was called');
      }

      return Application.configure(basePath: basePath ?? Directory.current.path)
          .withEnv(env ?? const <String, String>{})
          .withLogLevel(LogLevel.critical)
          .withDatabaseDriver('mysql', factory)
          .withDatabaseDriver('mariadb', factory)
          .withDatabaseDriver('pgsql', factory)
          .create();
    }

    late Application app;
    setUp(called.clear);
    tearDown(() => app.shutdown());

    Future<DatabaseDriver> open(String? name) =>
        app.run(() => App.make<DatabaseManager>().connection(name));

    test('DB_CONNECTION=mysql alone is refused before its driver is made '
        '(#710)', () async {
      app = await bootTestApp(
        createWithDrivers,
        env: {'DB_CONNECTION': 'mysql'},
      );
      await expectLater(
        open(null),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('[mysql] (mysql)'),
          ),
        ),
      );
      expect(called, isEmpty);
    });

    test('a built-in server connection used by name is refused', () async {
      app = await bootTestApp(createWithDrivers);
      for (final name in ['pgsql', 'mysql', 'mariadb']) {
        await expectLater(open(name), throwsA(isA<ConfigException>()));
      }
      expect(called, isEmpty);
      expect(await open(null), isA<SqliteDriver>());
    });

    test('DB_URL=sqlite::memory: keeps every built-in connection on SQLite, '
        'as before 1.29', () async {
      app = await bootTestApp(
        createWithDrivers,
        env: {'DB_CONNECTION': 'mysql', 'DB_URL': 'sqlite::memory:'},
      );
      expect(await open(null), isA<SqliteDriver>());
      expect(await open('pgsql'), isA<SqliteDriver>());
      expect(called, isEmpty);
    });
  });

  test('a createApp of the generated shape is a TestAppFactory', () {
    const TestAppFactory factory = createApp;
    expect(factory, isNotNull);
  });

  test('bootTestApp closes an application that fails to boot: the test has '
      'none to shut down', () async {
    var closed = 0;
    await expectLater(
      bootTestApp(
        ({basePath, env}) =>
            Application.configure(basePath: basePath!)
                .withEnv(env!)
                .withLogLevel(LogLevel.critical)
                .withBindings((_) => throw StateError('no binding'))
                .withShutdown((_) async => closed++)
                .create(),
      ),
      throwsStateError,
    );
    expect(closed, 1);
  });

  group('bootTestApp', () {
    late Application app;
    tearDown(() => app.shutdown());

    test('boots with testEnv and the current directory', () async {
      app = await bootTestApp(createApp, env: {'APP_NAME': 'Starter'});
      expect(givenBasePath, Directory.current.path);
      expect(givenEnv, testEnv({'APP_NAME': 'Starter'}));
      expect(app.env.maybeString('APP_ENV'), 'testing');
      expect(app.env.maybeString('APP_NAME'), 'Starter');
      expect(app.env.maybeString('DB_DATABASE'), ':memory:');
      expect(app.env.maybeString('DB_URL'), '');
      final database = app.config.section<DatabaseConfig>();
      expect(database.defaultConnection, 'sqlite');
      expect(database.connections['sqlite']!.database, ':memory:');
    });

    test('takes another base path', () async {
      final dir = Directory.systemTemp.createTempSync('boot_test_app_');
      addTearDown(() => dir.deleteSync(recursive: true));
      app = await bootTestApp(createApp, basePath: dir.path);
      expect(givenBasePath, dir.path);
      expect(app.basePath, dir.path);
    });
  });
}
