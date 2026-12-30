@Tags(['security'])
library;

import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _User implements Authenticatable {
  const _User(this.authIdentifier);

  @override
  final Object authIdentifier;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Answers with what [answer] says.
final class _Guard extends RequestGuard<_User> {
  _Guard(this.answer) : super(name: 'web');

  final Future<_User?> Function(Request request) answer;

  @override
  Future<_User?> resolveUser(Request request) => answer(request);
}

/// What a guard found out before it failed is no answer of its own.
void main() {
  late Container container;

  setUp(() => container = Container());

  Future<void> inRequest(Future<void> Function() body) =>
      container.runScoped('request', (scope) async {
        scope.put<Request>(Request.fake());
        await body();
      });

  test('a guard that failed behind the guard it wraps asks again', () async {
    final inner = _Guard((_) async => const _User(1));
    var isDown = true;
    final outer = _Guard((_) async {
      final user = await inner.user();
      return isDown ? throw StateError('no answer from the check') : user;
    });
    await inRequest(() async {
      await expectLater(outer.user(), throwsStateError);
      await expectLater(outer.user(), throwsStateError);
      expect(AuthScope.state().users, isEmpty);
      isDown = false;
      expect((await outer.user())?.authIdentifier, 1);
    });
  });

  test('one that failed leaves the answer that came beside it', () async {
    await inRequest(() async {
      final answers = [Completer<_User?>(), Completer<_User?>()];
      var asked = 0;
      final guard = _Guard((_) => answers[asked++].future);
      final first = guard.user();
      final second = guard.user();
      answers[0].complete(const _User(1));
      expect((await first)?.authIdentifier, 1);
      answers[1].completeError(StateError('no answer'));
      await expectLater(second, throwsStateError);

      expect((await guard.user())?.authIdentifier, 1);
      expect(asked, 2);
    });
  });

  test('so does one that failed after it set a user', () async {
    late final _Guard guard;
    guard = _Guard((_) async {
      guard.setUser(const _User(1));
      throw StateError('no answer from the check');
    });
    await inRequest(() async {
      await expectLater(guard.user(), throwsStateError);
      await expectLater(guard.user(), throwsStateError);
    });
  });

  test('a user set beside a guard that fails stays', () async {
    final going = Completer<void>();
    final guard = _Guard((_) async {
      await going.future;
      throw StateError('no answer from the check');
    });
    await inRequest(() async {
      final failing = expectLater(guard.user(), throwsStateError);
      guard.setUser(const _User(2));
      going.complete();
      await failing;
      expect((await guard.user())?.authIdentifier, 2);
    });
  });
}
