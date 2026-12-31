import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

typedef Answer = ({
  int status,
  String? retryAfter,
  int ms,
  int sentMs,

  /// How many queries were answered while it waited.
  int behind,
});

/// Requests that arrive whatever the server does, on real connections, at a
/// worker whose handlers all want the one connection of a database: who is
/// let in by the line it finds ([LineDoor] has the rules).
void main() {
  late Application app;
  late ServerEngine engine;
  late HttpClient client;
  late MemoryHandler log;

  /// How many queries the database answers in a turn of 5 ms.
  const perTurn = 2;
  late List<Completer<void>> line;

  /// How many it has answered: a clock that stands still when the machine does.
  late int answered;

  /// How long the machine held this isolate up, in ms. Server, clients and
  /// database are all in it: a worker that is behind refuses more, and answers
  /// later, as it should.
  late int stood;

  /// The database answers nothing for now.
  late bool isResting;
  final pool = Object();

  Future<void> query() async {
    final ended = ConnectionWaits.current?.begin(pool, 4);
    final turn = Completer<void>();
    line.add(turn);
    await turn.future;
    ended?.call(connected: true);
  }

  setUp(() async {
    line = [];
    isResting = false;
    answered = 0;
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          health: '/up',
          api: (router) {
            router.get('/page', (_) async {
              for (var n = 0; n < 4; n++) {
                await query();
              }
              return 'page';
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    client = HttpClient();
    addTearDown(() => client.close(force: true));
    // By the clock, so that a late timer makes up for it: 400 queries and
    // 100 pages a second.
    final clock = Stopwatch()..start();
    var turns = 0;
    var last = 0;
    stood = 0;
    final database = Timer.periodic(const Duration(milliseconds: 5), (_) {
      final now = clock.elapsedMilliseconds;
      final late = now - last - 5;
      last = now;
      if (late > 10) {
        stood += late;
      }
      final due = clock.elapsedMilliseconds ~/ 5;
      if (isResting) {
        turns = due;
      }
      for (; turns < due; turns++) {
        for (var n = 0; n < perTurn && line.isNotEmpty; n++) {
          line.removeAt(0).complete();
          answered++;
        }
      }
    });
    addTearDown(database.cancel);
  });

  Future<void> serve({
    HandlerConcurrency? concurrency,
    int? maxConcurrency,
    int limitMs = 250,
  }) async {
    engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxQueueDelay: Duration(milliseconds: limitMs),
        concurrency: concurrency,
        maxConcurrency: maxConcurrency,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    await engine.start();
    addTearDown(engine.stop);
  }

  /// In the place of a status: the system itself refused the connection. It
  /// does when the machine holds the server up for seconds (Windows lets 200
  /// wait for it), and that is no answer of the server.
  const noAnswer = 0;

  Future<Answer> get(Stopwatch clock) async {
    final sent = clock.elapsedMilliseconds;
    final before = answered;
    final HttpClientRequest request;
    try {
      request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${engine.port}/page'),
      );
    } on SocketException {
      return (
        status: noAnswer,
        retryAfter: null,
        ms: 0,
        sentMs: sent,
        behind: 0,
      );
    }
    final response = await request.close();
    await response.drain<void>();
    return (
      status: response.statusCode,
      retryAfter: response.headers.value('retry-after'),
      ms: clock.elapsedMilliseconds - sent,
      sentMs: sent,
      behind: answered - before,
    );
  }

  for (final (name, concurrency, number) in [
    // The limit it finds itself, held in place from the start here: this
    // database is not busy enough for the worker to close it.
    ('auto with a bound', const HandlerConcurrency.auto(min: 4, max: 8), null),
    ('a number', null, 8),
  ]) {
    group('$name:', () {
      test('in a storm of five times what the worker can do, who is let in '
          'waits about HTTP_MAX_QUEUE_DELAY, the others are refused, and '
          'the worker stays busy', () async {
        final total = Stopwatch()..start();
        while (true) {
          await serve(concurrency: concurrency, maxConcurrency: number);
          stood = 0;
          final clock = Stopwatch()..start();
          // How many more have to be refused before the storm is known for one:
          // the first, and as many as are on their way when the machine has
          // halted and what it kept back is sent at once. That is a burst, and
          // let in.
          var unknown = 1;
          var isHeldBack = false;
          var pending = 0;
          final afterwards = <Answer>[];
          Future<Answer> ask() async {
            final knew = unknown <= 0;
            pending++;
            final answer = await get(clock);
            pending--;
            if (answer.status == 503) {
              unknown--;
            }
            if (knew && answer.status == 200) {
              afterwards.add(answer);
            }
            return answer;
          }

          final answers = <Future<Answer>>[];
          // 500 a second for three seconds.
          while (clock.elapsedMilliseconds < 3000) {
            final due = clock.elapsedMilliseconds ~/ 2 - answers.length;
            if (due > 30) {
              isHeldBack = true;
              unknown = pending + due;
            }
            for (var n = 0; n < due; n++) {
              answers.add(ask());
            }
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
          final all = [
            for (final answer in await Future.wait(answers))
              if (answer.status != noAnswer || stood < 1000) answer,
          ];
          final good = [
            for (final answer in all)
              if (answer.status == 200) answer,
          ];
          final refused = all.where((answer) => answer.status != 200);
          // Of five times what it can do, however long the machine halts.
          expect(refused, isNotEmpty);
          expect(refused.map((answer) => answer.status), everyElement(503));
          expect(
            refused.map((answer) => answer.retryAfter),
            everyElement(isNotNull),
          );
          // A hundred a second is all there is, of the seconds there were.
          expect(
            good.length,
            greaterThanOrEqualTo(225 * (3000 - min(stood, 3000)) ~/ 3000),
            reason: log.records.map((line) => line.message).join('\n'),
          );
          final later = good.where((answer) => answer.sentMs > 1000);
          // Two seconds are left for them, or what the machine left of those.
          expect(
            later.length,
            greaterThanOrEqualTo(150 * (2000 - min(stood, 2000)) ~/ 2000),
          );
          // A run says who waits in a storm only when enough were let in after
          // it was known for one, and only the machine is an excuse for one in
          // which they were not.
          if (isHeldBack && afterwards.length < 50) {
            if (total.elapsed > const Duration(minutes: 1)) {
              return markTestSkipped(
                'this machine held the worker up each time',
              );
            }
            await engine.stop();
            continue;
          }
          expect(afterwards, hasLength(greaterThanOrEqualTo(50)));
          // Nobody of them waits for much longer than the limit: 600 ms, by
          // what the database answers in as long.
          expect(
            afterwards.map((answer) => answer.behind).reduce(max),
            lessThan(600 * perTurn ~/ 5),
          );
          // Nor by the clock, where the machine did not halt for long: that
          // counts what they wait for while the database has nothing to do.
          if (!isHeldBack) {
            expect(
              later.map((answer) => answer.ms).reduce(max),
              lessThan(600 + stood),
            );
          }
          return;
        }
      }, timeout: const Timeout(Duration(minutes: 2)));

      test('nobody waits for long whom the first moments of a storm put in '
          'line, before the door was closed', () async {
        for (var round = 1; ; round++) {
          await serve(concurrency: concurrency, maxConcurrency: number);
          stood = 0;
          final clock = Stopwatch()..start();
          final answers = <Future<Answer>>[];
          // 150 in the first 100 ms, a second and a half of work, and 500 a
          // second from there on.
          while (clock.elapsedMilliseconds < 2000) {
            final ms = clock.elapsedMilliseconds;
            final due = ms < 100 ? ms * 3 ~/ 2 : 150 + (ms - 100) ~/ 2;
            while (answers.length < due) {
              answers.add(get(clock));
            }
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
          final all = [
            for (final answer in await Future.wait(answers))
              if (answer.status != noAnswer || stood < 1000) answer,
          ];
          if (stood > 500) {
            // A machine that held the worker up for so long also gives it less
            // of the time in between, which nothing here can measure.
            if (round == 6) {
              return markTestSkipped(
                'this machine held the worker up each time',
              );
            }
            await engine.stop();
            continue;
          }
          expect({for (final answer in all) answer.status}, {200, 503});
          expect([
            for (final answer in all)
              if (answer.status == 503) answer.retryAfter,
          ], everyElement(isNotNull));
          // One and a half times the limit in line, and the page itself.
          expect(
            all.map((answer) => answer.ms).reduce(max),
            lessThan(750 + stood),
          );
          expect(
            engine.shedRequests,
            all.where((answer) => answer.status == 503).length,
          );
          break;
        }
      }, timeout: const Timeout(Duration(minutes: 1)));

      test('a burst on a quiet worker is answered whole, also when its last '
          'request waits longer than HTTP_MAX_QUEUE_DELAY', () async {
        const limitMs = 500;
        for (var round = 1; ; round++) {
          await serve(
            concurrency: concurrency,
            maxConcurrency: number,
            limitMs: limitMs,
          );
          final clock = Stopwatch()..start();
          // One after the other, for a while.
          for (var n = 0; n < 5; n++) {
            expect((await get(clock)).status, 200);
          }
          // At once: all of them are here before the first is done, however
          // long this machine takes to send them.
          isResting = true;
          clock.reset();
          final burst = [for (var n = 0; n < 100; n++) get(clock)];
          // One that the system refused never comes: then once more.
          while (engine.inFlight + engine.shedRequests < 100 &&
              clock.elapsedMilliseconds < 5 * limitMs) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          final took = clock.elapsedMilliseconds;
          isResting = false;
          final answers = await Future.wait(burst);
          if (took > limitMs && round < 12) {
            // The first had waited for too long when the last came.
            await engine.stop();
            continue;
          }
          expect({for (final answer in answers) answer.status}, {200});
          // A second of work.
          expect(
            answers.map((answer) => answer.ms).reduce(max),
            greaterThan(limitMs),
          );
          expect(engine.shedRequests, 0);
          break;
        }
      }, timeout: const Timeout(Duration(minutes: 1)));
    });
  }
}
