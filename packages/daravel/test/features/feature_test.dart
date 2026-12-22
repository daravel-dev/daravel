import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

final class Member extends Model with AuthenticatableModel {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'members',
    factory: Member.new,
  );
  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;

  static Member withId(int id) => Member()..setAttr('id', id);
}

void main() {
  group('array store', () {
    late FeatureManager features;
    late int calls;
    Object? user;

    setUp(() {
      calls = 0;
      user = null;
      features =
          FeatureManager(ArrayFeatureStore(), defaultScope: () async => user)
            ..define('beta', (scope) {
              calls++;
              return scope is Member && (scope.key! as int).isEven;
            })
            ..define('checkout', (scope) => scope == null ? 'classic' : 'v2');
    });

    test('resolves once per scope and stores the value', () async {
      user = Member.withId(2);
      expect(await features.active('beta'), isTrue);
      expect(await features.active('beta'), isTrue);
      expect(calls, 1);
      expect(await features.forScope(Member.withId(3)).active('beta'), isFalse);
      expect(calls, 2);
      expect(
        await features.forScope(Member.withId(3)).inactive('beta'),
        isTrue,
      );
      expect(calls, 2);
    });

    test(
      'rich values are active unless false; unknown features are off',
      () async {
        expect(await features.value('checkout'), 'classic');
        expect(await features.active('checkout'), isTrue);
        user = Member.withId(1);
        expect(await features.value('checkout'), 'v2');
        expect(await features.active('nope'), isFalse);
        expect(await features.store.get('nope', '__laravel_null'), (
          found: false,
          value: null,
        ), reason: 'unknown features are not stored');
        expect(await features.allAreActive(['checkout', 'nope']), isFalse);
        expect(await features.someAreActive(['checkout', 'nope']), isTrue);
      },
    );

    test('activate, deactivate, forget, for everyone and purge', () async {
      final member = Member.withId(5);
      final scoped = features.forScope(member);
      expect(await scoped.active('beta'), isFalse);
      await scoped.activate('beta');
      expect(await scoped.active('beta'), isTrue);
      await scoped.deactivate('beta');
      expect(await scoped.active('beta'), isFalse);
      await scoped.activate('beta', 'canary');
      expect(await scoped.value('beta'), 'canary');
      await scoped.forget('beta');
      expect(await scoped.value('beta'), isFalse, reason: 'resolved again');

      await features.forScope(Member.withId(2)).active('beta');
      await features.activateForEveryone('beta');
      expect(await scoped.active('beta'), isTrue);
      expect(await features.forScope(Member.withId(2)).active('beta'), isTrue);
      await features.deactivateForEveryone('beta');
      expect(await scoped.active('beta'), isFalse);

      await features.purge(['beta']);
      calls = 0;
      await scoped.active('beta');
      expect(calls, 1, reason: 'purged values resolve again');
    });

    test('scopes serialize as Pennant serializes them', () {
      expect(features.serializeScope(null), '__laravel_null');
      expect(features.serializeScope('team-7'), 'team-7');
      expect(features.serializeScope(7), '7');
      expect(features.serializeScope(1.5), '1.5');
      expect(features.serializeScope(Member.withId(9)), r'App\Models\Member|9');
      expect(() => features.serializeScope(Object()), throwsStateError);
    });
  });

  forEachDatabase(featureDatabaseTests);

  group('in an application', () {
    late Application app;

    setUp(() async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withRouting(
            api: (router) {
              router.get('/beta', (_) => {'ok': true}).middleware(const [
                'feature:beta',
              ]);
              router.get('/both', (_) => {'ok': true}).middleware(const [
                'feature:beta,checkout',
              ]);
            },
          )
          .create();
      await app.boot();
      app.container.make<FeatureManager>()
        ..define('beta', (_) => false)
        ..define('checkout', (_) => true);
    });
    tearDown(() => app.shutdown());

    test(
      'the feature middleware answers 400 unless every feature is on',
      () async {
        final client = TestClient(app);
        final off = await client.get('/api/beta');
        off.assertStatus(400);
        expect(jsonDecode(off.body), {'message': ''});
        (await client.get('/api/both')).assertStatus(400);

        await app.run(() => Feature.activateForEveryone('beta'));
        await app.run(() => Feature.forScope(null).activate('beta'));
        (await client.get('/api/beta')).assertOk();
        (await client.get('/api/both')).assertOk();
      },
    );

    test('testing uses the array store; the facade works in a scope', () async {
      expect(
        app.container.make<FeatureManager>().store,
        isA<ArrayFeatureStore>(),
      );
      await app.run(() async {
        expect(await Feature.active('checkout'), isTrue);
        expect(await Feature.inactive('beta'), isTrue);
      });
    });
  });

  group('while the user cannot be read', () {
    late Application app;
    late TestClient client;
    Object? outage;

    setUp(() async {
      outage = null;
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withAuth(
            (auth) => auth.register(
              'token',
              ClosureGuard<Member>(
                name: 'token',
                resolver: (request) {
                  if (request.bearerToken() == null) {
                    return null;
                  }
                  if (outage case final error?) {
                    throw error;
                  }
                  return Member.withId(7);
                },
              ),
            ),
          )
          .withLogLevel(LogLevel.emergency)
          .withRouting(
            apiPrefix: '',
            api: (router) {
              router.get(
                '/flag',
                (_) async => {'on': await Feature.active('new-checkout')},
              );
              router.post('/opt-in', (_) async {
                await Feature.activate('new-checkout');
                return {'ok': true};
              });
              router.post('/opt-out', (_) async {
                await Feature.deactivate('new-checkout');
                return {'ok': true};
              });
              router.post('/forget', (_) async {
                await Feature.forget('new-checkout');
                return {'ok': true};
              });
              router.get('/behind', (_) => {'ok': true}).middleware(const [
                'feature:new-checkout',
              ]);
            },
          )
          .create();
      await app.boot();
      app.container.make<FeatureManager>().define('new-checkout', (_) => false);
      client = TestClient(app);
    });
    tearDown(() => app.shutdown());

    Future<Object?> guestFlag() =>
        app.run(() => Feature.forScope(null).value('new-checkout'));

    test('activate answers 503 and leaves the flag of the guests', () async {
      expect(await guestFlag(), isFalse);
      outage = const ServiceUnavailableHttpException();
      final user = client.withToken('7');
      (await user.post('/opt-in')).assertStatus(503);
      expect(await guestFlag(), isFalse);

      await app.run(() => Feature.forScope(null).activate('new-checkout'));
      (await user.post('/opt-out')).assertStatus(503);
      (await user.post('/forget')).assertStatus(503);
      expect(await guestFlag(), isTrue);
    });

    test('nor is the flag read for a guest', () async {
      await app.run(() => Feature.forScope(null).activate('new-checkout'));
      outage = const ServiceUnavailableHttpException();
      final user = client.withToken('7');
      (await user.get('/flag')).assertStatus(503);
      (await user.get('/behind')).assertStatus(503);
    });

    test('any error of the guard is an outage, a StateError too', () async {
      for (final error in [
        StateError('PostgreSQL connection [main] is not open'),
        const SocketException('refused'),
      ]) {
        outage = error;
        final user = client.withToken('7');
        (await user.post('/opt-in')).assertStatus(500);
        expect(await guestFlag(), isFalse);
      }
    });

    test('no guard, no request or no application is no user', () async {
      Future<Object?> flag() =>
          app.container.make<FeatureManager>().value('new-checkout');
      await app.run(() => Feature.forScope(null).activate('new-checkout'));
      outage = const ServiceUnavailableHttpException();
      expect(await app.run(flag), isTrue, reason: 'a job or a command');
      expect(await flag(), isTrue, reason: 'no scope');
      app.container.make<AuthManager>().shouldUse('none');
      (await client.withToken('7').get('/flag')).assertOk();
      await app.shutdown();
      expect(await FeatureManager(ArrayFeatureStore()).value('x'), isFalse);
    });

    test('a guest is still a guest', () async {
      outage = const ServiceUnavailableHttpException();
      final flag = await client.get('/flag');
      flag.assertOk();
      expect(jsonDecode(flag.body), {'on': false});
    });
  });
}

/// The database store, also run on MySQL and MariaDB by
/// `daravel_mysql/test/orm_matrix_test.dart`.
void featureDatabaseTests(DatabaseOpener open) {
  late DatabaseManager db;
  late FeatureManager features;

  setUp(() async {
    db = open();
    await db.statement('DROP TABLE IF EXISTS features');
    await const CreateFeaturesTable().up(SchemaBuilder(await db.executor()));
    features =
        FeatureManager(DatabaseFeatureStore(db), defaultScope: () async => null)
          ..define('beta', (scope) => scope is Member)
          ..define('checkout', (_) => 'v2');
  });
  tearDown(() async {
    await db.statement('DROP TABLE IF EXISTS features');
    await db.closeAll();
  });

  test("stores values in Pennant's features table", () async {
    expect(await features.active('beta'), isFalse);
    expect(await features.forScope(Member.withId(1)).active('beta'), isTrue);
    expect(await features.value('checkout'), 'v2');
    final rows = await db
        .table('features')
        .select(const ['name', 'scope', 'value'])
        .orderBy('id')
        .get();
    expect(rows, [
      {'name': 'beta', 'scope': '__laravel_null', 'value': 'false'},
      {'name': 'beta', 'scope': r'App\Models\Member|1', 'value': 'true'},
      {'name': 'checkout', 'scope': '__laravel_null', 'value': '"v2"'},
    ]);
  });

  test('reads values a Laravel application stored', () async {
    await db.table('features').insert({
      'name': 'beta',
      'scope': r'App\Models\Member|4',
      'value': '"from-laravel"',
      'created_at': '2026-10-25 00:00:00',
      'updated_at': '2026-10-25 00:00:00',
    });
    expect(
      await features.forScope(Member.withId(4)).value('beta'),
      'from-laravel',
    );
  });

  test('activate upserts; for everyone updates every scope', () async {
    final scoped = features.forScope(Member.withId(2));
    await scoped.activate('beta', 'v3');
    await scoped.activate('beta', 'v4');
    expect(await db.table('features').count(), 1);
    expect(await scoped.value('beta'), 'v4');
    await features.active('beta');
    await features.deactivateForEveryone('beta');
    expect(
      ((await db.table('features').pluck('value')) as List<Object?>).toSet(),
      {'false'},
    );
    await features.purge();
    expect(await db.table('features').count(), 0);
  });
}
