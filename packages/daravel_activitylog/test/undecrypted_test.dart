import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_activitylog/daravel_activitylog.dart';
import 'package:test/test.dart';

final class Patient extends Model with LogsActivity {
  static final ModelDefinition<Patient> definition = ModelDefinition<Patient>(
    table: 'patients',
    factory: Patient.new,
    fillable: ['card', 'pin', 'prefs'],
    timestamps: false,
    casts: {
      'card': Cast.encrypted,
      'pin': Cast.encrypted,
      'prefs': Cast.encryptedJson,
    },
    observers: [ActivityLogObserver<Patient>()],
  );

  @override
  ModelDefinition<Patient> get modelDefinition => definition;

  @override
  LogOptions get activitylogOptions =>
      LogOptions.defaults().logOnly(['card', 'pin', 'prefs->city']);
}

final class CreatePatients extends Migration {
  const CreatePatients();

  @override
  String get name => '2026_01_01_000000_create_patients';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('patients', (table) {
    table.id();
    table.text('card').nullable();
    table.text('pin').nullable();
    table.text('prefs').nullable();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('patients');
}

/// Reading an encrypted attribute of another key throws. The log reads every
/// logged attribute at each write, so it takes the stored text then: a value
/// that is lost can be replaced, and its row deleted.
void main() {
  test('a value that cannot be decrypted is logged as stored', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_undecrypted_');
    final app = Application.configure(basePath: dir.path)
        .withActivityLog()
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:${base64.encode(List.filled(32, 7))}',
          'LOG_LEVEL': 'error',
          'DB_DATABASE': '${dir.path}/app.sqlite',
        })
        .withMigrations(const [CreatePatients(), CreateActivityLogTable()])
        .withModels([Patient.definition])
        .create();
    await app.boot();
    try {
      await app.run(() async {
        await app.container.make<Migrator>().run();
        final id = await DB.table('patients').insertGetId({
          'card': 'lost 1',
          'pin': 'lost 2',
          'prefs': 'lost 3',
        });
        Future<Map<String, Object?>> last() async {
          final logged = await Activity.query().orderByDesc('id').firstOrFail();
          return logged.properties;
        }

        final patient = await Patient.definition.query().findOrFail(id!);
        await patient.update({'card': '4111'});
        expect((await patient.fresh())!['card'], '4111');
        expect(await last(), {
          'attributes': {
            'card': '4111',
            'pin': 'lost 2',
            'prefs': {'city': null},
          },
          'old': {
            'card': 'lost 1',
            'pin': 'lost 2',
            'prefs': {'city': null},
          },
        });
        await patient.delete();
        expect(await DB.table('patients').count(), 0);
        expect(((await last())['old']! as Map)['pin'], 'lost 2');
      });
    } finally {
      await app.shutdown();
      dir.deleteSync(recursive: true);
    }
  });
}
