import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

final class Shelf extends Model {
  Shelf([this._of]);

  final ModelDefinition<Shelf>? _of;

  static final definition = ModelDefinition<Shelf>(
    table: 'plain_find_shelves',
    factory: Shelf.new,
    fillable: ['name', 'room_id'],
    timestamps: false,
    relations: {
      'room': () =>
          BelongsTo<Room>(() => Room.definition, foreignKey: 'room_id'),
    },
  );
  static final softDeleted = _like(softDeletes: true);
  static final scoped = _like(
    globalScopes: [(query) => query.where('name', '<>', 'b')],
  );

  /// Whether [switched] leaves out the rows without a room.
  static bool roomsOnly = false;
  static final switched = _like(
    globalScopes: [
      (query) => roomsOnly ? query.whereNotNull('room_id') : query,
    ],
  );
  static final named = _like(
    namedGlobalScopes: {'notB': (query) => query.where('name', '<>', 'b')},
  );

  static ModelDefinition<Shelf> _like({
    bool softDeletes = false,
    List<GlobalScopeFn<Shelf>> globalScopes = const [],
    Map<String, GlobalScopeFn<Shelf>> namedGlobalScopes = const {},
  }) {
    late final ModelDefinition<Shelf> definition;
    return definition = ModelDefinition<Shelf>(
      table: 'plain_find_shelves',
      factory: () => Shelf(definition),
      timestamps: false,
      softDeletes: softDeletes,
      globalScopes: globalScopes,
      namedGlobalScopes: namedGlobalScopes,
    );
  }

  @override
  ModelDefinition<Shelf> get modelDefinition => _of ?? definition;
}

final class Room extends Model {
  static final definition = ModelDefinition<Room>(
    table: 'plain_find_rooms',
    factory: Room.new,
    timestamps: false,
  );

  @override
  ModelDefinition<Room> get modelDefinition => definition;
}

/// `first()` of a query that asks for one key keeps its SQL: it must send
/// what the query builder compiles, which `limit(1).get()` still does.
void plainFindTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final release = await holdTables(db, [
      'plain_find_shelves',
      'plain_find_rooms',
    ]);
    addTearDown(release);
    final schema = SchemaBuilder(await db.connection());
    Future<void> drop() async {
      await schema.dropIfExists('plain_find_shelves');
      await schema.dropIfExists('plain_find_rooms');
    }

    await drop();
    addTearDown(drop);
    await schema.create('plain_find_rooms', (t) {
      t.id();
      t.string('name');
    });
    await schema.create('plain_find_shelves', (t) {
      t.id();
      t.string('name');
      t.integer('room_id').nullable();
      t.timestamp('deleted_at').nullable();
    });
    await db.table('plain_find_rooms').insert({'name': 'hall'});
    for (final name in ['a', 'b']) {
      await db.table('plain_find_shelves').insert({'name': name, 'room_id': 1});
    }
  });

  Future<List<(String, String)>> sent(Future<Object?> Function() run) async {
    final (_, queries) = await db.captureQueries(() async {
      try {
        await run();
      } catch (error) {
        // The same for both.
      }
    });
    return [for (final q in queries) (q.sql, '${q.bindings}')];
  }

  ModelQuery<Shelf> of(ModelDefinition<Shelf> definition) =>
      ModelQuery<Shelf>(definition, db: db);

  final changes = <String, ModelQuery<Shelf> Function(ModelQuery<Shelf> query)>{
    'nothing': (q) => q.whereKey(1),
    'a string': (q) => q.whereKey('2'),
    'the bare column': (q) => q.where('id', 2),
    'no row': (q) => q.whereKey(99),
    'null': (q) => q.whereKey(null),
    'a bool': (q) => q.whereKey(true),
    'a double': (q) => q.whereKey(1.0),
    'raw SQL': (q) => q.whereKey(RawExpression('1 + ?', [1])),
    'another column': (q) => q.where('name', 'b'),
    'another operator': (q) => q.where('plain_find_shelves.id', '>', 1),
    'two keys': (q) => q.whereKey(1).whereKey(2),
    'an or': (q) => q.whereKey(1).orWhere('name', 'b'),
    'an or first': (q) => q.orWhere('plain_find_shelves.id', 2),
    'columns': (q) => q.whereKey(1).select(['name']),
    'an order': (q) => q.whereKey(1).orderBy('name'),
    'an offset': (q) => q.whereKey(1).offset(1),
    'a lock': (q) => q.whereKey(1).lockForUpdate(),
    'distinct': (q) => q.whereKey(1)..builder.distinct(),
    'a join': (q) => q.whereKey(1)
      ..builder.join(
        'plain_find_rooms',
        'plain_find_rooms.id',
        '=',
        'plain_find_shelves.room_id',
      ),
    'a group': (q) => q.whereKey(1)
      ..builder.select(['plain_find_shelves.id'])
      ..builder.groupBy(['plain_find_shelves.id']),
    'a group alone': (q) => q.whereKey(1)..builder.groupBy(['name']),
    'a having': (q) => q.whereKey(1)..builder.having('name', '=', 'b'),
    'a subquery as the table': (q) => q
      ..builder.fromSub(
        db.table('plain_find_shelves').where('name', 'b'),
        'plain_find_shelves',
      )
      ..whereKey(1),
    'held to a row': (q) =>
        q.whereKey(1)..holdOnly(() => const BasicWhere('name', '=', 'b')),
    'a union': (q) =>
        q.whereKey(1)..builder.union(db.table('plain_find_shelves')),
    'another table': (q) => q.whereKey(1)..builder.from('plain_find_rooms'),
    'an alias': (q) => q
      ..builder.from('plain_find_shelves', alias: 's')
      ..whereKey(1),
    'an aggregate': (q) => q.whereKey(1).withCount(['room']),
    'an eager load': (q) => q.whereKey(1).with_('room'),
    'trashed too': (q) => q.whereKey(1).withTrashed(),
    'only trashed': (q) => q.whereKey(1).onlyTrashed(),
    'without trashed': (q) => q.whereKey(1).withoutTrashed(),
    'no scopes': (q) => q.whereKey(1).withoutGlobalScopes(),
    'no scope of that name': (q) => q.whereKey(1).withoutGlobalScope('notB'),
  };

  for (final MapEntry(key: kind, value: definition) in {
    'plain': () => Shelf.definition,
    'soft deletes': () => Shelf.softDeleted,
    'a global scope': () => Shelf.scoped,
    'a named scope': () => Shelf.named,
  }.entries) {
    test('first() sends what the query compiles to: $kind', () async {
      // Each twice: the first time may be the one that keeps the SQL.
      for (var run = 0; run < 2; run++) {
        for (final MapEntry(key: what, value: change) in changes.entries) {
          expect(
            await sent(() => change(of(definition())).first()),
            await sent(() => change(of(definition())).limit(1).get()),
            reason: '$kind, $what, run $run',
          );
        }
      }
    });
  }

  test('the SQL of a plain find is kept, for each kind of key', () async {
    Future<String> sql(Object key) async {
      final (_, queries) = await db.captureQueries(
        () => of(Shelf.softDeleted).find(key),
      );
      return queries.single.sql;
    }

    expect(await sql(1), same(await sql(2)));
    expect(await sql('1'), same(await sql('2')));
  });

  test('a scope is asked each time', () async {
    addTearDown(() => Shelf.roomsOnly = false);
    await db.table('plain_find_shelves').where('id', 1).update({
      'room_id': null,
    });
    for (final only in [false, true, false]) {
      Shelf.roomsOnly = only;
      expect(
        await of(Shelf.switched).find(1),
        only ? isNull : isNotNull,
        reason: 'roomsOnly: $only',
      );
    }
  });

  test('find gives the row, or null', () async {
    for (var i = 0; i < 3; i++) {
      expect(
        (await of(Shelf.definition).find(2))!.getAttr<String>('name'),
        'b',
      );
      expect((await of(Shelf.definition).find('1'))!['name'], 'a');
      expect(await of(Shelf.definition).find(99), isNull);
      expect(await of(Shelf.scoped).find(2), isNull);
      await expectLater(
        of(Shelf.definition).findOrFail(99),
        throwsA(isA<ModelNotFoundException>()),
      );
    }
    final trashed = (await of(Shelf.softDeleted).find(1))!;
    await trashed.delete();
    expect(await of(Shelf.softDeleted).find(1), isNull);
    expect(await of(Shelf.softDeleted).withTrashed().find(1), isNotNull);
  });

  test('a second find on one query asks for both keys, as before', () async {
    final query = of(Shelf.definition);
    expect(await query.find(1), isNotNull);
    expect(query.toSql(), contains('WHERE'));
    expect(await query.find(2), isNull);
  });

  test('what is asked of the query after the call is for the next', () async {
    await of(Shelf.definition).find(1);
    final query = of(Shelf.definition);
    final found = query.find(1);
    query.with_('room').where('name', 'none');
    expect((await found)!.relationLoaded('room'), isFalse);
    final loaded = await of(Shelf.definition).with_('room').find(1);
    expect(loaded!.relationLoaded('room'), isTrue);
  });

  test('it runs in the transaction it is called in', () async {
    await expectLater(
      db.transaction(() async {
        await db.table('plain_find_shelves').where('id', 1).update({
          'name': 'inside',
        });
        expect((await of(Shelf.definition).find(1))!['name'], 'inside');
        throw StateError('back');
      }),
      throwsStateError,
    );
    expect((await of(Shelf.definition).find(1))!['name'], 'a');
  });
}

void main() {
  forEachDatabase(plainFindTests);

  test('every field of QueryAst is looked at', () {
    final source = File('lib/src/database/query/query_ast.dart')
        .readAsStringSync();
    final all = source.substring(source.indexOf('final class QueryAst {'));
    final fields =
        RegExp(
          r'^  (?:final )?[\w<>]+\?? (\w+)(?: = [^;]+)?;$',
          multiLine: true,
        ).allMatches(all).map((m) => m[1]!).toSet()..removeAll([
          'table',
          // Nothing without a union.
          'firstOrders',
          'firstLimit',
          'firstOffset',
          // Of a write alone.
          'rowAddress',
          // Whose the [columns] are, where there are some.
          'isRelationsOwn',
        ]);
    expect(fields, hasLength(15), reason: '$fields');
    final getter = all.substring(
      all.indexOf('get onlyWhere'),
      all.indexOf('QueryAst clone()'),
    );
    for (final field in fields) {
      expect(getter, matches(RegExp('\\b$field\\b')));
    }
  });
}
