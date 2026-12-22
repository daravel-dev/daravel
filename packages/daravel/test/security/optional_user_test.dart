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
  late bool keyless;

  setUp(() {
    outage = null;
    keyless = false;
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
            return _Member()..setAttr('id', keyless ? null : 1);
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

  group('in an application, a user who cannot be read is no guest', () {
    late Application app;

    setUp(() async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
            'DB_DATABASE': ':memory:',
          })
          .withAuth((manager) => manager.register('token', auth.guard()))
          // A public page that some members may not see.
          .withPolicies(
            (gate) => gate.define('read', (user, _) => user == null),
          )
          .withLogLevel(LogLevel.emergency)
          .withRouting(
            apiPrefix: '',
            api: (router) {
              router.get('/read', (_) => {'ok': true}).middleware(const [
                'can:read',
              ]);
              router.get('/limited', (_) => {'ok': true}).middleware(const [
                'throttle:60,1',
              ]);
            },
          )
          .create();
      await app.boot();
    });
    tearDown(() => app.shutdown());

    Future<int> get(String path, {bool member = true}) async {
      final response = await app.handle(
        Request.fake(
          path: path,
          headers: {if (member) 'authorization': 'Bearer 1'},
        ),
      );
      return response.status;
    }

    test('for an ability that guests have', () async {
      expect(await get('/read', member: false), 200);
      expect(await get('/read'), 403);
      outage = const ServiceUnavailableHttpException();
      expect(await get('/read'), 503);
      outage = StateError('the pool is closed');
      expect(await get('/read'), 500);
      expect(await get('/read', member: false), 200);
    });

    test('for the key of a rate limit', () async {
      expect(await get('/limited'), 200);
      outage = const ServiceUnavailableHttpException();
      expect(await get('/limited'), 503);
      outage = StateError('the pool is closed');
      expect(await get('/limited'), 500);
      expect(await get('/limited', member: false), 200);
      outage = null;
      keyless = true;
      expect(await get('/limited'), 200, reason: 'a model not saved yet');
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
