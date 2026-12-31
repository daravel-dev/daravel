import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import '../foundation/cancellation.dart';
import '../foundation/safe_directories.dart';
import 'isolate_payload.dart';
import 'kept_timer.dart';

/// Thrown by [ComputePool.run] when the pool cannot take the task: its wait
/// queue is full, or no worker was free within `queueTimeout`.
final class ComputePoolSaturatedError extends StateError {
  /// The pool refused a task, saying why in [message].
  ComputePoolSaturatedError(super.message, {this.queueFull = false});

  /// Whether the wait queue was full; else no worker was free in time.
  final bool queueFull;
}

/// Warm worker isolates, spawned on demand up to [maxWorkers].
///
/// Between tasks the caller holds only `SendPort`s and an exit port that does
/// not keep it alive, so an idle pool never holds a CLI or a test process open.
///
/// A task that finds every worker busy waits in a queue of at most
/// [maxQueue] tasks (unbounded when it returns null); past that it fails at
/// once with [ComputePoolSaturatedError].
final class ComputePool {
  /// A pool of at most [maxWorkers] isolates, with at most [maxQueue] tasks
  /// waiting for one.
  ComputePool(this.maxWorkers, {int? Function()? maxQueue, this.beforeSpawn})
    : maxQueue = maxQueue ?? _unbounded;

  static int? _unbounded() => null;

  /// Read for each task, so it can change between runs: with fewer allowed
  /// than there are, an idle worker ends at the next task, a busy one with its
  /// own, and one that is starting with the task it starts for.
  final int Function() maxWorkers;

  /// Read at each queued task: the most tasks waiting for a worker, or null
  /// for no limit.
  final int? Function() maxQueue;

  /// Runs before each spawn; when it throws, the spawn fails with its
  /// error (tests use it to stand in for an isolate that cannot start).
  final FutureOr<void> Function()? beforeSpawn;

  final Set<_Worker> _workers = <_Worker>{};
  final List<_Worker> _idle = <_Worker>[];
  final ListQueue<_Waiter> _waiters = ListQueue<_Waiter>();

  /// Tasks a worker is being started for: not counted against [maxQueue],
  /// and served by a worker that comes free sooner.
  final ListQueue<_Waiter> _starting = ListQueue<_Waiter>();
  int _spawning = 0;

  /// Bumped by [shutdown], so a spawn in flight knows it is too late.
  int _epoch = 0;

  /// Workers alive right now.
  int get size => _workers.length;

  /// Tasks waiting for a busy worker right now.
  int get waiting => _waiters.length;

  /// Runs [task] on a worker. An error comes back with its stack trace and
  /// leaves the worker usable.
  ///
  /// [timeout] runs from this call, so it covers the wait for a worker as
  /// well as the task: past it the call fails with a [TimeoutException],
  /// and a task already running costs the worker its isolate.
  /// [queueTimeout] bounds the wait alone, for a busy worker or for one
  /// that starts, and fails with [ComputePoolSaturatedError], like a full
  /// queue. Zero or less never waits for a busy worker: with none idle and
  /// no room for another, the call fails at once. A worker the call starts
  /// is then waited for as long as its start takes ([timeout] still bounds
  /// it). A worker that started too late serves the next task.
  ///
  /// When [token] is cancelled before a worker takes the task, the call
  /// fails at once with [OperationCancelledException] and the task never
  /// starts; a task already sent to its worker is left to finish.
  Future<T> run<T>(
    FutureOr<T> Function() task, {
    Duration? timeout,
    Duration? queueTimeout,
    CancellationToken? token,
  }) async {
    final started = Stopwatch()..start();
    final worker = await _acquireFor(timeout, queueTimeout, token);
    try {
      return await worker.run(task, _remaining(timeout, started)) as T;
    } finally {
      _release(worker);
    }
  }

  /// [run] for a binary result (ADR-031): the worker sends it as an
  /// [IsolatePayload.bytes], so from [IsolatePayload.transferThreshold] on
  /// it moves here without a second copy. It is materialized in the reply
  /// handler, once. Errors, [timeout], [queueTimeout] and [token] behave as
  /// in [run].
  Future<Uint8List> runBytes(
    FutureOr<Uint8List> Function() task, {
    Duration? timeout,
    Duration? queueTimeout,
    CancellationToken? token,
  }) async {
    final started = Stopwatch()..start();
    final worker = await _acquireFor(timeout, queueTimeout, token);
    try {
      return await worker.run(
        _sendsBytes(task),
        _remaining(timeout, started),
        _fromWire,
      ) as Uint8List;
    } finally {
      _release(worker);
    }
  }

  /// What is left of [timeout]; at least a microsecond, so a task that got
  /// its worker just in time still fails by the timer, not before sending.
  static Duration? _remaining(Duration? timeout, Stopwatch started) {
    if (timeout == null) {
      return null;
    }
    final left = timeout - started.elapsed;
    return left > Duration.zero ? left : const Duration(microseconds: 1);
  }

  /// [_acquire], refused before and after the wait when [token] is
  /// cancelled; a worker taken for a cancelled task goes back.
  Future<_Worker> _acquireFor(
    Duration? timeout,
    Duration? queueTimeout,
    CancellationToken? token,
  ) async {
    token?.throwIfCancelled();
    final worker = await _acquire(timeout, queueTimeout, token);
    if (token != null && token.isCancelled) {
      _release(worker);
      token.throwIfCancelled();
    }
    return worker;
  }

  Future<_Worker> _acquire(
    Duration? timeout,
    Duration? queueTimeout,
    CancellationToken? token,
  ) async {
    while (_idle.isNotEmpty) {
      final worker = _idle.removeLast();
      if (!_isSurplus) {
        return worker;
      }
      _retire(worker);
    }
    final starts = _workers.length + _spawning < math.max(1, maxWorkers());
    // Without a wait, a worker this call starts is still waited for: timing
    // its start would refuse every task of a pool that has none yet.
    final queueWait =
        starts && queueTimeout != null && queueTimeout <= Duration.zero
        ? null
        : queueTimeout;
    // The earlier of the two limits ends the wait.
    final queueFirst =
        queueWait != null && (timeout == null || queueWait < timeout);
    final wait = queueFirst ? queueWait : timeout;
    Object waitedOut() => queueFirst
        ? ComputePoolSaturatedError('No compute worker was free within $wait.')
        : TimeoutException('No compute worker was free in time.', wait);
    if (!starts) {
      if (wait != null && wait <= Duration.zero) {
        // At once: a waiter would take a place of [maxQueue] until its
        // timer ran.
        throw waitedOut();
      }
      final limit = maxQueue();
      if (limit != null && _waiters.length >= limit) {
        throw ComputePoolSaturatedError(
          'The compute pool queue is full ($limit tasks waiting).',
          queueFull: true,
        );
      }
    }
    final waiter = _Waiter();
    void giveUp(Object error) {
      _waiters.remove(waiter);
      _starting.remove(waiter);
      waiter.completeError(error);
    }

    if (wait != null) {
      waiter.timer = Timer(wait, () => giveUp(waitedOut()));
    }
    waiter.cancelled = token?.onCancel(
      () => giveUp(OperationCancelledException(token.reason)),
    );
    if (starts) {
      unawaited(_spawnFor(waiter));
    } else {
      _waiters.add(waiter);
    }
    return waiter.completer.future;
  }

  Future<_Worker> _spawn() async {
    final epoch = _epoch;
    await beforeSpawn?.call();
    final worker = await _Worker.spawn(_forget);
    if (epoch != _epoch) {
      await worker.stop();
      throw StateError('The compute pool was shut down.');
    }
    _workers.add(worker);
    return worker;
  }

  /// A worker went away, perhaps while idle: nothing may be sent to it again.
  void _forget(_Worker worker) {
    _workers.remove(worker);
    _idle.remove(worker);
  }

  /// Whether there are more workers than [maxWorkers] allows by now. Those
  /// that start do not count: until one is there, the others are needed.
  bool get _isSurplus => _workers.length > math.max(1, maxWorkers());

  /// Ends [worker], which has no task and is not idle. The tasks that wait
  /// are for the workers that are left, as many as are allowed.
  void _retire(_Worker worker) {
    _workers.remove(worker);
    unawaited(worker.stop());
  }

  void _release(_Worker worker) {
    if (!worker.alive) {
      _forget(worker);
      _serveWaiters();
      return;
    }
    if (_isSurplus) {
      _retire(worker);
      return;
    }
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete(worker);
    } else if (_starting.isNotEmpty) {
      _starting.removeFirst().complete(worker);
    } else {
      _idle.add(worker);
    }
  }

  /// Spawns a worker for each waiting task there is room for. A spawn that
  /// fails fails its waiter and tries the next, so a failing spawn never
  /// leaves tasks waiting for a worker that will not come.
  void _serveWaiters() {
    while (_waiters.isNotEmpty &&
        _workers.length + _spawning < math.max(1, maxWorkers())) {
      unawaited(_spawnFor(_waiters.removeFirst()));
    }
  }

  /// Starts a worker for [waiter], unless one comes free sooner.
  Future<void> _spawnFor(_Waiter waiter) async {
    final epoch = _epoch;
    _starting.add(waiter);
    _spawning++;
    _Worker? worker;
    try {
      worker = await _spawn();
    } catch (error, stackTrace) {
      waiter.completeError(error, stackTrace);
    } finally {
      if (epoch == _epoch) {
        _spawning--;
      }
      _starting.remove(waiter);
    }
    if (worker == null) {
      _serveWaiters();
    } else if (waiter.completer.isCompleted) {
      // It gave up or was served meanwhile: the worker serves the next one.
      _release(worker);
    } else {
      // Also when fewer are allowed by now: it ends with this task, which had
      // no place in the queue and perhaps no time for one.
      waiter.complete(worker);
    }
  }

  /// Stops every worker. Tasks still running or waiting fail; the next run
  /// spawns anew, also while a worker of before is still starting (which ends
  /// as soon as it has started: [_spawn] sees the new epoch).
  Future<void> shutdown() async {
    _epoch++;
    final workers = _workers.toList();
    _workers.clear();
    _idle.clear();
    final waiters = [..._waiters, ..._starting];
    _waiters.clear();
    _starting.clear();
    _spawning = 0;
    for (final waiter in waiters) {
      waiter.completeError(StateError('The compute pool was shut down.'));
    }
    await Future.wait([for (final worker in workers) worker.stop()]);
  }
}

/// A task waiting for a worker.
final class _Waiter {
  final Completer<_Worker> completer = Completer<_Worker>();
  Timer? timer;

  /// Ends the wait when the caller's token is cancelled.
  CancellationListener? cancelled;

  void complete(_Worker worker) {
    _stopListening();
    completer.complete(worker);
  }

  void _stopListening() {
    timer?.cancel();
    cancelled?.remove();
  }

  void completeError(Object error, [StackTrace? stackTrace]) {
    _stopListening();
    if (!completer.isCompleted) {
      completer.completeError(error, stackTrace);
    }
  }
}

final class _Worker {
  _Worker(this._isolate, this._port, this._exit, this._onDeath);

  static Future<_Worker> spawn(void Function(_Worker) onDeath) async {
    final ready = Completer<SendPort>();
    final handshake = RawReceivePort((Object? message) {
      ready.complete(message! as SendPort);
    });
    // Given to `spawn`, not added later: `addOnExitListener` sends nothing for
    // an isolate that is already gone. It does not keep this isolate alive.
    final exit = RawReceivePort()..keepIsolateAlive = false;
    _Worker? worker;
    exit.handler = (Object? _) {
      if (!ready.isCompleted) {
        ready.completeError(StateError('The worker exited at start.'));
        exit.close();
      }
      worker?._died();
    };
    try {
      final isolate = await Isolate.spawn(
        _workerMain,
        handshake.sendPort,
        errorsAreFatal: false,
        onExit: exit.sendPort,
        debugName: 'daravel-compute',
      );
      return worker = _Worker(isolate, await ready.future, exit, onDeath);
    } finally {
      handshake.close();
    }
  }

  final Isolate _isolate;
  final SendPort _port;
  final RawReceivePort _exit;
  final void Function(_Worker) _onDeath;

  bool alive = true;
  bool _gone = false;
  void Function()? _abort;
  Completer<void>? _stopped;

  void _died() {
    if (_gone) {
      return;
    }
    _gone = true;
    alive = false;
    _exit.close();
    _onDeath(this);
    _abort?.call();
    _stopped?.complete();
  }

  /// [decode] turns a successful reply into the result, in the handler.
  Future<Object?> run(
    Object? task,
    Duration? timeout, [
    Object? Function(Object? value)? decode,
  ]) {
    final done = Completer<Object?>();
    final reply = RawReceivePort();
    Timer? timer;

    void finish(void Function() complete) {
      if (done.isCompleted) {
        return;
      }
      timer?.cancel();
      _abort = null;
      reply.close();
      complete();
    }

    reply.handler = (Object? message) {
      finish(() {
        switch (message) {
          case (true, final Object? value):
            if (decode == null) {
              done.complete(value);
            } else {
              try {
                done.complete(decode(value));
              } catch (error, stackTrace) {
                done.completeError(error, stackTrace);
              }
            }
          case (false, final Object error, final String stack):
            done.completeError(error, StackTrace.fromString(stack));
        }
      });
    };
    // Without this the caller would wait for ever on `Isolate.exit`.
    _abort = () {
      finish(() {
        done.completeError(
          RemoteError('The worker exited before the task finished.', ''),
          StackTrace.current,
        );
      });
    };
    if (timeout != null) {
      timer = Timer(timeout, () {
        finish(() {
          _kill();
          done.completeError(
            TimeoutException('The task did not finish in time.', timeout),
            StackTrace.current,
          );
        });
      });
    }
    try {
      _port.send((task, reply.sendPort));
    } catch (error, stackTrace) {
      // A closure that captures something unsendable. The worker is fine.
      finish(() => done.completeError(error, stackTrace));
    }
    return done.future;
  }

  void _kill() {
    alive = false;
    _isolate.kill(priority: Isolate.immediate);
  }

  Future<void> stop() {
    if (_gone) {
      return Future<void>.value();
    }
    final stopped = _stopped ??= Completer<void>();
    // Waited for now: the exit port, idle so far so an idle pool never held
    // the isolate open, must keep it alive until the exit arrives. Otherwise
    // an isolate with nothing else to do ends inside this wait, and the
    // caller's shutdown never returns (a command's last output was lost).
    _exit.keepIsolateAlive = true;
    _kill();
    return stopped.future;
  }
}

/// The task a worker runs for [ComputePool.runBytes]. Built here, not in the
/// async method, so the closure captures [task] alone.
FutureOr<Object> Function() _sendsBytes(FutureOr<Uint8List> Function() task) =>
    () async => IsolatePayload.bytes(await task()).toWire();

Object? _fromWire(Object? wire) => IsolatePayload.fromWire(wire!);

void _workerMain(SendPort ready) {
  SafeDirectories.install();
  // Never let go: the inbox keeps this isolate until the pool kills it.
  keepTimer();
  final inbox = RawReceivePort();
  inbox.handler = (Object? message) {
    final (task, reply) = message! as (Object?, SendPort);
    unawaited(_runTask(task! as FutureOr<Object?> Function(), reply));
  };
  ready.send(inbox.sendPort);
}

Future<void> _runTask(FutureOr<Object?> Function() task, SendPort reply) async {
  try {
    reply.send((true, await task()));
  } catch (error, stackTrace) {
    final stack = '$stackTrace';
    try {
      reply.send((false, error, stack));
    } on ArgumentError {
      // The error itself cannot cross: an exception holding a socket, say.
      reply.send((false, RemoteError('$error', stack), stack));
    }
  }
}
