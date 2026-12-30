import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class Member extends Model with AuthenticatableModel {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'members',
    factory: Member.new,
    keyType: KeyType.string,
    timestamps: false,
    fillable: ['id', 'password'],
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

final class CreateMembers extends Migration {
  const CreateMembers();

  @override
  String get name => '2026_01_01_000000_create_members';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('members', (t) {
    t.string('id').primary();
    t.string('password');
    t.string('remember_token').nullable();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('members');
}

/// The remember cookie of users whose key is a text, some of which read as a
/// number.
void main() {
  test('a remember cookie is that of the user it was made for', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
        })
        .withLogLevel(LogLevel.emergency)
        .withSession(csrfExcept: const ['*'])
        .withMigrations(const [CreateMembers()])
        .withAuth(
          (auth) => auth.session<Member>(
            'web',
            ModelUserProvider<Member>(Member.definition),
          ),
        )
        .withRouting(
          web: (router) => router.group((r) {
            r.post('/login/{id}', (request) async {
              final guard =
                  App.make<AuthManager>().guard('web') as SessionGuard<Member>;
              final id = request.param<String>('id');
              final member = await Member.definition.query().find(id);
              await guard.login(member!, remember: true);
              return {'id': await guard.id()};
            });
            r.get('/me', (_) async => {'id': await Auth.id(guard: 'web')});
          }, middleware: const ['web']),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    const ids = ['7', '0007', '0x7', '7abc', 'ana'];
    await app.run(() async {
      await App.make<Migrator>().run();
      for (final id in ids) {
        await Member.definition.query().create({'id': id, 'password': 'p$id'});
      }
    });
    final client = TestClient(app);
    for (final id in ids) {
      final login = await client.post('/login/$id');
      expect(login.jsonMap, {'id': id});
      final remember = login.headers
          .all('set-cookie')
          .singleWhere((line) => line.startsWith('remember_web_'));
      final me = await client.get(
        '/me',
        headers: {'cookie': remember.substring(0, remember.indexOf(';'))},
      );
      expect(me.jsonMap, {'id': id});
    }
  });
}
