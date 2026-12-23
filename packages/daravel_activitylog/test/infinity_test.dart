import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_activitylog/daravel_activitylog.dart';
import 'package:test/test.dart';

final class Offer extends Model with LogsActivity {
  static final ModelDefinition<Offer> definition = ModelDefinition<Offer>(
    table: 'offers',
    factory: Offer.new,
    fillable: ['ends_at', 'parent_id'],
    timestamps: false,
    casts: {'ends_at': Cast.dateTime},
    relations: {
      'parent': () =>
          BelongsTo<Offer>(() => Offer.definition, foreignKey: 'parent_id'),
    },
    observers: [ActivityLogObserver<Offer>()],
  );

  @override
  ModelDefinition<Offer> get modelDefinition => definition;

  @override
  LogOptions get activitylogOptions =>
      LogOptions.defaults().logOnly(['ends_at', 'parent.ends_at']);
}

final class CreateOffers extends Migration {
  const CreateOffers();

  @override
  String get name => '2026_01_01_000000_create_offers';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('offers', (table) {
    table.id();
    table.unsignedBigInteger('parent_id').nullable();
    table.timestamp('ends_at').nullable();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('offers');
}

/// A date cast throws for PostgreSQL's `infinity`. The log is written after
/// the row, so it takes the text: the write must not fail then, nor go
/// unlogged. SQLite keeps the text as well.
void main() {
  test('a date that is infinity is logged as its text', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_infinity_');
    final app = Application.configure(basePath: dir.path)
        .withActivityLog()
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_LEVEL': 'error',
          'DB_DATABASE': '${dir.path}/app.sqlite',
        })
        .withMigrations(const [CreateOffers(), CreateActivityLogTable()])
        .withModels([Offer.definition])
        .create();
    addTearDown(() async {
      await app.shutdown();
      dir.deleteSync(recursive: true);
    });
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      final parent = await Offer.definition.query().create({
        'ends_at': '-infinity',
      });
      final offer = await Offer.definition.query().create({
        'ends_at': 'infinity',
        'parent_id': parent.getAttr<Object>('id'),
      });
      await offer.update({'ends_at': DateTime.utc(2026)});
      await offer.update({'ends_at': 'infinity'});
      await offer.delete();

      final logged = await Activity.query().orderBy('id').get();
      expect(
        [
          for (final activity in logged.skip(1))
            (
              activity.event,
              (activity.properties['old'] as Map?)?['ends_at'],
              (activity.properties['attributes'] as Map?)?['ends_at'],
            ),
        ],
        [
          ('created', null, 'infinity'),
          ('updated', 'infinity', '2026-01-01T00:00:00.000000Z'),
          ('updated', '2026-01-01T00:00:00.000000Z', 'infinity'),
          ('deleted', 'infinity', null),
        ],
      );
      expect(
        (logged[1].properties['attributes']! as Map)['parent.ends_at'],
        '-infinity',
      );
    });
  });
}
