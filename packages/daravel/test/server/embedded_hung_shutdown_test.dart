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
        .withShutdown((_) => Completer<void>().future)
        .withEmbeddedWorker('short', (app, control) async => 0)
        .create();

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
