import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Chooses the tenant whose users `auth` looks among.
final class _Tenant implements Middleware {
  const _Tenant();

  @override
  Future<Response> handle(Request request, Next next) => next(request);
}

/// The same with a place in the order of Laravel's `$middlewarePriority`.
final class _PlacedTenant implements PrioritizedMiddleware {
  const _PlacedTenant();

  @override
  MiddlewarePriority get priority => MiddlewarePriority.authenticate;

  @override
  Future<Response> handle(Request request, Next next) => next(request);
}

/// What an application's own middleware written before `auth` meets when a
/// `throttle` stands before both, as the note on the order says.
void main() {
  List<String> order(List<Object> own, {List<Type> priority = const []}) {
    final registry = MiddlewareRegistry()
      ..alias('auth', const AuthenticateMiddleware())
      ..aliasFactory(
        'throttle',
        (params) =>
            ThrottleMiddleware.fromParams(params, limiter: RateLimiter()),
      )
      ..priority(priority);
    final router = Router();
    late final RouteEntry route;
    router.group((r) {
      route = r.get('/rooms', (request) => 'ok').middleware(own);
    }, middleware: ['throttle:60,1']);
    router.compile(registry);
    return [
      for (final layer in route.resolvedMiddleware) '${layer.runtimeType}',
    ];
  }

  test('auth goes ahead of the throttle and of what stands between', () {
    expect(order([const _Tenant(), 'auth']), [
      'AuthenticateMiddleware',
      'ThrottleMiddleware',
      '_Tenant',
    ]);
  });

  test('a middleware with the place of auth stays before it', () {
    expect(order([const _PlacedTenant(), 'auth']), [
      '_PlacedTenant',
      'AuthenticateMiddleware',
      'ThrottleMiddleware',
    ]);
  });

  test('a priority that names it puts it first', () {
    expect(order([const _Tenant(), 'auth'], priority: [_Tenant]), [
      '_Tenant',
      'AuthenticateMiddleware',
      'ThrottleMiddleware',
    ]);
  });
}
