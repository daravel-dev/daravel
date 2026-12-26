import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `APP_MAINTENANCE_DRIVER=cache`: maintenance mode in a cache store that
/// several instances share, under Laravel's key and payload (#687).
void main() {
  final bases = <Directory>[];
  final apps = <Application>[];

  Directory base() {
    final dir = Directory.systemTemp.createTempSync('daravel_down_cache');
    bases.add(dir);
    return dir;
  }

  Future<Application> boot(
    Directory dir, {
    Map<String, String> env = const {},
    CacheStore? shared,
  }) async {
    var builder = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_PREFIX': 'laravel-cache-',
          ...env,
        })
        .withRouting(
          apiPrefix: '/api',
          health: '/up',
          api: (r) => r.get('/ping', (_) => {'ok': true}),
        );
    if (shared != null) {
      builder = builder.withCacheStore('shared', (_) => shared);
    }
    final app = builder.create();
    apps.add(app);
    await app.boot();
    return app;
  }

  tearDown(() async {
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    for (final dir in bases) {
      dir.deleteSync(recursive: true);
    }
    bases.clear();
  });

  Future<int> status(Application app, String path) async =>
      (await app.handle(Request.fake(path: path))).status;

  /// Polls [app] until [path] answers [expected], for at most [within].
  Future<Duration> until(
    Application app,
    String path,
    int expected, {
    Duration within = const Duration(milliseconds: 1500),
  }) async {
    final watch = Stopwatch()..start();
    while (await status(app, path) != expected) {
      if (watch.elapsed > within) {
        fail('$path did not answer $expected within $within');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return watch.elapsed;
  }

  const cacheDriver = {
    'APP_MAINTENANCE_DRIVER': 'cache',
    'APP_MAINTENANCE_STORE': 'shared',
  };

  group('two instances sharing one store', () {
    test('down on one answers 503 on the other within the interval; '
        'up brings it back', () async {
      final shared = MemoryStore();
      final dirA = base();
      final dirB = base();
      final a = await boot(dirA, env: cacheDriver, shared: shared);
      final b = await boot(dirB, env: cacheDriver, shared: shared);
      expect(await status(b, '/api/ping'), 200);

      await a.maintenanceMode.activate(
        MaintenanceModeDriver.payload(
          retry: 60,
          refresh: 15,
          secret: 'preview-123',
          except: ['/api/status'],
        ),
      );
      final noticed = await until(b, '/api/ping', 503);
      expect(noticed, lessThan(const Duration(milliseconds: 1500)));
      final response = await b.handle(Request.fake(path: '/api/ping'));
      expect(response.headers.first('retry-after'), '60');
      expect(response.headers.first('refresh'), '15');
      expect(jsonDecode(await response.bodyText()), {
        'message': 'Service Unavailable',
      });
      expect(await status(b, '/up'), 200, reason: 'health stays up');
      expect(await status(b, '/api/status'), isNot(503), reason: 'except');
      expect(await status(a, '/api/ping'), 503);

      // The bypass secret works on the instance that did not go down.
      final bypass = await b.handle(Request.fake(path: '/preview-123'));
      expect(bypass.status, 302);
      final cookie = bypass.headers.first('set-cookie')!.split(';').first;
      final allowed = await b.handle(
        Request.fake(path: '/api/ping', headers: {'cookie': cookie}),
      );
      expect(allowed.status, 200);

      // Neither instance wrote a down file.
      for (final dir in [dirA, dirB]) {
        expect(
          File(p.join(dir.path, 'storage', 'framework', 'down')).existsSync(),
          isFalse,
        );
      }

      expect(await a.maintenanceMode.deactivate(), isTrue);
      await until(b, '/api/ping', 200);
      expect(await a.maintenanceMode.deactivate(), isFalse);
      expect(await a.maintenanceMode.active(), isFalse);
    });

    test('the entry is Laravel\'s payload under Laravel\'s key, after the '
        'cache prefix, with no expiry', () async {
      final shared = MemoryStore();
      final app = await boot(base(), env: cacheDriver, shared: shared);
      await app.maintenanceMode.activate(
        MaintenanceModeDriver.payload(secret: 's', retry: 5),
      );
      expect(await shared.get('laravel-cache-illuminate:foundation:down'), {
        'except': <Object?>[],
        'redirect': null,
        'retry': 5,
        'refresh': null,
        'secret': 's',
        'status': 503,
        'template': null,
      });
      expect(await shared.get('illuminate:foundation:down'), isNull);
      expect(await app.maintenanceMode.active(), isTrue);
    });

    test('a payload Laravel wrote under the key is honoured', () async {
      final shared = MemoryStore();
      // What `php artisan down --retry=30 --secret=lv --status=418` puts in
      // a store whose prefix is `laravel-cache-` (Laravel's default for an
      // APP_NAME of Laravel).
      await shared.forever('laravel-cache-illuminate:foundation:down', {
        'except': <Object?>[],
        'redirect': null,
        'retry': 30,
        'refresh': null,
        'secret': 'lv',
        'status': 418,
        'template': null,
      });
      final app = await boot(base(), env: cacheDriver, shared: shared);
      final response = await app.handle(Request.fake(path: '/api/ping'));
      expect(response.status, 418);
      expect(response.headers.first('retry-after'), '30');
      expect((await app.handle(Request.fake(path: '/lv'))).status, 302);
      expect(await app.maintenanceMode.read(), containsPair('secret', 'lv'));

      expect(await app.maintenanceMode.deactivate(), isTrue);
      expect(
        await shared.get('laravel-cache-illuminate:foundation:down'),
        isNull,
      );
    });

    test('a value that is not a map still means down, with defaults', () async {
      final shared = MemoryStore();
      await shared.forever('laravel-cache-illuminate:foundation:down', 'x');
      final app = await boot(base(), env: cacheDriver, shared: shared);
      expect(await status(app, '/api/ping'), 503);
      expect(await app.maintenanceMode.read(), <String, Object?>{});
    });
  });

  test('two instances on one SQLite database store', () async {
    final dirA = base();
    final dirB = base();
    final database = p.join(dirA.path, 'shared.sqlite');
    final env = {
      'DB_DATABASE': database,
      'CACHE_STORE': 'database',
      'APP_MAINTENANCE_DRIVER': 'cache',
      // Empty: the default store (CACHE_STORE).
      'APP_MAINTENANCE_STORE': '',
    };
    Future<Application> bootDb(Directory dir) async {
      final app = Application.configure(basePath: dir.path)
          .withEnv({'APP_ENV': 'testing', ...env})
          .withMigrations(const [CreateCacheTable()])
          .withRouting(api: (r) => r.get('/ping', (_) => {'ok': true}))
          .create();
      apps.add(app);
      await app.boot();
      return app;
    }

    final a = await bootDb(dirA);
    await a.run(() => App.make<Migrator>().run());
    final b = await bootDb(dirB);
    expect(await status(b, '/api/ping'), 200);
    await a.maintenanceMode.activate(MaintenanceModeDriver.payload());
    await until(b, '/api/ping', 503);
    await a.maintenanceMode.deactivate();
    await until(b, '/api/ping', 200);
  });

  group('a row of the shared cache table that Daravel did not write', () {
    const key = 'laravel-cache-illuminate:foundation:down';

    // `php artisan down --retry=60 --refresh=15 --secret=preview-123`, as
    // Laravel 13's DatabaseStore serializes it.
    const laravel =
        'a:7:{s:6:"except";a:1:{i:0;s:10:"api/open/*";}s:8:"redirect";N;'
        's:5:"retry";i:60;s:7:"refresh";s:2:"15";s:6:"secret";'
        's:11:"preview-123";s:6:"status";i:503;s:8:"template";N;}';

    Future<Application> bootDatabase() async {
      final app = await boot(
        base(),
        env: {'APP_MAINTENANCE_DRIVER': 'cache', 'CACHE_STORE': 'database'},
      );
      await app.run(
        () async => const CreateCacheTable().up(
          SchemaBuilder(await app.container.make<DatabaseManager>().executor()),
        ),
      );
      return app;
    }

    Future<void> write(Application app, String value) => app.run(() async {
      await DB.table('cache').delete();
      await DB.table('cache').insert({
        'key': key,
        'value': value,
        'expiration': 2147483647,
      });
    });

    Future<int> rows(Application app) =>
        app.run(() => DB.table('cache').count());

    test('is honoured with its options when Laravel wrote it, until up on '
        'either side', () async {
      final app = await bootDatabase();
      final log = await app.run(() async => Log.spy());
      expect(await status(app, '/api/ping'), 200);

      await write(app, laravel);
      await until(app, '/api/ping', 503);
      final answer = await app.handle(Request.fake(path: '/api/ping'));
      expect(answer.headers.first('retry-after'), '60');
      expect(answer.headers.first('refresh'), '15');
      expect(await status(app, '/api/open/x'), 404, reason: 'excepted');
      final bypass = await app.handle(Request.fake(path: '/preview-123'));
      expect(bypass.status, 302);
      final cookie = bypass.headers.first('set-cookie')!.split(';').first;
      expect(
        (await app.handle(
          Request.fake(path: '/api/ping', headers: {'cookie': cookie}),
        )).status,
        200,
      );
      expect(log.records, isEmpty);
      // Under this key and for this reader only.
      expect(
        await app.run(
          () => Cache.store().get<Object>('illuminate:foundation:down'),
        ),
        isNull,
      );

      // `dartisan up` takes Laravel's row out, and so does `artisan up`.
      expect(await app.run(app.maintenanceMode.deactivate), isTrue);
      expect(await rows(app), 0);
      await until(app, '/api/ping', 200);
      await write(app, laravel);
      await until(app, '/api/ping', 503);
      await app.run(() => DB.table('cache').delete());
      await until(app, '/api/ping', 200);

      // `dartisan down` replaces it.
      await write(app, laravel);
      await app.run(
        () => app.maintenanceMode.activate(
          MaintenanceModeDriver.payload(secret: 'mine-12345'),
        ),
      );
      await until(app, '/mine-12345', 302);
      expect(await rows(app), 1);
    });

    test('is read in the base64 form Laravel gives a text with a NUL, and '
        'an object in it is data', () async {
      final app = await bootDatabase();
      Future<Map<String, Object?>?> read(String value) async {
        await write(app, value);
        return app.run(app.maintenanceMode.read);
      }

      expect(
        await read(
          'YTozOntzOjY6InNlY3JldCI7czoxMToicHJldmlldy0xMjMiO3M6NToicmV0cnki'
          'O2k6NjA7czo4OiJ0ZW1wbGF0ZSI7czozOiJhAGIiO30=',
        ),
        {'secret': 'preview-123', 'retry': 60, 'template': 'a\u0000b'},
      );
      expect(
        await read(
          'a:2:{s:5:"retry";O:8:"stdClass":0:{}s:6:"secret";s:1:"x";}',
        ),
        {'retry': const PhpObject('stdClass', {}), 'secret': 'x'},
      );
      await until(app, '/x', 302);
      final answer = await app.handle(Request.fake(path: '/api/ping'));
      expect(answer.status, 503);
      expect(answer.headers.has('retry-after'), isFalse);
    });

    test('means down without options when it cannot be read, and the log says '
        'so once', () async {
      final app = await bootDatabase();
      final log = await app.run(() async => Log.spy());
      await write(app, laravel.substring(0, 120));
      await until(app, '/api/ping', 503);
      expect(await status(app, '/preview-123'), 503, reason: 'no bypass');
      // Read again: not said again.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await status(app, '/api/ping');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(await status(app, '/up'), 200, reason: 'health stays up');
      final warning = log.records.single;
      expect(warning.level, LogLevel.warning);
      expect(
        warning.message,
        allOf(
          contains(CacheBasedMaintenanceMode.laravelKey),
          contains('`dartisan up` removes it'),
        ),
      );

      for (final value in [
        'O:8:"stdClass":1:{s:6:"secret";s:11:"preview-123";}',
        'a:0:{}',
        'b:0;',
        'N;',
        '',
        'eHl6',
        'not base64!',
        '{"v":{"secret":"preview-123"',
      ]) {
        await write(app, value);
        expect(await app.run(app.maintenanceMode.read), isEmpty, reason: value);
      }

      // Down as well when the warning cannot be written.
      expect(await app.run(app.maintenanceMode.deactivate), isTrue);
      await until(app, '/api/ping', 200);
      app.container.bind<Logger>((_) => throw StateError('no log'));
      await write(app, 'b:0;');
      await until(app, '/api/ping', 503);
    });
  });

  group('driver selection', () {
    test('file is the default and keeps the down file', () async {
      final dir = base();
      final app = await boot(dir);
      final mode = app.maintenanceMode;
      expect(mode, isA<FileBasedMaintenanceMode>());
      expect(
        (mode as FileBasedMaintenanceMode).file.path,
        p.join(dir.path, 'storage', 'framework', 'down'),
      );
      expect(app.config.get<String>('app.maintenance.driver'), 'file');
      await mode.activate(MaintenanceModeDriver.payload(retry: 7));
      expect(
        jsonDecode(File(mode.file.path).readAsStringSync()),
        containsPair('retry', 7),
      );
      expect(await status(app, '/api/ping'), 503);
    });

    test('APP_MAINTENANCE_DRIVER=file names the default', () async {
      final app = await boot(base(), env: {'APP_MAINTENANCE_DRIVER': 'file'});
      expect(app.maintenanceMode, isA<FileBasedMaintenanceMode>());
    });

    test('cache with no store uses the default cache store', () async {
      final app = await boot(
        base(),
        env: {'APP_MAINTENANCE_DRIVER': 'cache', 'CACHE_STORE': 'memory'},
      );
      final mode = app.maintenanceMode;
      expect(mode, isA<CacheBasedMaintenanceMode>());
      final cache = app.container.make<CacheManager>();
      expect((mode as CacheBasedMaintenanceMode).store, same(cache.store()));
      expect(mode.key, 'illuminate:foundation:down');
      expect(app.config.get<String?>('app.maintenance.store'), isNull);
    });

    test('cache with a store uses that store', () async {
      final app = await boot(base(), env: cacheDriver, shared: MemoryStore());
      final cache = app.container.make<CacheManager>();
      expect(
        (app.maintenanceMode as CacheBasedMaintenanceMode).store,
        same(cache.store('shared')),
      );
      expect(app.config.get<String>('app.maintenance.store'), 'shared');
    });

    test('an unknown driver fails the boot, naming the variable', () async {
      await expectLater(
        boot(base(), env: {'APP_MAINTENANCE_DRIVER': 'redis'}),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains('APP_MAINTENANCE_DRIVER'), contains('redis')),
          ),
        ),
      );
    });

    test('an unknown store fails the boot, naming the variable', () async {
      await expectLater(
        boot(
          base(),
          env: {
            'APP_MAINTENANCE_DRIVER': 'cache',
            'APP_MAINTENANCE_STORE': 'nowhere',
          },
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains('APP_MAINTENANCE_STORE'), contains('nowhere')),
          ),
        ),
      );
    });
  });

  group('a cache that cannot be read', () {
    Future<int> send(
      PreventRequestsDuringMaintenance middleware, [
      String path = '/x',
    ]) async {
      try {
        return (await middleware.handle(
          Request.fake(path: path),
          (_) async => Response.text('ok'),
        )).status;
      } on HttpException catch (e) {
        return e.status;
      }
    }

    /// A request that starts a background read, a pause for it, and the
    /// request answered from what it read.
    Future<int> sendAfterRead(
      PreventRequestsDuringMaintenance middleware,
    ) async {
      await send(middleware);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      return send(middleware);
    }

    test('keeps the last state it read, and logs once', () async {
      final app = await boot(base());
      final driver = _FlakyDriver();
      final middleware = PreventRequestsDuringMaintenance.using(
        driver,
        checkInterval: Duration.zero,
      );
      await app.run(() async {
        final logs = Log.spy();
        expect(await send(middleware), 200);

        // Up, then the cache fails: the site stays up.
        driver.failing = true;
        expect(await sendAfterRead(middleware), 200);
        expect(await sendAfterRead(middleware), 200);
        expect(
          logs.records.where((r) => r.level == LogLevel.error),
          hasLength(1),
          reason: 'one error for the outage, not one per check',
        );
        expect(
          logs.records.firstWhere((r) => r.level == LogLevel.error).message,
          allOf(contains('Maintenance mode'), contains('stays up')),
        );

        // Down while it is readable, then it fails: the site stays down.
        driver
          ..failing = false
          ..state = MaintenanceModeDriver.payload();
        expect(await sendAfterRead(middleware), 503);
        driver.failing = true;
        expect(await sendAfterRead(middleware), 503);
        expect(await sendAfterRead(middleware), 503);
        expect(
          logs.records.lastWhere((r) => r.level == LogLevel.error).message,
          contains('stays down'),
        );
        expect(
          logs.records.where((r) => r.level == LogLevel.notice),
          hasLength(1),
          reason: 'the read that succeeded after the first outage',
        );

        // Readable again: the state it holds is used.
        driver
          ..failing = false
          ..state = null;
        expect(await sendAfterRead(middleware), 200);
      });
    });

    test(
      'a payload the file store cannot read is an error, not "up"',
      () async {
        final dir = base();
        final cache = CacheRepository(FileStore(dir.path, pruneInterval: null));
        final mode = CacheBasedMaintenanceMode(cache);
        expect(await mode.active(), isFalse);
        expect(await mode.read(), isNull);
        await mode.activate(MaintenanceModeDriver.payload());
        final middleware = PreventRequestsDuringMaintenance.using(
          mode,
          checkInterval: Duration.zero,
        );
        expect(await send(middleware), 503);

        // A directory in its place: there, and not readable, for root too.
        final file = dir
            .listSync(recursive: true)
            .whereType<File>()
            .singleWhere((f) => f.path.endsWith('.json'));
        file.deleteSync();
        Directory(file.path).createSync();
        expect(await sendAfterRead(middleware), 503);
        await expectLater(mode.active(), throwsA(isA<FileSystemException>()));
        await expectLater(
          mode.deactivate(),
          throwsA(isA<FileSystemException>()),
        );
      },
    );

    test('before any read succeeds, it answers as down (fails closed); '
        'health stays open', () async {
      final app = await boot(base());
      final driver = _FlakyDriver()..failing = true;
      final middleware = PreventRequestsDuringMaintenance.using(
        driver,
        except: {'/up'},
      );
      await app.run(() async {
        final logs = Log.spy();
        final response = middleware.handle(
          Request.fake(path: '/x'),
          (_) async => Response.text('ok'),
        );
        await expectLater(
          response,
          throwsA(isA<HttpException>().having((e) => e.status, 'status', 503)),
        );
        expect(await send(middleware), 503, reason: 'no wait after it');
        expect(await send(middleware, '/up'), 200);
        expect(
          logs.records.firstWhere((r) => r.level == LogLevel.error).message,
          contains('answers as down'),
        );

        // Nobody asked for this 503: the handler logs it, unlike one of
        // `down`.
        Future<int> logged() async {
          final before = logs.records.length;
          try {
            await middleware.handle(
              Request.fake(path: '/x'),
              (_) async => Response.text('ok'),
            );
          } on HttpException catch (error, stack) {
            await app.exceptions.handle(error, stack, Request.fake());
          }
          return logs.records.length - before;
        }

        app.exceptions.logger = app.container.make<Logger>();
        expect(await logged(), 1);
      });
    });

    test('a 503 of a state that was read is not logged', () async {
      final app = await boot(base());
      final driver = _FlakyDriver()..state = const <String, Object?>{};
      final middleware = PreventRequestsDuringMaintenance.using(driver);
      await app.run(() async {
        final logs = Log.spy();
        app.exceptions.logger = app.container.make<Logger>();
        await expectLater(
          Future.sync(
            () => middleware.handle(
              Request.fake(path: '/x'),
              (_) async => Response.text('ok'),
            ),
          ).onError<HttpException>(
            (error, stack) =>
                app.exceptions.handle(error, stack, Request.fake()),
          ),
          completion(isA<Response>().having((r) => r.status, 'status', 503)),
        );
        expect(logs.records, isEmpty);
      });
    });

    test('a read that throws at once is retried at the next check', () async {
      final driver = _FlakyDriver()..throwAtOnce = true;
      final middleware = PreventRequestsDuringMaintenance.using(
        driver,
        checkInterval: Duration.zero,
      );
      expect(await send(middleware), 503, reason: 'nothing read yet');
      driver.throwAtOnce = false;
      expect(await sendAfterRead(middleware), 200);
      expect(driver.reads, greaterThanOrEqualTo(2));
    });

    test(
      'a slow read does not hold requests once the state is known',
      () async {
        final driver = _FlakyDriver();
        final middleware = PreventRequestsDuringMaintenance.using(
          driver,
          checkInterval: Duration.zero,
        );
        expect(await send(middleware), 200);
        final answer = Completer<void>();
        driver
          ..held = answer.future
          ..failing = true;
        for (var i = 0; i < 5; i++) {
          expect(await send(middleware), 200);
        }
        // All were served, and the read has no answer yet.
        expect(driver.reads, 2, reason: 'one read in flight at a time');
        answer.complete();
        await pumpEventQueue();
        expect(await send(middleware), 200, reason: 'the last state holds');
      },
    );

    test('concurrent requests share one read per interval', () async {
      final driver = _FlakyDriver();
      final middleware = PreventRequestsDuringMaintenance.using(driver);
      await Future.wait<Response>([
        for (var i = 0; i < 20; i++)
          middleware.handle(
            Request.fake(path: '/x'),
            (_) async => Response.text('ok'),
          ),
      ]);
      expect(driver.reads, 1);
    });

    test('two first requests share one read, which runs outside the '
        'request that starts it', () async {
      final app = await boot(base());
      // Up: a request that did not wait for the read would answer 503.
      final driver = _FlakyDriver()..delay = const Duration(milliseconds: 20);
      final middleware = PreventRequestsDuringMaintenance.using(driver);
      final marker = _Marker();
      final first = app.container.runScoped(
        'request',
        (scope) => runZoned(() {
          scope.put<_Marker>(marker);
          return send(middleware);
        }, zoneValues: {_Marker: marker}),
      );
      expect(driver.reads, 1, reason: 'the first request started the read');
      final second = send(middleware);
      expect(await Future.wait([first, second]), [
        200,
        200,
      ], reason: 'both waited for the first read');
      expect(driver.reads, 1, reason: 'one read for both requests');
      expect(driver.seen, hasLength(1));
      final (:container, :scope, :zoneMarker) = driver.seen.single;
      expect(container, same(app.container), reason: 'the container bound');
      expect(scope, isNull, reason: 'not the first request\'s scope');
      expect(zoneMarker, isNull, reason: 'nor its zone values');
    });
  });

  group('the payload', () {
    test('Laravel\'s text retry and refresh are sent', () async {
      final shared = MemoryStore();
      // `php artisan down --refresh=15 --retry="2026-12-24 10:00"`.
      await shared.forever('laravel-cache-illuminate:foundation:down', {
        'except': <Object?>[],
        'redirect': null,
        'retry': 'Thu, 24 Dec 2026 10:00:00 GMT',
        'refresh': '15',
        'secret': null,
        'status': 503,
        'template': null,
      });
      final app = await boot(base(), env: cacheDriver, shared: shared);
      final response = await app.handle(Request.fake(path: '/api/ping'));
      expect(response.status, 503);
      expect(
        response.headers.first('retry-after'),
        'Thu, 24 Dec 2026 10:00:00 GMT',
      );
      expect(response.headers.first('refresh'), '15');
    });

    test('retry and refresh accept numbers, digits and HTTP dates only', () {
      expect(PreventRequestsDuringMaintenance.retryAfter(60), '60');
      expect(PreventRequestsDuringMaintenance.retryAfter('60'), '60');
      expect(
        PreventRequestsDuringMaintenance.retryAfter(
          'Thu, 24 Dec 2026 10:00:00 GMT',
        ),
        'Thu, 24 Dec 2026 10:00:00 GMT',
      );
      for (final bad in [
        'soon',
        '6 0',
        '-1',
        '60\r\nX-Evil: 1',
        'Thu, 24 Dec 2026 10:00:00 GMT\r\nX-Evil: 1',
        1.5,
        null,
      ]) {
        expect(
          PreventRequestsDuringMaintenance.retryAfter(bad),
          isNull,
          reason: '$bad',
        );
      }
      expect(PreventRequestsDuringMaintenance.refreshAfter(15), '15');
      expect(PreventRequestsDuringMaintenance.refreshAfter('15'), '15');
      for (final bad in [
        'Thu, 24 Dec 2026 10:00:00 GMT',
        '15\n',
        '15; url=x',
        null,
      ]) {
        expect(
          PreventRequestsDuringMaintenance.refreshAfter(bad),
          isNull,
          reason: '$bad',
        );
      }
    });

    test('except entries match as Laravel\'s stub matches them', () async {
      final dir = base();
      MaintenanceMode.at(dir.path)
          .activate(except: ['/api/status', 'api/docs/*', '/', 'a b']);
      final app = await boot(dir);
      Future<bool> open(String path) async => await status(app, path) != 503;
      expect(await open('/api/status'), isTrue);
      expect(await open('/api/status/'), isTrue);
      expect(await open('/api/docs/a/b'), isTrue);
      expect(await open('/'), isTrue);
      expect(await open('/a%20b'), isTrue, reason: 'the path is decoded');
      expect(await open('/api/statuses'), isFalse);
      expect(await open('/api/docs'), isFalse);
      expect(await open('/api/ping'), isFalse);
    });
  });

  test('the cache driver stores without expiry (database store)', () async {
    Clock.freeze();
    addTearDown(Clock.restore);
    final dir = base();
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': p.join(dir.path, 'db.sqlite'),
          'CACHE_STORE': 'database',
          'CACHE_PREFIX': 'p_',
          'APP_MAINTENANCE_DRIVER': 'cache',
        })
        .withMigrations(const [CreateCacheTable()])
        .create();
    apps.add(app);
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
      final row = await DB
          .table('cache')
          .where('key', 'p_illuminate:foundation:down')
          .first();
      expect(row, isNotNull);
      expect(row!['expiration'], DatabaseStore.foreverExpiration);
    });
  });

  test('a store of one isolate or process outside testing logs a boot '
      'warning, whatever its name', () async {
    for (final (store, warned) in [
      ('memory', true),
      ('array', true),
      ('process', true),
      ('mine', true),
      ('file', false),
      ('database', false),
    ]) {
      final dir = base();
      final logs = Directory(p.join(dir.path, 'logs'))..createSync();
      final app = Application.configure(basePath: dir.path)
          .withEnv({
            'APP_ENV': 'local',
            'DB_DATABASE': ':memory:',
            'APP_MAINTENANCE_STORE': store,
            'APP_MAINTENANCE_DRIVER': 'cache',
            'LOG_CHANNEL': 'daily',
            'LOG_PATH': logs.path,
          })
          .withCacheStore('mine', (_) => MemoryStore())
          .create();
      await app.boot();
      await app.shutdown();
      final text = [
        for (final file in logs.listSync().whereType<File>())
          file.readAsStringSync(),
      ].join();
      expect(
        text,
        warned
            ? allOf(
                contains('APP_MAINTENANCE_DRIVER=cache keeps maintenance'),
                contains('[$store]'),
              )
            : isNot(contains('APP_MAINTENANCE_DRIVER=cache')),
        reason: store,
      );
    }
  });

  test('the file constructor still reads the down file', () {
    final mode = MaintenanceMode.at(base().path);
    final middleware = PreventRequestsDuringMaintenance(mode);
    expect(middleware.mode, same(mode));
    expect(middleware.driver, isA<FileBasedMaintenanceMode>());
    expect(
      () => PreventRequestsDuringMaintenance.using(_FlakyDriver()).mode,
      throwsStateError,
    );
  });
}

final class _FlakyDriver implements MaintenanceModeDriver {
  bool failing = false;
  bool throwAtOnce = false;
  Duration delay = Duration.zero;

  /// While it is set, a read has its answer only once this is done.
  Future<void>? held;
  Map<String, Object?>? state;
  int reads = 0;

  /// What each read saw of its zone.
  final seen = <({Container? container, Scope? scope, Object? zoneMarker})>[];

  @override
  Future<bool> active() async => (await read()) != null;

  @override
  Future<Map<String, Object?>?> read() {
    reads++;
    final container = Container.currentOrNull;
    seen.add((
      container: container,
      scope: container?.currentScope,
      zoneMarker: Zone.current[_Marker],
    ));
    if (throwAtOnce) {
      // Before any future exists, as a resolver that throws does.
      throw StateError('cache store not defined');
    }
    return (held ?? Future<void>.delayed(delay)).then((_) {
      if (failing) {
        throw const SocketException('cache unreachable');
      }
      return state;
    });
  }

  @override
  Future<void> activate(Map<String, Object?> payload) async => state = payload;

  @override
  Future<bool> deactivate() async {
    final was = state != null;
    state = null;
    return was;
  }
}

/// A value of one request's scope and zone.
final class _Marker {}
