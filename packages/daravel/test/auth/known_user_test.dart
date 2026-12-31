import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Member extends Model with AuthenticatableModel {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'members',
    factory: Member.new,
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

final class CreateMembers extends Migration {
  const CreateMembers();

  @override
  String get name => '2026_01_01_000000_create_members';

  @override
  Future<void> up(SchemaBuilder schema) =>
      schema.create('members', (table) => table.id());

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('members');
}

/// A guard of an application, which answers in a way of its own: it has a new
/// user for each question, and lets nobody in once it is [closed].
final class _OwnGuard extends RequestGuard<Member> {
  _OwnGuard() : super(name: 'own');

  int asked = 0;
  bool closed = false;

  @override
  Future<Member?> resolveUser(Request request) async => Member();

  @override
  Future<Member?> user() async => Member()..setAttr('id', ++asked);

  @override
  Future<bool> check() async => !closed;
}

/// Somebody who may be authenticated, and is no [Member].
final class _Machine implements Authenticatable {
  const _Machine();

  @override
  Object get authIdentifier => 1;

  @override
  String get authIdentifierName => 'id';

  @override
  String? get authPassword => null;

  @override
  String get authPasswordName => 'password';

  @override
  String? get rememberToken => null;
}

/// Who `Auth.user()` says is there, once a guard has said it before.
void main() {
  late Application app;
  late _OwnGuard own;
  late String token;
  late DateTime now;

  Future<Object?> get(String path, {String? bearer}) async {
    final response = await app.handle(
      Request.fake(
        path: path,
        headers: {
          'accept': 'application/json',
          'authorization': 'Bearer ${bearer ?? token}',
        },
      ),
    );
    return response.status == 200 ? response.bodyText() : response.status;
  }

  setUp(() async {
    own = _OwnGuard();
    now = DateTime.utc(2027);
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'DB_DATABASE': ':memory:',
          'APP_KEY': Encrypter.generateKey(),
        })
        .withMigrations(const [
          CreateMembers(),
          CreatePersonalAccessTokensTable(),
        ])
        .withAuth((auth) {
          auth
            ..register(
              'token',
              TokenGuard<Member>(
                name: 'token',
                provider: ModelUserProvider<Member>(Member.definition),
                clock: () => now,
              ),
            )
            ..register('own', own);
        })
        .withRouting(
          web: (router) {
            Future<Object?> id() async =>
                (await Auth.user<Member>())?.authIdentifier;
            router
                .get('/own', (_) async => Response.text('${await id()}'))
                .middleware(['auth:own']);
            router
                .get('/known', (_) async {
                  final [one, other] = [
                    await Auth.user<Member>(),
                    await Auth.user<Member>(),
                  ];
                  final same = identical(one, other);
                  Auth.setUser(Member()..setAttr('id', 9));
                  final set = await id();
                  Auth.manager.forgetUser();
                  return Response.text('$same $set ${await id()}');
                })
                .middleware(['auth:token']);
            router.get('/who', (_) async => Response.text('${await id()}'));
          },
        )
        .create();
    await app.boot();
    token = await app.run(() async {
      await App.make<Migrator>().run();
      await DB.table('members').insert({'id': 1});
      return (await Auth.tokenGuard().issue(
        Member()..setAttr('id', 1),
        'phone',
      )).plainTextToken;
    });
  });
  tearDown(() => app.shutdown());

  test('a guard of an application is asked each time, its way', () async {
    expect(await get('/own'), '1');
    expect(await get('/own'), '2');
    own.closed = true;
    expect(await get('/own'), 401);
  });

  test('and so when it holds a user already', () async {
    await app.run(() async {
      own.setUser(Member()..setAttr('id', 9));
      for (final id in [1, 2]) {
        final user = await Auth.user<Member>(guard: 'own');
        expect(user!.authIdentifier, id);
      }
    });
  });

  test('a user of another kind is none of the guard', () async {
    await app.run(() async {
      // A guard around the one of the tokens, which goes by its name.
      ClosureGuard<Authenticatable>(
        name: 'token',
        resolver: (_) => null,
      ).setUser(const _Machine());
      expect(
        () => Auth.manager.guard('token').user(),
        throwsA(isA<TypeError>()),
      );
      expect(
        () => Auth.user<Authenticatable>(guard: 'token'),
        throwsA(isA<TypeError>()),
      );
    });
  });

  test('a user is known until another is set, or none', () async {
    expect(await get('/known'), 'true 9 1');
  });

  test('and to that request only', () async {
    expect(await get('/who'), '1');
    expect(await get('/who', bearer: '1|wrong'), 'null');
    expect(await get('/who'), '1');
    await app.run(() => DB.table('members').where('id', 1).delete());
    expect(await get('/who'), 'null');
    expect(await get('/known'), 401);
  });

  test('a use is written once a minute', () async {
    Future<Object?> used() => app.run(() async {
      final row = await DB.table('personal_access_tokens').first();
      return parseDbDateTime(row!['last_used_at']);
    });
    expect(await used(), isNull);
    final first = now;
    await get('/who');
    expect(await used(), first);
    now = now.add(const Duration(seconds: 59));
    await get('/who');
    expect(await used(), first);
    now = now.add(const Duration(seconds: 1));
    await get('/who');
    expect(await used(), now);
  });
}
