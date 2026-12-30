import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'auth_test.dart' show CreateUsers, TestUser;

final class _Hidden extends Model with AuthenticatableModel {
  static final ModelDefinition<_Hidden> definition = ModelDefinition<_Hidden>(
    table: 'users',
    factory: _Hidden.new,
    globalScopes: [(ModelQuery<_Hidden> query) => query.where('name', 'Bo')],
  );

  @override
  ModelDefinition<_Hidden> get modelDefinition => _Hidden.definition;
}

/// `rehashPasswordIfRequired`: hashing takes a while, and the user may have
/// got another password when it is done.
void main() {
  late Application app;
  late TestUser user;
  late ModelUserProvider<TestUser> provider;
  late String replacement;
  final low = HashManager(const HashConfig(bcryptRounds: 4));
  final high = HashManager(const HashConfig(bcryptRounds: 5));

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMigrations(const [CreateUsers()])
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    provider = ModelUserProvider(TestUser.definition, hasher: high);
    replacement = await low.make('new');
    final old = await low.make('old');
    user = await app.run(() async {
      await App.make<Migrator>().run();
      return TestUser.definition.query().create({
        'name': 'Ana',
        'email': 'ana@x.io',
        'password': old,
      });
    });
  });

  Future<String?> stored() async =>
      (await TestUser.definition.query().find(user.authIdentifier))!
          .authPassword;

  test('stores the new hash', () async {
    await app.run(() async {
      await provider.rehashPasswordIfRequired(user, {'password': 'old'});
      expect(user.authPassword, startsWith(r'$2y$05$'));
      expect(await stored(), user.authPassword);
      expect(user.wasChanged('password'), isTrue);
      expect(user.isDirty(), isFalse);
    });
  });

  test('leaves a password that was stored meanwhile', () async {
    await app.run(() async {
      final rehash = provider.rehashPasswordIfRequired(user, {
        'password': 'old',
      });
      final other = await TestUser.definition.query().find(user.authIdentifier);
      await other!.forceFill({'password': replacement}).save();
      await rehash;
      expect(await stored(), replacement);
      expect(user.isDirty(), isFalse);
    });
  });

  test('leaves a password that was set on the same model meanwhile', () async {
    await app.run(() async {
      final rehash = provider.rehashPasswordIfRequired(user, {
        'password': 'old',
      });
      await user.forceFill({'password': replacement}).save();
      await rehash;
      expect(user.authPassword, replacement);
      expect(await stored(), replacement);
    });
  });

  test('leaves a password that is not saved yet', () async {
    await app.run(() async {
      final rehash = provider.rehashPasswordIfRequired(user, {
        'password': 'old',
      });
      user.forceFill({'password': replacement});
      await rehash;
      expect(user.authPassword, replacement);
      expect(user.isDirty('password'), isTrue);
      await user.save();
      expect(await stored(), replacement);
    });
  });

  test('stores it whatever the global scopes of the model leave out', () async {
    final hidden = ModelUserProvider<_Hidden>(_Hidden.definition, hasher: high);
    await app.run(() async {
      final user = (await _Hidden.definition
          .query()
          .withoutGlobalScopes()
          .first())!;
      await hidden.rehashPasswordIfRequired(user, {'password': 'old'});
      expect(await stored(), startsWith(r'$2y$05$'));
    });
  });

  for (final force in [false, true]) {
    test('of two at once both users hold the hash that is stored'
        '${force ? ', forced' : ''}', () async {
      await app.run(() async {
        final query = TestUser.definition.query();
        final again = (await query.find(user.authIdentifier))!;
        final old = user.authPassword;
        await Future.wait([
          for (final each in [user, again])
            provider.rehashPasswordIfRequired(each, {
              'password': 'old',
            }, force: force),
        ]);
        final now = await stored();
        expect(now, isNot(old));
        // A session made at the login holds what its user holds, and ends
        // when that is not what is stored.
        expect([user.authPassword, again.authPassword], [now, now]);
        expect([user.isDirty(), again.isDirty()], [false, false]);
      });
    });
  }

  test('does not take over the hash of another password', () async {
    await app.run(() async {
      final before = user.authPassword;
      final rehash = provider.rehashPasswordIfRequired(user, {
        'password': 'old',
      });
      final other = await TestUser.definition.query().find(user.authIdentifier);
      await other!.forceFill({'password': replacement}).save();
      await rehash;
      expect(user.authPassword, before);
    });
  });

  test('a user who is gone meanwhile stays gone', () async {
    await app.run(() async {
      final rehash = provider.rehashPasswordIfRequired(user, {
        'password': 'old',
      });
      await TestUser.definition.query().delete();
      await rehash;
      expect(await TestUser.definition.query().count(), 0);
    });
  });
}
