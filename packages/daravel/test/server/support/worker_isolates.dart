import 'dart:async';
import 'dart:isolate';

import 'package:daravel/daravel.dart';

/// What stands between the workers of a test and its coordinator, so that
/// the test decides the order in which their messages arrive: it keeps the
/// calls that [holdCall] names, and the answers to those that [holdAnswer]
/// names, until the test lets them go.
final class CallGate {
  CallGate(this._coordinator) {
    _calls = RawReceivePort(_onCall, 'gate');
  }

  final SendPort _coordinator;
  late final RawReceivePort _calls;

  /// One port per worker, where the coordinator's answers to it arrive.
  final Map<SendPort, RawReceivePort> _answers = {};
  final Set<(SendPort, int)> _keep = {};

  bool Function(String op)? holdCall;
  bool Function(String op)? holdAnswer;

  final List<CoordinatorRequest> calls = [];
  final List<(SendPort, Object?)> answers = [];
  final List<SendPort> _questions = [];

  /// Where the workers send.
  SendPort get port => _calls.sendPort;

  static String opOf(CoordinatorRequest call) => switch (call.args) {
    RateLimitMessage(:final op) || LockMessage(:final op) => op,
    _ => call.op,
  };

  void _onCall(Object? message) {
    switch (message) {
      case final CoordinatorRequest call:
        if (holdCall?.call(opOf(call)) ?? false) {
          calls.add(call);
        } else {
          pass(call);
        }
      case CoordinatorBatch(:final requests, :final replyTo):
        if (requests.isEmpty && calls.isNotEmpty) {
          // It stays behind the calls that it asks about.
          _questions.add(replyTo);
          return;
        }
        if (holdCall != null && requests.any((r) => holdCall!(opOf(r)))) {
          calls.addAll(requests);
          return;
        }
        _coordinator.send(
          CoordinatorBatch([
            for (final r in requests) _through(r),
          ], _of(replyTo)),
        );
      case CoordinatorHello(:final replyTo, :final worker):
        _coordinator.send(CoordinatorHello(_of(replyTo), worker));
    }
  }

  /// Sends [call] on to the coordinator.
  void pass(CoordinatorRequest call) {
    if (holdAnswer?.call(opOf(call)) ?? false) {
      _keep.add((call.replyTo, call.id));
    }
    _coordinator.send(_through(call));
  }

  CoordinatorRequest _through(CoordinatorRequest call) => CoordinatorRequest(
    id: call.id,
    service: call.service,
    op: call.op,
    args: call.args,
    replyTo: _of(call.replyTo),
    deadline: call.deadline,
  );

  SendPort _of(SendPort worker) =>
      (_answers[worker] ??= RawReceivePort((Object? answer) {
        if (answer is CoordinatorReply && _keep.remove((worker, answer.id))) {
          answers.add((worker, answer));
          return;
        }
        worker.send(answer);
      }, 'gate answers')).sendPort;

  /// Lets everything go that was kept, and keeps nothing more.
  void open() {
    holdCall = holdAnswer = null;
    calls
      ..forEach(pass)
      ..clear();
    for (final worker in _questions) {
      _coordinator.send(CoordinatorBatch(const [], _of(worker)));
    }
    _questions.clear();
    for (final (worker, answer) in answers) {
      worker.send(answer);
    }
    answers.clear();
  }

  void close() {
    _calls.close();
    for (final port in _answers.values) {
      port.close();
    }
  }
}

/// How long the workers of a test answer `429` for a key by themselves.
const blockedCacheTtl = Duration(milliseconds: 20);

/// A worker isolate with a channel and stores of its own, that does what
/// the test asks, one thing after another unless the test does not wait.
final class TestWorker {
  TestWorker._(this._isolate, this._orders, this._exit);

  final Isolate _isolate;
  final SendPort _orders;
  final ReceivePort _exit;

  static Future<TestWorker> start(
    SendPort coordinator, {
    String name = 'worker',
    Duration timeout = const Duration(seconds: 10),
    Duration leaseTtl = const Duration(minutes: 1),
  }) async {
    final ready = ReceivePort();
    final exit = ReceivePort();
    final isolate = await Isolate.spawn(
      _main,
      (ready.sendPort, coordinator, name, timeout, leaseTtl),
      debugName: name,
      onExit: exit.sendPort,
    );
    return TestWorker._(isolate, await ready.first as SendPort, exit);
  }

  static void _main((SendPort, SendPort, String, Duration, Duration) start) {
    final (ready, coordinator, name, timeout, leaseTtl) = start;
    final channel = RemoteCoordinatorChannel(coordinator, worker: name);
    final limits = ProcessRateLimitStore(
      channel,
      timeout: timeout,
      leaseTtl: leaseTtl,
      blockedCacheTtl: blockedCacheTtl,
    );
    final cache = ProcessStore(channel, timeout: timeout);
    final orders = RawReceivePort((Object? order) async {
      final (SendPort reply, List<Object?> what) =
          order! as (SendPort, List<Object?>);
      Object? answer;
      try {
        answer = await switch (what) {
          [
            'attempts',
            final int n,
            final String key,
            final int max,
            final Duration decay,
          ] =>
            _attempts(limits, n, key, max, decay),
          ['clear', final String key] => limits.clear(key),
          ['flush'] => limits.flush(),
          [
            'acquire',
            final String name,
            final String owner,
            final Duration ttl,
          ] =>
            cache.acquireLock(name, owner, ttl),
          [
            'refresh',
            final String name,
            final String owner,
            final Duration ttl,
          ] =>
            cache.refreshLock(name, owner, ttl),
          ['release', final String name, final String owner] =>
            cache.releaseLock(name, owner),
          ['flushLocks'] => cache.flushLocks(),
          ['tagged', final String tag, final String key] =>
            cache.tags([tag]).get(key),
          ['putTagged', final String tag, final String key, final value] =>
            cache.tags([tag]).put(key, value),
          ['flushTag', final String tag] => cache.tags([tag]).flush(),
          ['revoke', final String id] => CacheJwtDenylist(
            () => cache,
          ).add(id, DateTime.utc(9999)),
          ['put', final String key, final Object? value] => cache.put(
            key,
            value,
          ),
          _ => throw ArgumentError('$what'),
        } as Object?;
      } on Object catch (error) {
        answer = 'error: $error';
      }
      reply.send(answer);
    });
    ready.send(orders.sendPort);
  }

  static Future<(int, int)> _attempts(
    RateLimitStore limits,
    int n,
    String key,
    int max,
    Duration decay,
  ) async {
    var allowed = 0;
    var degraded = 0;
    for (var i = 0; i < n; i++) {
      final result = await limits.attempt(key, max, decay);
      allowed += result.allowed ? 1 : 0;
      degraded += result.degraded ? 1 : 0;
    }
    return (allowed, degraded);
  }

  /// Does [what] in the worker; its answer, or `error: …`.
  Future<Object?> ask(List<Object?> what) async {
    final reply = ReceivePort();
    _orders.send((reply.sendPort, what));
    return reply.first;
  }

  /// [n] attempts, one after another: how many were let through. None may
  /// have been counted by the worker alone.
  Future<int> attempts(int n, String key, int max, Duration decay) async {
    final answer = await ask(['attempts', n, key, max, decay]);
    final (allowed, degraded) = answer! as (int, int);
    if (degraded > 0) {
      throw StateError('$degraded attempts did not reach the coordinator.');
    }
    return allowed;
  }

  Future<void> stop() async {
    _isolate.kill(priority: Isolate.immediate);
    await _exit.first;
  }
}
