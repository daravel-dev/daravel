import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:daravel_native/src/preflight.dart';
import 'package:test/test.dart';

/// In a file of its own: it is about the first request of an isolate.
void main() {
  final unavailable = nativeUnavailableReason();
  test('the first request is let go of after its answer', () async {
    WeakReference<Request>? first;
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HTTP_NATIVE_BACKEND': 'relic',
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get('/', (request) {
            first ??= WeakReference(request);
            return 'answer';
          }),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final server = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'native',
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
    );
    await server.start();
    addTearDown(() => server.stop(force: true));
    for (var i = 0; i < 3; i++) {
      final client = HttpClient();
      final request = await client.get('127.0.0.1', server.port!, '/');
      await (await request.close()).drain<void>();
      client.close();
    }
    expect(first, isNotNull);
    // Until a collection of the old generation has run.
    final kept = List<Uint8List?>.filled(8, null);
    for (var i = 0; i < 3000 && first!.target != null; i++) {
      kept[i % 8] = Uint8List(1 << 20);
      await Future<void>.delayed(Duration.zero);
    }
    expect(first!.target, isNull);
  }, skip: unavailable == null ? null : 'Not on this machine: $unavailable');
}
