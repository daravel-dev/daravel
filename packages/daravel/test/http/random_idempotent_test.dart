/// What `RouteEntry.idempotent()` does when a store fails, answers late or
/// stands still at any step, by the rules of its model
/// (`test_models/idempotent`): the middleware itself, on a store of the test's
/// own that does one call at a time, in the order a seed says, and with timers
/// that run when the seed says. So a seed has the same course each time.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  late Application app;
  late _Course course;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
          'HTTP_REQUEST_TIMEOUT': '0',
        })
        .withCacheStore('steps', (_) => _Store(() => course))
        .withRouting(
          apiPrefix: '',
          api: (r) => r
              .post('/orders', (request) => course.handle(request))
              .idempotent(store: 'steps'),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
  });

  test('one key runs its handler once, and no key is stuck', () async {
    final seen = <String>{};
    for (var seed = 0; seed < 600; seed++) {
      course = _Course(app, seed);
      await course.run();
      seen.addAll(course.seen);
    }
    expect(seen, {
      'answered',
      'refused by the handler',
      'replayed',
      'told to come back',
      'not kept',
      'another body',
      'failed',
      'done unheard',
      'done late',
      'run twice',
    });
  }, timeout: const Timeout(Duration(minutes: 2)));
}

/// A call of the store that waits for its turn.
final class _Call {
  _Call(this.name, this.act, this.answer, {required this.isLock});

  final String name;
  final Object? Function() act;
  final Completer<Object?> answer;
  final bool isLock;
}

/// Four requests of one key, one of them with another body, on one store.
final class _Course {
  _Course(this.app, this.seed) : _random = Random(seed);

  final Application app;
  final int seed;
  final Random _random;

  /// What the store came to, and what the requests got.
  final Set<String> seen = {};
  final List<String> _course = [];

  final Map<String, Object?> values = {};
  final Map<String, String> locks = {};
  final List<_Call> calls = [];
  final List<Object? Function()> _late = [];
  final List<_Timer> _timers = [];
  final Map<int, Completer<Response>> _atWork = {};

  /// Who ran its handler and answered below 400, and how many more may, since
  /// the lock of one at work was dropped.
  final List<int> _done = [];
  int _dropped = 0;
  int _failures = 4;

  void _tell(String what) => _course.add(what);

  bool _odds(int one, int of) => _random.nextInt(of) < one;

  Future<Object?> call(
    String name,
    Object? Function() act, {
    bool isLock = false,
  }) {
    final call = _Call(name, act, Completer(), isLock: isLock);
    calls.add(call);
    return call.answer.future;
  }

  Future<Response> handle(Request request) {
    final who = int.parse(request.header('x-who')!);
    _tell('$who runs');
    final before = _atWork.length + _done.length;
    if (before > 0) {
      seen.add('run twice');
    }
    expect(before, lessThanOrEqualTo(_dropped), reason: _why('ran again'));
    return (_atWork[who] = Completer()).future;
  }

  String _why(String what) => 'seed $seed, $what: ${_course.join(', ')}';

  Future<void> run() => runZoned(
    _run,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final timer = _Timer(this, (_) => callback(), isPeriodic: false);
        _timers.add(timer);
        return timer;
      },
      createPeriodicTimer: (self, parent, zone, period, callback) {
        final timer = _Timer(this, callback, isPeriodic: true);
        _timers.add(timer);
        return timer;
      },
    ),
  );

  Future<void> _run() async {
    final answers = <int, Response>{};
    final open = <int>{};
    final ordered = <int, String>{};
    var next = 0;
    // Nothing in a course waits for the machine: what comes is there at once.
    Future<void> settle() async {
      for (var turn = 0; turn < 4; turn++) {
        await Zone.root.run(() => Future<void>.delayed(Duration.zero));
        if (calls.isNotEmpty) {
          return;
        }
      }
    }

    void come(String body) {
      final who = next++;
      open.add(who);
      ordered[who] = body;
      _tell('$who comes');
      unawaited(
        app
            .handle(
              Request.fake(
                method: 'POST',
                path: '/orders',
                json: {'item': body},
                headers: {
                  'accept': 'application/json',
                  'idempotency-key': 'key-1',
                  'x-who': '$who',
                },
              ),
            )
            .then((response) {
              open.remove(who);
              answers[who] = response;
              _tell('$who has ${response.status}');
            }),
      );
    }

    for (var step = 0; step < 400; step++) {
      await settle();
      final can = <void Function()>[
        if (next < 4) () => come(next == 2 && seed.isOdd ? 'coffee' : 'tea'),
        for (final call in calls.toList()) () => _serve(call),
        for (final who in _atWork.keys.toList()) () => _answer(who),
        if (_late.isNotEmpty)
          () {
            seen.add('done late');
            _late.removeAt(_random.nextInt(_late.length))();
          },
        for (final timer in _timers.where((t) => t.isActive).toList())
          timer._fire,
        if (_atWork.isNotEmpty && locks.isNotEmpty && _odds(1, 12))
          () {
            _tell('the lock is dropped');
            _dropped++;
            locks.clear();
          },
      ];
      // Timers alone are the heart, or a try that waits.
      if (next == 4 &&
          open.isEmpty &&
          calls.isEmpty &&
          _late.isEmpty &&
          !_timers.any((timer) => timer.isActive)) {
        break;
      }
      can[_random.nextInt(can.length)]();
    }
    expect(open, isEmpty, reason: _why('no answer'));
    expect(_timers.where((t) => t.isActive), isEmpty, reason: _why('goes on'));

    // Nothing fails any more. A lock whose release failed ends with its time.
    _failures = 0;
    locks.clear();
    final kept = values.isNotEmpty;
    _dropped += kept ? 0 : 1;
    come('tea');
    final last = next - 1;
    for (var step = 0; step < 60 && open.isNotEmpty; step++) {
      await settle();
      calls.toList().forEach(_serve);
      _atWork.keys.toList().forEach(_answer);
    }
    expect(answers[last]?.status, isNotNull, reason: _why('stuck'));

    // One answer for all, that of a handler that ran.
    final bodies = <String>{};
    for (final MapEntry(key: who, value: response) in answers.entries) {
      final text = await response.bodyText();
      if (response.headers['idempotency-replayed'] == 'true' &&
          response.status == 201) {
        seen.add('replayed');
        bodies.add(text);
        final of = (jsonDecode(text) as Map<String, Object?>)['order'];
        expect(ordered[of], ordered[who], reason: _why('$who has that of $of'));
      } else {
        seen.add(switch (response.status) {
          201 => 'answered',
          404 => 'refused by the handler',
          422 => 'another body',
          409 when response.headers['retry-after'] == null => 'not kept',
          409 || 503 => 'told to come back',
          final status => 'status $status of $who',
        });
      }
    }
    expect(bodies.length, lessThanOrEqualTo(1), reason: _why('two answers'));
  }

  /// The store does [call], or fails: before it, after it, or before it does
  /// it all the same later.
  void _serve(_Call call) {
    calls.remove(call);
    const error = SocketException('connection reset');
    if (_failures > 0 && _odds(1, 6)) {
      _failures--;
      switch (_random.nextInt(3)) {
        case 0:
          seen.add('failed');
          _tell('${call.name} fails');
        case 1:
          seen.add('done unheard');
          _tell('${call.name} fails, done');
          call.act();
        default:
          _tell('${call.name} fails, done later');
          _late.add(call.act);
      }
      call.answer.completeError(error);
      return;
    }
    final answer = call.act();
    _tell('${call.name}: ${answer is String ? 'there' : answer}');
    call.answer.complete(answer);
  }

  void _answer(int who) {
    final work = _atWork.remove(who)!;
    switch (_random.nextInt(4)) {
      case 0:
        _tell('$who refuses');
        work.complete(Response.json(const {}, status: 404));
      case 1:
        _tell('$who streams');
        _done.add(who);
        work.complete(
          Response.stream(
            Stream.value([who]),
            contentType: 'text/plain',
            status: 201,
          ),
        );
      default:
        _tell('$who answers');
        _done.add(who);
        work.complete(Response.created({'order': who}));
    }
  }
}

final class _Timer implements Timer {
  _Timer(this._course, this._callback, {required this.isPeriodic});

  final _Course _course;
  final void Function(Timer timer) _callback;
  final bool isPeriodic;

  @override
  bool isActive = true;

  @override
  int tick = 0;

  void _fire() {
    tick++;
    isActive = isPeriodic;
    _course._tell('a timer');
    _callback(this);
  }

  @override
  void cancel() => isActive = false;
}

/// The store of a [_Course]: each call waits there for its turn.
final class _Store implements LockRefreshingCacheStore, StrictReadCacheStore {
  _Store(this._now);

  final _Course Function() _now;

  Future<T> _call<T>(
    String name,
    T Function(_Course course) act, {
    bool isLock = false,
  }) async {
    final course = _now();
    return await course.call(name, () => act(course), isLock: isLock) as T;
  }

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> getStrict(String key) =>
      _call('read', (course) => course.values[key]);

  @override
  Future<Object?> get(String key) => getStrict(key);

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      _call('add', (course) {
        final isNew = !course.values.containsKey(key);
        course.values.putIfAbsent(key, () => value);
        return isNew;
      });

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _call('put', (course) => course.values[key] = value);

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _call('lock', isLock: true, (course) {
        return course.locks.putIfAbsent(name, () => owner) == owner;
      });

  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) =>
      _call('extend', isLock: true, (course) => course.locks[name] == owner);

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _call('release', isLock: true, (course) {
        final isOwn = course.locks[name] == owner;
        if (isOwn) {
          course.locks.remove(name);
        }
        return isOwn;
      });

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
