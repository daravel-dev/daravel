import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'embedded_respawn_test.dart' show until;

/// Top-level: its worker ends at once, and its shutdown waits for something
/// that never comes.
Application hangingApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'sync',
        })
        .withLogLevel(LogLevel.error)
        .withProviders(const [_NeverReleased()])
        .withEmbeddedWorker('short', (app, control) async => 0)
        .create();

final class _NeverReleased extends ServiceProvider {
  const _NeverReleased();

  @override
  Future<void> shutdown(Container container) => Completer<void>().future;
}

void main() {
  test(
    'an embedded worker whose shutdown never ends is started again',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final log = MemoryHandler();
      final embedded = EmbeddedWorkers(
        hangingApp,
        roles: const [],
        custom: const ['short'],
        logger: Logger(handlers: [log]),
        crashDelay: (_) => Duration.zero,
      );
      await embedded.start();
      addTearDown(embedded.stop);
      await until(
        () => log.matching(LogLevel.info, 'isolate started').length > 2,
        'the third start',
      );
    },
  );
}
