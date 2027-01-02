/// `dart:io` hands over each request in a turn of the event loop of its own,
/// and the native engine all that have come in one. Were each begun as it is
/// handed over, whatever came later would wait for all of them. They stand in
/// a line instead, and a handful is begun in a turn.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/in_time.dart';
import 'support/engine.dart';

void main() {
  late ServerEngine engine;
  late MemoryHandler log;

  /// The work of each handler that has begun, in that order.
  final begun = <int>[];

  /// Called as each of them begins.
  late void Function() onBegun;

  /// The longest that a timer of a millisecond was late.
  late Duration behind;

  setUp(() {
    begun.clear();
    onBegun = () {};
    behind = Duration.zero;
  });

  Future<void> serve({
    Duration maxQueueDelay = const Duration(seconds: 5),
    Duration drainGrace = const Duration(milliseconds: 100),
    Duration shutdownTimeout = const Duration(seconds: 30),
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          health: '/up',
          api: (router) {
            router
              ..any('/work/{ms}', (request) {
                final ms = request.param<int>('ms');
                begun.add(ms);
                onBegun();
                final clock = Stopwatch()..start();
                while (clock.elapsedMilliseconds < ms) {}
                return 'done';
              })
              ..ws('/ws', (socket, request) {});
          },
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
        drainGrace: drainGrace,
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
    final answers = await _burst(engine.port!, 100, '/work/5', then: ['/up']);
    expect(answers, hasLength(101));
    expect({for (final answer in answers) answer.status}, {200});
    expect(answers.indexWhere((answer) => answer.path == '/up'), lessThan(40));
  });

  test('so does one whose headers are too large: it is not kept until its '
      'turn', () async {
    await serve();
    final answers = await _burst(
      engine.port!,
      100,
      '/work/5',
      then: ['/large'],
    );
    final at = answers.indexWhere((answer) => answer.path == '/large');
    expect(answers.removeAt(at).status, 431);
    expect(at, lessThan(40));
    expect({for (final answer in answers) answer.status}, {200});
  });

  test('health checks that come meanwhile do not make a burst of a '
      'storm', () async {
    await serve(maxQueueDelay: const Duration(milliseconds: 100));
    // Two seconds of work, and a check every 20 ms.
    final answers = await _burst(
      engine.port!,
      200,
      '/work/10',
      then: List.filled(100, '/up'),
      every: const Duration(milliseconds: 20),
    );
    expect(
      {
        for (final answer in answers)
          if (answer.path == '/up') answer.status,
      },
      {200},
    );
    final served = answers.where(
      (answer) => answer.path != '/up' && answer.status == 200,
    );
    // Three times the limit, unless the machine is slower.
    expect(served.length, inInclusiveRange(1, 60));
    expect(answers, hasLength(300));
    expect({for (final answer in answers) answer.status}, {200, 503});
    expect(engine.shedRequests, 200 - served.length);
  });

  for (final (path, how) in [
    ('/work/30', ''),
    // Only the router knows this one.
    ('/work/%330', ', also when dart:io has read it'),
  ]) {
    test(
      'once a line is known for that of a storm, who comes behind too many '
      'is told at once$how',
      () => expectInTime(() async {
        await serve(maxQueueDelay: const Duration(milliseconds: 200));
        // Three times what one worker can do, for two seconds.
        final answers = await _burst(
          engine.port!,
          10,
          path,
          then: List.filled(200, path),
          every: const Duration(milliseconds: 10),
        );
        expect({for (final answer in answers) answer.status}, {200, 503});
        final known = answers.firstWhere((answer) => answer.status == 503).at;
        expect(known, greaterThan(3 * 200));
        // Those that were in line by then have waited for one and a half times
        // the limit, or were served.
        final waits = [
          for (final answer in answers)
            if (answer.status == 503 && answer.sentAt > known + 300)
              answer.at - answer.sentAt,
        ]..sort();
        expect(waits.length, greaterThan(20));
        expect(engine.shedRequests, greaterThan(waits.length));
        return late(
          Duration(milliseconds: waits[waits.length ~/ 2]),
          const Duration(milliseconds: 100),
          'half of them were told',
        );
      }),
    );
  }

  test('a limit of less than 50 ms holds in a storm as well', () async {
    await serve(maxQueueDelay: const Duration(milliseconds: 20));
    // Three times what one worker can do, for a second.
    final answers = await _burst(
      engine.port!,
      10,
      '/work/10',
      then: List.filled(300, '/work/10'),
      every: const Duration(microseconds: 3333),
    );
    expect({for (final answer in answers) answer.status}, {200, 503});
    final waits = [
      for (final answer in answers)
        if (answer.status == 200) answer.at - answer.sentAt,
    ]..sort();
    expect(waits[waits.length ~/ 2], lessThan(250));
  });

  test('what one has waited before it was read counts as well', () async {
    await serve(maxQueueDelay: const Duration(milliseconds: 100));
    // They come behind a second of work, of which the native engine counts a
    // quarter: the lag timer had its tick before they were read. In line they
    // are for 175 ms, where a burst may take 300.
    final answers = await _burst(
      engine.port!,
      1,
      '/work/1000',
      then: List.filled(35, '/work/5'),
    );
    expect({for (final answer in answers) answer.status}, {200, 503});
  });

  test('who comes meanwhile is begun behind all of them', () async {
    await serve();
    // 300 ms of work, and another one after 100.
    final answers = await _burst(
      engine.port!,
      60,
      '/work/5',
      then: ['/work/1'],
      every: const Duration(milliseconds: 100),
    );
    expect({for (final answer in answers) answer.status}, {200});
    expect(begun, [...List.filled(60, 5), 1]);
  });

  test('the access log counts the wait in line', () async {
    await serve();
    // Half a second of work.
    await _burst(engine.port!, 100, '/work/5');
    final took = [
      for (final record in log.records)
        if (RegExp(r'GET /work/5 200 ([\d.]+)ms').firstMatch(record.message)
            case final line?)
          double.parse(line[1]!),
    ];
    expect(took, hasLength(100));
    expect(took.last, greaterThan(300));
  });

  test('a timer waits for a few of them', () async {
    await serve();
    int? atTimer;
    onBegun = () {
      if (begun.length == 1) {
        Timer(const Duration(milliseconds: 20), () => atTimer = begun.length);
      }
    };
    await _burst(engine.port!, 100, '/work/5');
    expect(begun, hasLength(100));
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

  test('a stop answers those that wait in line', () async {
    await serve();
    late final Future<void> stopped;
    onBegun = () {
      if (begun.length == 3) {
        stopped = engine.stop();
      }
    };
    // Two seconds of work.
    final answers = await _burst(engine.port!, 200, '/work/10');
    await stopped;
    expect(answers, hasLength(200));
    expect({for (final answer in answers) answer.status}, {200});
    expect(begun, hasLength(200));
  });

  test('a stop refuses all others once one of those in line has waited for '
      'too long', () async {
    await serve(maxQueueDelay: const Duration(milliseconds: 200));
    late final Future<void> stopped;
    onBegun = () {
      if (begun.length == 3) {
        stopped = engine.stop();
      }
    };
    // Four seconds of work. A burst may take 600 ms.
    final answers = await _burst(engine.port!, 400, '/work/10');
    await stopped;
    expect(answers, hasLength(400));
    expect({for (final answer in answers) answer.status}, {200, 503});
    expect(begun.length, lessThan(100));
  });

  test('a stop in a storm refuses who comes behind too many others, and none '
      'of those', () async {
    await serve(
      maxQueueDelay: const Duration(milliseconds: 400),
      drainGrace: const Duration(seconds: 1),
    );
    final storm = Stopwatch();
    Future<void>? stopped;
    var before = 0;
    onBegun = () {
      if (engine.shedRequests > 0) {
        storm.start();
      }
      // Those that came before it was known for one are through by then.
      if (stopped == null && storm.elapsedMilliseconds > 800) {
        before = begun.length;
        stopped = engine.stop();
      }
    };
    await _burst(
      engine.port!,
      20,
      '/work/30',
      then: List.filled(250, '/work/30'),
      every: const Duration(milliseconds: 12),
    );
    await stopped;
    // 400 ms of work stood in line.
    expect(before, greaterThan(0));
    expect(begun.length - before, greaterThan(6));
  });

  test('a WebSocket handshake that comes in a stop does not wait behind those '
      'in line', () async {
    await serve(drainGrace: const Duration(seconds: 1));
    late final Future<void> stopped;
    onBegun = () {
      if (begun.length == 3) {
        stopped = engine.stop();
      }
    };
    // Two seconds of work. It is sent when a tenth of that is done.
    final answers = await _burst(
      engine.port!,
      200,
      '/work/10',
      then: ['/ws'],
      after: 20,
    );
    await stopped;
    expect(answers, hasLength(201));
    final at = answers.indexWhere((answer) => answer.path == '/ws');
    // relic_native hands on no connection.
    final canUpgrade = testEngine == 'io' || onNativeCore;
    expect(answers.removeAt(at).status, canUpgrade ? 101 : 501);
    expect(at, lessThan(150));
    expect({for (final answer in answers) answer.status}, {200});
  });

  test('a stop refuses those in line for whom there is no time, and leaves '
      'nobody without an answer', () async {
    await serve(shutdownTimeout: const Duration(seconds: 3));
    late final Future<void> stopped;
    onBegun = () {
      if (begun.length == 3) {
        stopped = engine.stop();
      }
    };
    // Eight seconds of work.
    final answers = await _burst(engine.port!, 400, '/work/20');
    await stopped;
    expect(answers, hasLength(400));
    expect({for (final answer in answers) answer.status}, {200, 503});
  });

  test('nor any of those who come only once it has begun', () async {
    await serve(
      drainGrace: const Duration(seconds: 1),
      shutdownTimeout: const Duration(seconds: 3),
    );
    late final Future<void> stopped;
    // Eight seconds of work. Nobody waits when the stop accepts nobody else, so
    // it judges each for itself: those that wait then are of the test before.
    final answers = await _burstAfter(engine.port!, 400, '/work/20', () async {
      // Another engine keeps its connections to itself, and accepts all
      // through the grace.
      if (testEngine == 'io') {
        await _until(
          () => engine.openConnections == 400,
          orElse: () => '${engine.openConnections} of 400 connections are open',
        );
      }
      stopped = engine.stop();
      await _until(
        () => engine.isInGrace,
        orElse: () => 'the grace of the stop has not begun',
      );
      expect(begun, isEmpty);
    });
    await stopped;
    expect(answers, hasLength(400));
    expect({for (final answer in answers) answer.status}, {200, 503});
  });
}

const String _handshake =
    'Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n'
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n';

/// An answer, in the order they came: 0 for a connection that ended without
/// one. The times are in milliseconds.
typedef _Answer = ({String path, int status, int sentAt, int at});

/// Waits until [isSo], for ten seconds at most.
Future<void> _until(
  bool Function() isSo, {
  required String Function() orElse,
}) async {
  final watch = Stopwatch()..start();
  while (!isSo()) {
    if (watch.elapsed > const Duration(seconds: 10)) {
      fail(orElse());
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// A [_burst] that has its connections, and sends nothing until [before] is
/// done. Fails with the first of the two that does.
Future<List<_Answer>> _burstAfter(
  int port,
  int count,
  String path,
  Future<void> Function() before,
) async {
  final connected = ReceivePort();
  final answers = _burst(port, count, path, connected: connected.sendPort);
  final failed = Completer<List<_Answer>>();
  connected.listen((go) async {
    try {
      await before();
      (go as SendPort).send(null);
    } on Object catch (error, stackTrace) {
      failed.completeError(error, stackTrace);
    }
  });
  try {
    return await Future.any([answers, failed.future]);
  } finally {
    connected.close();
  }
}

/// Asks [count] times for [path] in one go, on a connection of its own each
/// that the server has accepted before, and for each of [then] when all of
/// those are sent and [after] of them answered, one [every] so often, however
/// late the timers of this machine are. It tells [connected] when it has its
/// connections, and goes on once that has answered. From another isolate, for
/// this one is busy.
Future<List<_Answer>> _burst(
  int port,
  int count,
  String path, {
  List<String> then = const [],
  int after = 0,
  Duration every = Duration.zero,
  SendPort? connected,
}) => Isolate.run(() async {
  final paths = [for (var n = 0; n < count; n++) path, ...then];
  final sockets = await Future.wait([
    for (final _ in paths) Socket.connect('127.0.0.1', port),
  ]);
  if (connected != null) {
    final go = ReceivePort();
    connected.send(go.sendPort);
    await go.first;
  } else {
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  final answers = <_Answer>[];
  final all = <Future<void>>[];
  final clock = Stopwatch()..start();
  var due = Duration.zero;
  for (final (n, socket) in sockets.indexed) {
    var sentAt = 0;
    socket.done.ignore(); // The server may have closed it.
    all.add(
      const LineSplitter()
          .bind(latin1.decoder.bind(socket))
          .first
          .then(
            (line) => int.parse(line.substring(9, 12)),
            onError: (Object _) => 0,
          )
          .then(
            (status) => answers.add((
              path: paths[n],
              status: status,
              sentAt: sentAt,
              at: clock.elapsedMilliseconds,
            )),
          )
          .whenComplete(socket.destroy),
    );
    if (n >= count) {
      if (answers.length < after) {
        await Future.wait(all.take(after));
      }
      due = (n == count ? clock.elapsed : due) + every;
      await Future<void>.delayed(due - clock.elapsed);
    }
    sentAt = clock.elapsedMilliseconds;
    socket.write(
      'GET ${paths[n]} HTTP/1.1\r\nHost: a\r\n'
      '${switch (paths[n]) {
        '/ws' => _handshake,
        '/large' => 'X-Large: ${'x' * 40000}\r\n',
        _ => '',
      }}\r\n',
    );
  }
  await Future.wait(all);
  return answers;
});
