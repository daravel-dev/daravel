import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// The HTTP isolates of an unset `APP_ISOLATES` here.
int? _auto() => planServerSizing(
  isolates: null,
  pool: null,
  server: true,
  hashing: 1,
  processors: usableProcessors,
  memory: usableMemory,
  budget: isolateRunBudget(),
).isolates;

/// A server's application with sessions, booted; [server] sizes it as a
/// server does.
Future<Application> _booted(
  Map<String, String> env, {
  bool server = true,
  ApplicationBuilder Function(ApplicationBuilder builder)? configure,
}) async {
  final builder = Application.configure(basePath: Directory.systemTemp.path)
      .withEnv({
        'APP_ENV': 'production',
        'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        'DB_CONNECTION': 'pgsql',
        'LOG_CHANNEL': 'null',
        ...env,
      })
      .withSession();
  final app = (configure?.call(builder) ?? builder).create();
  if (server) {
    app.sizeForServing();
  }
  await app.boot();
  addTearDown(app.shutdown);
  return app;
}

void main() {
  final several = (_auto() ?? 1) > 1;
  final skip = several ? null : 'auto is one isolate here anyway';

  group('APP_ISOLATES unset is held to one isolate by sessions kept in '
      'each:', () {
    for (final (env, setting) in [
      (const {'SESSION_DRIVER': 'array'}, 'SESSION_DRIVER=array'),
      (
        const {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'memory'},
        'SESSION_STORE=memory',
      ),
      (
        const {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'array'},
        'SESSION_STORE=array',
      ),
    ]) {
      test(setting, () async {
        final app = await _booted(env);
        expect(app.env.integer('APP_ISOLATES'), 1);
        expect(app.serverSizing!.isolateState, [setting]);
        expect(
          app.describeServerSizing(),
          contains('1 HTTP isolate ($setting keeps its state in each isolate'),
        );
      });
    }

    test('the cache driver on the default store, when that is memory: both '
        'named', () async {
      final app = await _booted(const {
        'SESSION_DRIVER': 'cache',
        'CACHE_STORE': 'memory',
      });
      expect(app.serverSizing!.isolateState, [
        'CACHE_STORE=memory',
        'SESSION_DRIVER=cache',
      ]);
    });

    test('a cache store of one isolate that only the booted application '
        'shows: held after boot', () async {
      final app = await _booted(
        const {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'near'},
        configure: (builder) =>
            builder.withCacheStore('near', (c) => MemoryStore()),
      );
      expect(app.env.integer('APP_ISOLATES'), _auto());
      expect(app.holdForIsolateState(), ['SESSION_STORE=near']);
      expect(app.serverSizing!.isolates, 1);
    }, skip: skip);

    for (final env in [
      const {'SESSION_DRIVER': 'cache'},
      const {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'process'},
      const {'SESSION_DRIVER': 'database'},
      const {'SESSION_DRIVER': 'file'},
    ]) {
      test('not for $env', () async {
        final app = await _booted(env);
        expect(app.env.integer('APP_ISOLATES'), _auto());
        expect(app.isolateScopedSettings(), isEmpty);
      });
    }
  });

  test('several processes: sessions of each isolate or of the process '
      'store are told; shared ones are not', () async {
    for (final (env, setting, scope) in [
      (
        const {'SESSION_DRIVER': 'array'},
        'SESSION_DRIVER=array',
        StateScope.isolate,
      ),
      (
        const {'SESSION_DRIVER': 'cache'},
        'SESSION_DRIVER=cache',
        StateScope.process,
      ),
      (
        const {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'process'},
        'SESSION_STORE=process',
        StateScope.process,
      ),
    ]) {
      final app = await _booted(env);
      final told = app.processLocalState(2);
      expect(
        [for (final kept in told) kept.setting],
        [setting],
        reason: '$env',
      );
      expect(told.single.scope, scope);
      expect(told.single.advice, startsWith('With 2 processes, $setting '));
    }
    for (final env in [
      const {'SESSION_DRIVER': 'database'},
      const {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'database'},
      // Its files are the machine's: the processes share them.
      const {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'file'},
    ]) {
      final app = await _booted(env);
      expect(app.processLocalState(2), isEmpty, reason: '$env');
    }
  });

  test('a number of isolates: the advice, as for the cache', () async {
    final app = await _booted(const {
      'SESSION_DRIVER': 'array',
      'APP_ISOLATES': '3',
    });
    expect(app.serverSizing, isNull);
    final advice = app.isolateLocalState(3).single;
    expect(advice.setting, 'SESSION_DRIVER=array');
    expect(
      advice.advice,
      allOf(
        startsWith('With 3 HTTP isolates, SESSION_DRIVER=array keeps '),
        contains('log'),
      ),
    );
  });

  test('a command is not sized', () async {
    final app = await _booted(const {'SESSION_DRIVER': 'array'}, server: false);
    expect(app.serverSizing, isNull);
  });

  group('the cache driver reads past the near cache of the process '
      'store', () {
    test('its handler has no near copy', () async {
      final app = await _booted(const {
        'SESSION_DRIVER': 'cache',
        'CACHE_PROCESS_L1_TTL': '5m',
      });
      final handler =
          app.container.make<SessionManager>().handler as CacheSessionHandler;
      expect((handler.cache.store as ProcessStore).l1Ttl, isNull);
      // The default store keeps its near cache.
      final store = app.container.make<CacheManager>().store().store;
      expect((store as ProcessStore).l1Ttl, const Duration(minutes: 5));
      expect(
        handler.cache.prefix,
        app.container.make<CacheManager>().store().prefix,
      );
    });

    test('a logout elsewhere is seen at once', () async {
      final app = await _booted(const {
        'SESSION_DRIVER': 'cache',
        'CACHE_PROCESS_L1_TTL': '5m',
      });
      final handler = app.container.make<SessionManager>().handler;
      final cache = app.container.make<CacheManager>().store();
      await app.run(() async {
        await handler.write('abc', 'logged in');
        expect(await handler.read('abc'), 'logged in');
        // Another isolate logs out: the coordinator forgets the session,
        // while this isolate's near copy of the default store keeps it.
        await cache.get<String>('abc');
        await ProcessStore(app.container.make<CoordinatorChannel>())
            .forget('${cache.prefix}abc');
        expect(await cache.get<String>('abc'), 'logged in');
        expect(await handler.read('abc'), isNull);
      });
    });
  });
}
