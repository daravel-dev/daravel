/// What the server does with a load, failures and stops at random, by the rules
/// of its model (`test_models/serving`): the engine itself, on a transport that
/// hands over what has come in one turn of the event loop. That loop and its
/// clock are the test's ([SimulatedLoop]), so a seed has the same course each
/// time, and a stop of seconds takes none.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/concurrency_controller.dart';
import 'package:daravel/src/http/serve_clock.dart';
import 'package:test/test.dart';

import 'support/simulated_loop.dart';

const int _ms = 1000;
const int _second = 1000 * _ms;

void main() {
  // Without the look for old uploads, which are files and take real time.
  setUpAll(() => ServerEngine.tellsChoice = false);
  tearDownAll(() => ServerEngine.tellsChoice = true);

  for (final (from, what) in [
    (0, 'no limit of handlers'),
    (1000, 'HTTP_MAX_CONCURRENCY'),
    (2000, 'HTTP_MAX_CONCURRENCY=auto'),
  ]) {
    test('each request has one end, no line stands still and a stop ends: '
        '$what', () async {
      final seen = <String>{};
      for (var seed = from; seed < from + 150; seed++) {
        final run = _Run(seed);
        await run.end();
        seen.addAll(run.seen);
      }
      expect(seen, {
        'cut off',
        'refused in a stop',
        'served in a stop',
        'untold',
        if (from > 0) 'at the gate',
        if (from == 2000) 'aside',
      });
    });
  }

  test(
    'a stop ends with the last in line, also when that is refused and nobody '
    'is at work any more',
    () async {
      // A connection with many requests ends just after the stop begins. So the
      // transport has nothing left to wait for, and the server has its line.
      final run = _Run(
        0,
        script: (run) {
          run._comes(1 * _ms, [
            for (var n = 0; n < 30; n++)
              _Exchange(run, kind: 'busy', write: .atOnce, leavesAt: 3 * _ms),
          ]);
          run._loop.at(2 * _ms, () => run._stop(isForced: false));
        },
      );
      await run.end();
      expect(
        run._came.where((one) => one.hasBegun).length,
        inInclusiveRange(2, 20),
      );
    },
  );

  test('who asks how the server is changes nothing', () async {
    for (var seed = 0; seed < 3000; seed += 30) {
      final quiet = _Run(seed);
      final asked = _Run(seed, isAsked: true);
      await quiet.end();
      await asked.end();
      expect(asked.course, quiet.course, reason: 'seed $seed');
    }
  });
}

/// The server under the load of [seed].
final class _Run {
  _Run(this.seed, {this.isAsked = false, this.script}) : _random = Random(seed);

  final int seed;
  final bool isAsked;

  /// What happens instead of what is random, with a limit of 5 ms in line.
  final void Function(_Run run)? script;
  final Random _random;
  final SimulatedLoop _loop = SimulatedLoop();
  final _Transport _transport = _Transport();
  final Completer<void> _release = Completer<void>();
  late final ServerEngine _engine;

  /// All that was handed over, and what happened, in that order.
  final List<_Exchange> _came = [];
  final List<String> course = [];

  /// What the server came to on the way.
  final Set<String> seen = {};

  /// The handlers at work, the health probes aside.
  int _atWork = 0;
  int? _stoppedAt;
  bool _isForced = false;
  int _ends = 0;

  /// Since when nobody is left for a stop to wait for.
  int? _idleSince;

  /// [what] happens now. The end of the time of a stop is by a clock that the
  /// test cannot hold: from then on it says only that.
  void _tell(String what) {
    final isLate =
        _stoppedAt != null &&
        _loop.now - _stoppedAt! > _timeout.inMicroseconds - 100 * _ms;
    course.add('${isLate ? 'late' : _loop.now} $what');
  }

  bool _happens(double share) => _random.nextDouble() < share;
  T _one<T>(List<T> of) => of[_random.nextInt(of.length)];

  /// What went wrong first: the server would take a failure in a handler or in a
  /// write for one of the application.
  String? _wrong;

  Never _broken(String what) {
    _wrong ??= 'seed $seed at ${_loop.now} µs: $what\n${course.join('\n')}';
    fail(_wrong!);
  }

  late final HandlerConcurrency? _concurrency = switch (seed ~/ 1000) {
    1 => HandlerConcurrency.fixed(1 + _random.nextInt(3)),
    2 => HandlerConcurrency.auto(min: 1, max: 2 + _random.nextInt(2)),
    _ => null,
  };
  late final int? _maxInFlight = script != null
      ? null
      : _one([null, null, 1, 3, 6]);
  late final Duration _timeout = Duration(seconds: _one([5, 20]));

  Future<void> end() async {
    ServeClock.heldAt = 0;
    addTearDown(() => ServeClock.heldAt = null);
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withHttpEngine('random', (_) => _transport)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get('/{kind}/{n}', _handle),
        )
        .create();
    await app.boot();
    try {
      await runZoned(() => _serve(app), zoneSpecification: _loop.zone);
    } finally {
      ServeClock.heldAt = null;
      await app.shutdown();
    }
  }

  Future<void> _serve(Application app) async {
    _engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'random',
        concurrency: _concurrency,
        maxInFlight: _maxInFlight,
        maxQueueDelay: script != null
            ? const Duration(milliseconds: 5)
            : _one([
                null,
                const Duration(milliseconds: 5),
                const Duration(milliseconds: 40),
              ]),
        drainDelay: Duration(milliseconds: script != null ? 0 : _one([0, 10])),
        drainGrace: Duration(milliseconds: script != null ? 0 : _one([0, 20])),
        shutdownTimeout: _timeout,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
    );
    await _engine.start();
    if (script case final script?) {
      script(this);
    } else {
      await _atRandom();
    }
    await _loop.run(100 * _second, afterTurn: _look);
    if (_ends == 0) {
      _broken('the stop has not ended');
    }
    // What was held up beyond the stop ends now, and changes nothing.
    if (!_release.isCompleted) {
      _loop.at(_loop.now, _release.complete);
    }
    await _loop.run(110 * _second, afterTurn: _look);
    if (_came.any((one) => !one.isDone)) {
      _broken('some have no end');
    }
    if (_engine.inFlight != 0 ||
        _engine.waitingRequests != 0 ||
        _engine.refusals.length != 0 ||
        _engine.queueDelay != Duration.zero ||
        _engine.uncaughtErrors != 0 ||
        _atWork != 0) {
      _broken(
        'something is left: ${_engine.inFlight} in flight, '
        '${_engine.waitingRequests} at the gate, ${_engine.refusals.length} '
        'untold, ${_engine.uncaughtErrors} errors, $_atWork at work',
      );
    }
  }

  /// A load, and a stop: half of the servers are left alone until all is quiet.
  Future<void> _atRandom() async {
    _transport.failsToClose = _happens(.1);
    _transport.takesToCut = Duration(milliseconds: _one([0, 5]));
    _load();
    if (_happens(.5)) {
      await _loop.run(4 * _second, afterTurn: _look);
      _isQuiet();
      _loop.at(_loop.now, _release.complete);
      await _loop.run(34 * _second, afterTurn: _look);
      if (_came.any((one) => !one.isDone)) {
        _broken('nobody holds anything, and some wait');
      }
      final isForced = _happens(.2);
      _loop.at(_loop.now, () => _stop(isForced: isForced));
    } else {
      _loop.at(_random.nextInt(120 * _ms), () => _stop(isForced: _happens(.2)));
      if (_happens(.4)) {
        final again = _random.nextInt(200 * _ms);
        _loop.at(again, () {
          if (_stoppedAt != null) {
            _stop(isForced: _happens(.6));
          }
        });
      }
    }
  }

  void _load() {
    for (var batch = 11; batch >= 0; batch--) {
      final due = _random.nextInt(100 * _ms);
      // They may have a connection in common, as from a proxy, that ends.
      final endsAt = _happens(.2) ? due + _random.nextInt(50 * _ms) : null;
      final isBusy = _happens(.2);
      _comes(due, [
        for (var n = _random.nextInt(_one([3, 20])); n >= 0; n--)
          _Exchange(
            this,
            kind: _happens(.08)
                ? 'up'
                : isBusy
                ? 'busy'
                : _one([
                    'sync', 'sync', 'throws', 'turns', 'turns', 'fails', //
                    'waits', 'waits', 'busy', 'long', 'hangs',
                  ]),
            write: _one(_Write.values),
            leavesAt:
                endsAt ??
                (_happens(.1) ? due + _random.nextInt(50 * _ms) : null),
          ),
      ]);
    }
  }

  /// [requests] are read at [due], in one go.
  void _comes(int due, List<_Exchange> requests) => _loop.at(due, () {
    for (final exchange in requests) {
      if (_transport.isClosed || _transport.isClosing && _happens(.5)) {
        continue;
      }
      exchange.number = _came.length;
      _came.add(exchange);
      _transport.onExchange(exchange);
      if (exchange.leavesAt case final at?) {
        _loop.at(at, exchange.leave);
      }
    }
  });

  Future<Object?> _handle(Request request) {
    final n = int.parse(request.param<String>('n'));
    final one = _came[n];
    if (one.hasBegun) {
      _broken('$n begins again');
    }
    if (one.status != null) {
      _broken('$n begins and has its end');
    }
    if (_ends > 0) {
      _broken('$n begins and the server has stopped');
    }
    if (_isForced) {
      _broken('$n begins and the stop is forced');
    }
    one.hasBegun = true;
    _tell('$n begins');
    _atWork++;
    final most = _concurrency?.limit ?? _concurrency?.max;
    if (most != null && _atWork > most) {
      _broken('$_atWork handlers at work, of $most');
    }
    return _work(one).whenComplete(() => _atWork--);
  }

  Future<Object?> _work(_Exchange one) async {
    final time = 1 + one.number % 7;
    switch (one.kind) {
      case 'throws':
        throw StateError('at once');
      case 'turns' || 'fails':
        for (var n = 0; n < time; n++) {
          await null;
        }
        if (one.kind == 'fails') {
          throw StateError('later');
        }
      case 'waits':
        // A query that has to wait for its connection.
        final ended = ConnectionWaits.current?.begin(this, 2);
        await Future<void>.delayed(Duration(milliseconds: time * 3));
        ended?.call(connected: true);
        await Future<void>.delayed(Duration(milliseconds: time));
      case 'busy':
        ServeClock.heldAt = _loop.now + time * 2 * _ms;
      case 'long':
        // It gives up its turn halfway, where the server sets the limit.
        for (var n = 0; n < ConcurrencyController.longHandler; n++) {
          ConnectionWaits.current?.begin(this, 2)(connected: true);
        }
        await Future<void>.delayed(Duration(milliseconds: time * 5));
      case 'hangs':
        await _release.future;
    }
    return 'done';
  }

  void _stop({required bool isForced}) {
    _tell('stop${isForced ? ' with force' : ''}');
    _stoppedAt ??= _loop.now;
    _isForced = _isForced || isForced;
    final isFirst = _ends == 0 && _transport.stops++ == 0;
    unawaited(
      _engine.stop(force: isForced).then((_) {
        if (!isFirst) {
          return;
        }
        _tell('stopped');
        _ends++;
        // The longest that the handlers of one turn hold it up, and what a
        // transport may take to close.
        const slack = _second;
        if (_loop.now - _stoppedAt! > _timeout.inMicroseconds + slack) {
          _broken('the stop took too long');
        }
        if (_idleSince case final since? when _loop.now - since > slack) {
          _broken('nobody was left since $since, and the stop went on');
        }
        if (_came.where((one) => !one.isDone).firstOrNull case final one?) {
          _broken('the stop has ended, and not ${one.number}');
        }
      }),
    );
  }

  /// What holds after each turn of the event loop.
  void _look() {
    if (_wrong case final wrong?) {
      fail(wrong);
    }
    if (isAsked) {
      _engine
        ..queueDelay
        ..inFlight
        ..waitingRequests
        ..handlerLimit
        ..handlersWithoutTurn
        ..lagTimerActive
        ..stopCensus
        ..refusals.share;
    }
    seen.addAll([
      if (_engine.refusals.length > 0) 'untold',
      if (_engine.waitingRequests > 0) 'at the gate',
      if (_engine.handlersWithoutTurn > 0) 'aside',
    ]);
    final inFlight = _engine.inFlight;
    final isIdle =
        _stoppedAt != null &&
        inFlight == 0 &&
        _came.every((one) => one.isDone || one.status != null);
    _idleSince = isIdle ? _idleSince ?? _loop.now : null;
    final probes = _came
        .where((one) => one.isProbe && !(one.isDone && one.isAnswered))
        .length;
    if (inFlight < 0 ||
        _maxInFlight != null && inFlight > _maxInFlight + probes) {
      _broken('$inFlight in flight, of $_maxInFlight and $probes probes');
    }
    final places = _concurrency?.limit;
    if (places != null && _engine.waitingRequests > 0 && _atWork < places) {
      _broken('a place is free, and ${_engine.waitingRequests} wait');
    }
    // Who has been passed over is one of those that are refused and not told yet.
    var waiting = 0;
    var passed = 0;
    for (final one in _came.where((one) => !one.isProbe)) {
      if (one.hasBegun) {
        passed = waiting;
      } else if (!one.isDone && one.status == null) {
        waiting++;
      }
    }
    if (passed > _engine.refusals.length) {
      _broken('$passed wait, and one that came later has begun');
    }
  }

  /// Nothing happens any more by itself: who has no end is held up by a handler
  /// that hangs, or waits for its place.
  void _isQuiet() {
    final left = _came.where((one) => !one.isDone).toList();
    final hung = left.where((one) => one.hasBegun).length;
    if (left.where((one) => one.hasBegun && one.kind != 'hangs').isNotEmpty ||
        left.length > hung + _engine.waitingRequests ||
        _engine.inFlight < left.length) {
      _broken(
        '${left.length} have no end: $hung hang and '
        '${_engine.waitingRequests} wait for a handler',
      );
    }
  }
}

enum _Write { atOnce, later, fails, throws }

/// A transport that keeps to its word: its close ends once all it handed over
/// have an end.
final class _Transport implements ServerTransport, ServerTransportListener {
  late void Function(ServerTransportExchange exchange) onExchange;
  final Set<_Exchange> open = {};
  final Completer<void> _closed = Completer<void>();
  bool failsToClose = false;
  Duration takesToCut = Duration.zero;
  bool isClosing = false;
  bool isClosed = false;
  int stops = 0;

  void look() {
    if (isClosing && open.isEmpty && !_closed.isCompleted) {
      isClosed = true;
      _closed.complete();
    }
  }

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
    return this;
  }

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  Future<void> close() {
    isClosing = true;
    if (failsToClose) {
      return Future.error(const SocketException('cannot close'));
    }
    look();
    return _closed.future;
  }

  @override
  Future<void> forceClose() async {
    isClosing = true;
    if (takesToCut > Duration.zero) {
      await Future<void>.delayed(takesToCut);
    }
    isClosed = true;
    for (final exchange in [...open]) {
      exchange.cut();
    }
  }
}

final class _Exchange implements ServerTransportExchange {
  _Exchange(
    this._run, {
    required this.kind,
    required this.write,
    required this.leavesAt,
  });

  final _Run _run;
  final String kind;
  final _Write write;

  /// When its client goes, whatever it has by then.
  final int? leavesAt;

  int _number = -1;
  int get number => _number;
  set number(int value) {
    _number = value;
    _run._transport.open.add(this);
  }

  bool get isProbe => kind == 'up';
  bool hasBegun = false;

  /// Whether nothing of its answer is on its way any more, whoever is there to
  /// read it.
  bool isAnswered = false;
  int? status;
  bool isDone = false;
  bool isCut = false;

  void _end(String how) {
    if (!isDone) {
      isDone = true;
      _run._tell('$number $how');
      _run._transport
        ..open.remove(this)
        ..look();
    }
  }

  void leave() {
    if (!isDone) {
      isCut = true;
      _end('left');
    }
  }

  void cut() {
    final stoppedAt = _run._stoppedAt;
    if (!_run._isForced &&
        !_run._transport.failsToClose &&
        (stoppedAt == null ||
            _run._loop.now - stoppedAt <
                _run._timeout.inMicroseconds - 100 * _ms)) {
      _run._broken('$number is cut off, and there was time');
    }
    _run.seen.add('cut off');
    isCut = true;
    _end('cut off');
  }

  @override
  Future<void> respond(ServerTransportResponse answer) {
    if (status != null) {
      _run._broken('$number has its $status, and gets ${answer.status}');
    }
    isAnswered = isDone || write != .later;
    if (isDone) {
      return Future.error(const SocketException('gone'));
    }
    status = answer.status;
    if (status == HttpStatus.serviceUnavailable) {
      // What there is no time for waits.
      ServeClock.heldAt = _run._loop.now + 300;
    }
    if (_run._stoppedAt != null &&
        _run._ends == 0 &&
        _run._transport.isClosing) {
      _run.seen.add(status == 503 ? 'refused in a stop' : 'served in a stop');
    }
    if (status == HttpStatus.serviceUnavailable && hasBegun) {
      _run._broken('$number has begun, and is refused');
    }
    switch (write) {
      case .atOnce:
        _end('$status');
        return ServerTransportExchange.written;
      case .later:
        return Future<void>.delayed(const Duration(milliseconds: 1), () {
          isAnswered = true;
          _end('$status');
        });
      case .fails:
        return Future.error(const SocketException('gone'));
      case .throws:
        throw const SocketException('gone already');
    }
  }

  @override
  void abort() => _end('let go of');

  @override
  String get method => 'GET';

  @override
  Uri get target => Uri.parse(isProbe ? '/up' : '/$kind/$number');

  @override
  final Headers headers = Headers({'host': 'localhost'});

  @override
  String get remoteAddress => '127.0.0.1';

  @override
  String get protocolVersion => '1.1';

  @override
  List<int>? get body => null;

  @override
  Stream<List<int>>? get bodyStream => null;
}
