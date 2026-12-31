import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// Adds [handler] to the application's logger once it is booted.
final class _SpyProvider extends ServiceProvider {
  const _SpyProvider(this.handler);

  final MemoryHandler handler;

  @override
  void boot(Container container) =>
      container.make<Logger>().addHandler(handler);
}

/// A store of the application on the disk of the machine.
final class _OnDisk implements MachineCacheStore {
  _OnDisk(this.scope);

  @override
  final StateScope scope;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Adds the store `mine` with locks of each isolate.
final class _LocksOfTheirOwn extends ServiceProvider {
  const _LocksOfTheirOwn(this.make);

  final CacheStore Function() make;

  @override
  void boot(Container container) => container.make<CacheManager>().extend(
    'mine',
    make,
    lockStore: MemoryStore(),
  );
}

/// Stores kept in one process (or, for `file`, on one machine).
const Map<String, String> _unshared = {
  'CACHE_STORE': 'memory',
  'CACHE_LIMITER': 'process',
  'QUEUE_UNIQUE_LOCK_STORE': 'process',
};

/// Stores every instance shares.
const Map<String, String> _shared = {
  'CACHE_STORE': 'database',
  'CACHE_LIMITER': 'database',
  'QUEUE_UNIQUE_LOCK_STORE': 'database',
};

/// The message of `APP_PROCESSES=2` with [_unshared], as it was before
/// APP_CLUSTERED (#734).
const String _processesMessage =
    'APP_PROCESSES=2 runs 2 separate processes, so state in these stores '
    'would not be shared between them: CACHE_STORE=memory, '
    'CACHE_LIMITER=process, QUEUE_UNIQUE_LOCK_STORE=process. Point them at '
    'database or redis (CACHE_STORE, CACHE_LIMITER, QUEUE_UNIQUE_LOCK_STORE), '
    'or set APP_PROCESSES_ALLOW_UNSHARED_STATE=true to accept per-process '
    'caches, rate limits and locks.';

/// What one `serveWith` did: the [ConfigException] it threw, if any, and
/// the warnings about shared state the served application logged.
typedef _Outcome = ({ConfigException? refused, List<String> warnings});

/// Thrown by a shutdown hook where `serveWith` shuts its application down
/// to hand over to the [ProcessSupervisor]: past every check, before any
/// process is started.
final class _BeforeSpawn implements Exception {
  const _BeforeSpawn();
}

late Directory _base;

/// Runs `Application.serveWith` over an application with [env] (and what
/// [configure] adds) and stops it once it listens. The warnings are those
/// that name [warnedOf].
Future<_Outcome> _serve(
  Map<String, String> env, {
  int? isolates,
  int? processes,
  ApplicationBuilder Function(ApplicationBuilder builder)? configure,
  String warnedOf = 'APP_CLUSTERED',
  bool media = false,
}) async {
  final spy = MemoryHandler();
  Application? probe;
  // With several processes, stop where the supervisor would start them.
  var stopBeforeSpawn = (processes ?? 1) > 1;
  Application factory() {
    final builder = Application.configure(basePath: _base.path)
        .withEnv({
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
          ...env,
        })
        .withProviders([_SpyProvider(spy)])
        .withSharedDisk(
          'MEDIA_DISK',
          (config) => media ? 'public' : 'none',
          holds: 'media files',
        )
        .withShutdown((_) async {
          if (stopBeforeSpawn) {
            stopBeforeSpawn = false;
            throw const _BeforeSpawn();
          }
        });
    return probe = (configure?.call(builder) ?? builder).create();
  }

  List<String> warnings() => [
    for (final record in spy.matching(LogLevel.warning))
      if (record.message.contains(warnedOf)) record.message,
  ];
  final served = Application.serveWith(
    factory,
    host: '127.0.0.1',
    port: 0,
    isolates: isolates,
    processes: processes,
  );
  final done = Completer<Object?>();
  unawaited(
    served.then(done.complete, onError: (Object e) => done.complete(e)),
  );
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (!done.isCompleted && probe?.engine?.port == null) {
    if (DateTime.now().isAfter(deadline)) {
      fail('the server did not start');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  if (!done.isCompleted) {
    await probe!.shutdown();
  }
  final result = await done.future;
  // The hook stops only the hand-over, not the clean-up below.
  stopBeforeSpawn = false;
  if (result is _BeforeSpawn) {
    // Past the checks. The application is released: the hook that threw was
    // part of that.
    return (refused: null, warnings: warnings());
  }
  if (result is ConfigException) {
    await probe?.shutdown();
    return (refused: result, warnings: warnings());
  }
  if (result is! int) {
    await probe?.shutdown();
    throw result!;
  }
  expect(result, 0);
  return (refused: null, warnings: warnings());
}

void main() {
  setUp(() async {
    _base = await Directory.systemTemp.createTemp('daravel_clustered_');
  });
  tearDown(() async {
    Container.setRoot(null);
    await deleteTempDirectory(_base);
  });

  group('APP_CLUSTERED=true (#734)', () {
    for (final appEnv in ['production', 'local']) {
      test(
        'refuses unshared stores with one process, APP_ENV=$appEnv',
        () async {
          final outcome = await _serve({
            'APP_CLUSTERED': 'true',
            'APP_ENV': appEnv,
            ..._unshared,
          });
          expect(
            outcome.refused?.message,
            'APP_CLUSTERED=true says several instances of this application '
            'serve together, so state in these stores would not be shared '
            'between them: CACHE_STORE=memory, CACHE_LIMITER=process, '
            'QUEUE_UNIQUE_LOCK_STORE=process. Point them at database or redis '
            '(CACHE_STORE, CACHE_LIMITER, QUEUE_UNIQUE_LOCK_STORE), or set '
            'APP_PROCESSES_ALLOW_UNSHARED_STATE=true to accept caches, rate '
            'limits and locks of their own in every instance.',
          );
          expect(outcome.warnings, isEmpty);
        },
      );

      test('serves shared stores quietly, APP_ENV=$appEnv', () async {
        final outcome = await _serve({
          'APP_CLUSTERED': 'true',
          'APP_ENV': appEnv,
          ..._shared,
        });
        expect(outcome.refused, isNull);
        expect(outcome.warnings, isEmpty);
      });
    }

    test('counts the file store (one machine) and the array store as '
        'unshared, and the default limiter', () async {
      final outcome = await _serve({
        'APP_CLUSTERED': 'true',
        'CACHE_STORE': 'file',
        'QUEUE_UNIQUE_LOCK_STORE': 'array',
      });
      expect(
        outcome.refused?.message,
        contains(
          'between them: CACHE_STORE=file, CACHE_LIMITER=process, '
          'QUEUE_UNIQUE_LOCK_STORE=array.',
        ),
      );
    });

    test('names only the stores that are not shared', () async {
      final outcome = await _serve({
        'APP_CLUSTERED': 'true',
        ..._shared,
        'CACHE_LIMITER': 'file',
      });
      expect(
        outcome.refused?.message,
        contains('between them: CACHE_LIMITER=file.'),
      );
    });

    test('refuses a store only a route names in idempotent(), with '
        'APP_PROCESSES too', () async {
      for (final (env, processes) in [
        (const {'APP_CLUSTERED': 'true'}, null),
        (const <String, String>{}, 2),
      ]) {
        final outcome = await _serve(
          {...env, ..._shared},
          processes: processes,
          configure: (builder) => builder.withRouting(
            api: (r) => r
              ..post('/a', (_) => 'a').idempotent(store: 'process')
              ..post('/b', (_) => 'b').idempotent(store: 'database'),
          ),
        );
        expect(
          outcome.refused?.message,
          contains('between them: idempotent(store: process).'),
        );
      }
    });

    test('refuses `array`, the other name of the memory store, wherever it is '
        'named', () async {
      for (final (env, processes) in [
        (const {'APP_CLUSTERED': 'true'}, null),
        (const <String, String>{}, 2),
      ]) {
        for (final (setting, named) in [
          (const {'CACHE_STORE': 'array'}, 'CACHE_STORE=array'),
          (const {'CACHE_LIMITER': 'array'}, 'CACHE_LIMITER=array'),
          (
            const {'QUEUE_UNIQUE_LOCK_STORE': 'array'},
            'QUEUE_UNIQUE_LOCK_STORE=array',
          ),
          (const <String, String>{}, 'idempotent(store: array)'),
        ]) {
          final outcome = await _serve(
            {...env, ..._shared, ...setting},
            processes: processes,
            configure: (builder) => builder.withRouting(
              api: (r) => r
                  .post('/a', (_) => 'a')
                  .idempotent(store: setting.isEmpty ? 'array' : 'database'),
            ),
          );
          expect(
            outcome.refused?.message,
            contains('between them: $named.'),
            reason: '$env $setting',
          );
        }
      }
    });

    test('a store of the application that has the name of a built-in one is '
        'refused when it is not shared either', () async {
      for (final (env, processes) in [
        (const {'APP_CLUSTERED': 'true'}, null),
        (const <String, String>{}, 2),
      ]) {
        for (final name in ['array', 'memory']) {
          for (final shared in [true, false]) {
            final outcome = await _serve(
              {...env, ..._shared},
              processes: processes,
              configure: (builder) => builder
                  .withCacheStore(
                    name,
                    (c) => shared
                        ? DatabaseStore(c.make<DatabaseManager>())
                        : MemoryStore(),
                  )
                  .withRouting(
                    api: (r) =>
                        r.post('/a', (_) => 'a').idempotent(store: name),
                  ),
            );
            expect(
              outcome.refused?.message,
              shared
                  ? isNull
                  : contains('between them: idempotent(store: $name).'),
              reason: '$env $name',
            );
          }
        }
      }
    });

    test('a store of the application called `memory` counts by what it is '
        'where `array` names it too', () async {
      for (final (env, processes) in [
        (const {'APP_CLUSTERED': 'true'}, null),
        (const <String, String>{}, 2),
      ]) {
        for (final shared in [true, false]) {
          final outcome = await _serve(
            {
              ...env,
              ..._shared,
              'CACHE_LIMITER': 'array',
              'QUEUE_UNIQUE_LOCK_STORE': 'array',
            },
            processes: processes,
            configure: (builder) => builder
                .withCacheStore(
                  'memory',
                  (c) => shared
                      ? DatabaseStore(c.make<DatabaseManager>())
                      : MemoryStore(),
                )
                .withRouting(
                  api: (r) =>
                      r.post('/a', (_) => 'a').idempotent(store: 'array'),
                ),
          );
          expect(
            outcome.refused?.message,
            shared
                ? isNull
                : contains(
                    'between them: CACHE_LIMITER=array, '
                    'QUEUE_UNIQUE_LOCK_STORE=array, idempotent(store: array).',
                  ),
            reason: '$env',
          );
        }
      }
    });

    test('a store of the application counts by its scope and that of its '
        'locks, whatever its name', () async {
      final stores = <(int, CacheStore Function(Container c))>[
        // How far each is shared: by none, the processes, the instances.
        (0, (_) => MemoryStore()),
        (0, (c) => ProcessStore(c.make<CoordinatorChannel>())),
        (0, (_) => _OnDisk(StateScope.isolate)),
        (1, (_) => FileStore('${_base.path}/own')),
        (1, (_) => _OnDisk(StateScope.process)),
        (2, (c) => DatabaseStore(c.make<DatabaseManager>())),
      ];
      for (final (env, processes, needed) in [
        (const {'APP_CLUSTERED': 'true'}, null, 2),
        (const <String, String>{}, 2, 1),
      ]) {
        for (final name in ['mine', 'file', 'database']) {
          for (final (shared, make) in stores) {
            Future<ConfigException?> refused([
              Map<String, String> more = const {},
            ]) async => (await _serve(
              {
                ...env,
                'CACHE_STORE': name,
                'CACHE_LIMITER': name,
                'QUEUE_UNIQUE_LOCK_STORE': name,
                ...more,
              },
              processes: processes,
              configure: (builder) => builder
                  .withCacheStore(name, make)
                  .withRouting(
                    api: (r) =>
                        r.post('/a', (_) => 'a').idempotent(store: name),
                  ),
            )).refused;

            expect(
              (await refused())?.message,
              shared >= needed
                  ? isNull
                  : contains(
                      'between them: CACHE_STORE=$name, CACHE_LIMITER=$name, '
                      'QUEUE_UNIQUE_LOCK_STORE=$name, '
                      'idempotent(store: $name).',
                    ),
              reason: '$env $name $shared',
            );
            if (name == 'mine') {
              expect(
                await refused({'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true'}),
                isNull,
                reason: '$env $shared',
              );
            }
          }
        }
        // Values that every server sees, and locks of one isolate; and a
        // store that nothing can say anything about.
        for (final (make, message) in [
          (
            () => DatabaseStore(App.make<DatabaseManager>()),
            contains(
              'between them: CACHE_STORE=mine, QUEUE_UNIQUE_LOCK_STORE=mine.',
            ),
          ),
          (() => throw StateError('no store'), isNull),
        ]) {
          final outcome = await _serve(
            {
              ...env,
              'CACHE_STORE': 'mine',
              'CACHE_LIMITER': 'mine',
              'QUEUE_UNIQUE_LOCK_STORE': 'mine',
            },
            processes: processes,
            configure: (builder) =>
                builder.withProviders([_LocksOfTheirOwn(make)]),
          );
          expect(outcome.refused?.message, message, reason: '$env');
        }
      }
    });

    test('what the doctor of 1.31 calls is there', () async {
      final app = Application.configure(basePath: _base.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withCacheStore('process', (_) => FileStore('${_base.path}/own'))
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      expect(app.isOwnSharedStore('memory'), isFalse);
      expect(app.isOwnSharedStore('process'), isTrue);
      expect(app.ownFileStoreAdvice(2), isNull);
    });

    test('refuses with several isolates too, before they start', () async {
      final outcome = await _serve({
        'APP_CLUSTERED': 'true',
        ..._unshared,
      }, isolates: 2);
      expect(outcome.refused?.message, startsWith('APP_CLUSTERED=true'));
    });

    test('APP_PROCESSES_ALLOW_UNSHARED_STATE=true still opts out', () async {
      final outcome = await _serve({
        'APP_CLUSTERED': 'true',
        'APP_ENV': 'production',
        'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
        ..._unshared,
      });
      expect(outcome.refused, isNull);
      expect(outcome.warnings, isEmpty);
    });

    test('a child without siblings leaves the check to its parent', () async {
      final outcome = await _serve({
        'APP_CLUSTERED': 'true',
        'DARAVEL_PROCESS_INDEX': '0',
        'APP_HOST': '127.0.0.1',
        'APP_PORT': '0',
        ..._unshared,
      });
      expect(outcome.refused, isNull);
      expect(outcome.warnings, isEmpty);
    });
  });

  // A swap starts the program of another release, whose `.env` the supervisor
  // never read.
  group('a child of several processes checks its own .env', () {
    final child = {
      'DARAVEL_PROCESS_INDEX': '0',
      'DARAVEL_PROCESS_COUNT': '2',
      'APP_HOST': '127.0.0.1',
      'APP_PORT': '0',
    };

    test('and refuses stores the processes do not share', () async {
      final outcome = await _serve({...child, ..._unshared});
      expect('${outcome.refused}', contains('APP_PROCESSES=2'));
    });

    test('and refuses stores the replicas do not share, as a cold start '
        'does', () async {
      final outcome = await _serve({
        ...child,
        ..._shared,
        'APP_CLUSTERED': 'true',
        'CACHE_LIMITER': 'file',
      });
      expect(
        '${outcome.refused}',
        allOf(contains('APP_CLUSTERED=true'), contains('CACHE_LIMITER=file')),
      );
    });

    test('also the one of a server of one process that can swap', () async {
      final outcome = await _serve({
        ...child,
        ..._unshared,
        'DARAVEL_PROCESS_COUNT': '1',
        'APP_CLUSTERED': 'true',
      });
      expect(
        '${outcome.refused}',
        allOf(
          contains('APP_CLUSTERED=true'),
          isNot(contains('APP_PROCESSES=')),
        ),
      );
    });

    test('and leaves the warning of a production server to its parent, '
        'which says it once', () async {
      final outcome = await _serve({
        ...child,
        ..._shared,
        'APP_ENV': 'production',
        'CACHE_LIMITER': 'file',
      });
      expect(outcome.refused, isNull);
      expect(outcome.warnings, isEmpty);
    });

    test('and serves with them when that is accepted', () async {
      final outcome = await _serve({
        ...child,
        ..._unshared,
        'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
      });
      expect(outcome.refused, isNull);
    });
  });

  group('APP_CLUSTERED unset (#734)', () {
    test('APP_ENV=production with unshared stores serves and warns once, '
        'naming them', () async {
      final outcome = await _serve({'APP_ENV': 'production', ..._unshared});
      expect(outcome.refused, isNull);
      expect(outcome.warnings, [
        'APP_ENV=production with state that other instances would not see: '
            'CACHE_STORE=memory, CACHE_LIMITER=process, '
            'QUEUE_UNIQUE_LOCK_STORE=process. If this app runs as several '
            'replicas, set APP_CLUSTERED=true (and point these at database '
            'or redis); if it is a single instance, set APP_CLUSTERED=false '
            'to silence this.',
      ]);
    });

    test('an empty APP_CLUSTERED is unset', () async {
      final outcome = await _serve({
        'APP_CLUSTERED': '',
        'APP_ENV': 'production',
        ..._unshared,
      });
      expect(outcome.refused, isNull);
      expect(outcome.warnings, hasLength(1));
    });

    test('a value that is not a boolean is refused', () async {
      await expectLater(
        _serve({'APP_CLUSTERED': 'maybe'}),
        throwsA(
          isA<EnvException>().having(
            (e) => e.message,
            'message',
            contains('[APP_CLUSTERED] must be a boolean'),
          ),
        ),
      );
    });

    test('APP_ENV=production with shared stores says nothing', () async {
      final outcome = await _serve({'APP_ENV': 'production', ..._shared});
      expect(outcome.refused, isNull);
      expect(outcome.warnings, isEmpty);
    });

    for (final stores in [_unshared, _shared]) {
      test('APP_ENV=local says nothing (${stores['CACHE_STORE']})', () async {
        final outcome = await _serve({'APP_ENV': 'local', ...stores});
        expect(outcome.refused, isNull);
        expect(outcome.warnings, isEmpty);
      });
    }

    test(
      'APP_PROCESSES_ALLOW_UNSHARED_STATE=true silences the warning',
      () async {
        final outcome = await _serve({
          'APP_ENV': 'production',
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
          ..._unshared,
        });
        expect(outcome.warnings, isEmpty);
      },
    );

    test(
      'the application a worker isolate serves does not warn again',
      () async {
        // Supervisor workers and embedded workers boot applications of their
        // own; the check is serveWith's, once, in the main isolate.
        final spy = MemoryHandler();
        final app = Application.configure(basePath: _base.path)
            .withEnv({
              'APP_ENV': 'production',
              'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
              'DB_DATABASE': ':memory:',
              'LOG_CHANNEL': 'null',
              ..._unshared,
            })
            .withProviders([_SpyProvider(spy)])
            .create();
        final served = app.serve(
          options: const ServeOptions(host: '127.0.0.1', port: 0),
        );
        while (app.engine?.port == null) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        await app.shutdown();
        await served;
        expect(spy.matching(LogLevel.warning, 'APP_CLUSTERED'), isEmpty);
      },
    );

    test('a boot that does not serve (queue:work, schedule:run) neither '
        'warns nor refuses', () async {
      for (final clustered in ['true', null]) {
        final spy = MemoryHandler();
        final app = Application.configure(basePath: _base.path)
            .withEnv({
              'APP_ENV': 'production',
              'DB_DATABASE': ':memory:',
              'LOG_CHANNEL': 'null',
              'APP_CLUSTERED': ?clustered,
              ..._unshared,
            })
            .withProviders([_SpyProvider(spy)])
            .create();
        await app.boot();
        app.scheduler();
        expect(spy.matching(LogLevel.warning, 'APP_CLUSTERED'), isEmpty);
        await app.shutdown();
        Container.setRoot(null);
      }
    });
  });

  group('APP_CLUSTERED=false (#734)', () {
    for (final appEnv in ['production', 'local']) {
      for (final stores in [_unshared, _shared]) {
        test('neither refuses nor warns, APP_ENV=$appEnv '
            '(${stores['CACHE_STORE']})', () async {
          final outcome = await _serve({
            'APP_CLUSTERED': 'false',
            'APP_ENV': appEnv,
            ...stores,
          });
          expect(outcome.refused, isNull);
          expect(outcome.warnings, isEmpty);
        });
      }
    }
  });

  group('APP_PROCESSES=2 is as before (#734)', () {
    for (final clustered in [null, 'true', 'false']) {
      test('refuses with the same message, APP_CLUSTERED=$clustered', () async {
        final outcome = await _serve({
          'APP_ENV': 'production',
          'APP_CLUSTERED': ?clustered,
          ..._unshared,
        }, processes: 2);
        expect(outcome.refused?.message, _processesMessage);
        expect(outcome.warnings, isEmpty);
      });
    }

    test('with shared stores, it reaches the supervisor', () async {
      final outcome = await _serve({
        'APP_ENV': 'production',
        ..._shared,
      }, processes: 2);
      expect(outcome.refused, isNull);
      expect(outcome.warnings, isEmpty);
    });

    test('APP_PROCESSES_ALLOW_UNSHARED_STATE=y is still refused', () async {
      await expectLater(
        _serve({
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'y',
          ..._unshared,
        }, processes: 2),
        throwsA(isA<EnvException>()),
      );
    });
  });

  group('APP_PROCESSES=2 and state the children would refuse or split', () {
    test('a lock store of one isolate with several isolates in each child '
        'is refused before the children start', () async {
      final outcome = await _serve(
        {
          ..._shared,
          'DB_DATABASE': '${_base.path}/app.sqlite',
          'QUEUE_UNIQUE_LOCK_STORE': 'shared',
          'APP_ISOLATES': '3',
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
        },
        processes: 2,
        configure: (builder) => builder.withBindings(
          (c) => c.make<CacheManager>().extend(
            'shared',
            () => FileStore(_base.path),
            lockStore: MemoryStore(),
          ),
        ),
      );
      expect(
        outcome.refused?.message,
        contains('QUEUE_UNIQUE_LOCK_STORE=shared keeps unique-job'),
      );
    });

    test('an embedded worker that nothing registered is refused before the '
        'children start', () async {
      final outcome = await _serve(
        {..._shared, 'SERVER_EMBED_WORKERS': 'indexer'},
        processes: 2,
        warnedOf: 'indexer',
      );
      expect(
        outcome.refused?.message,
        contains('Unknown embedded worker [indexer]'),
      );
    });

    test(
      'sessions kept in each isolate are told once, by the parent',
      () async {
        final outcome = await _serve(
          {..._shared, 'SESSION_DRIVER': 'array'},
          processes: 2,
          warnedOf: 'SESSION_DRIVER',
        );
        expect(outcome.refused, isNull);
        expect(outcome.warnings, [
          'With 2 processes, SESSION_DRIVER=array keeps sessions in each '
              'isolate: a login handled by one is unknown to the others, which '
              'log the user out and refuse its CSRF token. Use the database, '
              'file or redis driver.',
        ]);
      },
    );
  });

  group('APP_PROCESSES=2 and APP_CLUSTERED (#734)', () {
    // Processes of one machine share the file store, so the APP_PROCESSES
    // check accepts it; replicas do not.
    final file = {..._shared, 'CACHE_STORE': 'file'};

    test('APP_CLUSTERED=true refuses the file store too', () async {
      final outcome = await _serve({
        'APP_CLUSTERED': 'true',
        ...file,
      }, processes: 2);
      expect(
        outcome.refused?.message,
        allOf(
          startsWith('APP_CLUSTERED=true says'),
          contains('between them: CACHE_STORE=file.'),
        ),
      );
    });

    test(
      'APP_CLUSTERED=true with shared stores reaches the supervisor',
      () async {
        final outcome = await _serve({
          'APP_CLUSTERED': 'true',
          ..._shared,
        }, processes: 2);
        expect(outcome.refused, isNull);
        expect(outcome.warnings, isEmpty);
      },
    );

    test('APP_CLUSTERED unset in production warns once', () async {
      final outcome = await _serve({
        'APP_ENV': 'production',
        ...file,
      }, processes: 2);
      expect(outcome.refused, isNull);
      expect(outcome.warnings, hasLength(1));
      expect(outcome.warnings.single, contains(': CACHE_STORE=file. If'));
    });

    test('APP_CLUSTERED=false and the opt-out say nothing', () async {
      for (final extra in [
        {'APP_CLUSTERED': 'false'},
        {'APP_CLUSTERED': 'true', 'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true'},
        {'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true'},
      ]) {
        final outcome = await _serve({
          'APP_ENV': 'production',
          ...file,
          ...extra,
        }, processes: 2);
        expect(outcome.refused, isNull, reason: '$extra');
        expect(outcome.warnings, isEmpty, reason: '$extra');
      }
    });
  });

  group('a disk on this machine (#735)', () {
    test('a server of one process warns once, after the stores pass', () async {
      final outcome = await _serve({
        'APP_CLUSTERED': 'true',
        ..._shared,
      }, media: true);
      expect(outcome.refused, isNull);
      expect(outcome.warnings, [
        startsWith('APP_CLUSTERED=true with MEDIA_DISK=public, a disk on '),
      ]);
    });

    test('the parent of APP_PROCESSES warns once, and a refusal of the '
        'stores comes first', () async {
      final outcome = await _serve(
        {'APP_CLUSTERED': 'true', ..._shared},
        processes: 2,
        media: true,
      );
      expect(outcome.refused, isNull);
      expect(outcome.warnings, [
        startsWith('APP_CLUSTERED=true with MEDIA_DISK=public, a disk on '),
      ]);
      final refused = await _serve(
        {'APP_CLUSTERED': 'true', ..._unshared},
        processes: 2,
        media: true,
      );
      expect(refused.refused, isNotNull);
      expect(refused.warnings, isEmpty);
    });
  });

  group('APP_PROCESSES_ALLOW_UNSHARED_STATE that is not a boolean (#734)', () {
    test(
      'is not set for the warning, which a boot of 1.28 never read',
      () async {
        final outcome = await _serve({
          'APP_ENV': 'production',
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'y',
          ..._unshared,
        });
        expect(outcome.refused, isNull);
        expect(outcome.warnings, hasLength(1));
      },
    );

    test('is refused with APP_CLUSTERED=true', () async {
      await expectLater(
        _serve({
          'APP_CLUSTERED': 'true',
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'y',
          ..._unshared,
        }),
        throwsA(
          isA<EnvException>().having(
            (e) => e.message,
            'message',
            contains('APP_PROCESSES_ALLOW_UNSHARED_STATE'),
          ),
        ),
      );
    });
  });
}
