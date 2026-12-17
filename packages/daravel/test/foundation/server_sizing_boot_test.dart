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

Future<Application> booted(
  Map<String, String> env, {
  bool server = false,
}) async {
  final app = Application.configure(basePath: Directory.systemTemp.path)
      .withEnv({
        'APP_ENV': 'testing',
        'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        'DB_CONNECTION': 'pgsql',
        ...env,
      })
      .create();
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
