/// What a process does with the unique locks of dispatches that queued
/// nothing, when the lock store or the queue fails, loses an answer, or does
/// not answer for a while, and transactions roll back around them: the queue
/// manager itself, on a store of the test's own that does one call at a time,
/// in the order a seed says. So a seed has the same course each time.
///
/// `random_unique_jobs_test.dart` has the workers' part, with two processes.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

late _Course _course;

final class _Report extends Job {
  const _Report(this.id);
  final String id;
  @override
  String get jobName => 'report';
  @override
  String get uniqueId => id;
  @override
  Map<String, Object?> toJson() => {'id': id};
  @override
  Future<void> handle(JobContext ctx) async => _course.ends(ctx.id);
}

void main() {
  Future<Application> boot() async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'steps',
          'QUEUE_UNIQUE_LOCK_STORE': 'steps',
          'CACHE_STORE': 'memory',
        })
        .withJobs([
          JobDefinition('report', (json) => _Report(json['id']! as String)),
        ])
        .withCacheStore('steps', (_) => _Locks())
        .withQueueDriver('steps', (_) => _Jobs())
        .create();
    await app.boot();
    return app;
  }

  test('an id whose lock nobody rightly holds can be dispatched, and no two '
      'jobs of one are queued', () async {
    final seen = <String>{};
    for (var seed = 0; seed < 200; seed++) {
      // Of its own: when a release is tried again goes by the clock.
      final app = await boot();
      _course = _Course(app, seed);
      await _course.run();
      await app.shutdown();
      seen.addAll(_course.seen);
    }
    expect(seen, {
      'queued',
      'skipped',
      'failed',
      'done unheard',
      'done late',
      'rolled back',
      'committed',
      'done',
      'waits for a worker',
    });
  });
}

/// A call of the store or of the queue that waits for its turn.
final class _Call {
  _Call(this.name, this.act, {required this.dispatch, this.isRelease = false});
  final String name;
  final Object? Function() act;
  final Completer<Object?> answer = Completer();
  final _Dispatch? dispatch;
  final bool isRelease;
}

final class _Dispatch {
  _Dispatch(this.number, this.id, this.vain);
  final int number;
  final String id;

  /// Those before it that had queued nothing when it came: it is not skipped
  /// for one of them. For one that ends so later it may be.
  final Set<_Dispatch> vain;

  /// Whether it is known here that it queued nothing.
  bool isVain = false;

  /// Whether it is known here that it queued its job: a worker gives its lock
  /// back, and tries that again later.
  bool isQueued = false;
  @override
  String toString() => '$number ($id)';
}

final class _Entry {
  _Entry(this.number, this.payload, this.id);
  final int number;
  final JobPayload payload;
  final String id;
  bool isTaken = false;

  /// Whether another may be queued beside it: its worker is done with it, or
  /// the answer to its push was lost.
  bool isExcused = false;
}

final class _Course {
  _Course(this.app, this.seed) : _random = Random(seed);

  final Application app;
  final int seed;
  final Random _random;
  final Set<String> seen = {};
  final List<String> _told = [];

  final List<_Call> _calls = [];
  final List<Object? Function()> _late = [];
  final List<_Entry> _entries = [];

  /// The bodies of transactions, which go on when this says how they end.
  final List<Completer<bool>> _bodies = [];

  /// The owner of each lock, by its name, and the dispatch of each owner.
  final Map<String, String> _locks = {};
  final Map<String, _Dispatch> _owners = {};

  int _numbers = 0;
  int _open = 0;
  int _failures = 5;

  bool _odds(int one, int of) => _random.nextInt(of) < one;
  void _tell(String what) => _told.add(what);
  String _why(String what) => 'seed $seed, $what: ${_told.join(', ')}';

  Future<T> call<T>(
    String name,
    T Function() act, {
    _Dispatch? dispatch,
    bool isRelease = false,
  }) async {
    final call = _Call(name, act, dispatch: dispatch, isRelease: isRelease);
    _calls.add(call);
    return await call.answer.future as T;
  }

  Future<bool> acquire(String name, String owner) {
    final dispatch = Zone.current[#dispatch] as _Dispatch;
    _owners[owner] = dispatch;
    return call('acquire of $dispatch', dispatch: dispatch, () {
      final holder = _locks.putIfAbsent(name, () => owner);
      expect(
        dispatch.vain,
        isNot(contains(_owners[holder])),
        reason: _why('$dispatch is skipped for ${_owners[holder]}'),
      );
      return holder == owner;
    });
  }

  Future<bool> release(String name, String owner) =>
      call('release of ${_owners[owner]}', isRelease: true, () {
        final isOwn = _locks[name] == owner;
        if (isOwn) {
          _locks.remove(name);
        }
        return isOwn;
      });

  Future<Object> push(JobPayload payload) {
    final dispatch = _owners[payload.uniqueOwner]!;
    return call('push of $dispatch', dispatch: dispatch, () {
      for (final other in _entries) {
        expect(
          other.id != dispatch.id || other.isExcused,
          isTrue,
          reason: _why('$dispatch is queued beside ${other.number}'),
        );
      }
      _entries.add(_Entry(dispatch.number, payload, dispatch.id));
      return dispatch.number;
    });
  }

  QueuedJob? pop(String queue) {
    final entry = _entries.where((entry) => !entry.isTaken).firstOrNull;
    if (entry == null) {
      return null;
    }
    entry.isTaken = true;
    return QueuedJob(
      id: entry.number,
      queue: queue,
      payload: entry.payload,
      attempts: 1,
      raw: entry.payload.encode(),
    );
  }

  void ends(Object id) {
    seen.add('done');
    _entries.firstWhere((entry) => entry.number == id).isExcused = true;
  }

  void delete(QueuedJob job) =>
      _entries.removeWhere((entry) => entry.number == job.id);

  /// Runs [body] of the application, which may fail as the store does.
  Future<void> _start(_Dispatch? dispatch, Future<void> Function() body) async {
    _open++;
    try {
      await runZoned(() => app.run(body), zoneValues: {#dispatch: dispatch});
    } on FileSystemException {
      dispatch?.isVain = true;
    } finally {
      _open--;
    }
  }

  _Dispatch _comes(String id) => _Dispatch(++_numbers, id, {
    for (final other in _owners.values)
      if (other.isVain) other,
  });

  Future<void> _dispatch(String id) {
    final dispatch = _comes(id);
    _tell('$dispatch comes');
    return _start(dispatch, () async {
      final queued = await Queue.push(_Report(id)) != null;
      seen.add(queued ? 'queued' : 'skipped');
    });
  }

  /// A dispatch in a transaction, or in an inner one, awaited or not.
  Future<void> _dispatchIn(String id, {required bool isInner}) {
    final dispatch = _comes(id);
    final isAwaited = _random.nextBool();
    _tell(
      '$dispatch comes in ${isInner ? 'an inner' : 'a'} transaction'
      '${isAwaited ? '' : ', not awaited'}',
    );
    Future<void> body() async {
      final pushed = Queue.push(_Report(id));
      if (isAwaited) {
        await pushed;
      } else {
        pushed.ignore();
      }
      final gate = Completer<bool>();
      _bodies.add(gate);
      if (!await gate.future) {
        throw const _No();
      }
    }

    return _start(dispatch, () async {
      try {
        await DB.transaction(() async {
          if (!isInner) {
            return body();
          }
          try {
            await DB.transaction(body);
          } on _No {
            dispatch.isVain = true;
            seen.add('rolled back');
          }
        });
        seen.add('committed');
      } on _No {
        dispatch.isVain = true;
        seen.add('rolled back');
      }
    });
  }

  Future<void> _work() {
    _tell('a worker looks');
    return _start(null, () async {
      await QueueWorker(Queue.manager)
          .runNextJob(Queue.connection(), const WorkerOptions());
    });
  }

  void _serve(_Call call) {
    _calls.remove(call);
    const down = FileSystemException('The store went away');
    if (_failures > 0 && _odds(1, 2)) {
      _failures--;
      switch (_random.nextInt(call.isRelease ? 3 : 2)) {
        case 0:
          seen.add('failed');
          _tell('${call.name} fails');
        case 1:
          seen.add('done unheard');
          _tell('${call.name} is done unheard');
          call.act();
          if (call.name.startsWith('push')) {
            _entries.last.isExcused = true;
          }
        default:
          _tell('${call.name} fails, done late');
          _late.add(call.act);
      }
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
    _tell('${call.name}: $answer');
    if (answer is int) {
      call.dispatch!.isQueued = true;
    }
    call.answer.complete(answer);
  }

  void _endBody({bool? commits}) {
    final gate = _bodies.removeAt(_random.nextInt(_bodies.length));
    final answer = commits ?? _random.nextBool();
    _tell('a body ${answer ? 'returns' : 'throws'}');
    gate.complete(answer);
  }

  Future<void> _pump() => pumpEventQueue(times: 8);

  Future<void> run() async {
    const ids = ['a', 'a', 'b'];
    for (var step = 0; step < 60; step++) {
      await _pump();
      final id = ids[_random.nextInt(ids.length)];
      switch (_random.nextInt(12)) {
        case 0 || 1 || 6 when _numbers < 10:
          unawaited(_dispatch(id));
        case 2 when _numbers < 10:
          unawaited(_dispatchIn(id, isInner: _random.nextBool()));
        case 3 when _bodies.isNotEmpty:
          _endBody();
        case 4 when _late.isNotEmpty:
          seen.add('done late');
          _late.removeAt(0)();
        case 5 when _odds(1, 4):
          unawaited(_work());
        case > 6 when _calls.isNotEmpty:
          _serve(_calls[_random.nextInt(_calls.length)]);
      }
    }
    // The store is back, and what was begun ends.
    _failures = 0;
    _tell('the store is back');
    await _settle();
    for (final id in const ['a', 'b']) {
      final holder = _locks.entries
          .where((lock) => lock.key.endsWith(':$id'))
          .firstOrNull
          ?.value;
      final isRight = _entries.any(
        (entry) => entry.payload.uniqueOwner == holder && !entry.isExcused,
      );
      final before = _entries.length;
      unawaited(_dispatch(id));
      await _settle();
      if (holder != null && !isRight && _owners[holder]!.isQueued) {
        seen.add('waits for a worker');
        continue;
      }
      expect(
        _entries.length - before,
        isRight ? 0 : 1,
        reason: _why('the last one of $id, held by ${_owners[holder]}'),
      );
    }
  }

  Future<void> _settle() async {
    for (var turn = 0; turn < 400; turn++) {
      await _pump();
      if (_calls.isNotEmpty) {
        _serve(_calls.first);
      } else if (_bodies.isNotEmpty) {
        _endBody();
      } else if (_late.isNotEmpty) {
        _late.removeAt(0)();
      } else if (_open == 0) {
        return;
      }
    }
    fail(_why('it never ends'));
  }
}

final class _No implements Exception {
  const _No();
}

final class _Locks implements CacheStore {
  final MemoryStore _values = MemoryStore();

  static bool _isUnique(String name) => name.contains('unique');

  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _isUnique(name)
      ? _course.acquire(name, owner)
      : _values.acquireLock(name, owner, ttl);
  @override
  Future<bool> releaseLock(String name, String owner) => _isUnique(name)
      ? _course.release(name, owner)
      : _values.releaseLock(name, owner);
  @override
  Future<Object?> get(String key) => _values.get(key);
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Jobs implements QueueDriver {
  @override
  String get name => 'steps';
  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) => _course.push(payload);
  @override
  Future<QueuedJob?> pop(String queue) async => _course.pop(queue);
  @override
  Future<void> delete(QueuedJob job) async => _course.delete(job);
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
