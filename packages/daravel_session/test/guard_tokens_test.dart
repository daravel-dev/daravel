import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

const String appKey = 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
    hidden: ['password'],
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
    table.string('email').unique();
    table.string('password');
    table.string('remember_token').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}

SessionGuard<User> web() =>
    App.make<AuthManager>().guard('web') as SessionGuard<User>;

/// What the session guard and the token guard answer on this request.
Future<Map<String, Object?>> report() async {
  final api = Auth.tokenGuard('api');
  return {
    'active': Auth.manager.guard().name,
    'web': await web().id(),
    'api': await api.id(),
    'token': (await api.currentAccessToken())?.name,
    'can *': await api.tokenCan('*'),
    'unnamed token': (await Auth.tokenGuard().currentAccessToken())?.name,
  };
}

/// A session cookie and a bearer token on one request (a first-party page
/// and an API client of one application): the session guard authenticates
/// without a token, the token guard with its own.
void main() {
  late Directory base;
  late Application app;
  late TestClient client;
  late Map<String, String> jar;
  late String bearer;

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_guard_tokens');
    app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': appKey,
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
          'AUTH_GUARD': 'web',
          'BCRYPT_ROUNDS': '4',
        })
        .withLogLevel(LogLevel.warning)
        .withSession(csrfExcept: const ['*'])
        .withMigrations(const [
          CreateUsers(),
          CreatePersonalAccessTokensTable(),
        ])
        .withAuth((auth) {
          final users = ModelUserProvider<User>(User.definition);
          auth.session<User>('web', users);
          auth.token<User>('api', users);
        })
        .withRouting(
          web: (router) => router.group((r) {
            r.post('/login', (request) async {
              final ok = await web().attempt({
                'email': 'ana@x.io',
                'password': 'secret',
              });
              return {'ok': ok};
            });
            r.get('/report', (_) => report());
            r.get('/behind-web', (_) => report()).middleware(['auth:web']);
            r.get('/behind-api', (_) => report()).middleware(['auth:api']);
            r.post('/web-logout', (_) async {
              final before = await report();
              await web().logout();
              return {'before': before, 'after': await report()};
            });
            // A token kept under the session guard's name (as a guard of the
            // application might), then a login of [id].
            r.post('/login/{id}', (request) async {
              final before = await web().id();
              AuthScope.state().setToken('web', 'web-key');
              final id = int.parse(request.param<String>('id'));
              await web().login((await User.definition.query().find(id))!);
              return {
                'before': before,
                'web token': AuthScope.state().tokenOf('web'),
                'report': await report(),
              };
            });
            r.post('/token-revoke', (_) async {
              final before = await report();
              final deleted = await Auth.tokenGuard('api').revokeCurrent();
              return {
                'before': before,
                'deleted': deleted,
                'after': await report(),
              };
            });
          }, middleware: const ['web']),
        )
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      final hash = await Hash.make('secret');
      await User.definition.query().create({
        'name': 'Ana',
        'email': 'ana@x.io',
        'password': hash,
      });
      final bo = await User.definition.query().create({
        'name': 'Bo',
        'email': 'bo@x.io',
        'password': hash,
      });
      bearer = (await Auth.issueToken(
        bo,
        'bo-cli',
        guard: 'api',
      )).plainTextToken;
    });
    client = TestClient(app);
    jar = {};
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  /// Keeps the session cookie between requests, as a browser.
  Map<String, String> headers({bool token = false}) => {
    'accept': 'application/json',
    if (token) 'authorization': 'Bearer $bearer',
    if (jar.isNotEmpty)
      'cookie': [
        for (final MapEntry(:key, :value) in jar.entries)
          '$key=${Uri.encodeComponent(value)}',
      ].join('; '),
  };

  T keep<T extends TestResponse>(T response) {
    for (final line in response.headers.all('set-cookie')) {
      final equals = line.indexOf('=');
      final name = line.substring(0, equals);
      final value = line.substring(equals + 1, line.indexOf(';'));
      if (name == 'XSRF-TOKEN') {
        continue;
      }
      if (value.isEmpty || value == 'deleted') {
        jar.remove(name);
      } else {
        jar[name] = Uri.decodeComponent(value);
      }
    }
    return response;
  }

  Future<void> login() async {
    final response = keep(await client.post('/login', headers: headers()));
    expect(response.jsonMap['ok'], isTrue);
  }

  Future<int> tokenRows() =>
      app.run(() => DB.table('personal_access_tokens').count());

  const guest = <String, Object?>{
    'active': 'web',
    'web': null,
    'api': null,
    'token': null,
    'can *': false,
    'unnamed token': null,
  };
  final session = {...guest, 'web': 1};
  final token = {
    ...guest,
    'api': 2,
    'token': 'bo-cli',
    'can *': true,
    'unnamed token': 'bo-cli',
  };
  final both = {...token, 'web': 1};

  test('nobody', () async {
    final response = await client.get('/report', headers: headers());
    expect(response.jsonMap, guest);
  });

  test('a session gives the token guard no token', () async {
    await login();
    final response = await client.get('/report', headers: headers());
    expect(response.jsonMap, session);
    expect(
      (await client.get('/behind-web', headers: headers())).jsonMap,
      session,
    );
    expect((await client.get('/behind-api', headers: headers())).status, 401);

    final revoke = await client.post('/token-revoke', headers: headers());
    expect(revoke.jsonMap, {'before': session, 'deleted': 0, 'after': session});
    expect(await tokenRows(), 1);
  });

  test('a token gives the session guard no user', () async {
    final response = await client.get('/report', headers: headers(token: true));
    expect(response.jsonMap, token);
    expect(
      (await client.get('/behind-api', headers: headers(token: true))).jsonMap,
      {...token, 'active': 'api'},
    );
    expect(
      (await client.get('/behind-web', headers: headers(token: true))).status,
      401,
    );
  });

  test('a session and a token: each guard answers for itself', () async {
    await login();
    for (final (path, active) in [
      ('/report', 'web'),
      ('/behind-web', 'web'),
      ('/behind-api', 'api'),
    ]) {
      final response = await client.get(path, headers: headers(token: true));
      expect(response.jsonMap, {...both, 'active': active}, reason: path);
    }
  });

  test('the session guard\'s logout keeps the token guard\'s token', () async {
    await login();
    final response = keep(
      await client.post('/web-logout', headers: headers(token: true)),
    );
    expect(response.jsonMap, {'before': both, 'after': token});
    expect(await tokenRows(), 1);
    expect(
      (await client.get('/report', headers: headers(token: true))).jsonMap,
      token,
    );
  });

  test(
    'a login of another user forgets the session guard\'s token only',
    () async {
      await login();
      final response = await client.post(
        '/login/2',
        headers: headers(token: true),
      );
      expect(response.jsonMap, {
        'before': 1,
        'web token': null,
        'report': {...both, 'web': 2},
      });
    },
  );

  test('a login of the same user keeps the session guard\'s token', () async {
    await login();
    final response = await client.post(
      '/login/1',
      headers: headers(token: true),
    );
    expect(response.jsonMap, {
      'before': 1,
      'web token': 'web-key',
      'report': both,
    });
  });

  test('revoking the token keeps the session', () async {
    await login();
    final response = await client.post(
      '/token-revoke',
      headers: headers(token: true),
    );
    expect(response.jsonMap, {'before': both, 'deleted': 1, 'after': session});
    expect(await tokenRows(), 0);
    expect(
      (await client.get('/report', headers: headers(token: true))).jsonMap,
      session,
    );
  });
}
