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

  test('run and throwIfCancelled work as before', () {
    final token = CancellationToken();
    expect(token.run(() => CancellationToken.current), same(token));
    token.throwIfCancelled();
    token.cancel('gone');
    expect(token.throwIfCancelled, throwsA(isA<OperationCancelledException>()));
  });
}
