import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_activitylog/daravel_activitylog.dart';
import 'package:test/test.dart';

final class User extends Model {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name'],
    timestamps: false,
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}

/// The same table and morph class in another application.
final class Member extends Model {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'users',
    factory: Member.new,
    fillable: ['name'],
    timestamps: false,
    morphClass: _user,
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

const _user = r'App\Models\User';

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('activitylog_models_');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Future<Object?> causerOf(List<ModelDefinition<Model>> models) async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
        })
        .withActivityLog()
        .withMigrations(const [CreateActivityLogTable()])
        .withModels(models)
        .create();
    await app.boot();
    try {
      return await app.run(() async {
        await App.make<Migrator>().run();
        await Schema.create('users', (table) {
          table.id();
          table.string('name');
        });
        await DB.table('users').insert({'name': 'Rina'});
        await DB.table('activity_log').insert({
          'description': 'hello',
          'causer_type': _user,
          'causer_id': 1,
          'properties': '[]',
        });
        final found = await Activity.query().with_('causer').get();
        return found.single.related<Model?>('causer');
      });
    } finally {
      await app.shutdown();
    }
  }

  test('with_ loads the causer as the model of the application that asks, '
      'one after another in an isolate', () async {
    expect(await causerOf([User.definition]), isA<User>());
    expect(await causerOf([Member.definition]), isA<Member>());
  });

  test('an application without models leaves none for the next', () async {
    await expectLater(causerOf(const []), throwsA(anything));
    expect(await causerOf([Member.definition]), isA<Member>());
  });
}
