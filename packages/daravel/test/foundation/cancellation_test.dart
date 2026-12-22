import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Waiting for a [CancellationToken] (#157): `whenCancelled` and
/// `onCancel`.
void main() {
  group('whenCancelled', () {
    test('completes once the token is cancelled, not before', () async {
      final token = CancellationToken();
      var done = false;
      unawaited(token.whenCancelled.then((_) => done = true));
      await pumpEventQueue();
      expect(done, isFalse);
      token.cancel('stop');
      await pumpEventQueue();
      expect(done, isTrue);
    });

    test('of a token already cancelled completes at once', () async {
      final token = CancellationToken()..cancel();
      var done = false;
      unawaited(token.whenCancelled.then((_) => done = true));
      await pumpEventQueue(times: 1);
      expect(done, isTrue);
    });

    test('is the same future for every caller, and completes once', () async {
      final token = CancellationToken();
      final first = token.whenCancelled;
      expect(identical(token.whenCancelled, first), isTrue);
      var calls = 0;
      unawaited(first.then((_) => calls++));
      token
        ..cancel()
        ..cancel();
      await pumpEventQueue();
      expect(calls, 1);
    });

    test('asks nothing of a token nobody waits on', () {
      final token = CancellationToken()..cancel();
      expect(token.listenerCount, 0);
    });
  });

  group('onCancel', () {
    test(
      'calls each listener once, in the order they came, as cancel runs',
      () {
        final token = CancellationToken();
        final calls = <String>[];
        token
          ..onCancel(() => calls.add('a'))
          ..onCancel(() => calls.add('b'));
        token.cancel();
        expect(calls, ['a', 'b']);
        token.cancel();
        expect(calls, ['a', 'b']);
      },
    );

    test('a listener removed is not called, and is let go', () {
      final token = CancellationToken();
      final calls = <String>[];
      final a = token.onCancel(() => calls.add('a'));
      token.onCancel(() => calls.add('b'));
      expect(token.listenerCount, 2);
      a.remove();
      a.remove();
      expect(token.listenerCount, 1);
      token.cancel();
      expect(calls, ['b']);
    });

    test('lets every listener go once called', () {
      final token = CancellationToken();
      final listener = token.onCancel(() {});
      token.cancel();
      expect(token.listenerCount, 0);
      listener.remove();
      expect(token.listenerCount, 0);
    });

    test('on a token already cancelled: called in a microtask, not inside '
        'onCancel, and not when removed first', () async {
      final token = CancellationToken()..cancel();
      final calls = <String>[];
      token.onCancel(() => calls.add('a'));
      token.onCancel(() => calls.add('b')).remove();
      expect(calls, isEmpty);
      await pumpEventQueue(times: 1);
      expect(calls, ['a']);
      expect(token.listenerCount, 0);
    });

    test('a listener that throws: the others are still called, cancel does '
        'not throw, and the error goes to the listener\'s zone', () {
      final token = CancellationToken();
      final errors = <Object>[];
      final calls = <String>[];
      runZonedGuarded(
        () => token.onCancel(() => throw StateError('listener')),
        (error, _) => errors.add(error),
      );
      token.onCancel(() => calls.add('after'));
      token.cancel();
      expect(calls, ['after']);
      expect(errors.single, isA<StateError>());
    });

    test('a listener runs in the zone it was added in', () {
      final token = CancellationToken();
      final key = Object();
      Object? seen;
      runZoned(
        () => token.onCancel(() => seen = Zone.current[key]),
        zoneValues: {key: 'mine'},
      );
      token.cancel();
      expect(seen, 'mine');
    });

    test('a listener that adds another while cancel runs: it is called '
        'too, once', () async {
      final token = CancellationToken();
      final calls = <String>[];
      token.onCancel(() {
        calls.add('a');
        token.onCancel(() => calls.add('late'));
      });
      token.cancel();
      await pumpEventQueue(times: 1);
      expect(calls, ['a', 'late']);
    });

    test('a listener that removes itself, one called before it or one '
        'after it while cancel runs: the others are called once, the one '
        'after it is not', () {
      final token = CancellationToken();
      final calls = <String>[];
      late final CancellationListener first;
      late final CancellationListener self;
      late final CancellationListener after;
      first = token.onCancel(() => calls.add('first'));
      self = token.onCancel(() {
        calls.add('self');
        self.remove();
        first.remove();
        after.remove();
      });
      after = token.onCancel(() => calls.add('after'));
      token.onCancel(() => calls.add('last'));
      token.cancel();
      expect(calls, ['first', 'self', 'last']);
      expect(token.listenerCount, 0);
    });

    test('a listener that cancels again: none is skipped, none is called '
        'twice', () {
      final token = CancellationToken();
      final calls = <String>[];
      var completions = 0;
      unawaited(token.whenCancelled.then((_) => completions++));
      token
        ..onCancel(() => calls.add('a'))
        ..onCancel(() {
          calls.add('b');
          token.cancel('again');
        })
        ..onCancel(() => calls.add('c'));
      token.cancel('first');
      expect(calls, ['a', 'b', 'c']);
      expect(token.reason, 'first');
      return pumpEventQueue().then((_) => expect(completions, 1));
    });

    test('the reason is there for a listener', () {
      final token = CancellationToken();
      Object? reason;
      token.onCancel(() => reason = token.reason);
      token.cancel('timeout');
      expect(reason, 'timeout');
    });
  });

  group('a time limit', () {
    void wait(Duration time) {
      final watch = Stopwatch()..start();
      while (watch.elapsed < time) {}
    }

    test('cancels the token at the first check after it passed', () {
      final token = CancellationToken()
        ..expireIn(const Duration(milliseconds: 200), 'too late');
      final reasons = <Object?>[];
      token.onCancel(() => reasons.add(token.reason));
      token.throwIfCancelled();
      expect(
        token.remaining,
        lessThanOrEqualTo(const Duration(milliseconds: 200)),
      );
      wait(const Duration(milliseconds: 201));
      expect(token.remaining, Duration.zero);
      expect(token.isCancelled, isFalse, reason: 'nobody checked');
      expect(
        token.throwIfCancelled,
        throwsA(
          isA<OperationCancelledException>().having(
            (e) => e.reason,
            'reason',
            'too late',
          ),
        ),
      );
      expect(reasons, ['too late']);
      expect(token.expired, isTrue);
    });

    test('has passed when a timer for what remains fires', () async {
      // Timers count whole milliseconds: one of 1.9 ms fires after 1.
      for (var i = 0; i < 200; i++) {
        final token = CancellationToken()
          ..expireIn(Duration(microseconds: 1005 + i * 5), 'too late');
        await Future<void>.delayed(token.remaining!);
        expect(
          token.throwIfCancelled,
          throwsA(isA<OperationCancelledException>()),
          reason: 'round $i',
        );
      }
    });

    test('is gone once disarmed', () {
      final token = CancellationToken()
        ..expireIn(Duration.zero, 'too late')
        ..disarm();
      expect(token.remaining, isNull);
      token.throwIfCancelled();
    });

    test('is none without one, and stays out of an explicit cancel', () {
      final token = CancellationToken();
      expect(token.remaining, isNull);
      token
        ..expireIn(const Duration(hours: 1), 'too late')
        ..cancel('gone');
      expect(token.throwIfCancelled, throwsA(isA<Object>()));
      expect((token.reason, token.expired), ('gone', false));
    });

    test('of work inside other work is the shorter of the two', () {
      final outer = CancellationToken()
        ..expireIn(const Duration(minutes: 1), 'outer');
      final inner = CancellationToken()
        ..expireIn(const Duration(hours: 1), 'inner')
        ..follow(outer);
      expect(inner.remaining, lessThanOrEqualTo(const Duration(minutes: 1)));
      inner.expireIn(const Duration(seconds: 1), 'inner');
      expect(inner.remaining, lessThanOrEqualTo(const Duration(seconds: 1)));

      // The outer one's time is up: both are cancelled, by its reason.
      outer.expireIn(Duration.zero, 'outer');
      expect(
        inner.throwIfCancelled,
        throwsA(isA<OperationCancelledException>()),
      );
      expect((outer.isCancelled, outer.expired), (true, true));
      expect((inner.reason, inner.expired), ('outer', false));
    });

    test('of its own does not end the work around it', () {
      final outer = CancellationToken();
      final inner = CancellationToken()
        ..follow(outer)
        ..expireIn(Duration.zero, 'inner');
      expect(
        inner.throwIfCancelled,
        throwsA(isA<OperationCancelledException>()),
      );
      expect(outer.isCancelled, isFalse);
    });

    test('unfollow ends both the limit and the cancel of the other', () {
      final outer = CancellationToken()
        ..expireIn(const Duration(minutes: 1), 'outer');
      final inner = CancellationToken()
        ..follow(outer)
        ..unfollow();
      expect(outer.listenerCount, 0);
      expect(inner.remaining, isNull);
      outer.cancel();
      expect(inner.isCancelled, isFalse);
    });
  });

  test('run and throwIfCancelled work as before', () {
    final token = CancellationToken();
    expect(token.run(() => CancellationToken.current), same(token));
    token.throwIfCancelled();
    token.cancel('gone');
    expect(token.throwIfCancelled, throwsA(isA<OperationCancelledException>()));
  });

  group('unbroken', () {
    test('goes on after a cancel between two steps', () async {
      final token = CancellationToken();
      final done = <String>[];
      await token.run(
        () => CancellationToken.unbroken(() async {
          done.add('first');
          token.cancel('timeout');
          await Future<void>.value();
          CancellationToken.current?.throwIfCancelled();
          done.add('second');
        }),
      );
      expect(done, ['first', 'second']);
    });

    test('does none of the steps of work already cancelled', () {
      final token = CancellationToken()..cancel('timeout');
      expect(
        () => token.run(() => CancellationToken.unbroken(() => fail('ran'))),
        throwsA(isA<OperationCancelledException>()),
      );
    });

    test('does none once the time of the work is up', () async {
      final token = CancellationToken()
        ..expireIn(const Duration(milliseconds: 1), 'timeout');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(
        () => token.run(() => CancellationToken.unbroken(() => fail('ran'))),
        throwsA(isA<OperationCancelledException>()),
      );
    });

    test('is a plain call without a token, or in one around it', () {
      expect(CancellationToken.unbroken(() => 1), 1);
      final token = CancellationToken();
      expect(
        token.run(
          () => CancellationToken.unbroken(() {
            token.cancel();
            return CancellationToken.unbroken(() => 2);
          }),
        ),
        2,
      );
    });
  });
}
