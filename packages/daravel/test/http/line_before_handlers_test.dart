/// `dart:io` hands over each request in a turn of the event loop of its own,
/// and the native engine all that have come in one. Were each begun as it is
/// handed over, whatever came later would wait for all of them. They stand in
/// a line instead, and a handful is begun in a turn.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  late ServerEngine engine;
  late MemoryHandler log;

  /// How many handlers have begun.
  late int begun;

  /// Called as each of them begins.
  late void Function() onBegun;

  /// The longest that a timer of a millisecond was late.
  late Duration behind;

  setUp(() {
    begun = 0;
    onBegun = () {};
    behind = Duration.zero;
  });

  Future<void> serve({
    Duration maxQueueDelay = const Duration(seconds: 5),
    Duration shutdownTimeout = const Duration(seconds: 30),
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          health: '/up',
          api: (router) => router.any('/work/{ms}', (request) {
            begun++;
            onBegun();
            final clock = Stopwatch()..start();
            while (clock.elapsedMilliseconds < request.param<int>('ms')) {}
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
        shutdownTimeout: shutdownTimeout,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    await engine.start();
    addTearDown(engine.stop);
    var last = Stopwatch()..start();
    final beat = Timer.periodic(const Duration(milliseconds: 1), (_) {
      if (last.elapsed > behind) {
        behind = last.elapsed;
      }
      last = Stopwatch()..start();
    });
    addTearDown(beat.cancel);
  }

  test('a health check waits for a few of a burst that came before it, not '
      'for all of them', () async {
    await serve();
    final answers = await _burst(engine.port!, 100, '/work/5', then: '/up');
    expect(answers, hasLength(101));
    expect({for (final answer in answers) answer.status}, {200});
    expect(answers.indexWhere((answer) => answer.path == '/up'), lessThan(40));
  });

  test('a timer waits for a few of them', () async {
    await serve();
    int? atTimer;
    onBegun = () {
      if (begun == 1) {
        Timer(const Duration(milliseconds: 20), () => atTimer = begun);
      }
    };
    await _burst(engine.port!, 100, '/work/5');
    expect(begun, 100);
    expect(atTimer, lessThan(40));
  });

  test('the queue delay tells how long the first of them has waited', () async {
    await serve();
    var longest = Duration.zero;
    onBegun = () {
      if (engine.queueDelay > longest) {
        longest = engine.queueDelay;
      }
    };
    // Half a second of work.
    await _burst(engine.port!, 100, '/work/5');
    expect(longest, greaterThan(const Duration(milliseconds: 300)));
    expect(engine.queueDelay, lessThan(const Duration(milliseconds: 100)));
  });

  test('a stop answers those that wait in line, also when that takes longer '
      'than HTTP_MAX_QUEUE_DELAY lets a burst take', () async {
    const limit = Duration(milliseconds: 200);
    await serve(maxQueueDelay: limit);
    late final Future<void> stopped;
    onBegun = () {
      if (begun == 3) {
        stopped = engine.stop();
      }
    };
    // Two seconds of work.
    final answers = await _burst(engine.port!, 200, '/work/10');
    await stopped;
    expect(answers, hasLength(200));
    // Where the machine held up the loop for that long, some are refused for
    // it, as at any other time.
    if (behind < limit) {
      expect(
        {for (final answer in answers) answer.status},
        {200},
        reason: log.records.map((line) => line.message).join('\n'),
      );
      expect(begun, 200);
    }
  });

  test('a stop refuses those in line for whom there is no time, and leaves '
      'nobody without an answer', () async {
    await serve(shutdownTimeout: const Duration(seconds: 3));
    late final Future<void> stopped;
    onBegun = () {
      if (begun == 3) {
        stopped = engine.stop();
      }
    };
    // Eight seconds of work.
    final answers = await _burst(engine.port!, 400, '/work/20');
    await stopped;
    expect(answers, hasLength(400));
    expect({for (final answer in answers) answer.status}, {200, 503});
  });
}

/// An answer, in the order they came: 0 for a connection that ended without
/// one.
typedef _Answer = ({String path, int status});

/// Asks [count] times for [path] in one go, on a connection of its own each
/// that the server has accepted before, and once for [then] when all of those
/// are sent. From another isolate, for this one is busy.
Future<List<_Answer>> _burst(
  int port,
  int count,
  String path, {
  String? then,
}) => Isolate.run(() async {
  final paths = [for (var n = 0; n < count; n++) path, ?then];
  final sockets = await Future.wait([
    for (final _ in paths) Socket.connect('127.0.0.1', port),
  ]);
  await Future<void>.delayed(const Duration(milliseconds: 500));
  final answers = <_Answer>[];
  final all = <Future<void>>[];
  for (final (n, socket) in sockets.indexed) {
    all.add(
      socket.first
          .then(
            (bytes) => int.parse(String.fromCharCodes(bytes, 9, 12)),
            onError: (Object _) => 0,
          )
          .then((status) => answers.add((path: paths[n], status: status)))
          .whenComplete(socket.destroy),
    );
    socket.write('GET ${paths[n]} HTTP/1.1\r\nHost: a\r\n\r\n');
  }
  await Future.wait(all);
  return answers;
});
