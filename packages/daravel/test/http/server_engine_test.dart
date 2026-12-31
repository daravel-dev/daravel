import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/in_time.dart';

void main() {
  test('the access log measures the response, not deferred work', () async {
    // From before the request to the start of the deferred work: the server
    // measures inside this span, however slow the machine is.
    final watch = Stopwatch();
    var deferredAt = Duration.zero;
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/slow-defer', (request) {
              request.defer(() {
                deferredAt = watch.elapsed;
                return Future<void>.delayed(const Duration(seconds: 1));
              });
              return 'ok';
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final memory = MemoryHandler();
    final engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: [memory]),
    );
    await engine.start();
    addTearDown(engine.stop);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    await expectInTime(() async {
      memory.records.clear();
      watch
        ..reset()
        ..start();
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${engine.port}/slow-defer'),
      );
      await (await request.close()).drain<void>();

      final deadline = DateTime.now().add(const Duration(seconds: 20));
      LogRecord? access;
      while (access == null && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        access = memory.records
            .where((r) => r.message.startsWith('GET /slow-defer 200'))
            .firstOrNull;
      }
      expect(access, isNotNull, reason: 'access log line was not written');
      final ms = double.parse(
        RegExp(r'([\d.]+)ms$').firstMatch(access!.message)!.group(1)!,
      );
      expect(ms, lessThanOrEqualTo(deferredAt.inMicroseconds / 1000));
      // The deferred work takes a second.
      return late(
        Duration(microseconds: (ms * 1000).round()),
        const Duration(milliseconds: 800),
        'the time in the access line',
      );
    });
  });
  test('HTTP_ACCESS_LOG=false writes no access line', () async {
    expect(ServeOptions.fromEnv(Env.fromMap(const {})).accessLog, isTrue);
    final options = ServeOptions.fromEnv(
      Env.fromMap(const {'HTTP_ACCESS_LOG': 'false'}),
      host: '127.0.0.1',
      port: 0,
    );
    expect(options.accessLog, isFalse);
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get('/quiet', (_) => 'ok'),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final memory = MemoryHandler();
    final engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        accessLog: options.accessLog,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [memory]),
    );
    await engine.start();
    addTearDown(engine.stop);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}/quiet'),
    );
    final response = await request.close();
    expect(
      await response.transform(const SystemEncoding().decoder).join(),
      'ok',
    );
    // The access line would be written before the request leaves the
    // in-flight count.
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (engine.inFlight > 0 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(engine.inFlight, 0);
    expect(
      memory.records.where((r) => r.message.startsWith('GET /quiet')),
      isEmpty,
    );
  });
}
