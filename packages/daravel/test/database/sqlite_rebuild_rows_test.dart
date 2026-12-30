import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Which rows and values a SQLite table rebuild carries over, and what else
/// of the database it must not take with it.
void main() {
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = sqliteInMemory();
    schema = SchemaBuilder(await db.executor());
  });
  tearDown(() => db.closeAll());

  Future<void> run(List<String> statements) async {
    for (final sql in statements) {
      await db.statement(sql);
    }
  }

  group('a table of which no column stays', () {
    test('keeps its rows', () async {
      await run([
        'CREATE TABLE items (legacy TEXT)',
        "INSERT INTO items VALUES ('a'), ('b'), ('c')",
      ]);
      await schema.table('items', (t) {
        t.dropColumn('legacy');
        t.id();
        t.string('kind').defaultTo('normal');
      });
      expect(await db.select('SELECT * FROM items ORDER BY id'), [
        for (final id in [1, 2, 3]) {'id': id, 'kind': 'normal'},
      ]);
    });

    test('without rowids is refused when it has rows', () async {
      await run([
        'CREATE TABLE codes (code TEXT PRIMARY KEY) WITHOUT ROWID',
        "INSERT INTO codes VALUES ('a'), ('b')",
      ]);
      Future<void> replace() => schema.table('codes', (t) {
        t.dropColumn('code');
        t.string('name').primary();
      });
      await expectLater(replace(), throwsA(isA<StateError>()));
      expect(await db.table('codes').pluck('code'), ['a', 'b']);
      await db.table('codes').delete();
      await replace();
      expect(await schema.hasColumn('codes', 'name'), isTrue);
    });
  });

  test('a column dropped and added again in one change is empty', () async {
    await run([
      'CREATE TABLE accounts (id INTEGER PRIMARY KEY, token TEXT, name TEXT)',
      "INSERT INTO accounts VALUES (1, 'old', 'Ani')",
    ]);
    await schema.table('accounts', (t) {
      t.dropColumn('TOKEN');
      t.string('token').nullable().unique();
    });
    expect(await db.select('SELECT id, token, name FROM accounts'), [
      {'id': 1, 'token': null, 'name': 'Ani'},
    ]);
  });

  group('names that differ in the case of a letter beyond ASCII', () {
    setUp(
      () => run([
        'CREATE TABLE t ("Ä" TEXT, "ä" TEXT, flag INTEGER)',
        "INSERT INTO t VALUES ('upper', 'lower', 1)",
      ]),
    );

    test('are two columns, each with its values', () async {
      await schema.table('t', (t) => t.integer('flag').nullable().change());
      expect(await db.select('SELECT * FROM t'), [
        {'Ä': 'upper', 'ä': 'lower', 'flag': 1},
      ]);
    });

    test('are dropped one at a time', () async {
      await schema.table('t', (t) {
        t.dropColumn('ä');
        t.string('x').nullable().unique();
      });
      expect(await db.select('SELECT * FROM t'), [
        {'Ä': 'upper', 'flag': 1, 'x': null},
      ]);
    });

    test('are two tables, one of which can refer to the other', () async {
      await run([
        'CREATE TABLE "Ö" (id INTEGER PRIMARY KEY, a TEXT)',
        'CREATE TABLE "ö" (o INTEGER REFERENCES "Ö" (id) ON DELETE CASCADE)',
        'INSERT INTO "Ö" VALUES (1, NULL)',
        'INSERT INTO "ö" VALUES (1)',
      ]);
      await expectLater(
        db.transaction(
          () async =>
              SqliteTableRebuilder(await db.executor())
                  .rebuild(Blueprint('Ö', alter: true)),
        ),
        throwsA(isA<StateError>()),
      );
      expect(await db.select('SELECT * FROM "ö"'), [
        {'o': 1},
      ]);
    });
  });

  test(
    'a NULL in a key of text gets no number when the key becomes one',
    () async {
      await run([
        'CREATE TABLE members (code TEXT PRIMARY KEY, note TEXT)',
        "INSERT INTO members VALUES (NULL, 'old'), ('7', 'new')",
      ]);
      final rows = await db.select('SELECT * FROM members ORDER BY note');
      for (final make in <void Function(Blueprint t)>[
        (t) => t.integer('code').primary().change(),
        (t) => t.bigInteger('code').nullable().change(),
      ]) {
        await expectLater(
          schema.table('members', make),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(contains('[code]'), contains('NULL')),
            ),
          ),
        );
        expect(await db.select('SELECT * FROM members ORDER BY note'), rows);
      }
      // SQLite takes it in a key of text, and another change leaves it there.
      await schema.table(
        'members',
        (t) => t.string('note').nullable().change(),
      );
      expect(await db.select('SELECT * FROM members ORDER BY note'), rows);
      // id() asks for numbers.
      await schema.table('members', (t) => t.id('code').change());
      expect(
        await db.select('SELECT code FROM members WHERE code IS NULL'),
        isEmpty,
      );
    },
  );

  group('dropForeign()', () {
    Future<List<String>> left(String keys, String dropped) async {
      await run([
        'DROP TABLE IF EXISTS members',
        'CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY)',
        'CREATE TABLE IF NOT EXISTS staff (id INTEGER PRIMARY KEY)',
        'CREATE TABLE members (user_id INTEGER, $keys)',
      ]);
      await schema.table('members', (t) => t.dropForeign(dropped));
      return [
        for (final key in await schema.getForeignKeys('members'))
          key.foreignTable,
      ];
    }

    const staff =
        'CONSTRAINT must_be_staff FOREIGN KEY (user_id) REFERENCES staff (id)';

    test('takes the key of that name, not another on its column', () async {
      const users =
          'CONSTRAINT members_user_id_foreign FOREIGN KEY (user_id) '
          'REFERENCES users (id)';
      expect(await left('$users, $staff', 'members_user_id_foreign'), [
        'staff',
      ]);
      expect(await left('$users, $staff', 'must_be_staff'), ['users']);
    });

    test('takes the key without a name before one with another', () async {
      const users = 'FOREIGN KEY (user_id) REFERENCES users (id)';
      expect(await left('$users, $staff', 'members_user_id_foreign'), [
        'staff',
      ]);
    });

    test('takes a key of another name when it is the only one', () async {
      expect(await left(staff, 'members_user_id_foreign'), isEmpty);
    });

    test('refuses to choose between two', () async {
      const staffKey = 'FOREIGN KEY (user_id) REFERENCES staff (id)';
      const users = 'FOREIGN KEY (user_id) REFERENCES users (id)';
      for (final keys in [
        'CONSTRAINT must_be_user $users, $staff',
        'CONSTRAINT a $staffKey, CONSTRAINT b $staffKey',
        '$users, $staffKey',
      ]) {
        await expectLater(
          left(keys, 'members_user_id_foreign'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('[members_user_id_foreign]'),
                contains('REFERENCES staff (id)'),
              ),
            ),
          ),
        );
        expect(await schema.getForeignKeys('members'), hasLength(2));
      }
    });

    test(
      'takes the name as it is written before one in other letters',
      () async {
        const users =
            'CONSTRAINT FK FOREIGN KEY (user_id) REFERENCES users (id)';
        const fk = 'CONSTRAINT fk FOREIGN KEY (user_id) REFERENCES staff (id)';
        expect(await left('$users, $fk', 'fk'), ['users']);
        expect(await left('$users, $fk', 'FK'), ['staff']);
        expect(await left(users, 'fk'), isEmpty);
      },
    );

    test('takes no key for a name that is empty', () async {
      const users = 'FOREIGN KEY (user_id) REFERENCES users (id)';
      expect(await left(users, ''), ['users']);
      expect(await left('$users, $staff', ''), hasLength(2));
    });

    test('takes both of a key that is written twice', () async {
      const users = 'FOREIGN KEY (user_id) REFERENCES users (id)';
      expect(await left('$users, $users', 'members_user_id_foreign'), isEmpty);
    });
  });

  test(
    'foreign keys are on again when reading whether they are off fails',
    () async {
      await run(['CREATE TABLE t (a TEXT)']);
      await expectLater(
        SchemaBuilder(_FailsAfterOff(await db.executor()))
            .table('t', (t) => t.string('a').nullable().change()),
        throwsA(isA<StateError>().having((e) => e.message, 'message', 'I/O')),
      );
      expect((await db.select('PRAGMA foreign_keys')).single.values, [1]);
    },
  );

  test('a temporary table in front of a referencing one does not hide its '
      'rows', () async {
    await run([
      'CREATE TABLE parents (id INTEGER PRIMARY KEY, label TEXT)',
      'CREATE TABLE children (parent_id INTEGER REFERENCES parents (id) '
          'ON DELETE CASCADE)',
      "INSERT INTO parents VALUES (1, 'one')",
      'INSERT INTO children VALUES (1)',
      'CREATE TEMP TABLE children (parent_id INTEGER)',
    ]);
    await expectLater(
      db.transaction(
        () async =>
            SchemaBuilder(await db.executor())
                .table('parents', (t) => t.string('label').nullable().change()),
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('ON DELETE CASCADE'),
        ),
      ),
    );
    expect(await db.select('SELECT * FROM main.children'), [
      {'parent_id': 1},
    ]);

    // Outside a transaction the keys are off, and what they check is the
    // table itself again.
    await schema.table('parents', (t) => t.string('label').nullable().change());
    expect(await db.select('SELECT * FROM main.children'), [
      {'parent_id': 1},
    ]);
  });
}

/// Fails the first read after foreign keys were switched off.
final class _FailsAfterOff implements QueryExecutor {
  _FailsAfterOff(this._inner);

  final QueryExecutor _inner;
  bool _off = false;

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) {
    _off = sql == 'PRAGMA foreign_keys = OFF';
    return _inner.execute(sql, bindings);
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);

  @override
  SqlDialect get dialect => _inner.dialect;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) {
    if (_off) {
      _off = false;
      throw StateError('I/O');
    }
    return _inner.select(sql, bindings);
  }
}
