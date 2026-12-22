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
  bool sharedCache = true,
  bool sharedFeatures = true,
  ApplicationBuilder Function(ApplicationBuilder builder)? configure,
}) async {
  final builder = Application.configure(basePath: Directory.systemTemp.path)
      .withEnv({
        'APP_ENV': 'testing',
        'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        'DB_CONNECTION': 'pgsql',
        // Shared by the isolates: auto is not held to 1 for it.
        if (sharedCache) 'CACHE_STORE': 'process',
        // APP_ENV=testing defaults to the array store, kept in each
        // isolate.
        if (sharedFeatures) 'PENNANT_STORE': 'database',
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
      expect(app.serverSizing!.poolSized, isFalse);
      expect(app.env.maybeString('DB_POOL_SIZE'), isNull);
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

    test('a default connection of SQLite that only the configuration shows: '
        'held to one isolate after boot, not refused', () async {
      final app = await booted(
        {'APP_ISOLATES': 'auto', 'DB_CONNECTION': 'local'},
        server: true,
        configure: (builder) => builder.withDatabaseConnection(
          'local',
          (env) => const ConnectionConfig(driver: 'sqlite', database: 'x.db'),
        ),
      );
      final planned = _envIsolates()!;
      expect(app.env.integer('APP_ISOLATES'), planned);
      expect(app.holdForIsolateState(), ['DB_CONNECTION=local']);
      final held = app.serverSizing!;
      expect(held.isolates, 1);
      expect(held.heldBy, SizingLimit.sqlite);
      expect(held.sizedFor, planned);
      expect(
        app.describeServerSizing(),
        startsWith(
          'APP_ISOLATES=auto: 1 HTTP isolate (SQLite: one isolate writes; '
          'seen once booted, so the database pool and hashing were sized '
          'for $planned).',
        ),
      );
    }, skip: _envIsolates() == 1 ? 'auto is one isolate here anyway' : null);

    test('so is one of withConfig, in memory: the server serves one '
        'isolate', () async {
      final app = await booted(
        {'APP_ISOLATES': 'auto', 'DB_CONNECTION': 'pgsql'},
        server: true,
        configure: (builder) => builder.withConfig<DatabaseConfig>(
          (env) => const DatabaseConfig(
            defaultConnection: 'tenant',
            connections: {
              'tenant': ConnectionConfig(
                driver: 'sqlite',
                database: ':memory:',
              ),
            },
          ),
        ),
      );
      expect(app.holdForIsolateState(), ['DB_CONNECTION=tenant']);
      expect(app.serverSizing!.isolates, 1);
    }, skip: _envIsolates() == 1 ? 'auto is one isolate here anyway' : null);

    test(
      'a number of isolates with SQLite in memory is still refused',
      () async {
        final app = await booted(
          {'APP_ISOLATES': '3', 'DB_CONNECTION': 'tenant'},
          server: true,
          configure: (builder) => builder.withDatabaseConnection(
            'tenant',
            (env) =>
                const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          ),
        );
        expect(app.holdForIsolateState(), isEmpty);
        await expectLater(
          app.serve(options: const ServeOptions(port: 0, isolates: 3)),
          throwsA(
            isA<ConfigException>().having(
              (error) => error.message,
              'message',
              contains('in-memory SQLite'),
            ),
          ),
        );
      },
    );

    group('a child of the processes:', () {
      /// The environment of the process, as its parent starts it.
      void startedWith(Map<String, String> environment) {
        Application.processEnvironment = () => environment;
        addTearDown(
          () => Application.processEnvironment = () => Platform.environment,
        );
      }

      test('takes what its parent handed, over withEnv', () async {
        startedWith({
          'DARAVEL_PROCESS_INDEX': '1',
          'DARAVEL_PROCESS_OVERRIDES':
              '{"APP_ISOLATES":"3","DB_POOL_SIZE":"7"}',
        });
        final app = await booted({
          'APP_ISOLATES': 'auto',
          'DB_POOL_SIZE': '',
          'DARAVEL_PROCESS_OVERRIDES': '',
        }, server: true);
        expect(app.env.integer('APP_ISOLATES'), 3);
        expect(poolOf(app), 7);
        expect(app.serverSizing, isNull);
      });

      test('a parent hands what its own options hold', () async {
        startedWith({
          'DARAVEL_PROCESS_INDEX': '1',
          'DARAVEL_PROCESS_OVERRIDES':
              '{"APP_ISOLATES":"0",'
              '"HTTP_MAX_CONCURRENCY":"auto:2-64",'
              '"SERVER_EMBED_WORKERS":"horizon,ticker"}',
        });
        // A queue worker of Horizon in a child boots an application that
        // registers no embedded workers: it runs none.
        final app = await booted(const {});
        expect(app.env.integer('APP_ISOLATES'), 0);
        expect(app.env.maybeString('SERVER_EMBED_WORKERS'), 'horizon,ticker');
      });

      test('the queue workers a parent runs are handed (#493)', () async {
        startedWith({
          'DARAVEL_PROCESS_INDEX': '1',
          'DARAVEL_PROCESS_OVERRIDES':
              '{"SERVER_EMBED_QUEUE":"true",'
              '"SERVER_EMBED_QUEUE_WORKERS":"webhooks,messages;media*2"}',
        });
        final app = await booted(const {});
        expect(
          ServeOptions.fromEnv(app.env).embedQueueWorkers.join(';'),
          'webhooks,messages;media*2',
        );
      });

      test('large concurrency bounds a parent can write are read', () async {
        startedWith({
          'DARAVEL_PROCESS_INDEX': '1',
          'DARAVEL_PROCESS_OVERRIDES':
              '{"HTTP_MAX_CONCURRENCY":"auto:1-1000000000"}',
        });
        final app = await booted(const {});
        expect(
          app.env.maybeString('HTTP_MAX_CONCURRENCY'),
          'auto:1-1000000000',
        );
      });

      test('concurrency bounds a parent never writes are refused without '
          'them', () async {
        startedWith({
          'DARAVEL_PROCESS_INDEX': '1',
          'DARAVEL_PROCESS_OVERRIDES':
              '{"HTTP_MAX_CONCURRENCY":"auto:123456-1"}',
        });
        await expectLater(
          booted(const {}),
          throwsA(
            isA<ConfigException>().having(
              (error) => error.message,
              'message',
              allOf(
                contains('HTTP_MAX_CONCURRENCY'),
                isNot(contains('123456')),
              ),
            ),
          ),
        );
      });

      test('what withEnv or .env names is not what a parent handed', () async {
        final app = await booted({
          'APP_ISOLATES': '2',
          'DARAVEL_PROCESS_INDEX': '0',
          'DARAVEL_PROCESS_OVERRIDES': '{"APP_ISOLATES":"3"}',
        }, server: true);
        expect(app.env.integer('APP_ISOLATES'), 2);
      });

      test('what a parent hands is not read outside a child', () async {
        startedWith({'DARAVEL_PROCESS_OVERRIDES': '{"APP_ISOLATES":"3"}'});
        final app = await booted({'APP_ISOLATES': '2'}, server: true);
        expect(app.env.integer('APP_ISOLATES'), 2);
      });

      for (final json in [
        '{"APP_ISOLATES":3}',
        '[1]',
        '{"APP_ISOLATES":',
        '{"APP_ENV":"testing","DB_PASSWORD":"secret"}',
        '{"DB_POOL_SIZE":"secret"}',
        '{"APP_ISOLATES":"auto:secret"}',
        '{"SERVER_EMBED_WORKERS":"Secret Worker"}',
        '{"HTTP_MAX_CONCURRENCY":"auto:0-10"}',
        '{"SERVER_EMBED_QUEUE":"secret"}',
        '{"SERVER_EMBED_QUEUE_WORKERS":"media\\nsecret"}',
      ]) {
        test('$json is refused, without its values', () async {
          startedWith({
            'DARAVEL_PROCESS_INDEX': '0',
            'DARAVEL_PROCESS_OVERRIDES': json,
          });
          await expectLater(
            booted(const {}, server: true),
            throwsA(
              isA<ConfigException>().having(
                (error) => error.message,
                'message',
                allOf(isNot(contains('secret')), isNot(contains('testing'))),
              ),
            ),
          );
        });
      }
    });

    test('SQLite that withDatabaseConnection only sets up otherwise: one '
        'isolate, not refused', () async {
      final app = await booted(
        {'DB_CONNECTION': 'sqlite', 'APP_ISOLATES': 'auto'},
        server: true,
        configure: (builder) => builder.withDatabaseConnection(
          'sqlite',
          (env) => const ConnectionConfig(driver: 'sqlite', database: 'x.db'),
        ),
      );
      expect(app.env.integer('APP_ISOLATES'), 1);
    });

    test('a default connection with a pool where DB_* named SQLite: one '
        'isolate, its pool, and the start line says what it opens', () async {
      final app = await booted(
        {
          'DB_CONNECTION': 'sqlite',
          'APP_ISOLATES': 'auto',
          'APP_PROCESSES': '6',
        },
        server: true,
        configure: (builder) => builder.withConfig<DatabaseConfig>(
          (env) => DatabaseConfig(
            defaultConnection: 'reporting',
            connections: {
              'reporting': ConnectionConfig(
                driver: 'pgsql',
                database: 'reports',
                options: {'pool': env.integer('DB_POOL_SIZE', 10)},
              ),
            },
          ),
        ),
      );
      expect(app.env.integer('APP_ISOLATES'), 1);
      expect(poolOf(app, 'reporting'), 10);
      expect(
        app.describeServerSizing(),
        endsWith(
          'The default connection opens 10 each (its own pool), 60 '
          "connections at most; check the database's max_connections.",
        ),
      );
    });

    test('a pool in DB_URL holds DB_POOL_SIZE=auto at 10, whatever builds the '
        'default connection', () async {
      final app = await booted(
        {
          'DB_CONNECTION': 'pgsql',
          'DB_URL': 'postgres://u@db/main?pool=3',
          'APP_ISOLATES': '6',
          'DB_POOL_SIZE': 'auto',
        },
        server: true,
        configure: (builder) => builder.withConfig<DatabaseConfig>(
          (env) => DatabaseConfig(
            defaultConnection: 'reporting',
            connections: {
              'reporting': ConnectionConfig(
                driver: 'pgsql',
                database: 'reports',
                options: {'pool': env.integer('DB_POOL_SIZE', 10)},
              ),
            },
          ),
        ),
      );
      expect(poolOf(app, 'reporting'), 10);
      expect(app.serverSizing!.poolSized, isFalse);
    });

    test('so does a connection of withDatabaseConnection', () async {
      final app = await booted(
        {
          'DB_CONNECTION': 'reporting',
          'DB_URL': 'postgres://u@db/main?pool=3',
          'APP_ISOLATES': '6',
          'DB_POOL_SIZE': 'auto',
        },
        server: true,
        configure: (builder) => builder.withDatabaseConnection(
          'reporting',
          (env) => ConnectionConfig(
            driver: 'pgsql',
            database: 'reports',
            options: {'pool': env.integer('DB_POOL_SIZE', 10)},
          ),
        ),
      );
      expect(poolOf(app, 'reporting'), 10);
    });

    test('a hashing configuration of withConfig is not seen: the isolates are '
        'those of the environment', () async {
      final app = await booted(
        {'DB_CONNECTION': 'pgsql', 'APP_ISOLATES': 'auto'},
        server: true,
        configure: (builder) => builder.withConfig<HashConfig>(
          (env) => const HashConfig(concurrency: 8),
        ),
      );
      expect(
        app.env.integer('APP_ISOLATES'),
        planServerSizing(
          isolates: 'auto',
          pool: null,
          server: true,
          processors: usableProcessors,
          memory: usableMemory,
          budget: isolateRunBudget(),
        ).isolates,
      );
    });

    test('a builder connection of SQLite with one isolate anyway is not '
        'refused', () async {
      final app = await booted(
        {'APP_ISOLATES': 'auto:1', 'DB_CONNECTION': 'local'},
        server: true,
        configure: (builder) => builder.withDatabaseConnection(
          'local',
          (env) => const ConnectionConfig(driver: 'sqlite', database: 'x.db'),
        ),
      );
      expect(app.env.integer('APP_ISOLATES'), 1);
    });

    test('the start line has the pool the default connection opens', () async {
      final app = await booted(
        {'APP_ISOLATES': '6', 'DB_POOL_SIZE': 'auto'},
        server: true,
        configure: (builder) => builder.withDatabaseConnection(
          'pgsql',
          (env) => const ConnectionConfig(
            driver: 'pgsql',
            database: 'app',
            options: {'pool': 20},
          ),
        ),
      );
      expect(
        app.describeServerSizing(),
        'DB_POOL_SIZE=auto: 6 each for 6 HTTP isolates, 36 connections at '
        'most. The default connection opens 20 each (its own pool), 120 '
        "connections at most; check the database's max_connections.",
      );
    });

    test('DB_URL of another driver gets no pool', () async {
      final app = await booted({
        'DB_CONNECTION': 'sqlite',
        'DB_URL': 'custom://host/app',
      });
      expect(
        app.config.section<DatabaseConfig>().connections['sqlite']!.options,
        isNot(contains('pool')),
      );
    });

    test('the VM flags of the server it sizes for', () async {
      final app =
          Application.configure(basePath: Directory.systemTemp.path).withEnv({
              'APP_ENV': 'testing',
              'DB_CONNECTION': 'pgsql',
              'APP_ISOLATES': 'auto',
              'HASH_CONCURRENCY': '1',
            }).create()
            ..sizeForServing(vmArguments: const ['--new_gen_semi_max_size=8']);
      await app.boot();
      addTearDown(app.shutdown);
      // (4 - 1) ~/ 2
      expect(app.env.integer('APP_ISOLATES'), 1);
    }, skip: _envIsolates() == 1 ? 'one isolate without the flags too' : null);

    test('nothing auto: no plan', () async {
      final app = await booted({'APP_ISOLATES': '3'}, server: true);
      expect(app.serverSizing, isNull);
      expect(poolOf(app), 10);
    });

    group('APP_ISOLATES unset is auto:', () {
      for (final value in [null, '']) {
        test('"$value"', () async {
          final app = await booted({'APP_ISOLATES': ?value}, server: true);
          final plan = expected(isolates: value);
          expect(app.env.integer('APP_ISOLATES'), plan.isolates);
          expect(app.env.integer('APP_ISOLATES'), _envIsolates());
          expect(poolOf(app), plan.pool);
          expect(app.serverSizing?.isolatesByDefault, isTrue);
          expect(
            app.describeServerSizing(),
            startsWith('APP_ISOLATES=auto (the default): '),
          );
        });
      }

      test('APP_ISOLATES=1 is the opt-out', () async {
        final app = await booted({'APP_ISOLATES': '1'}, server: true);
        expect(app.env.integer('APP_ISOLATES'), 1);
        expect(app.serverSizing, isNull);
        expect(poolOf(app), 10);
      });

      test('a command leaves it unset', () async {
        final app = await booted(const {});
        expect(app.env.maybeString('APP_ISOLATES'), isNull);
        expect(app.serverSizing, isNull);
        expect(app.config.section<HashConfig>().serverIsolates, 1);
      });
    });

    group('held to 1 by state kept in each isolate, written or by '
        'default:', () {
      for (final (env, setting) in [
        (const {'CACHE_STORE': 'memory'}, 'CACHE_STORE=memory'),
        (const {'CACHE_STORE': 'array'}, 'CACHE_STORE=memory'),
        (const {'CACHE_LIMITER': 'memory'}, 'CACHE_LIMITER=memory'),
        (const {'CACHE_LIMITER': 'array'}, 'CACHE_LIMITER=array'),
        (const {'QUEUE_CONNECTION': 'memory'}, 'QUEUE_CONNECTION=memory'),
        (
          const {'QUEUE_UNIQUE_LOCK_STORE': 'memory'},
          'QUEUE_UNIQUE_LOCK_STORE=memory',
        ),
      ]) {
        for (final isolates in [null, 'auto']) {
          test('$setting, APP_ISOLATES=${isolates ?? 'unset'}', () async {
            final app = await booted({
              ...env,
              'APP_ISOLATES': ?isolates,
            }, server: true);
            expect(app.env.integer('APP_ISOLATES'), 1);
            expect(app.serverSizing!.heldBy, SizingLimit.isolateState);
            expect(app.serverSizing!.isolateState, [setting]);
            expect(
              app.describeServerSizing(),
              contains(
                '1 HTTP isolate ($setting keeps its state in each '
                'isolate)',
              ),
            );
          });
        }
      }

      test('CACHE_STORE unset is the process store: not held', () async {
        final app = await booted(const {}, server: true, sharedCache: false);
        expect(app.config.section<CacheConfig>().defaultStore, 'process');
        expect(app.env.integer('APP_ISOLATES'), _envIsolates());
        expect(app.serverSizing!.isolateState, isEmpty);
      });

      test('not for a number: the server warns or refuses as before', () async {
        final app = await booted({
          'APP_ISOLATES': '3',
          'CACHE_STORE': 'memory',
        }, server: true);
        expect(app.env.integer('APP_ISOLATES'), 3);
      });

      test('not for stores shared by the isolates', () async {
        final app = await booted({
          'CACHE_STORE': 'file',
          'CACHE_LIMITER': 'process',
          'QUEUE_CONNECTION': 'sync',
          'QUEUE_UNIQUE_LOCK_STORE': 'process',
        }, server: true);
        expect(app.env.integer('APP_ISOLATES'), _envIsolates());
      });

      test('a store of withCacheStore named memory is not the memory '
          'store', () async {
        final app = await booted(
          {'CACHE_STORE': 'memory'},
          server: true,
          configure: (builder) => builder.withCacheStore(
            'memory',
            (c) => FileStore(Directory.systemTemp.path),
          ),
        );
        expect(app.env.integer('APP_ISOLATES'), _envIsolates());
        expect(app.isolateScopedSettings(), isEmpty);
      });

      test('a store of one isolate that only the booted application shows: '
          'held after boot, without booting again, and the line says what '
          'was sized for more', () async {
        var registered = 0;
        final app = await booted(
          {'CACHE_STORE': 'local'},
          server: true,
          configure: (builder) => builder
              .withCacheStore('local', (c) => MemoryStore())
              .withProviders([_Counting(() => registered++)]),
        );
        final planned = _envIsolates()!;
        expect(app.env.integer('APP_ISOLATES'), planned);
        expect(app.holdForIsolateState(), ['CACHE_STORE=local']);
        expect(registered, 1);
        final held = app.serverSizing!;
        expect(held.isolates, 1);
        expect(held.heldBy, SizingLimit.isolateState);
        expect(held.sizedFor, planned);
        expect(held.environment['APP_ISOLATES'], '1');
        expect(
          app.describeServerSizing(),
          'APP_ISOLATES=auto (the default): 1 HTTP isolate (CACHE_STORE=local '
          'keeps its state in each isolate; seen once booted, so the '
          'database pool and hashing were sized for $planned). Database '
          'pool: ${expected(isolates: null).pool} each, '
          '${expected(isolates: null).pool} connections at most.',
        );
        // Once.
        expect(app.holdForIsolateState(), isEmpty);
      }, skip: _envIsolates() == 1 ? 'auto is one isolate here anyway' : null);

      test('nothing to hold after boot: the plan stays', () async {
        final app = await booted(const {}, server: true);
        final plan = app.serverSizing;
        expect(app.holdForIsolateState(), isEmpty);
        expect(app.serverSizing, same(plan));
        final number = await booted(
          {'APP_ISOLATES': '3', 'CACHE_STORE': 'local'},
          server: true,
          configure: (builder) =>
              builder.withCacheStore('local', (c) => MemoryStore()),
        );
        expect(number.holdForIsolateState(), isEmpty);
        expect(number.serverSizing, isNull);
      });

      test('a queue connection of one isolate that only the booted '
          'application shows is named', () async {
        final app = await booted(
          {'QUEUE_CONNECTION': 'local', 'QUEUE_UNIQUE_LOCK_STORE': 'near'},
          server: true,
          configure: (builder) => builder
              .withQueueDriver('local', (c) => MemoryQueue())
              .withCacheStore('near', (c) => MemoryStore()),
        );
        expect(app.isolateScopedSettings(), [
          'QUEUE_CONNECTION=local',
          'QUEUE_UNIQUE_LOCK_STORE=near',
        ]);
      });

      test('a cache store whose locks only are kept in each isolate, for the '
          'unique-job and scheduler locks: named, and a number is '
          'refused', () async {
        ApplicationBuilder sharedValuesLocalLocks(ApplicationBuilder builder) =>
            builder.withBindings(
              (c) => c.make<CacheManager>().extend(
                'shared',
                () => FileStore(Directory.systemTemp.path),
                lockStore: MemoryStore(),
              ),
            );
        final app = await booted(
          {'QUEUE_UNIQUE_LOCK_STORE': 'shared'},
          server: true,
          configure: sharedValuesLocalLocks,
        );
        expect(app.isolateScopedSettings(), ['QUEUE_UNIQUE_LOCK_STORE=shared']);
        final number = await booted(
          {'QUEUE_UNIQUE_LOCK_STORE': 'shared', 'APP_ISOLATES': '3'},
          server: true,
          configure: sharedValuesLocalLocks,
        );
        await expectLater(
          number.serve(options: const ServeOptions(port: 0, isolates: 3)),
          throwsA(
            isA<ConfigException>().having(
              (error) => error.message,
              'message',
              contains('QUEUE_UNIQUE_LOCK_STORE=shared'),
            ),
          ),
        );
      });

      group('PENNANT_STORE=array:', () {
        for (final (name, env) in [
          ('set', const {'PENNANT_STORE': 'array'}),
          ('the default with APP_ENV=testing', const <String, String>{}),
        ]) {
          test(name, () async {
            final app = await booted(env, server: true, sharedFeatures: false);
            expect(app.env.integer('APP_ISOLATES'), 1);
            expect(app.serverSizing!.isolateState, ['PENNANT_STORE=array']);
          });
        }

        test('the database store is shared', () async {
          final app = await booted(
            const {'PENNANT_STORE': 'database'},
            server: true,
            sharedFeatures: false,
          );
          expect(app.env.integer('APP_ISOLATES'), _envIsolates());
        });

        test('a number of isolates: the advice', () async {
          final app = await booted(
            const {'APP_ISOLATES': '3', 'PENNANT_STORE': 'array'},
            server: true,
            sharedFeatures: false,
          );
          final advice = app.isolateLocalState(3).single;
          expect(advice.setting, 'PENNANT_STORE=array');
          expect(advice.advice, startsWith('With 3 HTTP isolates, '));
        });
      });

      group('state a package keeps in each isolate (withIsolateState):', () {
        IsolateStateCheck check({required bool beforeBoot}) =>
            (query) => [
              if (beforeBoot || query.app != null)
                if (query.env.maybeString('WIDGET_STORE') == 'local' ||
                    query.cacheStoreScope(
                          query.env.maybeString('WIDGET_CACHE'),
                        ) ==
                        StateScope.isolate)
                  (
                    setting: 'WIDGET_STORE=local',
                    advice: 'WIDGET_STORE=local keeps widgets in each isolate.',
                    scope: StateScope.isolate,
                  ),
            ];

        test('seen in the environment: held before boot', () async {
          final app = await booted(
            const {'WIDGET_STORE': 'local'},
            server: true,
            configure: (builder) =>
                builder.withIsolateState(check(beforeBoot: true)),
          );
          expect(app.env.integer('APP_ISOLATES'), 1);
          expect(app.serverSizing!.isolateState, ['WIDGET_STORE=local']);
        });

        test('a built-in store of one isolate it names, before boot', () async {
          final app = await booted(
            const {'WIDGET_CACHE': 'array'},
            server: true,
            configure: (builder) =>
                builder.withIsolateState(check(beforeBoot: true)),
          );
          expect(app.env.integer('APP_ISOLATES'), 1);
        });

        test('seen once booted: held after boot', () async {
          final app = await booted(
            const {'WIDGET_STORE': 'local'},
            server: true,
            configure: (builder) =>
                builder.withIsolateState(check(beforeBoot: false)),
          );
          expect(app.env.integer('APP_ISOLATES'), _envIsolates());
          expect(app.holdForIsolateState(), ['WIDGET_STORE=local']);
          expect(app.serverSizing!.isolates, 1);
        }, skip: _envIsolates() == 1 ? 'one isolate here anyway' : null);

        test('a store of withCacheStore it names, once booted', () async {
          final app = await booted(
            const {'WIDGET_CACHE': 'near'},
            server: true,
            configure: (builder) => builder
                .withCacheStore('near', (c) => MemoryStore())
                .withIsolateState(check(beforeBoot: true)),
          );
          expect(app.env.integer('APP_ISOLATES'), _envIsolates());
          expect(app.isolateScopedSettings(), ['WIDGET_STORE=local']);
        });

        test('a number of isolates: the same advice as the cache', () async {
          final app = await booted(
            const {'APP_ISOLATES': '3', 'WIDGET_STORE': 'local'},
            server: true,
            configure: (builder) =>
                builder.withIsolateState(check(beforeBoot: true)),
          );
          expect(app.serverSizing, isNull);
          expect(app.isolateLocalState(3), [
            (
              setting: 'WIDGET_STORE=local',
              advice:
                  'With 3 HTTP isolates, WIDGET_STORE=local keeps widgets in '
                  'each isolate.',
              scope: StateScope.isolate,
            ),
          ]);
          expect(app.isolateLocalState(1), isEmpty);
        });

        test('a check that throws holds the server and names itself, with '
            'what it threw', () async {
          final app = await booted(
            const {},
            server: true,
            configure: (builder) => builder.withIsolateState(
              (query) => [
                (
                  setting: 'WIDGET_STORE=local',
                  advice: 'kept',
                  scope: StateScope.isolate,
                ),
                throw StateError('no'),
              ],
              settings: const ['WIDGET_STORE'],
            ),
          );
          expect(app.env.integer('APP_ISOLATES'), 1);
          const named =
              'withIsolateState check for WIDGET_STORE (threw Bad '
              'state: no)';
          expect(app.serverSizing!.isolateState, [named]);
          final number = await booted(
            const {'APP_ISOLATES': '3'},
            configure: (builder) =>
                builder.withIsolateState((query) => throw StateError('no')),
          );
          expect(
            number.isolateLocalState(3).single.advice,
            contains('withIsolateState check #1 threw Bad state: no'),
          );
        });

        test('before boot, the scope of the built-in stores', () async {
          Map<String?, StateScope?>? seen;
          IsolateStateCheck record(List<String?> stores) => (query) {
            if (query.app == null) {
              seen = {
                for (final store in stores) store: query.cacheStoreScope(store),
              };
            }
            return const [];
          };
          const stores = ['memory', 'array', 'process', 'database', null];
          await booted(
            const {'CACHE_STORE': 'database'},
            server: true,
            configure: (builder) => builder.withIsolateState(record(stores)),
          );
          expect(seen, {
            'memory': StateScope.isolate,
            'array': StateScope.isolate,
            'process': StateScope.process,
            'database': null,
            null: null,
          });
          await booted(
            const {},
            server: true,
            configure: (builder) => builder
                .withCacheStore('process', (c) => MemoryStore())
                .withIsolateState(record(const ['process'])),
          );
          expect(seen, {'process': null}, reason: 'a store of withCacheStore');
        });

        test('a number of isolates with DB_POOL_SIZE=auto: not asked before '
            'boot', () async {
          var asked = 0;
          final app = await booted(
            const {'APP_ISOLATES': '3', 'DB_POOL_SIZE': 'auto'},
            server: true,
            configure: (builder) => builder.withIsolateState((query) {
              asked++;
              return const [];
            }),
          );
          expect(app.serverSizing, isNotNull, reason: 'the pool is sized');
          expect(asked, 0);
        });

        test(
          'state of each process: not held, told to several processes',
          () async {
            final app = await booted(
              const {'WIDGET_STORE': 'shared-memory'},
              server: true,
              configure: (builder) => builder.withIsolateState(
                (query) => [
                  (
                    setting: 'WIDGET_STORE=shared-memory',
                    advice:
                        'WIDGET_STORE=shared-memory keeps widgets in each '
                        'process.',
                    scope: StateScope.process,
                  ),
                ],
              ),
            );
            expect(app.env.integer('APP_ISOLATES'), _envIsolates());
            expect(app.isolateScopedSettings(), isEmpty);
            expect(app.isolateLocalState(3), isEmpty);
            expect(app.processLocalState(1), isEmpty);
            expect(app.processLocalState(2), [
              (
                setting: 'WIDGET_STORE=shared-memory',
                advice:
                    'With 2 processes, WIDGET_STORE=shared-memory keeps '
                    'widgets in each process.',
                scope: StateScope.process,
              ),
            ]);
          },
        );
      });

      group('sessions and MCP sessions of a package that registers no '
          'check (older than this core):', () {
        for (final (env, setting) in [
          (const {'SESSION_DRIVER': 'array'}, 'SESSION_DRIVER=array'),
          (
            const {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'memory'},
            'SESSION_STORE=memory',
          ),
          (const {'MCP_SESSION_STORE': 'array'}, 'MCP_SESSION_STORE=array'),
        ]) {
          test('$setting: held before boot', () async {
            final app = await booted(env, server: true);
            expect(app.env.integer('APP_ISOLATES'), 1);
            expect(app.serverSizing!.isolateState, [setting]);
          });
        }

        test('SESSION_DRIVER=cache on CACHE_STORE=memory', () async {
          final app = await booted(const {
            'SESSION_DRIVER': 'cache',
            'CACHE_STORE': 'memory',
          }, server: true);
          expect(app.serverSizing!.isolateState, [
            'CACHE_STORE=memory',
            'SESSION_DRIVER=cache',
          ]);
        });

        test('shared stores and unset settings: not held', () async {
          for (final env in [
            const <String, String>{},
            const {'SESSION_DRIVER': 'cache'},
            const {'SESSION_DRIVER': 'database'},
            const {'MCP_SESSION_STORE': 'process'},
          ]) {
            final app = await booted(env, server: true);
            expect(
              app.env.integer('APP_ISOLATES'),
              _envIsolates(),
              reason: '$env',
            );
          }
        });

        test('the process store: told to several processes', () async {
          final app = await booted(const {
            'SESSION_DRIVER': 'cache',
            'SESSION_STORE': 'process',
          }, server: true);
          expect(
            [for (final kept in app.processLocalState(2)) kept.setting],
            ['SESSION_STORE=process'],
          );
        });

        test('a check that answers for the setting wins', () async {
          final app = await booted(
            const {'SESSION_DRIVER': 'array'},
            server: true,
            configure: (builder) => builder.withIsolateState(
              (query) => const [],
              settings: const ['SESSION_DRIVER', 'SESSION_STORE'],
            ),
          );
          expect(app.env.integer('APP_ISOLATES'), _envIsolates());
          expect(app.isolateScopedSettings(), isEmpty);
        });
      });

      test('holdForIsolateState before boot is a StateError', () {
        final app = Application.configure(basePath: Directory.systemTemp.path)
            .create();
        expect(app.holdForIsolateState, throwsStateError);
      });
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

  test('a PostgreSQL default connection under another name of the driver '
      'is checked', () async {
    await expectLater(
      booted(
        {'DB_CONNECTION': 'alias'},
        configure: (builder) => builder.withDatabaseConnection(
          'alias',
          (env) => const ConnectionConfig(
            driver: 'postgresql',
            database: 'x',
            options: {'pool': 0},
          ),
        ),
      ),
      throwsA(isA<ConfigException>()),
    );
  });

  test('a pool that is not a number is kept, to be refused', () async {
    await expectLater(
      booted({'DB_URL': 'postgres://app@db:5432/app?pool=null'}),
      throwsA(isA<ConfigException>()),
    );
    expect(
      ConnectionConfig.fromUrl('postgres://u@db/app?pool=abc').options['pool'],
      'abc',
    );
    expect(ConnectionConfig.fromUrl('postgres://u@db/app').options['pool'], 10);
  });

  for (final driver in ['postgres', 'postgresql']) {
    test('the driver name $driver is PostgreSQL\'s', () {
      expect(DatabaseConfig.pooledDrivers, contains(driver));
      expect(DatabaseConfig.postgresDrivers, contains(driver));
    });
  }

  test('a pool of a custom driver in a URL keeps its type', () {
    final custom = const ConnectionConfig(
      driver: 'sqlite',
      database: 'x',
    ).withUrl('custom://host/app?pool=false&n=1.5');
    expect(custom.options['pool'], isFalse);
    expect(custom.options['n'], 1.5);
    expect(
      const ConnectionConfig(
        driver: 'sqlite',
        database: 'x',
      ).withUrl('postgres://u@db/app?pool=false').options['pool'],
      'false',
    );
  });

  test('the PostgreSQL driver refuses a pool that is not a number', () {
    for (final pool in <Object>['abc', 0, false]) {
      expect(
        () => PostgresDriver.fromConfig(
          'reporting',
          ConnectionConfig(
            driver: 'pgsql',
            database: 'x',
            options: {'pool': pool},
          ),
        ),
        throwsA(isA<ConfigException>()),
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

/// The HTTP isolates of `APP_ISOLATES=auto` here, with the VM flags of
/// this process and the environment's defaults.
int? _envIsolates() => planServerSizing(
  isolates: 'auto',
  pool: null,
  server: true,
  hashing: 1,
  processors: usableProcessors,
  memory: usableMemory,
  budget: isolateRunBudget(),
).isolates;

/// Counts its registrations: a boot runs it once.
final class _Counting extends ServiceProvider {
  const _Counting(this.onRegister);

  final void Function() onRegister;

  @override
  void register(Container container) => onRegister();
}
