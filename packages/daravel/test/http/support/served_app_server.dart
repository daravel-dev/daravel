import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

/// An application served as a project serves it, by
/// `Application.serveWith` from `main`, for served_application_test.dart.
///
///     served_app_server <port> [<isolates>]
///
/// Its directory is the environment's `SERVED_DIRECTORY`. It logs as JSON
/// lines on its output and answers `/metrics`. `GET /__stop` shuts the
/// application down: with one isolate the process then ends, with code 0.

/// The application of this isolate, for the route that shuts it down.
Application? _served;

String get _isolate => Isolate.current.debugName ?? 'main';

Stream<List<int>> _chunks(int count, int size) async* {
  final chunk = Uint8List(size)..fillRange(0, size, 0x78);
  for (var i = 0; i < count; i++) {
    yield chunk;
  }
}

/// Top level and without parameters: a worker isolate calls it too.
Application createApp() {
  final directory = Platform.environment['SERVED_DIRECTORY']!;
  final app = Application.configure(basePath: directory)
      .withEnv({
        'APP_ENV': Platform.environment['SERVED_ENV'] ?? 'production',
        'APP_DEBUG': 'false',
        'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': '$directory${Platform.pathSeparator}db.sqlite',
        'LOG_CHANNEL': 'json',
        'METRICS_ENABLED': 'true',
        // With the workers of `Concurrency` (1 to 4): 10 to 13 isolates
        // that can be busy for one HTTP isolate, 21 to 27 for two. The VM
        // runs 16 at a time.
        'HASH_CONCURRENCY': '8',
        if (Platform.environment['SERVED_EMBED_SCHEDULER'] == 'true')
          'SERVER_EMBED_SCHEDULER': 'true',
      })
      .withRouting(
        apiPrefix: '',
        api: (router) => router
          ..get('/ok', (_) => 'ok $_isolate')
          // 1024 bytes of the 4096 it declares.
          ..get(
            '/short',
            (_) => Response.stream(
              _chunks(1, 1024),
              contentType: 'application/octet-stream',
              contentLength: 4096,
            ),
          )
          // A future nothing awaits fails after the answer.
          ..get('/fails-later', (_) {
            unawaited(
              Future<void>.delayed(
                const Duration(milliseconds: 20),
                () => throw StateError('later'),
              ),
            );
            return 'ok';
          })
          // Hands the server's own zone an error nothing catches, of a
          // `kind`.
          ..get('/__inject', (request) {
            final Object error = switch (request.query['kind']) {
              'stack-overflow' => const StackOverflowError(),
              'exception' => const FormatException('handed to the server'),
              _ => StateError('handed to the server'),
            };
            _served!.engine!.zone.run(() {
              Future<void>.error(error);
            });
            return 'handed $_isolate';
          })
          ..get('/__stop', (_) {
            Timer(
              const Duration(milliseconds: 50),
              () => unawaited(_served?.shutdown()),
            );
            return 'stopping';
          }),
      )
      .create();
  _served = app;
  return app;
}

Future<void> main(List<String> arguments) async {
  exitCode = await Application.serveWith(
    createApp,
    host: '127.0.0.1',
    port: int.parse(arguments[0]),
    isolates: arguments.length > 1 ? int.parse(arguments[1]) : 1,
  );
}
