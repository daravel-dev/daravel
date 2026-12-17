import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What the plan of this machine is, as the boot should find it.
ServerSizing expected({
  String? isolates = 'auto',
  String? pool,
  bool server = true,
  int processes = 1,
  bool sqlite = false,
}) => planServerSizing(
  isolates: isolates,
  pool: pool,
  server: server,
  processes: processes,
  processors: usableProcessors,
  memory: usableMemory,
  budget: isolateRunBudget(),
  sqlite: sqlite,
);

/// Calls of the connection factory of [booted]'s `reporting` connection.
int reportingCalls = 0;

Future<Application> booted(
  Map<String, String> env, {
  bool server = false,
  ApplicationBuilder Function(ApplicationBuilder builder)? configure,
}) async {
  final builder = Application.configure(basePath: Directory.systemTemp.path)
      .withEnv({
        'APP_ENV': 'testing',
        'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        'DB_CONNECTION': 'pgsql',
        ...env,
      });
  final app = (configure?.call(builder) ?? builder).create();
  if (server) {
    app.sizeForServing();
  }
  await app.boot();
  addTearDown(app.shutdown);
  return app;
}

Object? poolOf(Application app, [String connection = 'pgsql']) => app.config
    .section<DatabaseConfig>()
    .connections[connection]!
    .options['pool'];

void main() {
  group('a server:', () {
    test('APP_ISOLATES=auto is the number of the plan, everywhere', () async {
      final app = await booted({'APP_ISOLATES': 'auto'}, server: true);
      final plan = expected();
      expect(app.env.integer('APP_ISOLATES'), plan.isolates);
      expect(app.config.section<HashConfig>().serverIsolates, plan.isolates);
      expect(poolOf(app), plan.pool);
      expect(app.serverSizing?.environment, plan.environment);
    });

    test('auto:1 with an unset pool: 10', () async {
      final app = await booted({'APP_ISOLATES': 'auto:1'}, server: true);
      expect(app.env.integer('APP_ISOLATES'), 1);
      expect(poolOf(app), 10);
    });

    test('the processes share the processors', () async {
      final app = await booted({
        'APP_ISOLATES': 'auto',
        'APP_PROCESSES': '2',
      }, server: true);
      expect(app.env.integer('APP_ISOLATES'), expected(processes: 2).isolates);
    });

    test('a child of the processes counts as many as its parent', () async {
      final app = await booted({
        'APP_ISOLATES': 'auto',
        'APP_PROCESSES': '1',
        'DARAVEL_PROCESS_INDEX': '0',
        'DARAVEL_PROCESS_COUNT': '3',
      }, server: true);
      expect(app.env.integer('APP_ISOLATES'), expected(processes: 3).isolates);
    });

    test('DB_POOL_SIZE=auto with a number of isolates', () async {
      final app = await booted({
        'APP_ISOLATES': '6',
        'DB_POOL_SIZE': 'auto',
      }, server: true);
      expect(poolOf(app), 6);
      expect(app.env.integer('APP_ISOLATES'), 6);
    });

    test('a number in DB_POOL_SIZE is kept', () async {
      final app = await booted({
        'APP_ISOLATES': 'auto',
        'DB_POOL_SIZE': '4',
      }, server: true);
      expect(poolOf(app), 4);
    });

    test('the pool of DB_URL wins', () async {
      final app = await booted({
        'APP_ISOLATES': 'auto',
        'DB_URL': 'postgres://app@db:5432/app?pool=3',
      }, server: true);
      expect(poolOf(app), 3);
    });

    test('SQLite, also from DB_URL: one isolate', () async {
      final file = '${Directory.systemTemp.path}/sizing.sqlite';
      var app = await booted({
        'APP_ISOLATES': 'auto',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': file,
      }, server: true);
      expect(app.env.integer('APP_ISOLATES'), 1);
      app = await booted({
        'APP_ISOLATES': 'auto',
        'DB_URL': 'sqlite:$file',
      }, server: true);
      expect(app.env.integer('APP_ISOLATES'), 1);
    });

    test('DB_URL of PostgreSQL on the default sqlite connection gets the '
        'pool', () async {
      var app = await booted({
        'DB_CONNECTION': 'sqlite',
        'DB_URL': 'postgres://app@db:5432/app',
        'DB_POOL_SIZE': '4',
      }, server: true);
      expect(poolOf(app, 'sqlite'), 4);
      app = await booted({
        'DB_CONNECTION': 'sqlite',
        'DB_URL': 'postgres://app@db:5432/app',
        'APP_ISOLATES': '6',
        'DB_POOL_SIZE': 'auto',
      }, server: true);
      expect(poolOf(app, 'sqlite'), 6);
    });

    test('DB_POOL_SIZE=auto with SQLite sizes the other connections', () async {
      final app = await booted({
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': '${Directory.systemTemp.path}/sizing.sqlite',
        'APP_ISOLATES': '6',
        'DB_POOL_SIZE': 'auto',
      }, server: true);
      expect(poolOf(app), 6);
    });

    test('a connection factory runs once and sees numbers', () async {
      reportingCalls = 0;
      final app = await booted(
        {'APP_ISOLATES': 'auto:3', 'DB_POOL_SIZE': 'auto'},
        server: true,
        configure: (builder) =>
            builder.withDatabaseConnection('reporting', (env) {
              reportingCalls++;
              return ConnectionConfig(
                driver: 'pgsql',
                database: 'reports',
                options: {
                  'pool': env.integer('APP_ISOLATES', 1),
                  'size': env.integer('DB_POOL_SIZE', 10),
                },
              );
            }),
      );
      expect(reportingCalls, 1);
      final plan = expected(isolates: 'auto:3', pool: 'auto');
      expect(poolOf(app, 'reporting'), plan.isolates);
      expect(
        app.config
            .section<DatabaseConfig>()
            .connections['reporting']!
            .options['size'],
        plan.pool,
      );
    });

    test('a default connection of SQLite that only the configuration '
        'shows is refused rather than run by several isolates', () async {
      await expectLater(
        booted(
          {'APP_ISOLATES': 'auto', 'DB_CONNECTION': 'local'},
          server: true,
          configure: (builder) => builder.withDatabaseConnection(
            'local',
            (env) => const ConnectionConfig(driver: 'sqlite', database: 'x.db'),
          ),
        ),
        throwsA(
          isA<ConfigException>().having(
            (error) => error.message,
            'message',
            contains('APP_ISOLATES'),
          ),
        ),
      );
    }, skip: expected().isolates == 1 ? 'one isolate here anyway' : false);

    test('a child of the processes takes what its parent handed, over '
        'withEnv', () async {
      final app = await booted({
        'APP_ISOLATES': 'auto',
        'DB_POOL_SIZE': '',
        'DARAVEL_PROCESS_INDEX': '1',
        'DARAVEL_PROCESS_COUNT': '2',
        'DARAVEL_PROCESS_OVERRIDES': '{"APP_ISOLATES":"3","DB_POOL_SIZE":"7"}',
      }, server: true);
      expect(app.env.integer('APP_ISOLATES'), 3);
      expect(poolOf(app), 7);
      expect(app.serverSizing, isNull);
    });

    test('what a parent hands is not read outside a child', () async {
      final app = await booted({
        'APP_ISOLATES': '2',
        'DARAVEL_PROCESS_OVERRIDES': '{"APP_ISOLATES":"3"}',
      }, server: true);
      expect(app.env.integer('APP_ISOLATES'), 2);
    });

    test('a parent\'s values that cannot be read are refused', () async {
      await expectLater(
        booted({
          'DARAVEL_PROCESS_INDEX': '0',
          'DARAVEL_PROCESS_OVERRIDES': '{"APP_ISOLATES":3}',
        }, server: true),
        throwsA(isA<ConfigException>()),
      );
    });

    test('nothing auto: no plan', () async {
      final app = await booted({'APP_ISOLATES': '3'}, server: true);
      expect(app.serverSizing, isNull);
      expect(poolOf(app), 10);
    });
  });

  group('a command:', () {
    test('APP_ISOLATES=auto is a number, the pool stays 10', () async {
      final app = await booted({'APP_ISOLATES': 'auto'});
      expect(app.env.integer('APP_ISOLATES'), expected(server: false).isolates);
      expect(poolOf(app), 10);
    });

    test('DB_POOL_SIZE=auto is 10', () async {
      final app = await booted({'DB_POOL_SIZE': 'auto'});
      expect(poolOf(app), 10);
      expect(app.env.integer('DB_POOL_SIZE'), 10);
    });
  });

  test('auto:0 is refused at boot', () async {
    await expectLater(
      booted({'APP_ISOLATES': 'auto:0'}),
      throwsA(isA<EnvException>()),
    );
  });

  for (final pool in ['abc', '0', '-2', '1.5']) {
    test('a pool of "$pool" in DB_URL is refused at boot', () async {
      await expectLater(
        booted({'DB_URL': 'postgres://app@db:5432/app?pool=$pool'}),
        throwsA(isA<ConfigException>()),
      );
    });
  }

  test('a pool another driver reads its own way is not checked', () async {
    final app = await booted(
      {'DB_CONNECTION': 'custom'},
      configure: (builder) => builder.withDatabaseConnection(
        'custom',
        (env) => const ConnectionConfig(
          driver: 'custom',
          database: 'x',
          options: {'pool': false},
        ),
      ),
    );
    expect(poolOf(app, 'custom'), false);
  });

  test('a null pool is the driver default', () async {
    final app = await booted(
      {'DB_CONNECTION': 'nopool'},
      configure: (builder) => builder.withDatabaseConnection(
        'nopool',
        (env) => const ConnectionConfig(
          driver: 'pgsql',
          database: 'x',
          options: {'pool': null},
        ),
      ),
    );
    expect(poolOf(app, 'nopool'), isNull);
  });

  test('the pool option of any connection, read by the drivers', () {
    expect(DatabaseConfig.poolSizeOption(4, connection: 'pgsql'), 4);
    expect(DatabaseConfig.poolSizeOption(null, connection: 'pgsql'), isNull);
    for (final value in <Object>['abc', 0, -1, 1.5, '4']) {
      expect(
        () => DatabaseConfig.poolSizeOption(value, connection: 'reporting'),
        throwsA(
          isA<ConfigException>().having(
            (error) => error.message,
            'message',
            contains('reporting'),
          ),
        ),
        reason: '$value',
      );
    }
  });

  test('DB_POOL_SIZE=0 is refused at boot', () async {
    await expectLater(
      booted({'DB_POOL_SIZE': '0'}),
      throwsA(isA<ConfigException>()),
    );
  });

  test('sizeForServing after boot is a StateError', () async {
    final app = await booted(const {});
    expect(app.sizeForServing, throwsStateError);
  });
}
