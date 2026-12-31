import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Member extends Model with AuthenticatableModel {
  static final ModelDefinition<_Member> definition = ModelDefinition<_Member>(
    table: 'members',
    factory: _Member.new,
    fillable: ['name'],
    observers: const [_Held()],
  );

  @override
  ModelDefinition<_Member> get modelDefinition => _Member.definition;
}

/// Waits for [until] before each save.
final class _Held extends ModelObserver<_Member> {
  const _Held();

  static Future<void> Function()? until;

  @override
  Future<bool> saving(_Member model) async {
    await until?.call();
    return true;
  }
}

final class _CreateMembers extends Migration {
  const _CreateMembers();

  @override
  String get name => '2026_01_01_000000_create_members';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('members', (t) {
    t.id();
    t.string('name');
    t.string('remember_token').nullable();
    t.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('members');
}

/// A new remember token is no change of the user: `updated_at` stays, as
/// Laravel's `EloquentUserProvider::updateRememberToken` leaves it.
void main() {
  test(
    'updateRememberToken leaves updated_at, and only that call does',
    () async {
      final app = Application.configure()
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          })
          .withMigrations(const [_CreateMembers()])
          .withLogLevel(LogLevel.emergency)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        await App.make<Migrator>().run();
        final provider = ModelUserProvider<_Member>(_Member.definition);
        final id = (await _Member.definition.query().create({'name': 'Ana'}))
            .key!;
        const before = '2020-01-02 03:04:05';
        await DB.table('members').update({'updated_at': before});
        Future<Object?> stamp() => DB.table('members').value('updated_at');
        final stored = await stamp();

        final ana = (await provider.retrieveById(id))!;
        await provider.updateRememberToken(ana, 'token');
        expect((await provider.retrieveByToken(id, 'token'))?.key, id);
        expect(await stamp(), stored);
        expect(ana.isDirty(), isFalse);

        await ana.forceFill({'name': 'Bo'}).save();
        expect(await stamp(), isNot(stored));

        // Another change of the same model, while the token's is held up.
        await DB.table('members').update({'updated_at': before});
        final eve = (await provider.retrieveById(id))!;
        final (reached, goOn) = (Completer<void>(), Completer<void>());
        addTearDown(() => _Held.until = null);
        _Held.until = () async {
          if (!reached.isCompleted) {
            reached.complete();
            await goOn.future;
          }
        };
        final login = provider.updateRememberToken(eve, 'other');
        await reached.future;
        await eve.forceFill({'name': 'Eve'}).save();
        goOn.complete();
        await login;
        expect(await stamp(), isNot(stored));
      });
    },
  );
}
