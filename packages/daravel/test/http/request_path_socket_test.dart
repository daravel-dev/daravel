import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What the server does once for every request, and may leave out for one
/// that does not need it: nothing here may show that it did.
void main() {
  late HttpClient client;
  setUp(() => client = HttpClient());
  tearDown(() => client.close(force: true));

  Future<ServerEngine> serve(
    void Function(Router router) routes, {
    Logger? logger,
    ServeOptions options = const ServeOptions(
      host: '127.0.0.1',
      port: 0,
      handleSignals: false,
    ),
    void Function(MiddlewareRegistry middleware)? middleware,
  }) async {
    var builder = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(apiPrefix: '', api: routes);
    if (middleware != null) {
      builder = builder.withMiddleware(middleware);
    }
    final app = builder.create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      options,
      kernel: app.kernel,
      logger: logger ?? Logger(handlers: []),
    );
    await engine.start();
    addTearDown(engine.stop);
    return engine;
  }

  Future<String> get(ServerEngine engine, String path) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}$path'),
    );
    final response = await request.close();
    return utf8.decodeStream(response);
  }

  /// Until no request is in flight: the access line is written before.
  Future<void> settled(ServerEngine engine) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (engine.inFlight > 0 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(engine.inFlight, 0);
  }

  group('the access line', () {
    test('goes to a handler from the moment it is added, and no longer than '
        'it is there', () async {
      final logger = Logger(handlers: []);
      final engine = await serve(
        (router) => router.get('/hello', (_) => 'ok'),
        logger: logger,
      );
      final memory = MemoryHandler();
      await get(engine, '/hello');
      await settled(engine);
      logger.addHandler(memory);
      await get(engine, '/hello');
      await settled(engine);
      final line = memory.records.single;
      expect(line.level, LogLevel.info);
      expect(line.message, matches(r'^GET /hello 200 \d+\.\d\dms$'));
      expect(line.context.keys, contains('request_id'));
      logger.removeHandler(memory);
      await get(engine, '/hello');
      await settled(engine);
      expect(memory.records, hasLength(1));
    });

    test('goes to a handler that the request itself added, also as it is '
        'terminated', () async {
      final logger = Logger(handlers: []);
      final memory = MemoryHandler();
      final engine = await serve((router) {
        router
          ..get('/now', (_) {
            logger.addHandler(memory);
            return 'ok';
          })
          ..get('/after', (request) {
            request.defer(() => logger.addHandler(memory));
            return 'ok';
          });
      }, logger: logger);
      for (final path in ['/now', '/after']) {
        await get(engine, path);
        await settled(engine);
        expect(
          memory.records.single.message,
          matches(
            '^GET $path '
            r'200 \d+\.\d\dms$',
          ),
        );
        logger.removeHandler(memory);
        memory.records.clear();
      }
    });

    test('is dropped above info, and never goes to another channel', () async {
      final own = MemoryHandler();
      final other = MemoryHandler();
      final logger = Logger(minimumLevel: .warning, handlers: [own])
        ..registerChannel('audit', Logger(handlers: [other]));
      final engine = await serve(
        (router) => router.get('/hello', (_) {
          logger.warning('from the handler');
          logger.channelNamed('audit').info('to the channel');
          return 'ok';
        }),
        logger: logger,
      );
      await get(engine, '/hello');
      await settled(engine);
      expect(own.records.map((r) => r.message), ['from the handler']);
      expect(other.records.map((r) => r.message), ['to the channel']);
    });
  });

  test('Logger.writes says what log() does', () {
    for (final minimum in LogLevel.values) {
      for (final level in LogLevel.values) {
        final memory = MemoryHandler();
        final logger = Logger(minimumLevel: minimum, handlers: []);
        expect(logger.writes(level), isFalse);
        logger
          ..addHandler(memory)
          ..log(level, 'x');
        expect(logger.writes(level), memory.records.isNotEmpty);
      }
    }
  });
}
