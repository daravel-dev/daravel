import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

const int _size = 16 << 20;

/// Top-level factory: sendable to worker isolates.
Application sendTimeoutApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get(
            '/large',
            (_) => Response.bytes(Uint8List(_size), contentType: 'a/b'),
          ),
        )
        .create();

/// The workers of a supervisor serve with the options the supervisor was
/// given: each worker builds its own from them, field by field.
void main() {
  test('the workers of a supervisor give up a client that takes nothing for '
      'the send timeout of its options', () async {
    final port = await freePort();
    final supervisor = Supervisor(
      sendTimeoutApp,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 2,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 2),
        readyTimeout: const Duration(seconds: 60),
        sendTimeout: const Duration(seconds: 1),
      ),
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await supervisor.start().timeout(const Duration(seconds: 75));
    addTearDown(() => supervisor.stop());
    final socket = await Socket.connect('127.0.0.1', port);
    addTearDown(socket.destroy);
    socket.write('GET /large HTTP/1.1\r\nhost: x\r\n\r\n');
    // It reads nothing for several times the limit, then all there is: with
    // the connection open that would be the whole answer.
    await Future<void>.delayed(const Duration(seconds: 5));
    var got = 0;
    final ended = Completer<void>();
    socket.listen(
      (bytes) {
        got += bytes.length;
        if (got > _size) {
          ended.complete();
        }
      },
      onError: (Object _) => ended.isCompleted ? null : ended.complete(),
      onDone: () => ended.isCompleted ? null : ended.complete(),
      cancelOnError: true,
    );
    await ended.future.timeout(const Duration(seconds: 20));
    expect(got, lessThan(_size));
  }, skip: Platform.isLinux ? null : 'only Linux tells what a client took');
}
