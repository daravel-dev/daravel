import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Says when it runs; Laravel's priority does not name it.
final class _Plain implements Middleware {
  const _Plain(this.name, this.ran);

  final String name;
  final List<String> ran;

  @override
  Future<Response> handle(Request request, Next next) {
    ran.add(name);
    return next(request);
  }
}

/// An application's own middleware that a binder may count on.
final class _Tenant implements RunsBeforeBindings {
  const _Tenant();

  @override
  Future<Response> handle(Request request, Next next) => next(request);
}

final class _Match {
  const _Match(this.id);

  final String id;
}

void main() {
  late Router router;
  late MiddlewareRegistry registry;
  late HttpKernel kernel;
  late AuthorizationGate gate;
  late List<Object?> seen;

  setUp(() {
    seen = [];
    router = Router()..bind('match', (value, request) => _Match(value));
    registry = MiddlewareRegistry()
      ..alias('auth', const AuthenticateMiddleware())
      ..aliasFactory('can', AuthorizeMiddleware.fromParams)
      ..aliasFactory(
        'throttle',
        (params) =>
            ThrottleMiddleware.fromParams(params, limiter: RateLimiter()),
      );
    kernel = HttpKernel(
      router: router,
      middleware: registry,
      exceptions: ExceptionHandler(),
    );
    gate = AuthorizationGate(userResolver: () async => _User())
      ..define('view', (user, args) {
        seen.add(args.first);
        return args.first is _Match;
      });
  });

  List<String> running(RouteEntry route) => [
    for (final layer in route.resolvedMiddleware)
      layer is _Plain ? layer.name : '${layer.runtimeType}',
  ];

  List<String> listed(RouteEntry route) => [
    for (final entry in route.activeMiddlewareEntries)
      entry is String ? entry : '${entry.runtimeType}',
  ];

  Future<Response> get(String path) {
    final container = Container()..instance<AuthorizationGate>(gate);
    return container.runScoped(
      'request',
      (_) => kernel.handle(Request.fake(path: path)),
    );
  }

  for (final entries in [
    ['can:view,match', 'throttle:5,1'],
    ['throttle:5,1', 'can:view,match'],
  ]) {
    test('$entries: the policy gets the model', () async {
      final route = router
          .get('/matches/{match}', (request) => 'ok')
          .middleware(entries);
      router.compile(registry);

      final response = await get('/matches/7');

      expect(seen.single, isA<_Match>());
      expect(response.status, 200);
      expect(listed(route), ['throttle:5,1', 'can:view,match']);
    });
  }

  test('a refusal of the policy counts against the throttle', () async {
    gate.define('view', (user, args) => false);
    router.get('/matches/{match}', (request) => 'ok').middleware([
      'can:view,match',
      'throttle:2,1',
    ]);
    router.compile(registry);

    expect((await get('/matches/7')).status, 403);
    expect((await get('/matches/7')).status, 403);
    expect((await get('/matches/7')).status, 429);
  });

  test('what Laravel does not name stays where it was written', () {
    final ran = <String>[];
    final route = router.get('/matches/{match}', (request) => 'ok').middleware([
      _Plain('a', ran),
      'can:view,match',
      _Plain('b', ran),
      'throttle:5,1',
      _Plain('c', ran),
      'auth',
    ]);
    router.compile(registry);

    // Laravel's SortedMiddleware: each named one goes right before the
    // named one it has to precede, past what stands between.
    expect(running(route), [
      'a',
      'AuthenticateMiddleware',
      'ThrottleMiddleware',
      'AuthorizeMiddleware',
      'b',
      'c',
    ]);
  });

  test('a middleware of the application before the bindings goes ahead of '
      'can, and keeps its place among the others', () {
    final route = router.get('/matches/{match}', (request) => 'ok').middleware([
      'throttle:5,1',
      'can:view,match',
      const _Tenant(),
    ]);
    router.compile(registry);

    expect(running(route), [
      'ThrottleMiddleware',
      '_Tenant',
      'AuthorizeMiddleware',
    ]);
  });

  test('a group stays one entry in the list while its members run in a row, '
      'and is written out when they do not', () {
    registry
      ..group('api', ['throttle:5,1'])
      ..group('mixed', ['can:view,match', 'throttle:5,1']);
    final whole = router.get('/a/{match}', (request) => 'ok').middleware([
      'can:view,match',
      'api',
    ]);
    final split = router.get('/b/{match}', (request) => 'ok').middleware([
      'mixed',
    ]);
    router.compile(registry);

    expect(listed(whole), ['api', 'can:view,match']);
    expect(listed(split), ['throttle:5,1', 'can:view,match']);
    expect(split.runningMiddlewareEntries, ['throttle:5,1', 'can:view,match']);
  });

  group('a priority of the application', () {
    test('comes first, the others follow in the order of Laravel', () {
      final ran = <String>[];
      registry.priority([_Plain]);
      final route = router
          .get('/matches/{match}', (request) => 'ok')
          .middleware(['can:view,match', 'throttle:5,1', _Plain('a', ran)]);
      router.compile(registry);

      expect(running(route), [
        'a',
        'ThrottleMiddleware',
        'AuthorizeMiddleware',
      ]);
      expect(listed(route), ['_Plain', 'throttle:5,1', 'can:view,match']);
    });

    test('that puts can before the model is bound is refused at boot', () {
      registry.priority([AuthorizeMiddleware, ThrottleMiddleware]);
      router.get('/matches/{match}', (request) => 'ok').middleware([
        'throttle:5,1',
        'can:view,match',
      ]);

      expect(
        () => router.compile(registry),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('/matches/{match}'),
              contains('AuthorizeMiddleware'),
              contains('{match}'),
              contains('ThrottleMiddleware'),
              contains('priority'),
            ),
          ),
        ),
      );
    });

    test('may put a can that names no bound parameter first', () {
      registry.priority([AuthorizeMiddleware, ThrottleMiddleware]);
      final route = router
          .get('/matches/{match}', (request) => 'ok')
          .middleware(['throttle:5,1', 'can:admin']);
      router.compile(registry);

      expect(running(route), ['AuthorizeMiddleware', 'ThrottleMiddleware']);
    });
  });
}

final class _User implements Authenticatable {
  @override
  Object get authIdentifier => 1;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
