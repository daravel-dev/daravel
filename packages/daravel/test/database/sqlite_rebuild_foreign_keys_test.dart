import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// A SQLite table rebuild drops the old table. With foreign keys on, that
/// `DROP TABLE` deletes every row first, and the `ON DELETE` actions of the
/// tables that reference it run: `CASCADE` deleted their rows and
/// `SET NULL` cleared their keys. `defer_foreign_keys` defers the checks,
/// not the actions. The rebuild now turns foreign keys off around itself,
/// as SQLite's ALTER TABLE page documents, and fails rather than lose rows
/// where it cannot (inside a transaction).
void main() {
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = sqliteInMemory();
    schema = SchemaBuilder(await db.executor());
    for (final sql in [
      'CREATE TABLE parents (id INTEGER PRIMARY KEY, a TEXT NOT NULL, '
          'b TEXT)',
      'CREATE TABLE kids_cascade (id INTEGER PRIMARY KEY, parent_id INTEGER '
          'REFERENCES parents (id) ON DELETE CASCADE)',
      'CREATE TABLE kids_null (id INTEGER PRIMARY KEY, parent_id INTEGER '
          'REFERENCES parents (id) ON DELETE SET NULL)',
    ]) {
      await db.statement(sql);
    }
    await db.table('parents').insert([
      {'id': 1, 'a': 'one', 'b': 'x'},
      {'id': 2, 'a': 'two', 'b': 'y'},
    ]);
    await db.table('kids_cascade').insert([
      {'id': 10, 'parent_id': 1},
      {'id': 11, 'parent_id': 2},
    ]);
    await db.table('kids_null').insert([
      {'id': 20, 'parent_id': 1},
      {'id': 21, 'parent_id': 2},
    ]);
  });
  tearDown(() => db.closeAll());

  Future<List<Map<String, Object?>>> rows(String table) =>
      db.table(table).orderBy('id').get();

  Future<Object?> foreignKeys() async =>
      (await db.select('PRAGMA foreign_keys')).single.values.single;

  Future<void> expectKidsKept() async {
    expect(await rows('kids_cascade'), [
      {'id': 10, 'parent_id': 1},
      {'id': 11, 'parent_id': 2},
    ]);
    expect(await rows('kids_null'), [
      {'id': 20, 'parent_id': 1},
      {'id': 21, 'parent_id': 2},
    ]);
  }

  final rebuilds = <String, void Function(Blueprint)>{
    'change()': (t) => t.string('a').nullable().change(),
    'a dropped column': (t) {
      t.dropColumn('b');
      t.string('c').nullable().unique();
    },
    'a renamed column': (t) {
      t.renameColumn('b', 'note');
      t.string('c').nullable().unique();
    },
  };

  group('outside a transaction', () {
    for (final MapEntry(key: name, value: define) in rebuilds.entries) {
      test('a rebuild through $name keeps the referencing rows', () async {
        expect(await foreignKeys(), 1);
        await schema.table('parents', define);
        await expectKidsKept();
        expect((await rows('parents')).map((r) => r['id']), [1, 2]);
        expect(await foreignKeys(), 1, reason: 'foreign keys are on again');
        expect(await db.select('PRAGMA foreign_key_check'), isEmpty);
      });
    }

    test('foreign keys that were off stay off', () async {
      await db.statement('PRAGMA foreign_keys = OFF');
      await schema.table('parents', rebuilds['change()']!);
      await expectKidsKept();
      expect(await foreignKeys(), 0);
    });

    // The connection is used again: without its foreign keys, every later
    // write on it would go unchecked.
    for (final (name, change) in [
      (
        'a rebuild',
        (SchemaBuilder s) => s.table('parents', rebuilds['change()']!),
      ),
      ('dropAllTables', (SchemaBuilder s) => s.dropAllTables()),
    ]) {
      test('$name cancelled after any of its statements leaves foreign keys '
          'on', () async {
        for (var after = 1; ; after++) {
          final token = CancellationToken();
          var ran = 0;
          final stop = db.listen((event) {
            if (++ran == after) {
              token.cancel('timeout');
            }
          });
          try {
            await token.run(
              // Made here: an executor from before does not tell the listener.
              () async => change(SchemaBuilder(await db.executor())),
            );
          } on OperationCancelledException {
            // As it should.
          }
          stop();
          expect(await foreignKeys(), 1, reason: 'cancelled after $after');
          if (!token.isCancelled) {
            expect(after, greaterThan(3));
            break;
          }
        }
      });
    }

    test('a migration outside a transaction that ran is recorded, and one '
        'undone is not, when cancelled at its last statement', () async {
      Future<Object?> cancelledAt(
        String sql,
        Future<Object?> Function(Migrator) run,
      ) async {
        final token = CancellationToken();
        final stop = db.listen((event) {
          if (event.sql.startsWith(sql)) {
            token.cancel('timeout');
          }
        });
        await token.run(() => run(Migrator(db, const [_CreateNote()])));
        stop();
        expect(token.isCancelled, isTrue);
        return db.table('migrations').pluck('migration');
      }

      expect(await cancelledAt('CREATE TABLE "note"', (m) => m.run()), [
        '2026_12_22_000000_create_note',
      ]);
      expect(
        await cancelledAt('DROP TABLE IF EXISTS "note"', (m) => m.rollback()),
        isEmpty,
      );
    });

    test(
      'a violation the rebuild makes fails it and changes nothing',
      () async {
        await db.statement(
          'CREATE TABLE kids_code (id INTEGER PRIMARY KEY, code TEXT '
          'REFERENCES parents (a))',
        );
        await db.statement('CREATE UNIQUE INDEX parents_a ON parents (a)');
        await db.table('kids_code').insert({'id': 30, 'code': 'one'});
        // The rebuilt table loses the unique index of the key kids_code
        // references, which SQLite reports as a foreign key mismatch.
        await expectLater(
          schema.table('parents', (t) {
            t.dropIndex('parents_a');
            t.string('c').nullable().unique();
          }),
          throwsA(anything),
        );
        expect(await schema.hasColumn('parents', 'c'), isFalse);
        expect(
          (await db.select("PRAGMA index_list('parents')"))
              .map((r) => r['name']),
          contains('parents_a'),
        );
        await expectKidsKept();
        expect(await foreignKeys(), 1);
      },
    );

    test('a violation that was there before does not fail it', () async {
      await db.statement('PRAGMA foreign_keys = OFF');
      await db.table('kids_null').insert({'id': 22, 'parent_id': 99});
      await db.statement('PRAGMA foreign_keys = ON');
      await schema.table('parents', rebuilds['change()']!);
      expect((await rows('kids_null')).last, {'id': 22, 'parent_id': 99});
      expect(await rows('kids_cascade'), hasLength(2));
    });

    test('a foreign key added over orphan rows fails it', () async {
      await db.statement(
        'CREATE TABLE k (id INTEGER PRIMARY KEY, p_id INTEGER)',
      );
      await db.table('k').insert({'id': 1, 'p_id': 42});
      await expectLater(
        schema.table(
          'k',
          (t) => t.foreign(['p_id']).references(['id']).on('parents'),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              startsWith('Rebuilding [k] would break foreign keys'),
              contains('k -> parents'),
              endsWith('Nothing was changed.'),
            ),
          ),
        ),
      );
      expect(await db.select("PRAGMA foreign_key_list('k')"), isEmpty);
      expect(await rows('k'), [
        {'id': 1, 'p_id': 42},
      ]);
      expect(await foreignKeys(), 1);
    });

    test(
      'a broken foreign key of an unrelated table does not fail it',
      () async {
        // v references u (x), which is not unique: SQLite reports a foreign
        // key mismatch for v, which has nothing to do with parents.
        await db.statement('CREATE TABLE u (x INTEGER)');
        await db.statement(
          'CREATE TABLE v (id INTEGER PRIMARY KEY, y INTEGER REFERENCES u (x))',
        );
        await schema.table('parents', rebuilds['change()']!);
        final columns = await schema.getColumns('parents');
        expect(columns.firstWhere((c) => c.name == 'a').nullable, isTrue);
        await expectKidsKept();
      },
    );
  });

  group('inside a transaction', () {
    test('a rebuild that would run ON DELETE actions fails loudly', () async {
      await expectLater(
        db.transaction(
          () async =>
              SchemaBuilder(await db.executor())
                  .table('parents', rebuilds['change()']!),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('[parents]'),
              contains('kids_cascade (parent_id) ON DELETE CASCADE'),
              contains('kids_null (parent_id) ON DELETE SET NULL'),
              contains('withinTransaction'),
            ),
          ),
        ),
      );
      await expectKidsKept();
      final columns = await schema.getColumns('parents');
      expect(columns.firstWhere((c) => c.name == 'a').nullable, isFalse);
    });

    test('a referencing table whose name starts like SQLite\'s own '
        '(sqlitex) is seen too', () async {
      await db.table('kids_cascade').delete();
      await db.table('kids_null').delete();
      await db.statement(
        'CREATE TABLE sqlitex (id INTEGER PRIMARY KEY, parent_id INTEGER '
        'REFERENCES parents (id) ON DELETE CASCADE)',
      );
      await db.table('sqlitex').insert({'id': 50, 'parent_id': 1});
      await expectLater(
        db.transaction(
          () async =>
              SchemaBuilder(await db.executor())
                  .table('parents', rebuilds['change()']!),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('sqlitex (parent_id) ON DELETE CASCADE'),
          ),
        ),
      );
      expect(await rows('sqlitex'), [
        {'id': 50, 'parent_id': 1},
      ]);
    });

    test('a table that references itself rebuilds with its rows', () async {
      await db.statement(
        'CREATE TABLE tree (id INTEGER PRIMARY KEY, a TEXT NOT NULL, '
        'parent_id INTEGER REFERENCES tree (id) ON DELETE CASCADE)',
      );
      await db.table('tree').insert({'id': 1, 'a': 'root'});
      await db.table('tree').insert({'id': 2, 'a': 'leaf', 'parent_id': 1});
      final before = await rows('tree');
      await db.transaction(
        () async =>
            SchemaBuilder(await db.executor())
                .table('tree', rebuilds['change()']!),
      );
      expect(await rows('tree'), before);
      final columns = await schema.getColumns('tree');
      expect(columns.firstWhere((c) => c.name == 'a').nullable, isTrue);
    });

    test('without referencing rows it rebuilds', () async {
      await db.table('kids_cascade').delete();
      await db.table('kids_null').delete();
      await db.transaction(
        () async =>
            SchemaBuilder(await db.executor())
                .table('parents', rebuilds['change()']!),
      );
      final columns = await schema.getColumns('parents');
      expect(columns.firstWhere((c) => c.name == 'a').nullable, isTrue);
      expect(await rows('parents'), hasLength(2));
    });

    test('a NO ACTION reference with rows rebuilds, rows kept', () async {
      await db.table('kids_cascade').delete();
      await db.table('kids_null').delete();
      await db.statement(
        'CREATE TABLE kids_plain (id INTEGER PRIMARY KEY, parent_id INTEGER '
        'REFERENCES parents (id))',
      );
      await db.table('kids_plain').insert({'id': 40, 'parent_id': 2});
      await db.transaction(
        () async =>
            SchemaBuilder(await db.executor())
                .table('parents', rebuilds['change()']!),
      );
      expect(await rows('kids_plain'), [
        {'id': 40, 'parent_id': 2},
      ]);
    });

    test('a migration outside a transaction (withinTransaction)', () async {
      final migrated = await Migrator(db, const [
        _ChangeParents(withinTransaction: false),
      ]).run();
      expect(migrated, ['2026_12_14_000000_change_parents']);
      await expectKidsKept();
      final columns = await schema.getColumns('parents');
      expect(columns.firstWhere((c) => c.name == 'a').nullable, isTrue);
      expect(await foreignKeys(), 1);
    });

    test(
      'a migration inside its transaction fails and is not recorded',
      () async {
        await expectLater(
          Migrator(db, const [_ChangeParents(withinTransaction: true)]).run(),
          throwsStateError,
        );
        await expectKidsKept();
        expect(await db.table('migrations').count(), 0);
      },
    );
  });
}

final class _ChangeParents extends Migration {
  const _ChangeParents({required this.withinTransaction});

  @override
  final bool withinTransaction;

  @override
  String get name => '2026_12_14_000000_change_parents';

  @override
  Future<void> up(SchemaBuilder schema) =>
      schema.table('parents', (t) => t.string('a').nullable().change());

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

final class _CreateNote extends Migration {
  const _CreateNote();

  @override
  bool get withinTransaction => false;

  @override
  String get name => '2026_12_22_000000_create_note';

  @override
  Future<void> up(SchemaBuilder schema) =>
      schema.create('note', (t) => t.integer('id'));

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('note');
}
