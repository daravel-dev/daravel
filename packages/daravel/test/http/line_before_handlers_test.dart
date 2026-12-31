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

import 'support/engine.dart';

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
                begun++;
                onBegun();
                final clock = Stopwatch()..start();
                while (clock.elapsedMilliseconds < request.param<int>('ms')) {}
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
    test('once a line is known for that of a storm, who comes behind too many '
        'is told at once$how', () async {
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
      // Those that were in line by then have waited for one and a half times the
      // limit, or were served.
      final waits = [
        for (final answer in answers)
          if (answer.status == 503 && answer.sentAt > known + 300)
            answer.at - answer.sentAt,
      ]..sort();
      expect(waits.length, greaterThan(20));
      expect(waits[waits.length ~/ 2], lessThan(100));
      expect(engine.shedRequests, greaterThan(waits.length));
    });
  }

  test('a limit of less than 50 ms holds as well', () async {
    await serve(maxQueueDelay: const Duration(milliseconds: 20));
    final port = engine.port!;
    // Each waits for the other one's 45 ms.
    expect(await _refusedOf(port, clients: 2, path: '/work/45'), isTrue);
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

  test('a stop answers those that wait in line', () async {
    await serve();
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
    expect({for (final answer in answers) answer.status}, {200});
    expect(begun, 200);
  });

  test('a stop refuses all others once one of those in line has waited for '
      'too long', () async {
    await serve(maxQueueDelay: const Duration(milliseconds: 200));
    late final Future<void> stopped;
    onBegun = () {
      if (begun == 3) {
        stopped = engine.stop();
      }
    };
    // Four seconds of work. A burst may take 600 ms.
    final answers = await _burst(engine.port!, 400, '/work/10');
    await stopped;
    expect(answers, hasLength(400));
    expect({for (final answer in answers) answer.status}, {200, 503});
    expect(begun, lessThan(100));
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
        before = begun;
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
    expect(begun - before, greaterThan(6));
  });

  test('a WebSocket handshake that comes in a stop does not wait behind those '
      'in line', () async {
    await serve(drainGrace: const Duration(seconds: 1));
    late final Future<void> stopped;
    onBegun = () {
      if (begun == 3) {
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

const String _handshake =
    'Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n'
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n';

/// Whether one of so many [clients] is refused within ten seconds, each of which
/// asks for [path] again and again.
Future<bool> _refusedOf(
  int port, {
  required int clients,
  required String path,
}) => Isolate.run(() async {
  final client = HttpClient();
  final clock = Stopwatch()..start();
  var isRefused = false;
  await Future.wait([
    for (var n = 0; n < clients; n++)
      () async {
        while (!isRefused && clock.elapsed < const Duration(seconds: 10)) {
          final request = await client.get('127.0.0.1', port, path);
          final response = await request.close();
          await response.drain<void>();
          isRefused = isRefused || response.statusCode == 503;
        }
      }(),
  ]);
  client.close();
  return isRefused;
});

/// An answer, in the order they came: 0 for a connection that ended without
/// one. The times are in milliseconds.
typedef _Answer = ({String path, int status, int sentAt, int at});

/// Asks [count] times for [path] in one go, on a connection of its own each
/// that the server has accepted before, and for each of [then] when all of
/// those are sent and [after] of them answered, one [every] so often, however
/// late the timers of this machine are. From another isolate, for this one is
/// busy.
Future<List<_Answer>> _burst(
  int port,
  int count,
  String path, {
  List<String> then = const [],
  int after = 0,
  Duration every = Duration.zero,
}) => Isolate.run(() async {
  final paths = [for (var n = 0; n < count; n++) path, ...then];
  final sockets = await Future.wait([
    for (final _ in paths) Socket.connect('127.0.0.1', port),
  ]);
  await Future<void>.delayed(const Duration(milliseconds: 500));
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
