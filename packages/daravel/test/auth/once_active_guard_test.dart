import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _User implements Authenticatable {
  const _User(this.authIdentifier);

  @override
  final Object authIdentifier;
  @override
  String get authIdentifierName => 'id';
  @override
  String? get authPassword => 'x';
  @override
  String get authPasswordName => 'password';
  @override
  String? get rememberToken => null;
}

/// Answers a lookup when [gate] completes.
final class _SlowUsers implements UserProvider<_User> {
  final Completer<void> gate = Completer<void>();

  Future<_User?> _find() async {
    await gate.future;
    return const _User(7);
  }

  @override
  Future<_User?> retrieveById(Object id) => _find();

  @override
  Future<_User?> retrieveByCredentials(Map<String, Object?> credentials) =>
      _find();

  @override
  Future<bool> validateCredentials(
    _User user,
    Map<String, Object?> credentials,
  ) async => true;

  @override
  Future<_User?> retrieveByToken(Object id, String token) async => null;

  @override
  Future<void> updateRememberToken(_User user, String token) async {}

  @override
  Future<void> rehashPasswordIfRequired(
    _User user,
    Map<String, Object?> credentials, {
    bool force = false,
  }) async {}

  @override
  String get morphClass => 'User';
}

/// `Auth.once` and `Auth.onceUsingId` set the user on the guard that was the
/// request's when they were called, also when it is another by the time the
/// user is found.
void main() {
  for (final (name, call) in <(String, Future<void> Function(AuthManager))>[
    ('once', (auth) => auth.once({'email': 'ana@x.io', 'password': 'x'})),
    ('onceUsingId', (auth) => auth.onceUsingId<_User>(7)),
  ]) {
    test('$name: the user is set on the guard it was called on', () async {
      final users = _SlowUsers();
      final auth = AuthManager(const AuthConfig());
      for (final guard in ['web', 'staff']) {
        auth.viaRequest<_User>(guard, (_) => null, provider: users);
      }
      final container = Container()..instance<AuthManager>(auth);
      await container.runScoped('request', (scope) async {
        scope.put<Request>(Request.fake());
        auth.useForRequest('web');
        final pending = call(auth);
        auth.useForRequest('staff');
        users.gate.complete();
        await pending;
        expect(await auth.id(guard: 'web'), 7);
        expect(await auth.id(guard: 'staff'), isNull);
      });
    });
  }
}
