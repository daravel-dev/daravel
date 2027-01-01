/// Whole workers, with everything around them gone for a while and back: the
/// queue, `failed_jobs`, what the jobs need, the lock store, the store of the
/// signals and that of the maintenance state, one at a time and together, in an
/// order that a seed says. Time is the test's own: each timer of the workers
/// waits for its turn, so a seed has the same course each time, and an hour
/// takes a few milliseconds.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/by_chance.dart';

late _World _world;

final class _Work extends Job {
  const _Work(this.number, this.id);
  final int number;
  final String? id;
  @override
  String get jobName => 'work';
  @override
  String? get uniqueId => id;
  @override
  int get tries => 4;
  @override
  Duration get timeout => const Duration(minutes: 5);
  @override
  Map<String, Object?> toJson() => {'number': number, 'id': id};
  @override
  Future<void> handle(JobContext ctx) => _world.handles(number);
}

void main() {
  late Application app;
  setUpAll(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': 'memory',
          'QUEUE_CONNECTION': 'memory',
          'QUEUE_UNIQUE_LOCK_STORE': 'memory',
        })
        .withJobs([
          JobDefinition(
            'work',
            (json) => _Work(json['number']! as int, json['id'] as String?),
          ),
        ])
        .create();
    await app.boot();
  });
  tearDownAll(() => app.shutdown());
  tearDown(Clock.restore);

  final seen = <String>{};
  byChance(
    'no job is lost or run again without a reason, workers go on within '
    'their pause, and nothing is left behind a stop',
    200,
    (random) async {
      _world = _World(app, random, seen);
      await _world.run();
    },
    afterAll: () => expect(seen, {
      'refused',
      'done unheard',
      'stalled',
      'done',
      'done again',
      'failed',
      'held by maintenance',
      'stopped in an outage',
    }, reason: 'what has happened'),
  );
}

/// A timer of the test's time.
final class _Timer implements Timer {
  _Timer(this._world, this.due, this._act, {this.every, this.length});
  final _World _world;
  final void Function(_Timer timer) _act;
  final Duration? every;

  /// How long it was set for, when a worker set it.
  final Duration? length;
  Duration due;
  @override
  int tick = 0;

  @override
  bool get isActive => _world._timers.contains(this);
  @override
  void cancel() => _world._timers.remove(this);

  void fire() {
    tick++;
    if (every case final every?) {
      due += every;
    } else {
      cancel();
    }
    _act(this);
  }
}

/// Something beside the workers that can be away.
final class _Service {
  _Service(this._world, this.name);
  final _World _world;
  final String name;
  bool isAway = false;
  Completer<void> _back = Completer();

  void goes() {
    isAway = true;
    _world._changes();
    _back = Completer();
  }

  void comes() {
    isAway = false;
    _world._changes();
    _back.complete();
  }

  /// Does [act], or not: away, it refuses, or does it and the answer is lost,
  /// or says nothing until it is back, for half a minute at most.
  Future<T> call<T>(
    FutureOr<T> Function() act, {
    void Function()? onTrouble,
  }) async {
    if (_world._random.nextInt(4) == 0) {
      await _world.passes(Duration(milliseconds: _world._random.nextInt(40)));
    }
    if (!isAway) {
      return act();
    }
    onTrouble?.call();
    switch (_world._random.nextInt(6)) {
      case 0:
        _world._sees('done unheard');
        await act();
      case 1:
        _world._sees('stalled');
        await Future.any([
          _back.future,
          _world.passes(const Duration(seconds: 30)),
        ]);
      default:
        _world._sees('refused');
    }
    throw SocketException('$name is away');
  }
}

final class _Entry {
  _Entry(this.id, this.payload, this.number);
  final int id;
  final JobPayload payload;
  final int number;
  int attempts = 0;
  Duration availableAt = Duration.zero;
  bool isReserved = false;
}

final class _Worker {
  _Worker(this.worker);
  final QueueWorker worker;
  late final Future<int> ended;
  bool hasEnded = false;

  /// What it read last of the maintenance state, null before any.
  bool? isDown;

  /// Whether it has a job, and until when it had one.
  bool isBusy = false;
  Duration free = Duration.zero;

  /// When it asked for a job last.
  Duration asked = Duration.zero;
}

final class _World {
  _World(this.app, this._random, this._seen);

  final Application app;
  final Random _random;
  final Set<String> _seen;
  final List<String> _told = [];

  /// Since the beginning.
  Duration now = Duration.zero;
  static final DateTime _start = DateTime.utc(2027);
  final List<_Timer> _timers = [];

  late final _Service _queue = _Service(this, 'the queue');
  late final _Service _records = _Service(this, 'failed_jobs');
  late final _Service _needed = _Service(this, 'what jobs need');
  late final _Service _lockStore = _Service(this, 'the lock store');
  late final _Service _signals = _Service(this, 'the signal store');
  late final _Service _state = _Service(this, 'the maintenance store');
  late final List<_Service> _services = [
    _queue,
    _records,
    _needed,
    _lockStore,
    _signals,
    _state,
  ];

  late final QueueManager _manager;
  final List<_Worker> _workers = [];
  final List<_Entry> _entries = [];
  final MemoryStore _locks = MemoryStore();
  bool _isDown = false;

  /// Since when all is back, null while something is away.
  Duration? _back;

  int _numbers = 0;
  int _ids = 0;

  /// The jobs whose push was answered.
  final Set<int> _accepted = {};
  final Set<int> _done = {};
  final Set<int> _failed = {};

  /// Those of both that were taken again with an excuse, until they run.
  final Set<int> _again = {};

  /// The run of each job that has its reservation.
  final Map<int, Object> _running = {};

  /// Those that may run again after they ended, or beside themselves: an
  /// answer about the reservation or the removal was lost. Until the next
  /// reservation that is whole: what ran before does not count from then on.
  final Set<int> _excused = {};

  /// The ids whose lock a worker could not give back after their job: it tries
  /// that again by the real clock, which hardly goes on here.
  final Set<String> _kept = {};

  static const Duration _sleep = Duration(seconds: 3);
  static const Duration _retryAfter = Duration(seconds: 90);

  void _sees(String what) => _seen.add(what);

  /// Something went or came back.
  void _changes() => _back =
      _isDown || _services.any((service) => service.isAway) ? null : now;
  void _tell(String what) => _told.add('${now.inMilliseconds} $what');
  String _why(String what) =>
      '$what; '
      '${_told.skip(max(0, _told.length - 60)).join('\n')}';

  /// Kept until [_until] sees it: a worker goes on after what its queue throws.
  void _must(bool isSo, String what) {
    if (!isSo) {
      _broken ??= _why(what);
    }
  }

  String? _broken;

  _Timer _after(Duration wait, void Function() act) {
    final timer = _Timer(this, now + wait, (_) => act());
    _timers.add(timer);
    return timer;
  }

  Future<void> passes(Duration wait) {
    final done = Completer<void>();
    _after(wait, done.complete);
    return done.future;
  }

  /// Runs [body] as the application does, on the test's time.
  Future<T> _inside<T>(Future<T> Function() body, {_Worker? worker}) =>
      runZoned(
        () => app.run(body),
        zoneValues: {#worker: worker},
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = _Timer(
              this,
              now + duration,
              (_) => callback(),
              length: duration,
            );
            _timers.add(timer);
            return timer;
          },
          createPeriodicTimer: (self, parent, zone, every, callback) {
            final timer = _Timer(
              this,
              now + every,
              callback,
              every: every,
              length: every,
            );
            _timers.add(timer);
            return timer;
          },
        ),
      );

  /// Lets everything happen that is due until [end], or until [isSo].
  Future<void> _until(Duration end, {bool Function()? isSo}) async {
    while (true) {
      await Future<void>(() {});
      if (_broken case final broken?) {
        fail(broken);
      }
      if (isSo != null && isSo()) {
        return;
      }
      _Timer? next;
      for (final timer in _timers) {
        if (next == null || timer.due < next.due) {
          next = timer;
        }
      }
      if (next == null || next.due > end) {
        now = end;
        Clock.fake(_start.add(now));
        return;
      }
      if (next.due > now) {
        now = next.due;
        Clock.fake(_start.add(now));
      }
      next.fire();
    }
  }

  // What the workers find.

  Future<void> handles(int number) async {
    _must(!_running.containsKey(number), 'job $number runs beside itself');
    _must(
      !_done.contains(number) && !_failed.contains(number),
      'job $number runs again',
    );
    if (_again.remove(number)) {
      _sees('done again');
    }
    final run = _running[number] = Object();
    final worker = Zone.current[#worker] as _Worker..isBusy = true;
    _tell('job $number begins');
    try {
      // Some take longer than their reservation.
      await passes(
        Duration(seconds: _random.nextInt(oneOf(_random, [3, 3, 3, 60, 200]))),
      );
      if (_needed.isAway) {
        throw DatabaseUnreachableException(
          'pgsql',
          const SocketException('Connection refused'),
        );
      }
      if (_running[number] == run) {
        _done.add(number);
      }
      _sees('done');
      _tell('job $number is done');
    } finally {
      if (_running[number] == run) {
        _running.remove(number);
      }
      worker
        ..isBusy = false
        ..free = now;
    }
  }

  Future<bool> _looks() async {
    final worker = Zone.current[#worker] as _Worker;
    final begun = now;
    final down = await _state.call(() => _isDown);
    // One that took ten seconds is not waited for.
    if (now - begun < const Duration(seconds: 10)) {
      worker.isDown = down;
      if (down) {
        _sees('held by maintenance');
      }
    }
    return down;
  }

  Future<QueuedJob?> pop(String queue) {
    final worker = Zone.current[#worker] as _Worker;
    if (_back case final back? when worker.asked <= back) {
      final since = worker.free > back ? worker.free : back;
      _must(
        now - since <= const Duration(seconds: 61),
        'a worker asks ${now - since} after all was back',
      );
    }
    worker.asked = now;
    _must(
      worker.isDown == false,
      'a worker takes a job that does not know the state as up',
    );
    _Entry? taken;
    return _queue.call(() {
      for (final entry in _entries) {
        if (entry.availableAt > now) {
          continue;
        }
        if (entry.isReserved) {
          _must(
            _excused.contains(entry.number),
            'job ${entry.number} is taken from its worker',
          );
        }
        taken = entry;
        break;
      }
      final entry = taken;
      if (entry == null) {
        return null;
      }
      entry
        ..isReserved = true
        ..attempts += 1
        ..availableAt = now + _retryAfter;
      if (_queue.isAway) {
        _excused.add(entry.number); // Reserved, and nobody knows.
      } else if (_excused.remove(entry.number)) {
        _running.remove(entry.number);
        if (_done.remove(entry.number) | _failed.remove(entry.number)) {
          _again.add(entry.number);
        }
      }
      return QueuedJob(
        id: entry.id,
        queue: queue,
        payload: entry.payload,
        attempts: entry.attempts,
        raw: entry.payload.encode(),
        reservation: '${entry.attempts}',
        reservedUntil: _start.add(entry.availableAt),
      );
    });
  }

  /// The entry of [job] while it is still that worker's.
  _Entry? _own(QueuedJob job) => _entries
      .where((entry) => entry.id == job.id && entry.attempts == job.attempts)
      .firstOrNull;

  Future<T> change<T>(QueuedJob job, T Function(_Entry? entry) act) =>
      _queue.call(
        () => act(_own(job)),
        onTrouble: () => _excused.add(
          _entries.where((entry) => entry.id == job.id).firstOrNull?.number ??
              -1,
        ),
      );

  Future<Object> push(JobPayload payload, Duration? delay) => _queue.call(() {
    final entry = _Entry(++_ids, payload, payload.data['number']! as int)
      ..availableAt = now + (delay ?? Duration.zero);
    _entries.add(entry);
    return entry.id;
  });

  void remove(_Entry? entry) => _entries.remove(entry);

  // The course.

  void _works() {
    final worker = _Worker(QueueWorker(_manager))..free = now;
    _workers.add(worker);
    worker.ended = _inside(
      () => worker.worker.run(const WorkerOptions(sleep: _sleep)),
      worker: worker,
    ).whenComplete(() => worker.hasEnded = true)..ignore();
    _tell('a worker starts');
  }

  /// Stops all workers, and sees that nothing of them goes on.
  Future<void> _stop() async {
    _tell('the workers are told to stop');
    if (_services.any((service) => service.isAway)) {
      _sees('stopped in an outage');
    }
    final told = now;
    for (final worker in _workers) {
      expect(worker.hasEnded, isFalse, reason: _why('a worker has ended'));
      worker.worker.stop();
    }
    // A job of 200 seconds ends first, and each store that says nothing has
    // half a minute.
    await _until(
      told + const Duration(minutes: 10),
      isSo: () => _workers.every((worker) => worker.hasEnded),
    );
    for (final worker in _workers) {
      expect(worker.hasEnded, isTrue, reason: _why('a worker goes on'));
      expect(await worker.ended, 0, reason: _why('a worker restarts'));
    }
    await Future<void>(() {});
    expect(
      // A lock is given back beside the worker, and waited for five seconds.
      _timers
          .map((timer) => timer.length)
          .nonNulls
          .where((length) => length != const Duration(seconds: 5)),
      isEmpty,
      reason: _why('what a worker left'),
    );
    _workers.clear();
  }

  Future<Object?> _dispatch({String? id}) async {
    final number = ++_numbers;
    try {
      final pushed = await _inside(() => _manager.push(_Work(number, id)));
      if (pushed != null) {
        _accepted.add(number);
        _tell('job $number ($id) is pushed');
      }
      return pushed;
    } on Exception {
      _tell('job $number ($id) is refused');
      return null;
    }
  }

  Future<void> run() async {
    Clock.fake(_start);
    final made = app.container.make<QueueManager>();
    final locks = CacheRepository(_LockStore(this));
    _manager = QueueManager(
      config: made.config,
      registry: made.registry,
      events: made.events,
      container: made.container,
      processor: JobProcessor(
        registry: made.registry,
        events: made.events,
        failedJobs: _Records(this),
        container: made.container,
        uniqueLockStore: () => locks,
      ),
      lockStore: locks,
      signalStore: CacheRepository(_SignalStore(this)),
      isDownForMaintenance: _looks,
    )..extend('memory', () => _Jobs(this));

    for (var i = _random.nextInt(2); i >= 0; i--) {
      _works();
    }
    for (var episode = 0; episode < 4; episode++) {
      // One of them, or several, which go and come one after the other.
      final gone = [
        for (final service in _services)
          if (_random.nextInt(3) == 0) service,
      ];
      if (gone.isEmpty) {
        gone.add(oneOf(_random, _services));
      }
      for (final service in gone) {
        final away = Duration(milliseconds: _random.nextInt(20000));
        _after(away, () {
          _tell('${service.name} goes');
          service.goes();
        });
        _after(
          away +
              Duration(
                milliseconds:
                    1 + _random.nextInt(oneOf(_random, [5000, 60000, 300000])),
              ),
          () {
            _tell('${service.name} is back');
            service.comes();
          },
        );
      }
      for (var i = _random.nextInt(12); i >= 0; i--) {
        final id = _random.nextInt(3) == 0 ? oneOf(_random, ['a', 'b']) : null;
        _after(
          Duration(milliseconds: _random.nextInt(200000)),
          () => unawaited(_dispatch(id: id)),
        );
      }
      if (_random.nextInt(3) == 0) {
        final begins = Duration(milliseconds: _random.nextInt(100000));
        for (final (wait, down) in [
          (begins, true),
          (begins + const Duration(minutes: 2), false),
        ]) {
          _after(wait, () {
            _tell('the application is ${down ? 'down' : 'up'}');
            _isDown = down;
            _changes();
          });
        }
      }
      if (_random.nextInt(3) == 0) {
        await _until(now + Duration(milliseconds: _random.nextInt(200000)));
        await _stop();
        _works();
      }
      await _until(now + const Duration(minutes: 6));
      if (_services.any((service) => service.isAway) || _isDown) {
        await _until(
          now + const Duration(hours: 1),
          isSo: () => !_isDown && _services.every((service) => !service.isAway),
        );
      }
      await _goOn();
    }
    await _ends();
  }

  /// All is back: each worker looks for a job within the longest pause, and
  /// then as often as ever.
  Future<void> _goOn() async {
    _tell('all is back');
    final back = _back!;
    await _until(
      now + const Duration(minutes: 10),
      isSo: () => _workers.every((worker) => worker.asked > back),
    );
    for (final worker in _workers) {
      expect(worker.hasEnded, isFalse, reason: _why('a worker has ended'));
      expect(worker.asked, greaterThan(back), reason: _why('no worker asks'));
    }
    await _until(now + const Duration(seconds: 20));
    for (final worker in _workers) {
      final last = worker.free > worker.asked ? worker.free : worker.asked;
      expect(
        worker.isBusy || now - last < _sleep + const Duration(seconds: 1),
        isTrue,
        reason: _why('a worker asks seldom'),
      );
    }
  }

  Future<void> _ends() async {
    bool isSettled() =>
        _entries.isEmpty &&
        _accepted.every(
          (number) => _done.contains(number) || _failed.contains(number),
        );
    await _until(now + const Duration(hours: 1), isSo: isSettled);
    expect(isSettled(), isTrue, reason: _why('a job is lost'));
    for (final id in {'a', 'b'}.difference(_kept)) {
      final before = _accepted.length;
      unawaited(_dispatch(id: id));
      await _until(
        now + const Duration(minutes: 1),
        isSo: () => _accepted.length > before,
      );
      expect(
        _accepted.length,
        before + 1,
        reason: _why('the lock of $id is left'),
      );
    }
    await _until(now + const Duration(hours: 1), isSo: isSettled);
    expect(isSettled(), isTrue, reason: _why('a job is lost'));
    await _stop();
  }
}

/// A queue that reserves its jobs, as the database and Redis ones do.
final class _Jobs implements ExtendingQueueDriver {
  _Jobs(this._world);
  final _World _world;

  @override
  String get name => 'memory';
  @override
  StateScope get scope => StateScope.cluster;
  @override
  Duration get retryAfter => _World._retryAfter;
  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) => _world.push(payload, delay);
  @override
  Future<QueuedJob?> pop(String queue) => _world.pop(queue);
  @override
  Future<void> touch(QueuedJob job) => extend(job);
  @override
  Future<DateTime?> extend(QueuedJob job) => _world.change(job, (entry) {
    if (entry == null) {
      return null;
    }
    entry.availableAt = _world.now + retryAfter;
    return _World._start.add(entry.availableAt);
  });
  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      _world.change(job, (entry) {
        entry
          ?..isReserved = false
          ..availableAt = _world.now + delay;
      });
  @override
  Future<void> delete(QueuedJob job) => _world.change(job, _world.remove);
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Records implements FailedJobProvider {
  _Records(this._world);
  final _World _world;

  @override
  Future<Object> log({
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  }) {
    final number = JobPayload.decode(payload).data['number']! as int;
    return _world._records.call(
      // Without a record it stays reserved, and is failed after that.
      onTrouble: () => _world._excused.add(number),
      () {
        _world
          .._sees('failed')
          .._tell('job $number is recorded as failed')
          .._failed.add(number);
        return number;
      },
    );
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _LockStore implements CacheStore {
  _LockStore(this._world);
  final _World _world;

  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _world._lockStore.call(() => _world._locks.acquireLock(name, owner, ttl));
  @override
  Future<bool> releaseLock(String name, String owner) {
    final id = name.split(':').last;
    final isOfWorker = Zone.current[#worker] != null;
    return _world._lockStore.call(
      () => _world._locks.releaseLock(name, owner),
      onTrouble: () => isOfWorker ? _world._kept.add(id) : null,
    );
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _SignalStore implements CacheStore {
  _SignalStore(this._world);
  final _World _world;

  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<Object?> get(String key) => _world._signals.call(() => null);
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
