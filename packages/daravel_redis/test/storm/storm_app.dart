import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// The application of the release gate: logins in a session, revocable
/// tokens, a cached list, a throttled page, an order written in a
/// transaction and an upstream, behind a real server on a socket.
///
/// Revoked tokens are kept in the cache store [denylist], or where the
/// framework puts them.
Future<Application> bootStormApp(
  TestRedis redis,
  Map<String, String> env, {
  String? denylist,
}) async {
  final base = Directory.systemTemp.createTempSync('daravel_storm_app');
  addTearDown(() => base.deleteSync(recursive: true));
  final app = Application.configure(basePath: base.path)
      .withRedis()
      .withSession()
      .withMigrations(const [
        CreateSessionsTable(),
        CreateCacheTable(),
        _CreateOrders(),
      ])
      .withAuth(
        (auth) => auth
          ..session<StormUser>('web', const _Users())
          ..jwt<StormUser>(
            'jwt',
            const _Users(),
            denylist: denylist == null
                ? null
                : CacheJwtDenylist(
                    () => App.make<CacheManager>().store(denylist).store,
                  ),
          ),
      )
      .withRouting(web: _web, api: _api)
      .withEnv({
        ...testEnv(),
        'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
        // A file, not memory: the store of real sessions.
        'DB_DATABASE': '${base.path}/storm.sqlite',
        'SESSION_DRIVER': 'database',
        'SESSION_LOTTERY': '0,100',
        'REDIS_URL': redis.url,
        'REDIS_COMMAND_TIMEOUT': '200ms',
        ...env,
      })
      .withLogLevel(LogLevel.emergency)
      .create();
  await app.boot();
  addTearDown(app.shutdown);
  await app.run(() => App.make<Migrator>().run());
  return app;
}

void _web(Router router) {
  router
    ..get('/csrf', (_) => 'ready')
    ..post('/login/{id}', (request) async {
      await _guard.login(StormUser(request.param<int>('id')));
      return 'welcome';
    })
    ..get('/cart', (request) async {
      final user = await _guard.user();
      if (user == null) {
        throw const HttpException(401, 'Logged out.');
      }
      return {
        'user': user.authIdentifier,
        'items': request.session.get<int>('items') ?? 0,
      };
    })
    ..post('/cart', (request) => {'items': request.session.increment('items')})
    ..get('/slow-cart', (request) async {
      final items = request.session.increment('items');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      return {'items': items};
    });
}

SessionGuard<StormUser> get _guard =>
    Auth.guard('web') as SessionGuard<StormUser>;

void _api(Router router) {
  router
    ..get('/plain', (_) => 'plain')
    ..post('/orders', (_) async {
      await DB.transaction(() async {
        await DB.insertGetId('insert into orders (total) values (?)', [10]);
      });
      return 'ordered';
    })
    ..get(
      '/list',
      (_) => Cache.remember(
        'orders',
        const Duration(milliseconds: 50),
        () => DB.select('select count(*) as n from orders'),
      ),
    )
    ..get(
      '/flexible',
      (_) => Cache.flexible('orders:flexible', (
        const Duration(milliseconds: 50),
        const Duration(minutes: 1),
      ), () => DB.select('select count(*) as n from orders')),
    )
    ..get('/put', (_) async {
      await Cache.put('seen', 1);
      return 'put';
    })
    ..get('/locked', (_) async {
      return await Cache.lock('report').get(() {}) ? 'locked' : 'busy';
    })
    ..get('/charge', (_) async {
      try {
        return (await Http.timeout(const Duration(milliseconds: 300))
                .get('https://api.pay.test/charge'))
            .body;
      } on ConnectionException {
        throw const ServiceUnavailableHttpException();
      }
    })
    ..get(
      '/charge-uncaught',
      (_) async =>
          (await Http.timeout(const Duration(milliseconds: 300))
                  .get('https://api.pay.test/charge'))
              .body,
    );
  router.get('/throttled', (_) => 'plain').middleware(['throttle:100000,1']);
  router
      .get('/me', (_) async => {'id': await Auth.id(guard: 'jwt')})
      .middleware(['auth:jwt']);
}

final class _CreateOrders extends Migration {
  const _CreateOrders();

  @override
  String get name => '2026_01_01_000000_create_orders';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('orders', (table) {
    table.id();
    table.integer('total');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('orders');
}

/// A user who exists whatever happens to the database.
final class StormUser implements Authenticatable {
  const StormUser(this.authIdentifier);

  @override
  final Object authIdentifier;

  @override
  String get authIdentifierName => 'id';

  @override
  String? get authPassword => null;

  @override
  String get authPasswordName => 'password';

  @override
  String? get rememberToken => null;
}

final class _Users implements UserProvider<StormUser> {
  const _Users();

  @override
  Future<StormUser?> retrieveById(Object id) async => StormUser(id);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
