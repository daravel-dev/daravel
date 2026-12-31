import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_reverb/daravel_reverb.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import '../../daravel/test/http/support/engine.dart';

final String secretA = 'a' * 32;
final String secretB = 'b' * 32;

Application appWith({
  Map<String, String> env = const {},
  String dashboard = '/reverb',
  List<Object> middleware = const [],
  List<ServiceProvider> beforeReverb = const [],
  List<ServiceProvider> afterReverb = const [],
  List<Migration> migrations = const [],
  ReverbAppsFactory apps = ReverbApps.fromSource,
  bool tenants = false,
}) {
  final builder =
      Application.configure(
            basePath: Directory.systemTemp.createTempSync('reverb_dash_').path,
          )
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'METRICS_ENABLED': 'true',
            'QUEUE_SIGNAL_STORE': 'file',
            'REVERB_APP_ID': '42',
            'REVERB_APP_KEY': 'key-a',
            'REVERB_APP_SECRET': secretA,
            'REVERB_APPS': jsonEncode([
              {
                'app_id': '7',
                'key': 'key-b',
                'secret': secretB,
                'allowed_origins': ['b.example.com'],
                'max_connections': 5,
              },
            ]),
            ...env,
          })
          .withLogLevel(LogLevel.critical)
          .withMigrations(migrations)
          .withBroadcasting(authMiddleware: const []);
  builder
    ..withProviders(beforeReverb)
    ..withReverb(apps: apps, dashboard: dashboard, middleware: middleware)
    ..withProviders(afterReverb);
  if (tenants) {
    builder.withDatabaseConnection(
      'tenants',
      (_) => const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
    );
  }
  return builder.create();
}

/// An application's own provider: it finds, and has no list.
final class _OwnProvider implements BroadcastAppProvider {
  const _OwnProvider();

  @override
  BroadcastApp? byKey(String key) => null;

  @override
  BroadcastApp? byId(String id) => null;
}

final class _ApplicationRoute extends ServiceProvider {
  const _ApplicationRoute({this.fallback = false});

  final bool fallback;

  @override
  void boot(Container container) {
    final router = container.make<Router>();
    if (fallback) {
      router.fallback((_) => 'application fallback');
    } else {
      router.get('/{slug}', (_) => 'application route');
    }
  }
}

/// Stands in for `['auth', 'can:viewReverb']`: refuses everyone.
final class _Refuse implements Middleware {
  const _Refuse();

  @override
  Future<Response> handle(Request request, Next next) async =>
      Response(status: 403);
}

/// Stands in for a middleware that lets the operator through.
final class _Allow implements Middleware {
  const _Allow();

  @override
  Future<Response> handle(Request request, Next next) => next(request);
}

Future<Application> booted(Application app) async {
  await app.boot();
  addTearDown(app.shutdown);
  return app;
}

void main() {
  // APP_ENV=testing opens nothing: these tests let every request in. The
  // gate itself: test/dashboard_gate_test.dart.
  setUp(() => ReverbDashboard.auth((_) => true));
  tearDown(() => ReverbDashboard.auth(null));

  test('no routes with an empty dashboard path', () async {
    final app = await booted(appWith(dashboard: ''));
    final client = TestClient(app);
    expect((await client.get('/reverb')).status, 404);
    expect((await client.get('/reverb/api/stats')).status, 404);
    // The HTTP application does not watch for reverb:restart.
    expect(app.container.resolved<ReverbRestartWatcher>(), isNull);
  });

  test('the page: tabs, CSP nonce, hardening headers, no secret', () async {
    final app = await booted(appWith());
    final client = TestClient(app);
    final page = await client.get('/reverb');
    expect(page.status, 200);
    final csp = page.headers['content-security-policy']!;
    final nonce = RegExp(r"'nonce-([^']+)'").firstMatch(csp)![1]!;
    expect(page.body, contains('nonce="$nonce"'));
    expect(csp, contains("default-src 'none'"));
    expect(page.headers['x-frame-options'], 'DENY');
    expect(page.headers['cache-control'], 'no-store');
    expect(page.body, isNot(contains('src="http')));
    final again = await client.get('/reverb/workers');
    expect(again.status, 200);
    expect(again.headers['content-security-policy'], isNot(csp));
    expect((await client.get('/reverb/nope')).status, 404);
    expect(app.router.routes.map((r) => r.routeName), contains('reverb.index'));
  });

  test('an htmx request for a page loads it as a whole page (#670)', () async {
    final app = await booted(appWith());
    final client = TestClient(app);
    const htmx = {'HX-Request': 'true', 'HX-Boosted': 'true'};
    for (final path in ['/reverb', '/reverb/workers']) {
      final boosted = await client.get(path, headers: htmx);
      expect(boosted.status, 204, reason: path);
      expect(boosted.headers['hx-redirect'], path);
      expect(boosted.body, isNot(contains('<script')));
    }
    expect((await client.get('/reverb/nope', headers: htmx)).status, 404);
    final api = await client.get('/reverb/api/stats', headers: htmx);
    expect(api.status, 200);
    expect(api.headers['hx-redirect'], isNull);
  });

  test('an htmx request for a closed page is refused, not redirected '
      '(#670)', () async {
    ReverbDashboard.auth((_) => false);
    final client = TestClient(await booted(appWith()));
    const htmx = {'HX-Request': 'true', 'HX-Boosted': 'true'};
    for (final path in ['/reverb', '/reverb/workers']) {
      final closed = await client.get(path, headers: htmx);
      expect(closed.status, 403, reason: path);
      expect(closed.headers['hx-redirect'], isNull, reason: path);
    }
  }, tags: 'security');

  test('at the root, page URLs stay on this origin', () async {
    final app = await booted(appWith(dashboard: '/'));
    final page = await TestClient(app).get('/');
    expect(page.status, 200);
    expect(page.body, contains('data-base=""'));
    expect(page.body, contains('href="/overview"'));
    expect(page.body, isNot(contains('href="//')));
    expect(page.body, isNot(contains('data-base="/"')));
  });

  test(
    'at the root, application routes and fallback keep their paths',
    () async {
      ReverbDashboard.auth(null);
      for (final environment in ['local', 'production']) {
        final env = {
          'APP_ENV': environment,
          'APP_KEY': 'base64:${base64.encode(List.generate(32, (i) => i + 3))}',
        };
        for (final before in [true, false]) {
          final route = const _ApplicationRoute();
          final app = await booted(
            appWith(
              dashboard: '/',
              env: env,
              beforeReverb: before ? [route] : const [],
              afterReverb: before ? const [] : [route],
            ),
          );
          final response = await TestClient(app).get('/application-page');
          expect(response.status, 200, reason: '$environment before=$before');
          expect(response.body, 'application route');
        }
        final fallback = await booted(
          appWith(
            dashboard: '/',
            env: env,
            afterReverb: const [_ApplicationRoute(fallback: true)],
          ),
        );
        final response = await TestClient(fallback).get('/missing-page');
        expect(response.status, 200, reason: '$environment fallback');
        expect(response.body, 'application fallback');
      }
    },
    tags: 'security',
  );

  test('an unknown tab is a 404 in local and outside it', () async {
    ReverbDashboard.auth(null);
    for (final environment in ['local', 'production']) {
      final app = await booted(
        appWith(
          env: {
            'APP_ENV': environment,
            'APP_KEY':
                'base64:${base64.encode(List.generate(32, (i) => i + 3))}',
          },
        ),
      );
      expect(
        (await TestClient(app).get('/reverb/unknown-tab')).status,
        404,
        reason: environment,
      );
    }
  }, tags: 'security');

  test('api/stats is reverb:stats --json, api/apps has no secret', () async {
    final app = await booted(appWith());
    final client = TestClient(app);
    await app.run(() {
      final metrics = App.make<AppMetrics>()
        ..recordReverbConnection('42', 1)
        ..recordReverbSubscription('42', 'presence', 1)
        ..recordReverbMessage('42', 'in')
        ..recordReverbFanout('42', const Duration(microseconds: 300))
        ..recordReverbRejected('connection_quota', app: '7');
      return metrics;
    });
    final stats = (await client.get('/reverb/api/stats')).jsonMap;
    final a = (stats['apps']! as Map)['42']! as Map;
    expect(a['connections'], 1);
    expect(a['channels'], {'presence': 1});
    expect(a['messages_in'], 1);
    expect((a['fanout']! as Map)['count'], 1);
    expect(stats['rejected'], {'connection_quota': 1});
    expect(stats.keys, containsAll(['apps', 'workers', 'slow_clients']));

    final apps = await client.get('/reverb/api/apps');
    expect(apps.jsonMap['provider'], 'config');
    final list = apps.jsonMap['apps']! as List;
    expect(list.map((x) => (x! as Map)['id']), ['42', '7']);
    expect((list.first! as Map)['settings'], isTrue);
    expect(apps.body, isNot(contains(secretA)));
    expect(apps.body, isNot(contains(secretB)));
  }, tags: 'security');

  test('api/apps of the reverb_apps table: a refused row is listed as '
      'refused, the others as they are', () async {
    final app = await booted(
      appWith(
        env: {'REVERB_APPS_PROVIDER': 'database'},
        migrations: const [CreateReverbAppsTable()],
      ),
    );
    await app.run(() => App.make<Migrator>().run());
    await app.run(() async {
      for (final row in <Map<String, Object?>>[
        {'app_id': '8', 'key': 'key-c', 'secret': secretB},
        {
          'app_id': '9',
          'key': 'key-d',
          'secret': secretB,
          'max_message_size': 0,
        },
        {
          'app_id': '10',
          'key': 'key-e',
          'secret': secretB,
          'allowed_origins': 'example.com,app.example.com',
        },
        // The id of the settings app under another key: clients of that key
        // are served from the row.
        {'app_id': '42', 'key': 'key-f', 'secret': secretB},
      ]) {
        await DB.table('reverb_apps').insert(row);
      }
    });
    final apps = await TestClient(app).get('/reverb/api/apps');
    expect(apps.status, 200);
    final list = (apps.jsonMap['apps']! as List).cast<Map<String, Object?>>();
    expect(list.map((x) => x['id']), ['42', '10', '42', '8', '9']);
    expect(list[2]['key'], 'key-f');
    expect(list[2]['settings'], isNull);
    expect(list[3]['refused'], isNull);
    expect(list[3]['max_message_size'], 10000);
    expect(list[4]['key'], 'key-d');
    expect(list[4]['refused'], contains('max_message_size'));
    expect(list[1]['refused'], contains('not JSON'));
    expect(apps.body, isNot(contains(secretB)));
  });

  test('api/apps of withReverb(apps: ReverbApps.database(connection:)) reads '
      'that connection, whatever REVERB_APPS_PROVIDER says', () async {
    final app = await booted(
      appWith(
        apps: ReverbApps.database(connection: 'tenants'),
        tenants: true,
        migrations: const [CreateReverbAppsTable()],
      ),
    );
    await app.run(() async {
      final tenants = App.make<DatabaseManager>();
      await const CreateReverbAppsTable().up(
        SchemaBuilder(await tenants.executor('tenants')),
      );
      await tenants.table('reverb_apps', connection: 'tenants').insert({
        'app_id': '8',
        'key': 'key-c',
        'secret': secretB,
      });
    });
    final apps = await TestClient(app).get('/reverb/api/apps');
    expect(apps.status, 200, reason: apps.body);
    expect(apps.jsonMap['provider'], 'database');
    expect(apps.jsonMap['note'], isNull);
    final list = (apps.jsonMap['apps']! as List).cast<Map<String, Object?>>();
    expect(list.map((x) => x['id']), ['42', '8']);
    expect(list.map((x) => x['settings']), [true, null]);
  });

  test('api/apps of a table with more rows than it lists says so', () async {
    final app = await booted(
      appWith(
        env: {'REVERB_APPS_PROVIDER': 'database'},
        migrations: const [CreateReverbAppsTable()],
      ),
    );
    Future<void> insert(int from, int to) => app.run(
      () => DB.table('reverb_apps').insert([
        for (var i = from; i < to; i++)
          {'app_id': 'a$i', 'key': 'k$i', 'secret': secretB},
      ]),
    );
    await app.run(() => App.make<Migrator>().run());
    final client = TestClient(app);
    await insert(0, 500);
    var apps = (await client.get('/reverb/api/apps')).jsonMap;
    expect(apps['apps'], hasLength(501), reason: 'with the settings app');
    expect(apps['note'], isNull);
    await insert(500, 501);
    apps = (await client.get('/reverb/api/apps')).jsonMap;
    expect(apps['apps'], hasLength(501));
    expect(apps['note'], contains('first 500'));
    expect((await client.get('/reverb/apps')).body, contains('d.note'));
  });

  test('api/apps lists the applications the server serves', () async {
    // An entry of REVERB_APPS with the id of the settings replaces them.
    final replaced = await booted(
      appWith(
        env: {
          'REVERB_APPS': jsonEncode([
            {'app_id': '42', 'key': 'key-listed', 'secret': secretB},
          ]),
        },
      ),
    );
    var apps = (await TestClient(replaced).get('/reverb/api/apps')).jsonMap;
    var app = (apps['apps']! as List).single as Map<String, Object?>;
    expect(app['key'], 'key-listed');
    expect(app['settings'], isNull);

    final only = await booted(appWith(env: {'REVERB_APPS': ''}));
    apps = (await TestClient(only).get('/reverb/api/apps')).jsonMap;
    app = (apps['apps']! as List).single as Map<String, Object?>;
    expect(app['key'], 'key-a');
    expect(app['settings'], isTrue);

    final own = await booted(appWith(apps: (_) => const _OwnProvider()));
    apps = (await TestClient(own).get('/reverb/api/apps')).jsonMap;
    expect(apps['provider'], 'custom');
    expect(apps['apps'], isEmpty);
    expect(apps['note'], contains('cannot list'));
  });

  test('outside local, 403 without a callback or gate, mutations '
      'too', () async {
    ReverbDashboard.auth(null);
    final app = await booted(
      appWith(
        env: {
          'APP_ENV': 'production',
          'APP_KEY': 'base64:${base64.encode(List.generate(32, (i) => i + 3))}',
        },
      ),
    );
    final client = TestClient(app);
    for (final path in ['/reverb', '/reverb/api/stats', '/reverb/api/apps']) {
      final response = await client.get(path);
      expect(response.status, 403, reason: path);
      expect(response.body, isNot(contains(secretA)));
    }
    expect((await client.post('/reverb/api/restart')).status, 403);
    final signals = app.container.make<QueueManager>().signalStore!.store;
    expect(await signals.get(reverbRestartKey), isNull);
  }, tags: 'security');

  test('middleware runs before the gate and cannot open it', () async {
    final refused = await booted(appWith(middleware: [const _Refuse()]));
    expect((await TestClient(refused).get('/reverb')).status, 403);
    ReverbDashboard.auth(null);
    final passed = await booted(
      appWith(
        env: {
          'APP_ENV': 'production',
          'APP_KEY': 'base64:${base64.encode(List.generate(32, (i) => i + 3))}',
        },
        middleware: [const _Allow()],
      ),
    );
    expect((await TestClient(passed).get('/reverb')).status, 403);
  });

  test('api/restart puts the reverb:restart signal', () async {
    final app = await booted(appWith());
    final restarted = await TestClient(app).post('/reverb/api/restart');
    expect(restarted.status, 200);
    expect(restarted.jsonMap['restarting'], isTrue);
    final signals = app.container.make<QueueManager>().signalStore!.store;
    expect(await signals.get(reverbRestartKey), isA<int>());
  });

  test('api/stream sends a retry, updates, and ends when the server '
      'drains', () async {
    final app = await booted(appWith());
    final engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: Duration(seconds: 5),
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final response = await (await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}/reverb/api/stream'),
    )).close();
    expect(response.headers.contentType?.mimeType, 'text/event-stream');
    final text = StringBuffer();
    final ended = Completer<void>();
    response.transform(utf8.decoder).listen(text.write, onDone: ended.complete);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!'$text'.contains('event: update') &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect('$text', contains('retry: '));
    expect('$text', contains('event: update'));
    await engine.stop();
    await ended.future.timeout(const Duration(seconds: 10));
  });

  test('REVERB_METRICS_URL: the numbers of a reverb:start server', () async {
    // The WebSocket server, as reverb:start runs it.
    final ws = reverbServer(appWith)();
    await ws.boot();
    addTearDown(ws.shutdown);
    final engine = ServerEngine(
      ws,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: Duration(seconds: 5),
      ),
      kernel: ws.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    addTearDown(engine.stop);
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${engine.port}/app/key-a?protocol=7',
    );
    addTearDown(socket.close);
    expect(
      await socket.first.timeout(const Duration(seconds: 5)),
      contains('connection_established'),
    );

    // The HTTP application's dashboard reads it.
    final dashboard = await booted(
      appWith(
        env: {'REVERB_METRICS_URL': 'http://127.0.0.1:${engine.port}/metrics'},
      ),
    );
    final stats = (await TestClient(dashboard).get('/reverb/api/stats'))
        .jsonMap;
    expect(((stats['apps']! as Map)['42']! as Map)['connections'], 1);
  }, skip: dartIoOnly('relic_native serves no WebSocket'));

  test('REVERB_METRICS_URL that does not answer: 503 "Metrics unreachable" '
      'within the timeout, the token and the URL never shown', () async {
    // Accepts connections and never answers.
    final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final held = <Socket>[];
    silent.listen(held.add);
    addTearDown(() async {
      for (final s in held) {
        s.destroy();
      }
      await silent.close();
    });
    const token = 'metrics-token-do-not-leak';
    final url =
        'http://scraper:pass-do-not-leak@127.0.0.1:${silent.port}/metrics';
    final app = await booted(
      appWith(env: {'REVERB_METRICS_URL': url, 'METRICS_TOKEN': token}),
    );
    final client = TestClient(app);
    final watch = Stopwatch()..start();
    final stats = await client.get('/reverb/api/stats');
    expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
    expect(stats.status, 503);
    expect(stats.jsonMap['message'], startsWith('Metrics unreachable'));
    final page = await client.get('/reverb');
    for (final body in [stats.body, page.body]) {
      expect(body, isNot(contains(token)));
      expect(body, isNot(contains('pass-do-not-leak')));
    }
    final shown = jsonEncode(app.config.section<ReverbConfig>().toMap());
    expect(shown, isNot(contains('pass-do-not-leak')));
    expect(shown, contains('***@127.0.0.1'));
  }, tags: 'security');

  test('REVERB_METRICS_URL is read once a second, however many clients ask; '
      'a failure too', () async {
    var reads = 0;
    var fail = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((r) {
      reads++;
      r.response
        ..statusCode = fail ? 500 : 200
        ..write('# nothing\n')
        ..close();
    });
    freezeTime();
    final app = await booted(
      appWith(
        env: {'REVERB_METRICS_URL': 'http://127.0.0.1:${server.port}/metrics'},
      ),
    );
    final first = TestClient(app);
    final second = TestClient(app);
    for (var tick = 1; tick <= 2; tick++) {
      for (final client in [first, second]) {
        expect((await client.get('/reverb/api/stats')).status, 200);
      }
      expect(reads, tick, reason: 'one read a second');
      travel(const Duration(seconds: 1));
    }
    // A failing read is kept for its second as well.
    fail = true;
    for (final client in [first, second]) {
      expect((await client.get('/reverb/api/stats')).status, 503);
    }
    expect(reads, 3);
  });

  test('REVERB_METRICS_URL: a redirect is not followed, so the token goes '
      'to no other host', () async {
    var redirected = 0;
    final elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(elsewhere.close);
    elsewhere.listen((r) {
      redirected++;
      r.response.close();
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((r) {
      r.response
        ..statusCode = 302
        ..headers.set('location', 'http://127.0.0.1:${elsewhere.port}/steal')
        ..close();
    });
    final app = await booted(
      appWith(
        env: {
          'REVERB_METRICS_URL': 'http://127.0.0.1:${server.port}/metrics',
          'METRICS_TOKEN': 'metrics-token',
        },
      ),
    );
    final stats = await TestClient(app).get('/reverb/api/stats');
    expect(stats.status, 503);
    expect(stats.jsonMap['message'], contains('302'));
    expect(redirected, 0);
  }, tags: 'security');

  test('REVERB_METRICS_URL with a body that does not end: 503, and no '
      'more of it is read than metrics can be', () async {
    var sent = 0;
    // A plain socket: a HttpServer goes on taking what is written to a
    // connection that its client has closed, and nothing would tell it.
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final line = utf8.encode('reverb_connections{app="42"} 1\n' * 32768);
    server.listen((socket) async {
      socket.listen((_) {}, onError: (Object _) {});
      try {
        socket.write('HTTP/1.1 200 OK\r\nconnection: close\r\n\r\n');
        while (sent < 256 << 20) {
          socket.add(line);
          await socket.flush();
          sent += line.length;
        }
      } on Object {
        // The dashboard closed the connection.
      } finally {
        socket.destroy();
      }
    });
    final app = await booted(
      appWith(
        env: {'REVERB_METRICS_URL': 'http://127.0.0.1:${server.port}/metrics'},
      ),
    );
    final stats = await TestClient(app).get('/reverb/api/stats');
    expect(stats.status, 503);
    expect(stats.jsonMap['message'], contains('too long'));
    expect(sent, lessThan(64 << 20));
  });

  test('REVERB_METRICS_URL slow in each part: one timeout for all of '
      'it', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      const pause = Duration(milliseconds: 1300);
      try {
        await Future<void>.delayed(pause);
        r.response
          ..bufferOutput = false
          ..write('# nothing\n');
        await r.response.flush();
        for (var i = 0; i < 3; i++) {
          await Future<void>.delayed(pause);
          r.response.write('# nothing\n');
          await r.response.flush();
        }
        await r.response.close();
      } on Object {
        // The dashboard closed the connection.
      }
    });
    final app = await booted(
      appWith(
        env: {'REVERB_METRICS_URL': 'http://127.0.0.1:${server.port}/metrics'},
      ),
    );
    final watch = Stopwatch()..start();
    final stats = await TestClient(app).get('/reverb/api/stats');
    expect(stats.status, 503);
    // The answer began after 1.3 seconds: two more for the rest of it would
    // end after 3.3.
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 3200)));
  });

  test('the live page keeps "Metrics unreachable" on show: an update with an '
      'error does not say "Live"', () async {
    final app = await booted(appWith());
    final page = (await TestClient(app).get('/reverb')).body;
    final update = RegExp(r"addEventListener\('update',e=>\{(.*?)\}\);")
        .firstMatch(page)!
        .group(1)!;
    // render() shows the error in the same place.
    expect(page, contains('if(s.error){status(s.error);return;}'));
    expect(update, contains('render(d.stats,d.at);'));
    expect(update, contains("if(!d.stats.error)status('Live '"));
  });

  test('REVERB_METRICS_URL is http(s) only', () {
    final env = Env.fromMap({'REVERB_METRICS_URL': 'file:///etc/passwd'});
    final config = ConfigRepository()
      ..register<ReverbConfig>(ReverbConfig.fromEnv(env))
      ..register<BroadcastConfig>(BroadcastConfig.fromEnv(env));
    expect(
      ReverbConfig.check(env, config).where((i) => i.isError).single.message,
      contains('REVERB_METRICS_URL'),
    );
  }, tags: 'security');
}
