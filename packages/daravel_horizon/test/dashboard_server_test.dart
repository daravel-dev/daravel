import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/commands.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:test/test.dart';

Application productionApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'production',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'memory',
        })
        .withLogLevel(LogLevel.critical)
        .withHorizon(createApp: productionApp)
        .create();

Application serverApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'memory',
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          web: (r) => r.get('/secret', (Request q) => Response.text('app')),
        )
        .withHorizon(createApp: serverApp)
        .create();

/// An application whose environment narrows the request limits of `serve`.
Application strictApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'memory',
          'HTTP_MAX_HEADERS': '10',
          'HTTP_MAX_HEADER_BYTES': '4096',
          'HTTP_MAX_HEADER_LINE_BYTES': '1024',
          'HTTP_MAX_IN_FLIGHT': '7',
          'HTTP_MAX_QUEUE_DELAY': '250ms',
          'HTTP_MAX_CONCURRENCY': '3',
          'HTTP_MAX_BODY': '2048',
          'HTTP_REQUEST_TIMEOUT': '11s',
          'HTTP_IDLE_TIMEOUT': '13s',
          'SHUTDOWN_TIMEOUT': '17s',
          'HTTP_ACCESS_LOG': 'false',
        })
        .withLogLevel(LogLevel.critical)
        .withHorizon(createApp: strictApp)
        .create();

void main() {
  test('horizon --dashboard addresses', () {
    expect(HorizonCommand.parseAddress(':8090'), ('127.0.0.1', 8090));
    expect(HorizonCommand.parseAddress('0.0.0.0:9000'), ('0.0.0.0', 9000));
    expect(HorizonCommand.parseAddress('8090'), isNull);
    expect(HorizonCommand.parseAddress(':99999'), isNull);
  });

  test('the dashboard server does not bind in production without APP_KEY '
      '(#350)', () async {
    final app = productionApp();
    await app.boot();
    addTearDown(app.shutdown);
    await expectLater(
      HorizonCommand.serveDashboard(app, host: '127.0.0.1', port: 0),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          allOf(contains('APP_KEY'), contains('dartisan key:generate')),
        ),
      ),
    );
  });

  test(
    'horizon --dashboard refuses before its supervisors start (#350)',
    () async {
      final runner = CommandRunner<int>('dartisan', 'test');
      for (final factory in horizonCommands) {
        runner.addCommand(factory(productionApp));
      }
      final out = _Capture();
      addTearDown(out.close);
      await expectLater(
        IOOverrides.runZoned(
          () => runner.run(['horizon', '--dashboard', '127.0.0.1:0']),
          stdout: () => out,
        ),
        throwsA(isA<ConfigException>()),
      );
      expect('${out.text}', isNot(contains('Horizon started')));
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'horizon --dashboard refuses a limit serve refuses before its supervisors '
    'start (#807)',
    () async {
      Application badApp() =>
          Application.configure(basePath: Directory.systemTemp.path)
              .withEnv({
                'APP_ENV': 'testing',
                'DB_DATABASE': ':memory:',
                'QUEUE_CONNECTION': 'memory',
                'HTTP_MAX_HEADERS': '-1',
              })
              .withLogLevel(LogLevel.critical)
              .withHorizon(createApp: badApp)
              .create();
      final runner = CommandRunner<int>('dartisan', 'test');
      for (final factory in horizonCommands) {
        runner.addCommand(factory(badApp));
      }
      final out = _Capture();
      addTearDown(out.close);
      await expectLater(
        IOOverrides.runZoned(
          () => runner.run(['horizon', '--dashboard', '127.0.0.1:0']),
          stdout: () => out,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.name,
            'name',
            'HTTP_MAX_HEADERS',
          ),
        ),
      );
      expect('${out.text}', isNot(contains('Horizon started')));
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'the dashboard server answers Horizon\'s routes and nothing else',
    () async {
      HorizonDashboard.auth((Request request) => true);
      addTearDown(() => HorizonDashboard.auth(null));
      final app = serverApp();
      await app.boot();
      addTearDown(app.shutdown);
      final engine = await HorizonCommand.serveDashboard(
        app,
        host: '127.0.0.1',
        port: 0,
      );
      addTearDown(engine.stop);
      final client = HttpClient();
      addTearDown(client.close);
      Future<(int, String)> get(String path) async {
        final response = await (await client.get(
          '127.0.0.1',
          engine.port!,
          path,
        )).close();
        return (response.statusCode, await utf8.decodeStream(response));
      }

      final (status, body) = await get('/horizon/api/stats');
      expect(status, 200, reason: body);
      expect(jsonDecode(body), containsPair('status', 'inactive'));
      expect((await get('/horizon')).$1, 200);
      expect((await get('/secret')).$1, 404, reason: 'not the app\'s routes');
    },
  );

  test('the dashboard server applies the request limits of the environment, '
      'as serve does (#807)', () async {
    HorizonDashboard.auth((Request request) => true);
    addTearDown(() => HorizonDashboard.auth(null));
    final app = strictApp();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = await HorizonCommand.serveDashboard(
      app,
      host: '127.0.0.1',
      port: 0,
    );
    addTearDown(engine.stop);
    final client = HttpClient();
    addTearDown(client.close);
    Future<int> get(List<(String, String)> headers) async {
      final request = await client.get(
        '127.0.0.1',
        engine.port!,
        '/horizon/api/stats',
      );
      for (final (name, value) in headers) {
        request.headers.add(name, value);
      }
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    }

    expect(await get(const []), 200);
    expect(await get([for (var i = 0; i < 20; i++) ('x-$i', '$i')]), 431);
    expect(await get([('x-pad', 'p' * 2000)]), 431);
    expect(await get([for (var i = 0; i < 5; i++) ('x-$i', 'p' * 900)]), 431);

    final options = engine.options;
    expect(options.host, '127.0.0.1');
    expect(options.handleSignals, isFalse);
    expect(options.maxHeaders, 10);
    expect(options.maxHeaderBytes, 4096);
    expect(options.maxHeaderLineBytes, 1024);
    expect(options.maxInFlight, 7);
    expect(options.maxQueueDelay, const Duration(milliseconds: 250));
    expect(options.maxConcurrency, 3);
    expect(options.maxBodyBytes, 2048);
    expect(options.requestTimeout, const Duration(seconds: 11));
    expect(options.idleTimeout, const Duration(seconds: 13));
    expect(options.shutdownTimeout, const Duration(seconds: 17));
    expect(options.accessLog, isFalse);
  });

  test('in production without HTTP_MAX_* the dashboard server gets the '
      'defaults of serve (#807)', () async {
    HorizonDashboard.auth((Request request) => true);
    addTearDown(() => HorizonDashboard.auth(null));
    final app = productionAppWithKey();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = await HorizonCommand.serveDashboard(
      app,
      host: '127.0.0.1',
      port: 0,
    );
    addTearDown(engine.stop);
    expect(engine.options.maxQueueDelay, ServeOptions.defaultMaxQueueDelay);
    expect(engine.options.concurrency?.isAuto, isTrue);
  });
}

Application productionAppWithKey() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'production',
          'APP_KEY':
              'base64:${base64Encode(List<int>.generate(32, (i) => i + 7))}',
          // Empty means the default, whatever the shell running the test sets.
          'HTTP_MAX_QUEUE_DELAY': '',
          'HTTP_MAX_CONCURRENCY': '',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'memory',
        })
        .withLogLevel(LogLevel.critical)
        .withHorizon(createApp: productionAppWithKey)
        .create();

/// What the command writes to stdout.
final class _Capture implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  Future<void> close() async {}

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}
