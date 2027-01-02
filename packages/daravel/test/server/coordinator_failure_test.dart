import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Waits until [condition] holds (polling), failing after [within].
Future<void> eventually(
  FutureOr<bool> Function() condition, {
  Duration within = const Duration(seconds: 10),
}) async {
  final watch = Stopwatch()..start();
  while (!await condition()) {
    if (watch.elapsed > within) {
      fail('Condition not met within $within.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// A remote-looking channel whose next [lostAcquires] lock acquisitions are
/// handled by the coordinator but answered with a timeout, as when the
/// reply comes after the worker gave up on it.
final class _LostAckChannel implements CoordinatorChannel {
  _LostAckChannel(this.coordinator);

  final Coordinator coordinator;
  int lostAcquires = 1;

  @override
  StateScope get scope => StateScope.process;

  @override
  bool get isRemote => true;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) async {
    final result = await coordinator.handle(service, op, args);
    if (op == 'acquireLock' && lostAcquires > 0) {
      lostAcquires--;
      throw CoordinatorTimeoutException(service, timeout);
    }
    return result;
  }
}

/// A service whose calls never end, as behind a store that has stopped
/// answering.
final class _HangingService implements CoordinatorService {
  @override
  String get name => 'hanging';

  @override
  FutureOr<Object?> handle(String op, Map<String, Object?> args) =>
      Completer<Object?>().future;

  @override
  Map<String, Object?> stats() => const {};
}

final class _EchoService implements CoordinatorService {
  @override
  String get name => 'echo';

  @override
  Map<String, Object?> stats() => const {};

  @override
  FutureOr<Object?> handle(String op, Map<String, Object?> args) async => op;
}

/// Its calls are refused last.
final class _CriticalService implements CoordinatorService, PrioritizedService {
  @override
  String get name => 'critical';

  @override
  Map<String, Object?> stats() => const {};

  @override
  Set<String> get bulkOperations => const {};

  @override
  CoordinatorPriority get priority => CoordinatorPriority.critical;

  @override
  CoordinatorPriority priorityFor(String op, Object args) => priority;

  @override
  Future<Object?> handle(String op, Map<String, Object?> args) async =>
      op == 'hang' ? await Completer<Object?>().future : op;
}

/// The answers of a channel made in the root zone, whose hooks throw, and what
/// was written to stderr.
Future<List<Object?>> _hooksInTheRootZone() async {
  // ignore: close_sinks
  final errors = _Lines();
  IOOverrides.global = _Stderr(errors);
  return Zone.root.run(() async {
    final coordinator = Coordinator()
      ..register(_HangingService())
      ..register(_EchoService());
    final channel = RemoteCoordinatorChannel(coordinator.listen())
      ..onCallDuration = ((_, _) => throw StateError('recorder closed'))
      ..onCallTimeout = ((_) => throw StateError('recorder closed'));
    final answers = [
      await channel.call('echo', 'get', {}),
      await channel
          .call('hanging', 'get', {}, timeout: const Duration(milliseconds: 50))
          .onError<CoordinatorTimeoutException>((_, _) => 'timed out'),
      await channel.call('echo', 'get', {}),
    ];
    channel.close();
    coordinator.close();
    return [...answers, ...errors.lines];
  });
}

/// The answers of a channel made in the root zone, whose hook throws while
/// stderr does too: it is closed, or a flush is under way.
Future<Object?> _hookWithoutStderr() async {
  IOOverrides.global = _Stderr(_Closed());
  return Zone.root.run(() async {
    final coordinator = Coordinator()..register(_EchoService());
    final channel = RemoteCoordinatorChannel(coordinator.listen())
      ..onCallDuration = ((_, _) => throw StateError('recorder closed'));
    try {
      return await channel
          .call('echo', 'get', {})
          .timeout(const Duration(seconds: 3), onTimeout: () => 'no answer');
    } finally {
      channel.close();
      coordinator.close();
    }
  });
}

final class _Closed implements Stdout {
  @override
  void writeln([Object? object = '']) =>
      throw StateError('StreamSink is closed');

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Stderr extends IOOverrides {
  _Stderr(this.stderr);

  @override
  final Stdout stderr;
}

final class _Lines implements Stdout {
  final List<String> lines = [];

  @override
  void writeln([Object? object = '']) => lines.add('$object');

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A cache store whose backend is down: every call fails.
final class _DownStore implements CacheStore {
  @override
  StateScope get scope => StateScope.cluster;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      Future<Never>.error(const SocketException('Connection refused'));
}

void main() {
  group('a lock acquisition whose answer is lost', () {
    late Coordinator coordinator;
    setUp(() => coordinator = createStandardCoordinator());
    tearDown(() => coordinator.close());

    test('is released at once instead of held until its TTL', () async {
      final store = ProcessStore(_LostAckChannel(coordinator));
      await expectLater(
        store.acquireLock('order:1', 'request-a', const Duration(minutes: 1)),
        throwsA(isA<CoordinatorTimeoutException>()),
      );
      final locks = ProcessStore(LocalCoordinatorChannel(coordinator));
      await eventually(() async => await locks.lockOwner('order:1') == null);
      expect(
        await locks.acquireLock(
          'order:1',
          'request-b',
          const Duration(minutes: 1),
        ),
        isTrue,
      );
    });

    test('counts as not acquired in Lock.block, which tries again', () async {
      final store = ProcessStore(_LostAckChannel(coordinator));
      final lock = Lock(store, 'report', ttl: const Duration(minutes: 1));
      final ran = await lock.block(
        const Duration(seconds: 10),
        () => 'ran',
        interval: const Duration(milliseconds: 1),
      );
      expect(ran, 'ran');
      expect(await lock.currentOwner(), isNull, reason: 'released after');
    });

    test('a release does not take a lock someone else holds', () async {
      final locks = ProcessStore(LocalCoordinatorChannel(coordinator));
      expect(
        await locks.acquireLock('busy', 'holder', const Duration(minutes: 1)),
        isTrue,
      );
      final store = ProcessStore(_LostAckChannel(coordinator));
      await expectLater(
        store.acquireLock('busy', 'other', const Duration(minutes: 1)),
        throwsA(isA<CoordinatorTimeoutException>()),
      );
      // Let the release go through, then check the holder kept the lock.
      await locks.lockOwner('busy');
      await Future<void>.delayed(Duration.zero);
      expect(await locks.lockOwner('busy'), 'holder');
    });
  });

  group('CacheRateLimitStore with a cache store that fails', () {
    const decay = Duration(minutes: 1);

    test('fails open, degraded, and reports the error', () async {
      final errors = <Object>[];
      final store = CacheRateLimitStore(_DownStore.new, onError: errors.add);
      final result = await store.attempt('k', 5, decay);
      expect(result.allowed, isTrue);
      expect(result.degraded, isTrue);
      expect(errors.single, isA<SocketException>());
      final sliding = await store.attemptWith(
        RateLimitAlgorithm.slidingWindow,
        'k',
        5,
        decay,
      );
      expect(sliding.allowed && sliding.degraded, isTrue);
    });

    test('fails closed when the store or the limit says so', () async {
      final closed = CacheRateLimitStore(_DownStore.new, failClosed: true);
      final refused = await closed.attempt('k', 5, decay);
      expect(refused.allowed, isFalse);
      expect(refused.degraded, isTrue);
      expect(refused.retryAfter, ProcessRateLimitStore.failClosedRetryAfter);

      final limiter = RateLimiter(store: CacheRateLimitStore(_DownStore.new));
      final result = await limiter.attempt('k', 5, decay, failClosed: true);
      expect(result.allowed, isFalse);
    });

    test('a throttled route answers instead of failing with a 500', () async {
      final middleware = ThrottleMiddleware(
        maxAttempts: 5,
        limiter: RateLimiter(store: CacheRateLimitStore(_DownStore.new)),
      );
      final response = await middleware.handle(
        Request.fake(),
        (_) async => Response.text('ok'),
      );
      expect(response.status, 200);
    });
  });

  test('ThrottledReporter reports at most once per interval', () {
    var now = Duration.zero;
    final reports = <(Object, int)>[];
    final reporter = ThrottledReporter(
      (error, skipped) => reports.add((error, skipped)),
      elapsed: () => now,
    );
    for (var i = 0; i < 1000; i++) {
      reporter('timeout $i');
      now += const Duration(microseconds: 900);
    }
    // 1000 failures over 0.9 s: one warning.
    expect(reports, [('timeout 0', 0)]);
    now += const Duration(seconds: 1);
    reporter('later');
    expect(reports.last, ('later', 999));
  });

  group('the process store near cache', () {
    late Coordinator coordinator;
    setUp(() => coordinator = createStandardCoordinator());
    tearDown(() => coordinator.close());

    test('does not keep a value it wrote past the value TTL', () async {
      final store = ProcessStore(
        LocalCoordinatorChannel(coordinator),
        l1Ttl: const Duration(hours: 1),
      );
      await store.put('k', 'v', ttl: const Duration(milliseconds: 20));
      await eventually(() async => await store.get('k') == null);
      await store.putMany({'a': 1}, ttl: const Duration(milliseconds: 20));
      await eventually(() async => (await store.many(['a']))['a'] == null);
    });

    test('does not keep a value it read past the value TTL', () async {
      final writer = ProcessStore(LocalCoordinatorChannel(coordinator));
      final reader = ProcessStore(
        LocalCoordinatorChannel(coordinator),
        l1Ttl: const Duration(hours: 1),
      );
      await writer.put('k', 'v', ttl: const Duration(milliseconds: 20));
      await writer.put('m', 'w', ttl: const Duration(milliseconds: 20));
      // Read once while live (unless the runner was slower than the TTL).
      await reader.get('k');
      await reader.many(['m']);
      await eventually(() async => await reader.get('k') == null);
      await eventually(() async => (await reader.many(['m']))['m'] == null);
      // A value without a TTL is still kept for l1Ttl.
      await writer.put('forever', 'x');
      expect(await reader.get('forever'), 'x');
      await writer.put('forever', 'y');
      expect(await reader.get('forever'), 'x', reason: 'served from L1');
    });
  });

  group('a service that hangs', () {
    const soon = Duration(milliseconds: 50);
    late Coordinator coordinator;

    setUp(() {
      coordinator = Coordinator(maxQueue: 2)
        ..register(_HangingService())
        ..register(_EchoService())
        ..register(_CriticalService());
    });
    tearDown(() => coordinator.close());

    test('takes no other service down with it', () async {
      final channel = RemoteCoordinatorChannel(coordinator.listen());
      addTearDown(channel.close);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          channel.call('hanging', 'read', {}, timeout: soon),
          throwsA(isA<CoordinatorTimeoutException>()),
        );
      }
      expect(await channel.call('critical', 'release', {}), 'release');
      for (var i = 0; i < 2; i++) {
        await expectLater(
          channel.call('critical', 'hang', {}, timeout: soon),
          throwsA(isA<CoordinatorTimeoutException>()),
        );
      }
      expect(await channel.call('critical', 'release', {}), 'release');
      expect(await channel.call('echo', 'get', {}), 'get');
      // Its own calls are refused at once: what waits stays bounded.
      await expectLater(
        channel.call('hanging', 'read', {}),
        throwsA(isA<CoordinatorOverloaded>()),
      );
      expect(coordinator.stats()['rejected'], 1);
    });

    test('has a bound for its critical calls too, and says so', () async {
      final channel = RemoteCoordinatorChannel(coordinator.listen());
      addTearDown(channel.close);
      await Future.wait([
        for (var i = 0; i < 20; i++)
          expectLater(
            channel.call('critical', 'hang', {}, timeout: soon),
            throwsA(isA<CoordinatorTimeoutException>()),
          ),
      ]);
      await expectLater(
        channel.call('critical', 'release', {}),
        throwsA(
          isA<CoordinatorOverloaded>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('20 calls of [critical]'),
              contains('critical ones are refused too'),
            ),
          ),
        ),
      );
      expect(await channel.call('echo', 'get', {}), 'get');
      expect(coordinator.stats()['rejected'], 1);
    });

    test('is waited for no longer than the timeout in one isolate '
        'either', () async {
      final channel = LocalCoordinatorChannel(coordinator);
      await expectLater(
        channel
            .call('hanging', 'read', {}, timeout: soon)
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<CoordinatorTimeoutException>()),
      );
      expect(await channel.call('echo', 'get', {}, timeout: soon), 'get');
    });
  });

  test('a hook that throws does not end the isolate, though the channel was '
      'made where nobody hears errors', () async {
    expect(await Isolate.run(_hooksInTheRootZone), [
      'get',
      'timed out',
      'get',
      for (var i = 0; i < 3; i++) ...[
        contains('recorder closed'),
        contains('_hooksInTheRootZone'), // Its stack trace.
      ],
    ]);
  });

  test(
    'nor does it keep the answer from its caller when stderr is closed',
    () async {
      expect(await Isolate.run(_hookWithoutStderr), 'get');
    },
  );

  group('a hook of the channel that calls', () {
    late ReceivePort port;
    late RemoteCoordinatorChannel channel;
    late List<CoordinatorRequest> sent;
    late List<Object?> ends;

    setUp(() {
      sent = [];
      ends = [];
      // A coordinator that answers nothing.
      port = ReceivePort()
        ..listen((message) {
          if (message is CoordinatorRequest) sent.add(message);
        });
      channel = RemoteCoordinatorChannel(port.sendPort, bulkWindow: 1);
    });
    tearDown(() {
      channel.close();
      port.close();
    });

    void call({
      bool bulk = false,
      Duration timeout = const Duration(milliseconds: 50),
    }) => unawaited(
      (bulk
              ? channel.callBulk('log', 'add', {}, timeout: timeout)
              : channel.call('log', 'add', {}, timeout: timeout))
          .then(ends.add, onError: ends.add),
    );

    for (final (what, bulk) in [('', false), (' that wait', true)]) {
      test('onCallTimeout: all the calls$what end once', () async {
        if (bulk) {
          // It has the one credit.
          call(bulk: true, timeout: const Duration(minutes: 1));
        }
        var again = 0;
        channel.onCallTimeout = (_) {
          if (again++ < 3) call(bulk: bulk);
        };
        for (var i = 0; i < 3; i++) {
          call(bulk: bulk);
        }
        await eventually(() => ends.length == 6);
        expect(ends, everyElement(isA<CoordinatorTimeoutException>()));
        expect(again, 6);
      });
    }

    test('onShortCircuit: all the calls that wait are refused', () async {
      const minute = Duration(minutes: 1);
      for (var i = 0; i < 4; i++) {
        call(bulk: true, timeout: minute);
      }
      await eventually(() => sent.isNotEmpty);
      expect(channel.bulkWaiting, 3);
      var told = 0;
      channel.onShortCircuit = (_) {
        told++;
        unawaited(
          channel
              .callBulk('other', 'add', {}, timeout: minute)
              .then(ends.add, onError: (Object _) {}),
        );
      };
      sent.single.replyTo.send(
        CoordinatorHealth(CoordinatorState.saturated.index, 1000, 1, 'log'),
      );
      await eventually(() => ends.length == 3);
      expect(ends, everyElement(isA<CoordinatorOverloaded>()));
      expect(told, 3);
      expect(channel.bulkWaiting, 3, reason: 'those of the hook');
    });
  });

  group('a hook of the channel that throws', () {
    late Coordinator coordinator;
    late RemoteCoordinatorChannel channel;
    late List<Object> uncaught;

    setUp(() {
      uncaught = [];
      coordinator = Coordinator()
        ..register(_HangingService())
        ..register(_EchoService());
      runZonedGuarded(
        () => channel = RemoteCoordinatorChannel(coordinator.listen()),
        (error, _) => uncaught.add(error),
      );
    });
    tearDown(() {
      channel.close();
      coordinator.close();
    });

    test('onCallDuration: the caller has its answer', () async {
      channel.onCallDuration = (_, _) => throw StateError('recorder closed');
      expect(
        await channel
            .call('echo', 'get', {})
            .timeout(const Duration(seconds: 3)),
        'get',
      );
      await pumpEventQueue();
      expect(uncaught, [isStateError]);
    });

    test('onCallTimeout: every call still ends', () async {
      channel.onCallTimeout = (_) => throw StateError('recorder closed');
      final ends = <Object?>[];
      for (var i = 0; i < 3; i++) {
        unawaited(
          channel
              .call(
                'hanging',
                'read',
                {},
                timeout: Duration(milliseconds: 50 + 300 * i),
              )
              .then(ends.add, onError: ends.add),
        );
      }
      await eventually(() => ends.length == 3);
      expect(ends, everyElement(isA<CoordinatorTimeoutException>()));
      expect(uncaught, hasLength(3));
      expect(uncaught, everyElement(isStateError));
    });

    test('onShortCircuit: every refusal is told, and ends its call', () async {
      // A coordinator that answers nothing.
      final sent = <CoordinatorRequest>[];
      final port = ReceivePort()
        ..listen((message) {
          if (message is CoordinatorRequest) sent.add(message);
        });
      addTearDown(port.close);
      final refusing = runZonedGuarded(
        () => RemoteCoordinatorChannel(port.sendPort, bulkWindow: 1),
        (error, _) => uncaught.add(error),
      )!;
      addTearDown(refusing.close);
      var told = 0;
      refusing.onShortCircuit = (_) {
        told++;
        throw StateError('recorder closed');
      };
      final ends = <Object?>[];
      void call() => unawaited(
        refusing
            .callBulk('log', 'add', {}, timeout: const Duration(minutes: 1))
            .then(ends.add, onError: ends.add),
      );
      for (var i = 0; i < 4; i++) {
        call();
      }
      await eventually(() => sent.isNotEmpty);
      // Three of them wait.
      sent.single.replyTo.send(
        CoordinatorHealth(CoordinatorState.saturated.index, 1000, 1, 'log'),
      );
      await eventually(() => ends.length == 3);
      await pumpEventQueue();
      expect(told, 3);
      call();
      await eventually(() => ends.length == 4);
      expect(ends, everyElement(isA<CoordinatorOverloaded>()));
      expect(uncaught, hasLength(4));
      expect(uncaught, everyElement(isStateError));
    });
  });
}
