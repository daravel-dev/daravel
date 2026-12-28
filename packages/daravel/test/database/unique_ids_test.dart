import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Laravel's `uniqueIds()` of `HasUuids` and `HasUlids`: columns besides the
/// key that a new row gets an id in.
final class Parcel extends Model {
  static final ModelDefinition<Parcel> definition = ModelDefinition<Parcel>(
    table: 'uid_parcels',
    factory: Parcel.new,
    timestamps: false,
    fillable: ['name', 'depot_id'],
    uniqueIds: {'public_id': .uuid, 'tracking': .ulid},
    observers: const [_Watcher()],
  );

  @override
  ModelDefinition<Parcel> get modelDefinition => definition;
}

/// Keeps what a `creating` observer saw last.
final class _Watcher extends ModelObserver<Parcel> {
  const _Watcher();

  static Object? seen;

  @override
  bool? creating(Parcel model) {
    seen = model['public_id'];
    return null;
  }
}

/// A key that the application makes, of either type.
final class Ticket extends Model {
  Ticket(this.type);

  static final ModelDefinition<Ticket> uuids = _of(.uuid);
  static final ModelDefinition<Ticket> ulids = _of(.ulid);

  static ModelDefinition<Ticket> _of(KeyType type) => ModelDefinition<Ticket>(
    table: 'uid_tickets',
    factory: () => Ticket(type),
    timestamps: false,
    fillable: ['name'],
    keyType: type,
    observers: const [_TicketWatcher()],
  );

  final KeyType type;

  @override
  ModelDefinition<Ticket> get modelDefinition => type == .uuid ? uuids : ulids;
}

final class _TicketWatcher extends ModelObserver<Ticket> {
  const _TicketWatcher();

  static Object? seen;

  @override
  bool? creating(Ticket model) {
    seen = model.key;
    if (model['name'] == 'taken away') {
      model['id'] = null;
    }
    return model['name'] != 'refused';
  }
}

final class Depot extends Model {
  static final ModelDefinition<Depot> definition = ModelDefinition<Depot>(
    table: 'uid_depots',
    factory: Depot.new,
    timestamps: false,
    fillable: ['name'],
    relations: {
      'parcels': () =>
          HasMany<Parcel>(() => Parcel.definition, foreignKey: 'depot_id'),
    },
  );

  @override
  ModelDefinition<Depot> get modelDefinition => definition;

  HasMany<Parcel> get parcels =>
      modelDefinition.requireRelation('parcels') as HasMany<Parcel>;
}

void main() {
  forEachDatabase((open) {
    late DatabaseManager db;

    setUp(() async {
      db = open();
      final schema = await freshSchema(db, [
        'uid_parcels',
        'uid_depots',
        'uid_tickets',
      ]);
      await schema.create('uid_tickets', (t) {
        t.string('id').primary();
        t.string('name').nullable();
      });
      await schema.create('uid_depots', (t) {
        t.id();
        t.string('name').nullable();
      });
      await schema.create('uid_parcels', (t) {
        t.id();
        t.string('name').nullable();
        t.integer('depot_id').nullable();
        t.string('public_id').unique();
        t.string('tracking').unique();
      });
    });
    tearDown(() => db.closeAll());

    ModelQuery<Parcel> query() => Parcel.definition.query(db: db);

    /// The ids of [parcel], which are those of its row.
    Future<(String, String)> ids(Parcel parcel) async {
      final row = await db.table('uid_parcels').where('id', parcel.key).first();
      final (public, tracking) = (parcel['public_id'], parcel['tracking']);
      expect((row!['public_id'], row['tracking']), (public, tracking));
      expect(Str.isUuid('$public'), isTrue, reason: '$public');
      expect(Str.isUlid('$tracking'), isTrue, reason: '$tracking');
      return ('$public', '$tracking');
    }

    test('save and create give them, and the key stays a number', () async {
      final saved = Parcel()..attachDatabase(db);
      saved['name'] = 'a';
      await saved.save();
      expect(saved.key, isA<int>());
      final first = await ids(saved);
      final second = await ids(await query().create({'name': 'b'}));
      expect(first.$1, isNot(second.$1));
      expect(first.$2, isNot(second.$2));
    });

    test('an update leaves them, and one that is set is kept', () async {
      final parcel = Parcel()..attachDatabase(db);
      parcel['public_id'] = '0190b2f4-6b0a-7cc3-98c4-dc0c0c07398f';
      // Laravel's `empty()`: an empty text is none.
      parcel['tracking'] = '';
      await parcel.save();
      final before = await ids(parcel);
      expect(before.$1, '0190b2f4-6b0a-7cc3-98c4-dc0c0c07398f');
      parcel['name'] = 'renamed';
      await parcel.save();
      expect(await ids(parcel), before);
    });

    test('firstOrCreate, updateOrCreate and createOrFirst', () async {
      final made = await query().firstOrCreate({'name': 'a'});
      final before = await ids(made);
      expect(await ids(await query().firstOrCreate({'name': 'a'})), before);
      final updated = await query().updateOrCreate(
        {'name': 'a'},
        {'depot_id': 3},
      );
      expect(await ids(updated), before);
      await ids(await query().updateOrCreate({'name': 'b'}, {}));
      await ids(await query().createOrFirst({'name': 'c'}));
      expect(await query().count(), 3);
    });

    test('a relation and a factory', () async {
      final depot = await Depot.definition.query(db: db).create({'name': 'd'});
      await ids(await depot.parcels.create(depot, db, {'name': 'a'}));
      final factory = ModelFactory<Parcel>(
        Parcel.definition,
        (faker) => {'name': 'f'},
        db: db,
      );
      for (final parcel in await factory.count(3).createMany()) {
        await ids(parcel);
      }
      expect(await query().count(), 4);
    });

    test('a creating observer sees them, as in Laravel', () async {
      _Watcher.seen = null;
      final parcel = await query().create({'name': 'a'});
      expect(_Watcher.seen, isNotNull);
      expect(_Watcher.seen, parcel['public_id']);
    });

    test('it sees the key too, and what it leaves is written', () async {
      for (final definition in [Ticket.uuids, Ticket.ulids]) {
        final ticket = await definition.query(db: db).create({'name': 'a'});
        expect(_TicketWatcher.seen, isNotNull);
        expect(ticket.key, _TicketWatcher.seen);
        expect((await ticket.fresh())!['name'], 'a');

        final set = definition.factory()
          ..attachDatabase(db)
          ..forceFill({'id': 'own-${definition.keyType.name}'});
        await set.save();
        expect(_TicketWatcher.seen, 'own-${definition.keyType.name}');

        final again = await definition.query(db: db).create({
          'name': 'taken away',
        });
        expect(again.key, isNotNull);
        expect(again.key, isNot(_TicketWatcher.seen));
      }
      expect(await db.table('uid_tickets').count(), 6);
      final refused = Ticket(.ulid)
        ..attachDatabase(db)
        ..fill({'name': 'refused'});
      expect(await refused.save(), isFalse);
      expect(await db.table('uid_tickets').count(), 6);
    });

    test('a ULID is written in lower case, as HasUlids does', () async {
      final parcel = await Parcel.definition.query(db: db).create({
        'name': 'a',
      });
      final ticket = await Ticket.ulids.query(db: db).create({'name': 'a'});
      for (final id in ['${parcel['tracking']}', '${ticket.key}']) {
        expect(id, id.toLowerCase());
        expect(Str.isUlid(id), isTrue);
      }
    });

    test('replicate leaves them out, and the copy gets its own', () async {
      final parcel = await query().create({'name': 'a'});
      final copy = parcel.replicate() as Parcel;
      expect(copy.hasAttribute('public_id'), isFalse);
      expect(copy.hasAttribute('tracking'), isFalse);
      expect(copy['name'], 'a');
      await copy.save();
      expect((await ids(copy)).$1, isNot((await ids(parcel)).$1));
    });
  });

  test('a definition refuses what is no such id', () {
    ModelDefinition<Parcel> define(Map<String, KeyType> uniqueIds) =>
        ModelDefinition<Parcel>(
          table: 'p',
          factory: Parcel.new,
          uniqueIds: uniqueIds,
        );
    expect(() => define({'public_id': .string}), throwsArgumentError);
    // The key has `keyType`.
    expect(() => define({'id': .uuid}), throwsArgumentError);
  });
}
