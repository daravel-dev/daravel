import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel, HasRoles {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}

final class CreateUsers extends Migration {
  const CreateUsers();

  @override
  String get name => '2026_01_01_000000_create_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('name');
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}

/// A TCP proxy to the test server, which can be taken away.
final class Proxy {
  Proxy(this.host, this.target);

  final String host;
  final int target;
  final Set<Socket> _open = {};
  ServerSocket? _server;
  int port = 0;

  Future<void> start() async {
    final server = await ServerSocket.bind('127.0.0.1', port);
    _server = server;
    port = server.port;
    server.listen((client) async {
      try {
        // Closed by stop().
        // ignore: close_sinks
        final target = await Socket.connect(host, this.target);
        for (final (from, to) in [(client, target), (target, client)]) {
          _open.add(from);
          from.done.ignore();
          from.listen(
            to.add,
            onDone: to.destroy,
            onError: (Object _) => to.destroy(),
          );
        }
      } on Object {
        client.destroy();
      }
    });
  }

  Future<void> stop() async {
    await _server?.close();
    _server = null;
    for (final socket in _open.toList()) {
      socket.destroy();
    }
    _open.clear();
  }
}

/// `daravel_permission` on `CACHE_STORE=redis` and `tiered`: two servers
/// (applications with a coordinator each) on one database and one Redis see
/// each other's changes whatever became of the version they share.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'permissions of two servers (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      tags: ['integration'],
      skip: true,
    );
    return;
  }

  for (final store in ['redis', 'tiered']) {
    group('CACHE_STORE=$store', tags: ['integration'], () {
      late Directory dir;
      late Proxy proxy;
      late String prefix;
      late RedisClient raw;

      setUp(() async {
        dir = Directory.systemTemp.createTempSync('daravel_redis_perm');
        prefix = 'test_${Random().nextInt(1 << 32)}_';
        final server = Uri.parse(url);
        proxy = Proxy(server.host, server.hasPort ? server.port : 6379);
        await proxy.start();
        raw = RedisClient(RedisConnectionConfig.fromUrl(url));
      });

      tearDown(() async {
        await proxy.stop();
        final keys = await raw.scan(match: '$prefix*').toList();
        if (keys.isNotEmpty) {
          await raw.del(keys);
        }
        await raw.close();
        dir.deleteSync(recursive: true);
      });

      Future<Application> server() async {
        final app = Application.configure(basePath: dir.path)
            .withRedis()
            .withPermissions()
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': '${dir.path}/app.sqlite',
              'CACHE_STORE': store,
              'REDIS_URL': Uri.parse(url)
                  .replace(host: '127.0.0.1', port: proxy.port)
                  .toString(),
              'REDIS_PREFIX': prefix,
              'REDIS_COMMAND_TIMEOUT': '1s',
            })
            .withMigrations(const [CreateUsers(), CreatePermissionTables()])
            .withAuth(
              (auth) => auth.register(
                'token',
                ClosureGuard<User>(
                  name: 'token',
                  resolver: (request) async {
                    final token = request.bearerToken();
                    return token == null
                        ? null
                        : User.definition.query().find(int.parse(token));
                  },
                ),
              ),
            )
            .withRouting(
              apiPrefix: '',
              api: (router) {
                router.get('/admin', (_) => {'ok': true}).middleware(const [
                  'role:admin',
                ]);
              },
            )
            .withLogLevel(LogLevel.emergency)
            .create();
        await app.boot();
        addTearDown(app.shutdown);
        return app;
      }

      Future<void> seed(Application app) => app.run(() async {
        await App.make<Migrator>().run();
        await Role.create('admin');
        final ana = await User.definition.query().create({'name': 'Ana'});
        await ana.assignRole('admin');
      });

      Future<int> admin(Application app) async => (await app.handle(
        Request.fake(
          path: '/admin',
          headers: {'authorization': 'Bearer 1', 'accept': 'application/json'},
        ),
      )).status;

      Future<void> revoke(Application app) => app.run(
        () async =>
            (await User.definition.query().find(1))!.removeRole('admin'),
      );

      Future<Object?> version(Application app) => app.run(
        () => Cache.store().get<Object>('daravel_permission:version'),
      );

      Future<void> nextRead() =>
          Future<void>.delayed(const Duration(milliseconds: 1100));

      test('a change is seen by the other server although the cache was '
          'cleared', () async {
        final a = await server();
        await seed(a);
        final b = await server();
        expect(await admin(b), 200);
        final before = await version(a);
        // The version starts over, and other changes follow: as many as a
        // count needs to be where it was.
        await a.run(() => Cache.store().flush());
        for (var i = 1; i < min(before as int, 10); i++) {
          await a.run(
            () => PermissionRegistrar.current.forgetCachedPermissions(),
          );
        }
        await revoke(a);
        expect(await admin(a), 403);
        await nextRead();
        expect(await admin(b), 403);
      });

      test('two servers that find no version agree on one', () async {
        final a = await server();
        await seed(a);
        final b = await server();
        await a.run(() => Cache.store().flush());
        await nextRead();
        expect(await Future.wait([admin(a), admin(b)]), [200, 200]);
        final agreed = await version(a);
        expect(agreed, isA<int>());
        await nextRead();
        expect(await Future.wait([admin(a), admin(b)]), [200, 200]);
        expect(await version(a), agreed);
        // What a server of an older release does with it.
        expect(
          await a.run(
            () => Cache.store().increment('daravel_permission:version'),
          ),
          (agreed! as int) + 1,
        );
      });

      test('a change made while Redis is down reaches the other server once '
          'it is back', () async {
        final a = await server();
        await seed(a);
        final b = await server();
        expect(await admin(a), 200);
        expect(await admin(b), 200);
        await proxy.stop();
        await expectLater(revoke(a), throwsA(isA<RedisConnectionException>()));
        expect(await admin(a), 403);
        await proxy.start();
        // The client waits before it connects again.
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        var status = 200;
        while (status != 403 && DateTime.now().isBefore(deadline)) {
          await nextRead();
          expect(await admin(a), 403);
          status = await admin(b);
        }
        expect(status, 403);
      });
    });
  }
}
