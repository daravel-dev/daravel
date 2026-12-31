/// Who has connected, and waits in the kernel until the server has time to
/// accept the connection, and who waits behind others in the event loop:
/// `HTTP_MAX_QUEUE_DELAY` counts either wait as long as it really was, as
/// `LoopPatience` has it.
@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/accept_queue.dart';
import 'package:daravel/src/http/loop_patience.dart';
import 'package:test/test.dart';

void main() {
  const limit = 400;
  const burst = LoopPatience.burst * limit;
  late ServerEngine engine;
  late MemoryHandler log;

  Future<void> serve({
    Duration? maxQueueDelay = const Duration(milliseconds: limit),
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          health: '/up',
          api: (router) => router.any('/work/{ms}', (request) {
            sleep(Duration(milliseconds: request.param<int>('ms')));
            return 'done';
          }),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxQueueDelay: maxQueueDelay,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    await engine.start();
    addTearDown(engine.stop);
  }

  /// The answers to [count] times [path], asked for in one go: on connections
  /// that the kernel holds, whose requests are there before the server has
  /// accepted the first, or that it has accepted and nothing has come on.
  Future<List<_Answer>> come(
    int count,
    String path, {
    required bool isAccepted,
  }) async {
    final port = engine.port!;
    final answers = _come(
      port,
      count,
      'GET $path HTTP/1.1\r\nHost: a\r\n\r\n',
      after: isAccepted ? const Duration(milliseconds: 500) : Duration.zero,
    );
    if (!isAccepted) {
      final waiting = AcceptQueue(InternetAddress.loopbackIPv4, port);
      final since = Stopwatch()..start();
      while (waiting.length()! < count && since.elapsed.inSeconds < 20) {
        sleep(const Duration(milliseconds: 5));
      }
      sleep(const Duration(milliseconds: 100)); // Their requests come last.
      expect(waiting.length(), count);
    }
    return answers;
  }

  Iterable<String> warnings() => log.records
      .map((record) => record.message)
      .where((message) => message.startsWith('Load shedding'));

  for (final isAccepted in [false, true]) {
    group(isAccepted ? 'in the event loop' : 'in the kernel', () {
      for (final (name, path) in [
        ('refused before dart:io reads it', '/work/5'),
        ('left to dart:io', '/wor%6b/5'),
      ]) {
        test('nobody who waits there is served once a burst would be over, '
            '$name', () async {
          await serve();
          // Four seconds of work.
          final answers = await come(800, path, isAccepted: isAccepted);
          expect({for (final answer in answers) answer.status}, {200, 503});
          final served = answers.where((answer) => answer.status == 200);
          final refused = answers.where((answer) => answer.status == 503);
          // Not before, by the clock of the kernel.
          expect(
            refused.map((answer) => answer.at),
            everyElement(greaterThan(burst - 20)),
          );
          // So who has waited for longer than the limit was served as well.
          expect(
            served.map((answer) => answer.at),
            contains(greaterThan(2 * limit)),
          );
          expect(
            served.map((answer) => answer.at),
            everyElement(lessThan(2 * burst)),
          );
          expect(engine.shedRequests, refused.length);
          expect(
            warnings().first,
            contains(
              isAccepted ? 'HTTP_MAX_QUEUE_DELAY' : 'a request has waited',
            ),
          );
        });
      }

      test('a burst is served whole that is over by then', () async {
        await serve();
        // Six tenths of a second.
        final answers = await come(30, '/work/20', isAccepted: isAccepted);
        expect({for (final answer in answers) answer.status}, {200});
        expect(
          answers.map((answer) => answer.at),
          contains(greaterThan(limit)),
        );
        expect(warnings(), isEmpty);
      });

      test('nobody is refused without a limit', () async {
        await serve(maxQueueDelay: null);
        final answers = await come(300, '/work/5', isAccepted: isAccepted);
        expect({for (final answer in answers) answer.status}, {200});
      });

      test('a health check is not refused', () async {
        await serve();
        final others = come(600, '/work/5', isAccepted: isAccepted);
        final checks = await come(50, '/up', isAccepted: true);
        expect({for (final answer in checks) answer.status}, {200});
        await others;
      });
    });
  }
}

/// [at] is in milliseconds since they asked.
typedef _Answer = ({int status, int at});

/// Asks [count] times for the same, on a connection of its own each, [after]
/// all of them are connected. From another isolate, for this one is busy.
Future<List<_Answer>> _come(
  int port,
  int count,
  String request, {
  required Duration after,
}) => Isolate.run(() async {
  final sockets = await Future.wait([
    for (var n = 0; n < count; n++) Socket.connect('127.0.0.1', port),
  ]);
  await Future<void>.delayed(after);
  final clock = Stopwatch()..start();
  for (final socket in sockets) {
    socket.write(request);
  }
  return Future.wait([for (final socket in sockets) _answerOn(socket, clock)]);
});

Future<_Answer> _answerOn(Socket socket, Stopwatch clock) async {
  try {
    final first = await socket.first;
    return (
      status: int.parse(String.fromCharCodes(first, 9, 12)),
      at: clock.elapsedMilliseconds,
    );
  } finally {
    socket.destroy();
  }
}
