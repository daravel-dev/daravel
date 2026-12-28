import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

/// Top-level factory: sendable to worker isolates.
Application headerLimitsApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.error)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/ok', (_) => 'ok');
          },
        )
        .create();

/// The workers of a supervisor serve with the options the supervisor was
/// given: each worker builds its own from them, field by field.
void main() {
  /// Sends `GET /ok` with `host: x` and [headers]; the status of the reply.
  Future<int> send(int port, List<(String, String)> headers) async {
    final socket = await Socket.connect('127.0.0.1', port);
    final received = BytesBuilder();
    final done = Completer<void>();
    socket
        .timeout(const Duration(seconds: 1), onTimeout: (sink) => sink.close())
        .listen(
          received.add,
          onError: (Object _) => done.isCompleted ? null : done.complete(),
          onDone: () => done.isCompleted ? null : done.complete(),
          cancelOnError: true,
        );
    socket.write(
      'GET /ok HTTP/1.1\r\nhost: x\r\nconnection: close\r\n'
      '${headers.map((h) => '${h.$1}: ${h.$2}\r\n').join()}\r\n',
    );
    await socket.flush();
    await done.future;
    socket.destroy();
    return int.parse(latin1.decode(received.takeBytes()).split(' ')[1]);
  }

  test('the workers of a supervisor apply the header limits of its '
      'options', () async {
    final port = await freePort();
    final supervisor = Supervisor(
      headerLimitsApp,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 2,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 5),
        readyTimeout: const Duration(seconds: 60),
        // Each far below its default, so a request over one of them is
        // within the defaults.
        maxHeaders: 8,
        maxHeaderLineBytes: 200,
        maxHeaderBytes: 600,
      ),
      logger: Logger(minimumLevel: LogLevel.error),
    );
    await supervisor.start().timeout(const Duration(seconds: 75));
    addTearDown(supervisor.stop);

    // Several times each: the workers take the connections in turn.
    for (var round = 0; round < 4; round++) {
      expect(await send(port, [('a', '1'), ('b', '2')]), 200);
      expect(
        await send(port, [for (var i = 0; i < 12; i++) ('h$i', '1')]),
        431,
        reason: 'fourteen headers, the limit is eight',
      );
      expect(
        await send(port, [('long', 'v' * 300)]),
        431,
        reason: 'one line of over 300 bytes, the limit is 200',
      );
      expect(
        await send(port, [for (var i = 0; i < 4; i++) ('p$i', 'v' * 170)]),
        431,
        reason:
            'over 700 bytes in all, the limit is 600; six headers, no '
            'line over 200',
      );
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a worker is given every option of ServeOptions, or it is listed '
      'here with the reason', () {
    // Told to the worker another way, or not a worker's to have.
    const elsewhere = {
      'embedQueue': 'SERVER_EMBED_QUEUE, set in the worker environment',
      'embedScheduler':
          'SERVER_EMBED_SCHEDULER, set in the worker '
          'environment',
      'embedWorkers': 'SERVER_EMBED_WORKERS, set in the worker environment',
      'embedQueueWorkers':
          'SERVER_EMBED_QUEUE_WORKERS, set in the worker environment',
      // One watch per process: a worker's own would warn once per isolate
      // and could only restart itself, which gives no memory back.
      'memory':
          'the supervisor watches it: the workers are isolates of its process '
          'and share its heap and limit (memory_restart_test.dart)',
      'reportForcedStop':
          'the exit code is that of the process: a worker says in its census '
          'what it cut off, whatever the setting (Supervisor.wasForced)',
    };
    final engine = File('lib/src/http/server_engine.dart').readAsStringSync();
    final constructor = RegExp(
      r'const ServeOptions\(\{(.*?)\}\);',
      dotAll: true,
    ).firstMatch(engine)!.group(1)!;
    final options = [
      for (final match in RegExp(r'this\.(\w+)').allMatches(constructor))
        match.group(1)!,
    ];
    expect(options.length, greaterThan(15), reason: 'the constructor is read');

    final supervisor = File('lib/src/server/supervisor.dart')
        .readAsStringSync();
    final built = RegExp(
      r'final engineOptions = ServeOptions\((.*?)\n    \);',
      dotAll: true,
    ).firstMatch(supervisor)!.group(1)!;
    final given = {
      for (final match in RegExp(
        r'^\s*(\w+):',
        multiLine: true,
      ).allMatches(built))
        match.group(1)!,
    };

    expect(
      [
        for (final option in options)
          if (!given.contains(option) && !elsewhere.containsKey(option)) option,
      ],
      isEmpty,
      reason: 'a worker would serve with the default of these',
    );
    expect(
      elsewhere.keys.where(given.contains),
      isEmpty,
      reason: 'listed as told elsewhere, and given too',
    );
  });
}
