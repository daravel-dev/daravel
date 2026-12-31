import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// The ids of attach(), sync() and toggle() with pivot columns of their own,
// as InteractsWithPivotTable::formatRecordsList reads them, and the pivot's
// timestamps in JSON.

final class _Member extends Model {
  static final ModelDefinition<_Member> definition = ModelDefinition<_Member>(
    table: 'pv_members',
    factory: _Member.new,
    guarded: [],
    timestamps: false,
    relations: {
      'roles': () => BelongsToMany<_Role>(
        () => _Role.definition,
        pivotTable: 'pv_member_role',
        foreignPivotKey: 'member_id',
        relatedPivotKey: 'role_id',
        withPivot: ['active', 'note'],
        withTimestamps: true,
      ),
    },
  );
  @override
  ModelDefinition<_Member> get modelDefinition => _Member.definition;
}

final class _Role extends Model {
  static final ModelDefinition<_Role> definition = ModelDefinition<_Role>(
    table: 'pv_roles',
    factory: _Role.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<_Role> get modelDefinition => _Role.definition;
}

const _tables = ['pv_members', 'pv_roles', 'pv_member_role'];

/// The suite, also run on MySQL and MariaDB
/// (`daravel_mysql/test/orm_matrix_test.dart`).
void pivotValueTests(DatabaseOpener open) {
  late DatabaseManager db;
  late _Member member;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, _tables);
    addTearDown(() async {
      for (final table in _tables.reversed) {
        await schema.dropIfExists(table);
      }
    });
    await schema.create('pv_members', (t) {
      t.id();
      t.string('name');
    });
    await schema.create('pv_roles', (t) {
      t.id();
      t.string('name');
    });
    await schema.create('pv_member_role', (t) {
      t.id();
      t.integer('member_id');
      t.integer('role_id');
      t.boolean('active').defaultTo(false);
      t.string('note').nullable();
      t.timestamps();
    });
    await db.table('pv_roles').insert([
      for (var id = 1; id <= 5; id++) {'id': id, 'name': 'r$id'},
    ]);
    member = await _Member.definition.query(db: db).create({'name': 'Ana'});
    Clock.fake(DateTime.utc(2026, 1, 2, 3, 4, 5));
    addTearDown(Clock.restore);
  });

  test(
    'two sync() at once that both detach a row: the later one holds',
    () async {
      for (final (first, second) in [
        ([2], [3]),
        ([2, 1], [3]),
        ([3], [1, 3]),
        (<int>[], [3]),
      ]) {
        await member.sync('roles', [1, 4]);
        final results = await Future.wait([
          member.sync('roles', first),
          member.sync('roles', second),
        ]);
        expect(
          await db.table('pv_member_role').orderBy('role_id').pluck('role_id'),
          anyOf(equals(second), equals([...first]..sort())),
          reason: '$first and $second',
        );
        if (first.contains(1) || second.contains(1)) {
          continue; // When one of them took row 1 too, nobody can tell.
        }
        expect(
          [for (final result in results) ...result['detached']!]
              .where((id) => id == 4),
          hasLength(1),
          reason: '$first and $second',
        );
      }
    },
  );

  /// The pivot rows in the order they were written.
  Future<List<String>> pivots() async => [
    for (final row in await db.table('pv_member_role').orderBy('id').get())
      '${row['role_id']}'
          '${row['active'] == true || row['active'] == 1 ? ' active' : ''}'
          '${row['note'] == null ? '' : ' ${row['note']}'}',
  ];

  test('sync() attaches each id with its own columns, and updates those of '
      'the ids that are attached', () async {
    expect(
      await member.sync('roles', {
        1: {'active': true},
        2: <String, Object?>{},
        3: {'note': 'x', 'active': true},
      }),
      {
        'attached': [1, 2, 3],
        'detached': <Object?>[],
        'updated': <Object?>[],
      },
    );
    expect(await pivots(), ['1 active', '2', '3 active x']);

    expect(
      await member.sync('roles', {
        4: {'note': 'new'},
        2: {'note': 'y'},
        1: <String, Object?>{},
      }),
      {
        'attached': [4],
        'detached': [3],
        'updated': [2],
      },
    );
    expect(await pivots(), ['1 active', '2 y', '4 new']);
  });

  test('syncWithoutDetaching() leaves the others', () async {
    await member.attach('roles', [1, 2]);
    expect(
      await member.syncWithoutDetaching('roles', {
        2: {'note': 'y'},
        3: {'note': 'z'},
      }),
      {
        'attached': [3],
        'detached': <Object?>[],
        'updated': [2],
      },
    );
    expect(await pivots(), ['1', '2 y', '3 z']);
  });

  test('toggle() attaches with the columns of the id', () async {
    await member.attach('roles', [1, 2]);
    expect(
      await member.toggle('roles', {
        2: {'note': 'y'},
        3: {'note': 'z'},
        4: null,
      }),
      {
        'attached': [3, 4],
        'detached': [2],
      },
    );
    expect(await pivots(), ['1', '3 z', '4']);
  });

  test('attach() too, with the columns given for all above them', () async {
    final roles = await _Role.definition.query(db: db).orderBy('id').get();
    await member.attach(
      'roles',
      {
        roles[0]: {'note': 'own'},
        2: {'active': false},
      },
      pivot: {'active': true},
    );
    expect(await pivots(), ['1 active own', '2 active']);
  });

  test('a map of anything else is refused with nothing written', () async {
    await member.attach('roles', [1]);
    for (final ids in <Object>[
      {1: 2},
      {
        2: {'note': 'y'},
        3: 'y',
      },
      {
        2: {3: 'y'},
      },
    ]) {
      await expectLater(member.sync('roles', ids), throwsArgumentError);
      await expectLater(member.toggle('roles', ids), throwsArgumentError);
      await expectLater(member.attach('roles', ids), throwsArgumentError);
    }
    expect(await pivots(), ['1']);
  });

  test('what fails on the way undoes it all', () async {
    await member.attach('roles', [1, 2]);
    await expectLater(
      member.sync('roles', {
        2: {'note': 'y'},
        3: {'missing': 1},
      }),
      throwsA(isA<QueryException>()),
    );
    expect(await pivots(), ['1', '2']);
  });

  test('the timestamps of a pivot are dates in JSON', () async {
    await member.attach('roles', {
      1: {'note': '2026-01-02 03:04:05'},
    });
    final role = (await member.relatedQuery<_Role>('roles').get()).single;
    final pivot = {
      'member_id': member.key,
      'role_id': 1,
      'active': anyOf(0, false),
      'note': '2026-01-02 03:04:05',
      'created_at': '2026-01-02T03:04:05.000000Z',
      'updated_at': '2026-01-02T03:04:05.000000Z',
    };
    final body = utf8.decode((Response.json(role).body as BytesBody).bytes);
    expect((jsonDecode(body) as Map<String, Object?>)['pivot'], pivot);
    // As a map holds it, for a resource that adds to it.
    expect(
      (jsonDecode(
        utf8.decode(
          (Response.json({...role.toJson(), 'a': 1}).body as BytesBody).bytes,
        ),
      ) as Map<String, Object?>)['pivot'],
      pivot,
    );
  });
}

void main() => forEachDatabase(pivotValueTests);
