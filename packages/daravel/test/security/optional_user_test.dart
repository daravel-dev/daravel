@Tags(['security'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Who counts as a guest where the user is optional: nobody whose user could
/// not be read.
void main() {
  late Object? outage;
  late AuthManager auth;

  setUp(() {
    outage = null;
    auth = AuthManager(const AuthConfig())
      ..register(
        'token',
        ClosureGuard<_Member>(
          name: 'token',
          resolver: (request) {
            if (request.bearerToken() == null) {
              return null;
            }
            if (outage case final error?) {
              throw error;
            }
            return _Member();
          },
        ),
      )
      ..register('strict', _Strict());
  });

  Future<Authenticatable?> ask({
    String? token,
    String? guard,
    bool request = true,
  }) => Container().runScoped('test', (scope) {
    if (request) {
      scope.put<Request>(Request.fake(headers: {'authorization': ?token}));
    }
    return auth.optionalUser(guard: guard);
  });

  group('AuthManager.optionalUser', () {
    test('the user, and null for a guest', () async {
      expect(await ask(token: 'Bearer 1'), isA<_Member>());
      expect(await ask(), isNull);
    });

    test('null where there is nobody to ask', () async {
      expect(await ask(token: 'Bearer 1', guard: 'none'), isNull);
      expect(await ask(request: false), isNull);
      expect(await ask(request: false, guard: 'strict'), isNull);
      expect(await auth.optionalUser(), isNull, reason: 'no scope');
    });

    test('an error of the guard goes on, whatever its type', () async {
      for (final error in <Object>[
        const ServiceUnavailableHttpException(),
        const SocketException('refused'),
        StateError('the pool is closed'),
      ]) {
        outage = error;
        await expectLater(ask(token: 'Bearer 1'), throwsA(same(error)));
        expect(await ask(), isNull);
      }
      await expectLater(ask(guard: 'strict'), throwsStateError);
    });
  });
}

final class _Member extends Model with AuthenticatableModel {
  static final ModelDefinition<_Member> definition = ModelDefinition<_Member>(
    table: 'members',
    factory: _Member.new,
  );

  @override
  ModelDefinition<_Member> get modelDefinition => definition;
}

/// A guard of an application that throws where it has nothing to read.
final class _Strict implements Guard<_Member> {
  @override
  String get name => 'strict';

  @override
  Future<_Member?> user() => Future.error(StateError('nothing to read'));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
