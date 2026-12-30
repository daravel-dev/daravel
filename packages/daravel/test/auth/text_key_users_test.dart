import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Member extends Model with AuthenticatableModel {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'members',
    factory: Member.new,
    keyType: KeyType.string,
    timestamps: false,
    fillable: ['id', 'name'],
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
    t.string('name');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('members');
}

/// Users whose key is a text, some of which read as a number.
void main() {
  // The two long ones are one number for SQLite, which keeps them as a double.
  const long = ['9223372036854775808', '9223372036854775809'];
  const ids = ['7', '0007', '+7', '0x7', '7abc', 'ana', 'null', ...long];
  late Application app;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
        })
        .withMigrations(const [
          CreateMembers(),
          CreatePersonalAccessTokensTable(),
        ])
        .withAuth((auth) {
          final members = ModelUserProvider<Member>(Member.definition);
          auth
            ..jwt<Member>('jwt', members)
            ..token<Member>('api', members);
        })
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await App.make<Migrator>().run();
      for (final id in ids) {
        await Member.definition.query().create({'id': id, 'name': 'n$id'});
      }
    });
  });

  test('the tokens are those of the user as they were asked for', () async {
    await app.run(() async {
      final guard = App.make<AuthManager>().guard('api') as TokenGuard<Member>;
      final ana = (await Member.definition.query().find('ana'))!;
      final abc = (await Member.definition.query().find('7abc'))!;
      await guard.issue(ana, 'of ana');
      await guard.issue(abc, 'of 7abc');

      final asked = guard.tokens(ana);
      ana.setAttr('id', '7abc');

      expect([for (final token in await asked) token.name], ['of ana']);
    });
  });

  test('a token is that of the user it was issued for', () async {
    for (final id in ids) {
      final token = await app.run(
        () async => Auth.issueJwt((await Member.definition.query().find(id))!),
      );
      final seen = await app.run(
        () => Container.current.runScoped('request', (scope) {
          scope.put<Request>(
            Request.fake(headers: {'authorization': 'Bearer $token'}),
          );
          return Auth.id(guard: 'jwt');
        }),
      );
      expect(seen, id);
    }
  });

  group('an API token', () {
    TokenGuard<Authenticatable> guard() => Auth.tokenGuard('api');
    Future<Member> member(String id) async =>
        (await Member.definition.query().find(id))!;

    Future<Object?> seen(String token) =>
        Container.current.runScoped('request', (scope) {
          scope.put<Request>(
            Request.fake(headers: {'authorization': 'Bearer $token'}),
          );
          return Auth.id(guard: 'api');
        });

    test('is refused to a user whose key its column would take for another '
        'one', () async {
      await app.run(() async {
        final other = await guard().issue(await member('7'), 'phone');
        for (final id in ['0007', '+7', ...long]) {
          final user = await member(id);
          await expectLater(
            guard().issue(user, 'phone'),
            throwsA(
              isA<ArgumentError>().having(
                (error) => '$error',
                'message',
                contains('personal_access_tokens.tokenable_id'),
              ),
            ),
          );
          expect(await guard().tokens(user), isEmpty);
          expect(await guard().revokeAll(user), 0);
          expect(await guard().revoke(user, other.accessToken.id), 0);
        }
        expect(await DB.table('personal_access_tokens').count(), 1);
        expect(await seen(other.plainTextToken), '7');
        expect(await guard().tokens(await member('7')), hasLength(1));
      });
    });

    test('is that of the user it was issued for', () async {
      await app.run(() async {
        await (await Schema.builder()).table(
          'personal_access_tokens',
          (table) => table.string('tokenable_id').change(),
        );
        for (final id in ids) {
          final user = await member(id);
          final token = await guard().issue(user, 'phone');
          expect(await seen(token.plainTextToken), id);
          expect(await guard().tokens(user), hasLength(1), reason: id);
        }
      });
    });
  });

  test('a user is found by the key as the model has it', () async {
    final provider = ModelUserProvider<Member>(Member.definition);
    await app.run(() async {
      for (final id in ids) {
        expect((await provider.retrieveById(id))?.authIdentifier, id);
      }
      // A number, from a caller that keeps none but those.
      expect((await provider.retrieveById(7))?.authIdentifier, '7');
      expect(await provider.retrieveById(8), isNull);
    });
  });
}
