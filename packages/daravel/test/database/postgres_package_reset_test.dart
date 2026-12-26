@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `DB_PGSQL_CLIENT=package`: a connection that is reset fails what waits for
/// it, and that is all. The end of the connection fails with it as well, and who
/// only waits for that left it unheard, which ends a command or a queue worker.
///
/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`;
/// skipped without it, and where a socket cannot be reset as Linux does it.
void main() {
  final url = Uri.parse(Platform.environment['DARAVEL_TEST_PG'] ?? '');

  /// Resets each connection when the client has sent [messages].
  Future<int> resetting(int messages) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((client) async {
      client.done.ignore();
      // Closed by the end of the client's side.
      // ignore: close_sinks
      final postgres = await Socket.connect(url.host, url.port);
      postgres.done.ignore();
      postgres.listen(client.add, onError: (_) {});
      var left = messages;
      client.listen(
        (bytes) {
          if (--left > 0) {
            postgres.add(bytes);
          } else if (left == 0) {
            // SO_LINGER of no time.
            client
              ..setRawOption(RawSocketOption(1, 13, Uint8List(8)..first = 1))
              ..destroy();
            postgres.destroy();
          }
        },
        onError: (_) {},
        onDone: postgres.destroy,
      );
    });
    return server.port;
  }

  /// The errors nobody was told of while [use] met a reset at one message
  /// after the other.
  Future<List<String>> unheard(
    Future<void> Function(PostgresDriver driver) use,
  ) async {
    final errors = <String>[];
    for (var messages = 1; messages <= 14; messages++) {
      final port = await resetting(messages);
      final ended = Completer<void>();
      unawaited(
        runZonedGuarded(() async {
          final driver = PostgresDriver(
            host: '127.0.0.1',
            port: port,
            database: url.pathSegments.last,
            username: url.userInfo.split(':').first,
            password: url.userInfo.split(':').last,
            sslMode: PostgresSslMode.disable,
            client: PostgresClient.package,
          );
          try {
            await use(driver);
          } on Object {
            // Told, as it must be.
          }
          await driver.close();
          await Future<void>.delayed(const Duration(milliseconds: 20));
          ended.complete();
        }, (error, _) => errors.add('at message $messages: $error')),
      );
      await ended.future;
    }
    return errors;
  }

  group(
    'a reset is told once:',
    () {
      test('to a query', () async {
        expect(
          await unheard((driver) async {
            await driver.connect();
            for (var i = 0; i < 10; i++) {
              await driver.select(r'SELECT $1::int AS n', [i]);
            }
          }),
          isEmpty,
        );
      });

      test('to a listener', () async {
        expect(
          await unheard(
            (driver) => driver
                .listen('c')
                .drain<void>()
                .timeout(const Duration(milliseconds: 500)),
          ),
          isEmpty,
        );
      });

      test('to who holds a lock', () async {
        expect(
          await unheard((driver) async {
            final lock = await driver.advisoryLock(
              'reset',
              wait: const Duration(seconds: 1),
            );
            await lock?.release();
          }),
          isEmpty,
        );
      });
    },
    skip: url.host.isEmpty || !Platform.isLinux
        ? 'needs DARAVEL_TEST_PG and Linux'
        : null,
  );
}
