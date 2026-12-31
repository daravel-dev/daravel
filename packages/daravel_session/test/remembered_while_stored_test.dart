import 'dart:convert';

import 'package:crypto/crypto.dart' hide Hash;
import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// The browser has a remember cookie, its page asks for no user, and the
/// session handler is the one that asks, while the session is being stored.
void main() {
  late Application app;
  final jar = <String, String>{};
  final recaller =
      'remember_web_${sha1.convert(utf8.encode(r'Illuminate\Auth\SessionGuard'))}';
  const cookie = 'my_app_session';

  setUp(() async {
    jar.clear();
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'My App',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'database',
          'BCRYPT_ROUNDS': '4',
          'AUTH_GUARD': 'web',
        })
        .withLogLevel(LogLevel.emergency)
        .withSession(csrfExcept: const ['*'])
        .withMigrations(const [CreateSessionsTable(), _CreateUsers()])
        .withAuth(
          (auth) => auth
            ..session<_User>('web', ModelUserProvider<_User>(_User.definition))
            ..session<_User>(
              'admin',
              ModelUserProvider<_User>(_User.definition),
            ),
        )
        .withRouting(
          web: (router) => router
            ..get('/about', (request) {
              request.session.put('seen', 'about');
              return 'about';
            })
            ..get(
              '/seen',
              (request) => '${request.session.get<Object>('seen')}',
            )
            ..get('/me', (_) async => '${await Auth.guard('web').id()}')
            ..get('/admin-in', (_) async {
              await (Auth.guard('admin') as StatefulGuard<_User>).login(
                (await _User.definition.query().first())!,
              );
              return 'in';
            })
            ..get('/again', (request) async {
              await request.session.regenerate(destroy: true);
              return 'again';
            })
            ..get('/remember', (_) async {
              await (Auth.guard('web') as StatefulGuard<_User>).login(
                (await _User.definition.query().first())!,
                remember: true,
              );
              return 'in';
            }),
        )
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      await DB.table('users').insert({
        'name': 'Ana',
        'password': await Hash.make('secret'),
      });
    });
  });
  tearDown(() => app.shutdown());

  Future<(Response, String)> send(String path) async {
    final response = await app.handle(
      Request.fake(
        path: path,
        headers: {
          'cookie': [for (final e in jar.entries) '${e.key}=${e.value}']
              .join('; '),
        },
      ),
    );
    for (final line in response.headers.all('set-cookie')) {
      final pair = line.split(';').first;
      final at = pair.indexOf('=');
      jar[pair.substring(0, at)] = pair.substring(at + 1);
    }
    expect(response.status, 200);
    return (response, await response.bodyText());
  }

  Future<List<Map<String, Object?>>> rows() =>
      app.run(() => DB.table('sessions').get());
  List<String> names(Response r) => [
    for (final line in r.headers.all('set-cookie'))
      line.substring(0, line.indexOf('=')),
  ];

  test('a guest keeps what the session holds', () async {
    await send('/about');
    final guest = jar[cookie]!;
    jar.clear();
    await send('/remember');
    final remember = jar[recaller]!;
    await app.run(() => DB.table('sessions').where('user_id', 1).delete());
    jar
      ..clear()
      ..[cookie] = guest
      ..[recaller] = remember;
    final (response, _) = await send('/about');
    final now = await rows();
    printOnFailure('${now.map((r) => (r['id'], r['user_id'])).toList()}');
    expect(names(response), contains(cookie));
    expect(now.length, 1);
    expect((await send('/seen')).$2, 'about');
    expect((await send('/me')).$2, '1');
  });

  test('the cookie of a first visit names a session that is stored', () async {
    await send('/remember');
    jar.remove(cookie);
    await app.run(() => DB.table('sessions').delete());
    final (response, _) = await send('/about');
    final now = await rows();
    printOnFailure('${now.map((r) => (r['id'], r['user_id'])).toList()}');
    expect(names(response), contains(cookie));
    expect((await send('/seen')).$2, 'about');
    expect((await send('/me')).$2, '1');
  });

  test(
    'the sign-in of another guard goes with the session to its new id',
    () async {
      await send('/remember');
      final remember = jar[recaller]!;
      jar.clear();
      await send('/admin-in');
      jar[recaller] = remember;
      await send('/again');
      final now = await rows();
      printOnFailure('${now.map((r) => (r['id'], r['user_id'])).toList()}');
      final session = await app.run(() async {
        final clear = await Crypt.encrypter.decryptString(
          Uri.decodeComponent(jar[cookie]!),
        );
        return CookieValuePrefix.remove(clear);
      });
      final row = now.singleWhere((row) => row['id'] == session);
      expect(
        utf8.decode(base64.decode('${row['payload']}')),
        contains('login_admin_'),
      );
    },
  );
}

final class _CreateUsers extends Migration {
  const _CreateUsers();
  @override
  String get name => '2026_01_01_000000_create_users';
  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('name');
    table.string('password');
    table.rememberToken();
    table.timestamps();
  });
  @override
  Future<void> down(SchemaBuilder schema) => schema.drop('users');
}

final class _User extends Model with AuthenticatableModel {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
  );
  @override
  ModelDefinition<_User> get modelDefinition => definition;
}
