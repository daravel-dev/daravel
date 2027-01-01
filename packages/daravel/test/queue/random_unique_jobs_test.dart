/// What becomes of the lock of a unique job when a queue or a lock store
/// fails, a process dies, a job is cleared or another worker takes it at any
/// step, by the rules of its model (`test_models/job_locks`): the queue manager
/// and the worker themselves, in two processes that share one queue and one
/// lock store of the test's own. These do one call at a time, in the order a
/// seed says. So a seed has the same course each time.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

late _Course _course;

final class _Report extends Job {
  const _Report(this.number);
  final int number;
  @override
  String get jobName => 'report';
  @override
  String get uniqueId => 'daily';
  @override
  int get tries => 0;
  @override
  Map<String, Object?> toJson() => {'number': number};
  @override
  Future<void> handle(JobContext ctx) => _course.work(ctx);
}

void main() {
  test('one job of an id is queued while its lock lasts, and none leaves its '
      'lock behind', () async {
    final seen = <String>{};
    final courses = <_Course>[];
    for (var seed = 0; seed < 150; seed++) {
      _course = _Course(seed);
      courses.add(_course);
      await _course.run();
      seen.addAll(_course.seen);
    }
    // A release that failed twice waits a second for the next try.
    await Future<void>.delayed(const Duration(milliseconds: 2200));
    for (final course in courses) {
      _course = course;
      await course.end();
    }
    expect(seen, {
      'queued',
      'skipped',
      'failed',
      'done unheard',
      'cleared while it waited',
      'cleared at work',
      'done',
      'failed for good',
      'retried',
      'released',
      'taken by another',
      'at two workers',
      'died',
      'ran out',
    });
  }, timeout: const Timeout(Duration(minutes: 2)));
}

final class _Call {
  _Call(this.process, this.name, this.act, this.answer, this.of);
  final _Process process;
  final String name;
  final Object? Function() act;
  final Completer<Object?> answer;

  /// The job that a worker asks about, puts back or removes.
  final QueuedJob? of;
}

/// A job on the queue. [attempts] is the number of its reservation too.
final class _Entry {
  _Entry(this.id, this.payload);
  final int id;
  final JobPayload payload;
  int attempts = 0;
  _Process? by;

  /// Whether a worker is done with it, and may give its lock back; it goes on
  /// with that when another takes the job then.
  bool ends = false;

  /// Whether its worker has gone on, and could not tell the queue.
  bool isLeft = false;
}

final class _Process {
  _Process(this.number);
  final int number;
  late final Application app;
  bool isAlive = true;
  bool works = false;
}

final class _Course {
  _Course(this.seed) : _random = Random(seed);

  final int seed;
  final Random _random;
  final Set<String> seen = {};
  final List<String> _told = [];

  final List<_Process> _processes = [];
  final List<_Call> _calls = [];
  final List<_Entry> _entries = [];
  final Map<int, (_Entry, _Process, Completer<void>, JobContext)> _atWork = {};
  int _next = 0;

  /// Who has the lock of the id, and whose lock is not to be there any more
  /// while its job is, or whose is left behind, by a cause that has a name.
  String? _owner;
  final Set<String> _owners = {};
  final Set<String> _excused = {};
  final Set<String> _left = {};

  int _failures = 3;
  int _mishaps = 3;

  bool _odds(int one, int of) => _random.nextInt(of) < one;
  void _tell(String what) => _told.add(what);
  String _why(String what) => 'seed $seed, $what: ${_told.join(', ')}';

  _Entry? _entryOf(String? owner) =>
      _entries.where((e) => e.payload.uniqueOwner == owner).firstOrNull;

  Future<T> _call<T>(
    _Process process,
    String name,
    T Function() act, [
    QueuedJob? of,
  ]) async {
    final call = _Call(process, name, act, Completer(), of);
    _calls.add(call);
    return await call.answer.future as T;
  }

  // What the store and the queue do.

  bool _acquire(String owner) {
    if (_owner != null && _owner != owner) {
      return false;
    }
    _owner = owner;
    for (final entry in _entries) {
      final other = entry.payload.uniqueOwner;
      expect(
        other == null || other == owner || _excused.contains(other),
        isTrue,
        reason: _why('$owner is queued beside $other'),
      );
    }
    return true;
  }

  bool _release(String owner) {
    if (_owner != owner) {
      return false;
    }
    _owner = null;
    if (_entryOf(owner) case final entry?) {
      expect(
        entry.ends || _excused.contains(owner),
        isTrue,
        reason: _why('the job of $owner is queued, and its lock given back'),
      );
      _excused.add(owner);
    }
    return true;
  }

  Object _push(JobPayload payload) {
    if (payload.uniqueOwner case final owner?) {
      expect(_owners.add(owner), isTrue, reason: _why('$owner has two jobs'));
    }
    final entry = _Entry(++_next, payload);
    _entries.add(entry);
    return entry.id;
  }

  QueuedJob? _pop(_Process process) {
    final entry = _entries.where((e) => e.by == null).firstOrNull;
    if (entry == null) {
      return null;
    }
    if (_atWork.values.any((run) => run.$1 == entry)) {
      seen.add('at two workers');
    }
    if (entry.ends) {
      seen.add('taken by another');
      _excused.add(entry.payload.uniqueOwner ?? '');
    }
    entry
      ..by = process
      ..ends = false
      ..isLeft = false
      ..attempts += 1;
    return QueuedJob(
      id: entry.id,
      queue: 'default',
      payload: entry.payload,
      attempts: entry.attempts,
      raw: entry.payload.encode(),
    );
  }

  _Entry? _mine(QueuedJob job) => _entries
      .where((e) => e.id == job.id && e.attempts == job.attempts)
      .firstOrNull;

  ReservationState _reservationOf(QueuedJob job) {
    final entry = _entries.where((e) => e.id == job.id).firstOrNull;
    return switch (entry) {
      null => ReservationState.gone,
      _Entry(:final attempts) when attempts != job.attempts =>
        ReservationState.lost,
      _Entry(by: null) => ReservationState.ended,
      _ => ReservationState.held,
    };
  }

  // The handler.

  Future<void> work(JobContext ctx) {
    final entry = _entries.where((e) => e.id == ctx.id).firstOrNull;
    final gate = Completer<void>();
    if (entry != null) {
      _atWork[entry.id * 100 + ctx.attempt] = (entry, entry.by!, gate, ctx);
    } else {
      gate.complete(); // Cleared before it began.
    }
    return gate.future;
  }

  void _finish(int run, {bool well = false}) {
    final (entry, _, gate, ctx) = _atWork.remove(run)!;
    final how = well ? 0 : _random.nextInt(4);
    if (how != 3 && entry.attempts == ctx.attempt) {
      entry.ends = true;
    }
    _tell('job ${entry.id} ${const ['ends', 'ends', 'fails', 'waits'][how]}');
    if (how == 2) {
      seen.add('failed for good');
      ctx.fail();
    } else if (how == 3) {
      seen.add('released');
      ctx.release();
    } else {
      seen.add('done');
    }
    gate.complete();
  }

  // The course.

  Future<void> _boot(int number) async {
    final process = _Process(number);
    process.app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'memory',
          'QUEUE_UNIQUE_LOCK_STORE': 'steps',
          'CACHE_STORE': 'memory',
        })
        .withJobs([
          JobDefinition('report', (json) => _Report(json['number']! as int)),
        ])
        .withCacheStore('steps', (_) => _Locks(this, process))
        .create();
    await process.app.boot();
    addTearDown(process.app.shutdown);
    process.app.container.make<QueueManager>().extend(
      'steps',
      () => _Jobs(this, process),
    );
    _processes.add(process);
  }

  void _dispatch(_Process process, int number) {
    _tell('${process.number} dispatches $number');
    unawaited(
      process.app
          .run(() => Queue.push(_Report(number), connection: 'steps'))
          .then<void>(
            (id) => seen.add(id == null ? 'skipped' : 'queued'),
            onError: (Object error) => _failed(error),
          ),
    );
  }

  void _work(_Process process) {
    process.works = true;
    unawaited(
      process.app
          .run(
            () => QueueWorker(Queue.manager)
                .runNextJob(Queue.connection('steps'), const WorkerOptions()),
          )
          .then<void>((_) {}, onError: (Object error) => _failed(error))
          .whenComplete(() => process.works = false),
    );
  }

  void _failed(Object error) {
    if (error is! FileSystemException) {
      fail(_why('$error'));
    }
  }

  void _perform(_Call call) {
    _calls.remove(call);
    final fails = _failures > 0 && call.name != 'pop' && _odds(1, 8);
    const down = FileSystemException('The store went away');
    if (fails && _odds(1, 2)) {
      _failures--;
      seen.add('failed');
      _tell('${call.process.number}: ${call.name} fails');
      _leaves(call.of);
      call.answer.completeError(down);
      return;
    }
    final Object? answer;
    try {
      answer = call.act();
    } on Object catch (error, trace) {
      call.answer.future.ignore();
      Error.throwWithStackTrace(error, trace);
    }
    if (fails) {
      _failures--;
      seen.add('done unheard');
      _tell('${call.process.number}: ${call.name} is done unheard');
      if (call.name == 'push') {
        _excused.addAll([?_entries.last.payload.uniqueOwner]);
      }
      _leaves(call.of);
      call.answer.completeError(down);
    } else {
      _tell('${call.process.number}: ${call.name} $answer');
      call.answer.complete(answer);
    }
  }

  /// Its worker goes on without having told the queue: nobody gives the lock back
  /// when the job is cleared before it is taken again, or was.
  void _leaves(QueuedJob? job) {
    if (job == null) {
      return;
    }
    if (_entries.where((e) => e.id == job.id).firstOrNull case final entry?) {
      entry.isLeft = entry.attempts == job.attempts;
    } else {
      _left.addAll([?job.payload.uniqueOwner]);
    }
  }

  void _dies(_Process process) {
    _tell('${process.number} dies');
    seen.add('died');
    process.isAlive = false;
    _calls.removeWhere((call) => call.process == process);
    _atWork.removeWhere((_, run) => run.$2 == process);
    if (_owner case final owner? when _entryOf(owner) == null) {
      _left.add(owner);
    }
    for (final entry in _entries) {
      if (entry.by == process) {
        entry.by = null;
      }
    }
  }

  void _clear(_Process process) {
    _tell('${process.number} clears');
    unawaited(
      process.app
          .run(() => Queue.connection('steps').clear('default'))
          .then<void>((_) {}, onError: (Object error) => _failed(error)),
    );
  }

  int clear(_Process process, Future<void> Function(JobPayload)? onCleared) {
    final all = [..._entries];
    _entries.clear();
    for (final entry in all) {
      final isWaiting = entry.by == null;
      seen.add(isWaiting ? 'cleared while it waited' : 'cleared at work');
      if (isWaiting && entry.payload.uniqueOwner != null) {
        unawaited(onCleared!(entry.payload));
      }
      if (entry.isLeft) {
        _left.addAll([?entry.payload.uniqueOwner]); // Nobody has it.
      }
    }
    return all.length;
  }

  Future<void> run() async {
    await _boot(1);
    await _boot(2);
    var dispatched = 0;
    for (var step = 0; step < 90; step++) {
      await _pump();
      final alive = [
        for (final process in _processes)
          if (process.isAlive) process,
      ];
      final process = alive[_random.nextInt(alive.length)];
      if (_calls.isNotEmpty && _odds(3, 5)) {
        _perform(_calls[_random.nextInt(_calls.length)]);
      } else if (dispatched < 6 && _odds(1, 5)) {
        _dispatch(process, ++dispatched);
      } else if (_atWork.isNotEmpty && _odds(1, 3)) {
        _finish(_atWork.keys.elementAt(_random.nextInt(_atWork.length)));
      } else if (!process.works && _odds(1, 2)) {
        _work(process);
      } else if (_odds(1, 12)) {
        _clear(process);
      } else if (_odds(1, 10)) {
        await _retry(process);
      } else if (_mishaps > 0 && _odds(1, 4)) {
        _mishap(process, isLast: alive.length == 1);
      }
    }
    _failures = 0;
    await _settle();
  }

  void _mishap(_Process process, {required bool isLast}) {
    final held = [
      for (final entry in _entries)
        if (entry.by != null) entry,
    ];
    switch (_random.nextInt(4)) {
      case 0 when !isLast:
        _dies(process);
      case 1 when _owner != null:
        _tell('the lock of $_owner runs out');
        seen.add('ran out');
        _excused.add(_owner!);
        _owner = null;
      case >= 2 when held.isNotEmpty:
        final entry = held[_random.nextInt(held.length)];
        _tell('job ${entry.id} waits again');
        entry.by = null;
      default:
        return;
    }
    _mishaps--;
  }

  Future<void> _retry(_Process process) async {
    final manager = process.app.container.make<QueueManager>();
    final failed = await manager.processor.failedJobs.all();
    if (failed.isEmpty) {
      return;
    }
    _tell('${process.number} retries');
    seen.add('retried');
    unawaited(
      process.app
          .run(() => manager.retryFailed(failed.first.id))
          .then<void>((_) {}, onError: (Object error) => _failed(error)),
    );
  }

  Future<void> _pump() => pumpEventQueue(times: 5);

  /// What is still to be done is done, and each job ends.
  Future<void> _settle() async {
    for (var turn = 0; turn < 400; turn++) {
      await _pump();
      if (_calls.isNotEmpty) {
        _perform(_calls.first);
      } else if (_atWork.isNotEmpty) {
        _finish(_atWork.keys.first, well: true);
      } else if (_entries.isEmpty) {
        return;
      } else {
        // Its worker could not remove it: retry_after ends.
        for (final entry in _entries) {
          entry.by = null;
        }
        for (final process in _processes) {
          if (process.isAlive && !process.works) {
            _work(process);
          }
        }
      }
    }
    fail(_why('it never ends'));
  }

  /// Each process looks for a job once more, and gives back what it could not.
  Future<void> end() async {
    for (final process in _processes) {
      if (process.isAlive) {
        _work(process);
      }
    }
    await _pump();
    while (_calls.isNotEmpty) {
      _perform(_calls.first);
      await _pump();
    }
    expect(
      _owner == null || _left.contains(_owner),
      isTrue,
      reason: _why('the lock of $_owner is left'),
    );
  }
}

/// The lock store, as one process has it.
final class _Locks implements CacheStore {
  _Locks(this._course, this._process);
  final _Course _course;
  final _Process _process;
  final MemoryStore _values = MemoryStore();

  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _isUnique(name)
      ? _course._call(
          _process,
          'acquire of $owner',
          () => _course._acquire(owner),
        )
      : _values.acquireLock(name, owner, ttl);
  @override
  Future<bool> releaseLock(String name, String owner) => _isUnique(name)
      ? _course._call(
          _process,
          'release of $owner',
          () => _course._release(owner),
        )
      : _values.releaseLock(name, owner);

  /// `queue:retry` has a lock of its own.
  static bool _isUnique(String name) => name.contains('unique');

  @override
  Future<Object?> get(String key) => _values.get(key);
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The queue, as one process has it.
final class _Jobs implements ReservationQueueDriver, ClearedLocksQueueDriver {
  _Jobs(this._course, this._process);
  final _Course _course;
  final _Process _process;

  @override
  Future<void> Function(JobPayload payload)? onCleared;

  Future<T> _call<T>(String name, T Function() act, [QueuedJob? of]) =>
      _course._call(_process, name, act, of);

  @override
  String get name => 'steps';
  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) => _call('push', () => _course._push(payload));
  @override
  Future<QueuedJob?> pop(String queue) =>
      _call('pop', () => _course._pop(_process));
  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      _call('release', () => _course._mine(job)?.by = null, job);
  @override
  Future<bool> owns(QueuedJob job) =>
      _call('owns', () => _course._mine(job) != null, job);
  @override
  Future<ReservationState> reservationOf(QueuedJob job) =>
      _call('reservation of', () => _course._reservationOf(job), job);
  @override
  Future<bool> deleteOwned(QueuedJob job) =>
      _call('delete', () => _course._entries.remove(_course._mine(job)), job);
  @override
  Future<void> delete(QueuedJob job) => deleteOwned(job);
  @override
  Future<int> size(String queue) async => _course._entries.length;
  @override
  Future<Duration?> oldestWait(String queue) async => null;
  @override
  Future<int> clear(String queue) =>
      _call('clear', () => _course.clear(_process, onCleared));
}
