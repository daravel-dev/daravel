/// Storms against a server on a transport that hands over all it has read in
/// one turn of the event loop, as the native engine does: more requests come
/// than the worker can answer, whatever it does.
///
/// The event loop and its clock are the test's ([_Loop]): only the work of the
/// handlers takes time. So a storm has the same course on every machine.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/loop_patience.dart';
import 'package:daravel/src/http/serve_clock.dart';
import 'package:test/test.dart';

const int _ms = 1000;
const int _second = 1000 * _ms;

/// `HTTP_MAX_QUEUE_DELAY`, and how long a line stands before it is known for
/// that of a storm.
const int _limit = 500 * _ms;
const int _known = LoopPatience.burst * _limit;

/// What it takes the worker to read a request, and to refuse it, as measured:
/// on connections that stay open, or with many that a proxy opens anew. And
/// whether it hears of a request before that is read.
const _Costs _io = ('dart:io', 15, 20, false);
const _Costs _ioByProxy = ('dart:io behind a proxy', 35, 18, false);
const _Costs _native = ('the native engine', 14, 3, true);

typedef _Costs = (String, int reading, int refusal, bool isToldFirst);

void main() {
  // A handler does its work before it waits for anything (0 parts), in one
  // piece after an `await`, or in many with nothing to wait for between them.
  for (final (:factor, :work, :parts) in [
    for (final (work, parts) in [
      (1, 0),
      (1, 1),
      (10, 0),
      (10, 1),
      (10, 20),
      (10, 1000),
    ])
      for (final factor in [2, 5, 10])
        (factor: factor, work: work * _ms, parts: parts),
  ]) {
    test(
      '$factor times what fits, ${work ~/ _ms} ms each in $parts: once it is '
      'known for a storm, who comes is refused if others will take longer than '
      'HTTP_MAX_QUEUE_DELAY, and told soon, and nobody is answered who has '
      'waited for more than one and a half times that',
      () async {
        final storm = await _Storm.run(
          rate: factor * _second / work,
          work: work,
          parts: parts,
          length: 6 * _second,
        );
        printOnFailure('$storm');
        final each = work + (parts + 20) * _Loop._hop;
        // A turn of the event loop. The longest is that of a handful that is
        // begun before it is known what one of them takes, with the next turn.
        final turn = 5 * _ms + each;
        final longest = 8 * each + turn;
        expect(storm.requests.map((one) => one.status).toSet(), {200, 503});
        // Nobody is refused before, as nobody is in a burst.
        expect([
          for (final one in storm.requests)
            if (one.status == 503) one.due + one.waited,
        ], everyElement(greaterThan(_known)));
        // The line begins once more than a handful come in one turn, with the
        // last one that hardly waits: the wait grows by the time in which one
        // is served, for each of the [factor] that come in it but one.
        final since = 16 * each + _limit ~/ LoopPatience.calm ~/ (factor - 1);
        expect([
          for (final one in storm.requests)
            if (one.status == 200 && one.begun! > _known + since)
              one.begun! - one.came!,
        ], everyElement(lessThanOrEqualTo(_limit * 3 ~/ 2)));
        for (final status in [200, 503]) {
          expect(storm.wait(status, 1), lessThan(_known + longest));
        }
        expect(storm.wait(200, .5, from: _known), lessThan(_limit + 2 * turn));
        final late = _known + since + longest;
        expect(storm.wait(503, .5, from: late), lessThan(_limit ~/ 4));
        expect(storm.wait(503, 1, from: late), lessThan(_limit * 3 ~/ 2));
        expect(storm.probes.map((one) => one.status), everyElement(200));
        expect(storm.probeWait(.5), lessThan(turn + each));
        expect(storm.probeWait(1), lessThan(longest));
        // It has worked all the time, in the order in which they came.
        expect(
          storm.inTime(200) * each + storm.inTime(503) * _Exchange.usual,
          greaterThan(storm.length * .95),
        );
        expect(storm.begun, [...storm.begun]..sort());
      },
    );
  }

  for (final (factor, cause) in [
    (2.0, r'a request has waited 7\d\dms for the event loop'),
    // It is known for a storm before anybody has waited for so long.
    (
      1.4,
      r'one more request would wait 70\dms for the event loop, '
          r'behind 1[34]\d others',
    ),
  ]) {
    test('the log says what the first is refused for, at $factor times what '
        'fits', () async {
      final storm = await _Storm.run(
        rate: factor * _second / (5 * _ms),
        work: 5 * _ms,
        length: 3 * _second,
      );
      printOnFailure('$storm');
      expect(
        storm.warnings.first,
        matches(
          '^Load shedding: $cause '
          r'\(HTTP_MAX_QUEUE_DELAY=500ms\); refused GET /work with 503 '
          r'\(1 refused so far\)\.$',
        ),
      );
    });
  }

  for (final parts in [0, 1]) {
    test('a burst is answered whole that takes longer than '
        'HTTP_MAX_QUEUE_DELAY, 5 ms each in $parts', () async {
      final storm = await _Storm.run(
        rate: 40,
        work: 5 * _ms,
        parts: parts,
        length: 4 * _second,
        burst: 200,
      );
      printOnFailure('$storm');
      expect(storm.requests.map((one) => one.status), everyElement(200));
      expect(storm.wait(200, 1), greaterThan(2 * _limit));
      expect(storm.probeWait(1), lessThan(50 * _ms));
    });

    test('one that takes longer than three times that is not, and ends with '
        'it, 5 ms each in $parts', () async {
      final storm = await _Storm.run(
        rate: 40,
        work: 5 * _ms,
        parts: parts,
        length: 4 * _second,
        burst: 400,
      );
      printOnFailure('$storm');
      final refused = storm.requests.where((one) => one.status == 503);
      // Of two seconds of work, and what came beside it.
      expect(refused.length, inInclusiveRange(110, 150));
      expect(storm.wait(503, 1), lessThan(_known + 50 * _ms));
      expect(
        refused.map((one) => one.due),
        everyElement(
          lessThan(_Storm.burstAt + _known - _limit * 3 ~/ 2 + 50 * _ms),
        ),
      );
    });
  }

  test('in a storm nobody waits for a refusal that was known when it came, '
      'as after the worker was held up', () async {
    const at = 3 * _second;
    const held = 400 * _ms;
    final storm = await _Storm.run(
      rate: 400,
      work: 5 * _ms,
      length: 5 * _second,
      heldAt: at,
      held: held,
    );
    printOnFailure('$storm');
    // Who came meanwhile was read when that was over.
    final late = storm.requests.where(
      (one) => one.due > at && one.due < at + held,
    );
    expect(late.length, 159);
    expect([
      for (final one in storm.requests)
        if (one.status == 503 && one.due > at) one.due + one.waited - one.came!,
    ], everyElement(lessThan(20 * _ms)));
    expect([
      for (final one in late)
        if (one.status == 200) one.waited,
    ], everyElement(lessThanOrEqualTo(_limit * 3 ~/ 2 + 10 * _ms)));
    // And the worker has always had something to do.
    expect(
      storm.inTime(200) * 5 * _ms,
      greaterThan((storm.length - held) * .9),
    );
  });

  test('nor is anybody of as many clients as wait for less than '
      'HTTP_MAX_QUEUE_DELAY, each of whom comes again at once', () async {
    final storm = await _Storm.run(
      rate: 0,
      work: 5 * _ms,
      length: 6 * _second,
      clients: 90,
    );
    printOnFailure('$storm');
    expect(storm.requests.map((one) => one.status), everyElement(200));
    expect(storm.wait(200, .5), greaterThan(_limit * .85));
    expect(storm.requests.length, greaterThan(1100));
  });

  for (final (clients, pause, work, (engine, reading, refusal, isToldFirst))
      in [
        (600, 0, _ms, _io),
        (3000, 300 * _ms, _ms, _io),
        (5000, 0, 5 * _ms, _io),
        (600, 0, _ms, _ioByProxy),
        (3000, 0, _ms, _ioByProxy),
        (3000, 100 * _ms, _ms, _ioByProxy),
        (600, 0, _ms, _native),
        (3000, 0, _ms, _native),
        (20000, 0, _ms, _native),
        (20000, 200 * _ms, _ms, _native),
      ]) {
    test('$clients clients, each of whom comes again '
        '${pause == 0 ? 'as soon as' : 'about ${pause ~/ _ms} ms after'} it is '
        'refused, leave most of the time to those that are served, '
        '${work ~/ _ms} ms each, by $engine', () async {
      final storm = await _Storm.run(
        rate: 0,
        work: work,
        length: 6 * _second,
        clients: clients,
        pause: pause,
        reading: reading,
        refusal: refusal,
        isToldFirst: isToldFirst,
      );
      printOnFailure('$storm');
      expect({for (final one in storm.requests) one.status}, {200, 503});
      // Once it is known for a storm, and what comes after that has settled.
      expect(storm.atWork(from: 3 * _second), greaterThan(.7));
      expect(storm.wait(503, 1), lessThan(3 * _second));
      // All of them come in one go at first.
      expect(storm.probeWait(1), lessThan(50 * _ms + clients * reading));
    });
  }

  test('they do so beside a storm of others, who come once', () async {
    final storm = await _Storm.run(
      rate: 3 * _second / _ms,
      work: _ms,
      length: 6 * _second,
      clients: 1000,
    );
    printOnFailure('$storm');
    expect({for (final one in storm.requests) one.status}, {200, 503});
    expect(storm.atWork(from: 3 * _second), greaterThan(.6));
  });

  test('where nobody comes again, all are told soon, also if that takes a good '
      'part of the time', () async {
    final storm = await _Storm.run(
      rate: 5 * _second / _ms,
      work: _ms,
      length: 6 * _second,
      refusal: 40,
    );
    printOnFailure('$storm');
    expect({for (final one in storm.requests) one.status}, {200, 503});
    expect(storm.wait(503, .5, from: 2 * _second), lessThan(_limit ~/ 2));
    expect(storm.wait(503, .99, from: 2 * _second), lessThan(_limit * 3 ~/ 2));
    expect(storm.atWork(from: 3 * _second), greaterThan(.6));
  });

  test('nobody is refused where all fit', () async {
    final storm = await _Storm.run(
      rate: .9 * _second / _ms,
      work: _ms,
      length: 6 * _second,
    );
    printOnFailure('$storm');
    expect(storm.requests.map((one) => one.status), everyElement(200));
    expect(storm.wait(200, 1), lessThan(2 * _ms));
  });
}

/// An event loop whose time stands still but for the work done on it, and
/// [_hop] for each step after an `await`.
///
/// As in an isolate, one event runs at a time, all microtasks right after it,
/// and what came due meanwhile follows in the order it did.
final class _Loop {
  /// The time now: [ServeClock] is held at it, and a handler's work moves it.
  int get now => ServeClock.heldAt!;

  final SplayTreeSet<_Event> _events = SplayTreeSet();
  int _posted = 0;

  _Event at(int due, void Function() run) {
    final event = _Event(due, _posted++, run);
    _events.add(event);
    return event;
  }

  static const int _hop = 2;

  /// Timers that are events of this loop.
  late final ZoneSpecification zone = ZoneSpecification(
    createTimer: (_, _, _, duration, run) =>
        _LoopTimer(this, duration, (_) => run(), isPeriodic: false),
    createPeriodicTimer: (_, _, _, duration, run) =>
        _LoopTimer(this, duration, run, isPeriodic: true),
    runUnary: <R, T>(_, parent, zone, run, value) {
      ServeClock.heldAt = now + _hop;
      return parent.runUnary(zone, run, value);
    },
  );

  /// Runs what is due by [until], and what comes due by then.
  Future<void> run(int until) async {
    while (_events.isNotEmpty && _events.first.due <= until) {
      final event = _events.first;
      _events.remove(event);
      ServeClock.heldAt = max(now, event.due);
      event.run();
      // A turn of the real event loop: every microtask has run after it.
      await Zone.root.run(() => Future<void>.delayed(Duration.zero));
    }
  }
}

final class _Event implements Comparable<_Event> {
  _Event(this.due, this._number, this.run);

  final int due;
  final int _number;
  final void Function() run;

  @override
  int compareTo(_Event other) =>
      due == other.due ? _number - other._number : due - other.due;
}

final class _LoopTimer implements Timer {
  _LoopTimer(
    this._loop,
    Duration duration,
    this._run, {
    required bool isPeriodic,
  }) : _everyUs = isPeriodic ? max(1, duration.inMicroseconds) : null {
    _post(_loop.now + max(0, duration.inMicroseconds));
  }

  final _Loop _loop;
  final void Function(Timer timer) _run;
  final int? _everyUs;
  _Event? _event;

  void _post(int due) => _event = _loop.at(due, () {
    _event = null;
    tick++;
    if (_everyUs case final every?) {
      _post(max(due + every, _loop.now));
    }
    _run(this);
  });

  @override
  int tick = 0;

  @override
  bool get isActive => _event != null;

  @override
  void cancel() {
    if (_event case final event?) {
      _loop._events.remove(event);
      _event = null;
    }
  }
}

/// What came of a storm.
final class _Storm {
  _Storm._(this.work, this.length);

  final int work;
  final int length;
  final List<_Exchange> requests = [];
  final List<_Exchange> probes = [];
  final List<int> begun = [];
  final MemoryHandler _log = MemoryHandler();

  Iterable<String> get warnings => _log.records
      .where((record) => record.level == LogLevel.warning)
      .map((record) => record.message);

  /// When a [run]'s burst comes.
  static const int burstAt = _second;

  /// [rate] requests a second for [length], each of which takes [work] of the
  /// worker in [parts] (0: before the first `await`), as many as [burst] more
  /// in one go, and a health probe every 100 ms. And [clients], each of whom
  /// sends the next one when it is answered, or about [pause] later. It takes
  /// [reading] to read a request, and [refusal] to refuse one; with
  /// [isToldFirst] the server hears of one before it is read. At [heldAt]
  /// something else holds the worker up for as long as [held].
  static Future<_Storm> run({
    required double rate,
    required int work,
    required int length,
    int parts = 1,
    int burst = 0,
    int clients = 0,
    int pause = 0,
    int reading = 0,
    int refusal = _Exchange.usual,
    bool isToldFirst = false,
    int heldAt = 0,
    int held = 0,
  }) async {
    ServeClock.heldAt = 0;
    addTearDown(() => ServeClock.heldAt = null);
    final storm = _Storm._(work, length);
    final loop = _Loop();
    final transport = isToldFirst ? _ArrivalTransport() : _BatchTransport();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withHttpEngine('batches', (_) => transport)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get(
            '/work',
            parts == 0
                ? (request) {
                    storm.begun.add(int.parse(request.query['n']!));
                    ServeClock.heldAt = loop.now + work;
                    return {'ok': true};
                  }
                : (request) async {
                    storm.begun.add(int.parse(request.query['n']!));
                    for (var part = 0; part < parts; part++) {
                      await null;
                      ServeClock.heldAt = loop.now + work ~/ parts;
                    }
                    return {'ok': true};
                  },
          ),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await runZoned(() async {
      final server = ServerEngine(
        app,
        ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'batches',
          maxQueueDelay: const Duration(microseconds: _limit),
        ),
        kernel: app.kernel,
        logger: Logger(handlers: [storm._log]),
      );
      await server.start();
      final dues = [
        if (rate > 0)
          for (var n = 0; n * _second / rate < length; n++)
            (n * _second / rate).round(),
        for (var n = 0; n < burst; n++) burstAt,
      ]..sort();
      for (final (n, due) in dues.indexed) {
        storm.requests.add(
          _Exchange('/work?n=$n', due, loop, refusal: refusal),
        );
      }
      for (var due = 0; due < length; due += 100 * _ms) {
        storm.probes.add(_Exchange('/up', due, loop));
      }
      final all = ListQueue.of(
        [...storm.requests, ...storm.probes]..sort((a, b) => a.due - b.due),
      );
      // One message for all that has come since the last, as it is posted with
      // the first of them.
      void read() {
        while (all.isNotEmpty && all.first.due <= loop.now) {
          ServeClock.heldAt = loop.now + reading;
          final exchange = all.removeFirst()..came = loop.now;
          transport.onExchange(exchange);
        }
        if (all.isNotEmpty) {
          loop.at(all.first.due, read);
        }
      }

      loop.at(0, read);
      if (held > 0) {
        loop.at(heldAt, () => ServeClock.heldAt = loop.now + held);
      }
      // So it is with those who come again.
      final again = <_Exchange>[];
      final random = Random(1);
      late final void Function() answered;
      void ask() {
        if (loop.now < length) {
          final n = storm.requests.length;
          final next = _Exchange('/work?n=$n', loop.now, loop, refusal: refusal)
            ..onAnswer = answered;
          storm.requests.add(next);
          again.add(next);
          if (again.length == 1) {
            loop.at(loop.now, () {
              final all = [...again];
              again.clear();
              for (final one in all) {
                ServeClock.heldAt = loop.now + reading;
                transport.onExchange(one..came = loop.now);
              }
            });
          }
        }
      }

      answered = pause == 0
          ? ask
          : () => loop.at(loop.now + pause ~/ 2 + random.nextInt(pause), ask);
      for (var n = 0; n < clients; n++) {
        ask();
      }
      await loop.run(length + 60 * _second);
    }, zoneSpecification: loop.zone);
    return storm;
  }

  /// How many got [status] while the storm went on.
  int inTime(int status) => requests
      .where((one) => one.status == status && one.due + one.waited <= length)
      .length;

  /// The share of the time after [from] that went into what is served, while
  /// the storm went on.
  double atWork({required int from}) =>
      requests
          .where(
            (one) =>
                one.status == 200 && one.begun! >= from && one.begun! < length,
          )
          .length *
      work /
      (length - from);

  /// For how long at most the given [share] of those who came at [from] or
  /// later and got [status] have waited for it.
  int wait(int status, double share, {int from = 0}) => _at(
    requests.where((one) => one.status == status && one.due >= from),
    share,
  );

  int probeWait(double share) => _at(probes, share);

  static int _at(Iterable<_Exchange> all, double share) {
    final waits = [for (final one in all) one.waited]..sort();
    return waits.isEmpty
        ? 0
        : waits[min(waits.length - 1, (share * waits.length).floor())];
  }

  @override
  String toString() {
    int count(int? status) =>
        requests.where((one) => one.status == status).length;
    String ms(int us) => (us / _ms).toStringAsFixed(0);
    String waits(int status) =>
        '${ms(wait(status, .5))}/${ms(wait(status, 1))} ms';
    return 'answered ${count(200)} after ${waits(200)}, '
        'refused ${count(503)} after ${waits(503)}, '
        'left ${count(null)} without an answer, '
        'health probes after ${ms(probeWait(.5))}/${ms(probeWait(1))} ms, '
        'at work for ${inTime(200) * work * 100 ~/ length} %';
  }
}

/// Hands over whatever is given to [onExchange].
final class _BatchTransport implements ServerTransport {
  late void Function(ServerTransportExchange exchange) onExchange;

  @override
  ServerTransportInfo get info => const ServerTransportInfo(
    package: 'fake',
    version: '1.0.0',
    backend: 'none',
    backendVersion: '0',
    platform: 'test',
  );

  @override
  Future<String?> unavailableReason() async => null;

  @override
  Future<ServerTransportListener> bind(
    ServeOptions options,
    void Function(ServerTransportExchange exchange) onExchange,
  ) async {
    this.onExchange = onExchange;
    return _Listener();
  }
}

/// One that tells of a request before it reads it.
final class _ArrivalTransport extends _BatchTransport
    implements ServerTransportArrivals {
  @override
  Future<ServerTransportListener> bindArrivals(
    ServeOptions options,
    void Function(ServerTransportArrival arrival) onArrival,
  ) => bind(options, (exchange) => onArrival(_Arrival(exchange)));
}

final class _Arrival implements ServerTransportArrival, ServerTransportKept {
  _Arrival(this._exchange);

  final ServerTransportExchange _exchange;

  @override
  String get method => _exchange.method;

  @override
  String get path => _exchange.target.path;

  @override
  ServerTransportKept keep() => this;

  @override
  ServerTransportExchange read() => _exchange;
}

final class _Listener implements ServerTransportListener {
  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  Future<void> close() async {}

  @override
  Future<void> forceClose() async {}
}

/// A request that came when it was [due].
final class _Exchange implements ServerTransportExchange {
  _Exchange(String target, this.due, this._loop, {this.refusal = usual})
    : target = Uri.parse(target);

  final int due;
  final _Loop _loop;

  /// When it was handed over, and when the server has begun it: it looks for
  /// the body then.
  int? came;
  int? begun;
  int? status;

  /// What it takes to refuse one: when it is told at once, as measured on
  /// `dart:io`.
  final int refusal;
  static const int usual = 12;

  /// How long it took until it was answered.
  int waited = 0;
  void Function()? onAnswer;

  @override
  String get method => 'GET';

  @override
  final Uri target;

  @override
  final Headers headers = Headers({'host': 'localhost'});

  @override
  String get remoteAddress => '127.0.0.1';

  @override
  String get protocolVersion => '1.1';

  @override
  List<int>? get body {
    begun ??= _loop.now;
    return null;
  }

  @override
  Stream<List<int>>? get bodyStream => null;

  @override
  Future<void> respond(ServerTransportResponse answer) {
    status = answer.status;
    waited = _loop.now - due;
    if (status == HttpStatus.serviceUnavailable) {
      ServeClock.heldAt = _loop.now + refusal;
    }
    onAnswer?.call();
    return ServerTransportExchange.written;
  }

  @override
  void abort() {}
}
