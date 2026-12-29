import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException, sqlite3;
import 'package:test/test.dart';

import 'support/test_databases.dart';

final class QfNote extends Model {
  static final ModelDefinition<QfNote> definition = ModelDefinition<QfNote>(
    table: 'qf_notes',
    factory: QfNote.new,
    guarded: [],
    timestamps: false,
    observers: [_InsertsADuplicate()],
  );
  @override
  ModelDefinition<QfNote> get modelDefinition => QfNote.definition;
}

final class QfTag extends Model {
  static final ModelDefinition<QfTag> definition = ModelDefinition<QfTag>(
    table: 'qf_tags',
    factory: QfTag.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<QfTag> get modelDefinition => QfTag.definition;
}

final class _InsertsADuplicate extends ModelObserver<QfNote> {
  /// Set by the test that needs it.
  static DatabaseManager? db;

  @override
  Future<bool?> created(QfNote model) async {
    await db?.table('qf_notes').insert({'title': 'n1'});
    return null;
  }
}

/// What a query of an unusual shape does where Laravel has an answer: paging
/// by a column that is not selected, `IS` with null, nothing to write, a `?`
/// that is text, and a limited update that nobody awaits.
void queryFindingTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    const tables = ['qf_notes', 'qf_tags', 'qf_note_tag'];
    final schema = await freshSchema(db, tables);
    addTearDown(() async {
      for (final table in tables) {
        await schema.dropIfExists(table);
      }
    });
    await schema.create('qf_notes', (t) {
      t.id();
      t.string('title').unique();
      t.integer('rank').nullable();
    });
    await schema.create('qf_tags', (t) {
      t.id();
      t.string('name');
    });
    await schema.create('qf_note_tag', (t) {
      t.integer('note_id');
      t.integer('tag_id');
    });
    await db.table('qf_notes').insert([
      for (var i = 1; i <= 5; i++)
        {'title': 'n$i', 'rank': i.isEven ? null : i},
    ]);
  });

  QueryBuilder notes() => db.table('qf_notes');
  Future<Object?> titles(QueryBuilder query) =>
      query.orderBy('id').pluck('title');

  group('chunkById', () {
    Matcher aborted(String column) => throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        'The chunkById operation was aborted because the [$column] column is '
            'not present in the query result.',
      ),
    );

    test('a column that is not selected ends it after one page', () async {
      var pages = 0;
      Object? count(Object? rows) => ++pages > 5 ? false : null;
      await expectLater(
        notes().select(['title']).chunkById(2, count),
        aborted('id'),
      );
      expect(pages, 1);
      // As in Laravel also when that page was the last.
      await expectLater(
        notes().select(['title']).chunkById(50, count),
        aborted('id'),
      );
      expect(pages, 2);
      await expectLater(
        QfNote.definition.query(db: db).select(['title']).chunkById(2, count),
        aborted('id'),
      );
      expect(pages, 3);
    });

    test('a last value of null ends it too', () async {
      var pages = 0;
      await expectLater(
        notes()
            .whereNull('rank')
            .chunkById(1, (_) => ++pages > 5 ? false : null, column: 'rank'),
        aborted('rank'),
      );
    });

    test('a callback that stops, and no rows, need no column', () async {
      await notes().select(['title']).chunkById(2, (_) => false);
      await notes()
          .select(['title'])
          .where('id', 0)
          .chunkById(2, (_) => fail('no rows'));
    });

    test('alias: the name the column has in the rows', () async {
      final seen = <Object?>[];
      await notes()
          .select(['qf_notes.id as note_id', 'title'])
          .chunkById(
            2,
            (rows) => seen.addAll(rows.map((row) => row['title'])),
            column: 'qf_notes.id',
            alias: 'note_id',
          );
      expect(seen, ['n1', 'n2', 'n3', 'n4', 'n5']);
      await expectLater(
        notes()
            .select(['qf_notes.id as note_id'])
            .chunkById(2, (_) => null, column: 'qf_notes.id'),
        aborted('id'),
      );
      // A qualified column needs none.
      seen.clear();
      await notes().chunkById(
        2,
        (rows) => seen.addAll(rows.map((row) => row['id'])),
        column: 'qf_notes.id',
      );
      expect(seen, hasLength(5));
    });
  });

  test("where with 'IS' and 'IS NOT' and null", () async {
    expect(await titles(notes().where('rank', 'IS', null)), ['n2', 'n4']);
    expect(await titles(notes().where('rank', 'is not', null)), [
      'n1', 'n3', 'n5', //
    ]);
    expect(await titles(notes().where('id', 1).orWhere('rank', 'IS', null)), [
      'n1',
      'n2',
      'n4',
    ]);
    expect(notes().where('rank', 'IS', null).toSql(), contains('IS NULL'));
  });

  test('nothing to upsert, nothing to attach', () async {
    final sent = <String>[];
    db.listen((event) => sent.add(event.sql));
    expect(await notes().upsert(<Map<String, Object?>>[], ['title']), 0);
    expect(
      await notes().upsert(<Map<String, Object?>>[], ['title'], ['rank']),
      0,
    );
    final tags = BelongsToMany<QfTag>(
      () => QfTag.definition,
      pivotTable: 'qf_note_tag',
      foreignPivotKey: 'note_id',
      relatedPivotKey: 'tag_id',
    );
    final note = QfNote()..setAttr('id', 1);
    await tags.attach(note, db, <Object?>[], const {});
    expect(sent, isEmpty);
  });

  test('a ? that is text takes no binding', () async {
    final row = await notes().selectRaw("'?' AS q, ? AS v", ['42']).first();
    expect(row, {'q': '?', 'v': '42'});
    final row2 = await notes()
        .selectRaw("'?' AS q /* ? */, ? AS v", ['42'])
        .where('id', 1)
        .first();
    expect(row2, {'q': '?', 'v': '42'});
    // One too many: told before it is sent, and what is wrong with it.
    await expectLater(
      () => notes().selectRaw("'?' AS q, ? AS v", ['ignored', '42']).get(),
      throwsA(
        isA<ArgumentError>().having(
          (e) => '${e.message}',
          'message',
          contains('1 placeholder(s) for 2 binding(s)'),
        ),
      ),
    );
  });

  test('holdOpen: work that throws at once has ended', () async {
    // No caller of the framework does; it hung the transaction for ever.
    await db
        .transaction(() async {
          db.holdOpen<void>(() => throw StateError('at once')).ignore();
          await notes().where('id', 1).update({'title': 'kept'});
        })
        .timeout(const Duration(seconds: 5));
    expect((await notes().find(1))!['title'], 'kept');
    await expectLater(
      db
          .transaction(() async {
            db
                .holdOpen<void>(() => throw StateError('part'), isPart: true)
                .ignore();
          })
          .timeout(const Duration(seconds: 5)),
      throwsA(isA<StateError>().having((e) => e.message, 'message', 'part')),
    );
  });

  test('createOrFirst: an observer of its own row is told as a duplicate, '
      'as in Laravel', () async {
    _InsertsADuplicate.db = db;
    addTearDown(() => _InsertsADuplicate.db = null);
    // Outside a transaction the row is there, and it is what comes back.
    final note = await QfNote.definition.query(db: db).createOrFirst({
      'title': 'new',
    });
    expect(note.getAttr<String>('title'), 'new');
    expect(note.wasRecentlyCreated, isFalse);
    expect(await notes().where('title', 'new').count(), 1);
    // Inside one its savepoint takes the row away, and the error is told.
    await db.transaction(() async {
      await expectLater(
        QfNote.definition.query(db: db).createOrFirst({'title': 'newer'}),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });
    expect(await notes().where('title', 'newer').count(), 0);
  });

  group('a limited write that nobody awaits', () {
    for (final nested in [false, true]) {
      final where = nested ? 'nested' : 'flat';
      Future<void> run(Future<void> Function() body) =>
          db.transaction(() => nested ? db.transaction(body) : body());

      test('$where: is part of the transaction', () async {
        await run(() async {
          unawaited(notes().where('id', 1).limit(1).update({'title': 'a'}));
          unawaited(notes().orderBy('id').limit(1).increment('rank'));
          unawaited(notes().orderByDesc('id').limit(1).delete());
          unawaited(notes().insert({'title': 'last'}));
        });
        expect(await titles(notes()), ['a', 'n2', 'n3', 'n4', 'last']);
        expect((await notes().find(1))!['rank'], 2);
      });

      test('$where: one that fails rolls it back with its error', () async {
        await expectLater(
          run(() async {
            await notes().insert({'title': 'gone'});
            notes().where('id', 1).limit(1).update({'title': 'n2'}).ignore();
          }),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
        expect(await titles(notes()), ['n1', 'n2', 'n3', 'n4', 'n5']);
      });

      test(
        '$where: one that keeps coming is refused after the limit',
        () async {
          final limit = DatabaseManager.callbackWaitLimit;
          DatabaseManager.callbackWaitLimit = const Duration(milliseconds: 200);
          addTearDown(() => DatabaseManager.callbackWaitLimit = limit);
          var stop = false;
          addTearDown(() => stop = true);
          Future<void> loop() async {
            while (!stop) {
              await notes().orderBy('id').limit(1).update({'rank': 9});
            }
          }

          await expectLater(
            run(() async => loop().ignore()),
            throwsA(isA<StateError>()),
          ).timeout(const Duration(seconds: 10));
          expect((await notes().find(1))!['rank'], 1);
        },
      );
    }

    test('one that is caught leaves the transaction usable', () async {
      await db.transaction(() async {
        await expectLater(
          notes().where('id', 1).limit(1).update({'title': 'n2'}),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
        if (db.dialectOf() == SqlDialect.postgres) {
          await notes().where('id', 1).update({'title': 'fine'});
        }
      });
    });
  });
}

void main() {
  forEachDatabase(queryFindingTests);

  test('which ? is a placeholder is read as each database reads it', () {
    (int, bool) count(String sql, {bool mysql = false}) =>
        SqlBindings.countPositional(sql, mysql: mysql);

    for (final mysql in [false, true]) {
      expect(count('a = ? AND b = ?', mysql: mysql), (2, false));
      expect(count("'it''s ?' = ?", mysql: mysql), (1, true));
      expect(count('"a?" = ? AND `b?` = ?', mysql: mysql), (2, true));
      expect(count('? /* ? */ -- ?', mysql: mysql), (1, true));
      expect(count("? = 'open", mysql: mysql), (1, false));
    }
    expect(count('[a?] = ?'), (1, true));
    // On MySQL `--` needs a blank to be a comment, `#` needs nothing, and
    // the comment of a version is SQL.
    expect(count('5--?', mysql: true), (1, false));
    expect(count('? # ?\n = ?', mysql: true), (2, true));
    expect(count('/*!80000 ? */ ?', mysql: true), (2, false));
    // A backslash escapes, unless the session says it does not.
    expect(count(r"'it\'s ?' = ?", mysql: true), (1, true));
    expect(count(r"a LIKE '%\' AND b = ? AND c = '?'", mysql: true), (1, true));
  });

  test('insertGetId on SQLite gives the column it was asked for', () async {
    final db = sqliteInMemory();
    addTearDown(db.closeAll);
    await db.statement(
      'CREATE TABLE items (code TEXT PRIMARY KEY, name TEXT) WITHOUT ROWID',
    );
    await db.statement(
      'CREATE TABLE made (id INTEGER PRIMARY KEY, '
      'token TEXT DEFAULT (lower(hex(randomblob(4)))), name TEXT)',
    );
    expect(
      await db.table('items').insertGetId({
        'code': 'abc',
        'name': 'x',
      }, idColumn: 'code'),
      'abc',
    );
    final token = await db.table('made').insertGetId({
      'name': 'x',
    }, idColumn: 'token');
    expect(token, (await db.table('made').first())!['token']);
    expect(await db.table('made').insertGetId({'name': 'y'}), 2);
    expect(
      await db.table('made').insertGetId({'name': 'z'}, idColumn: 'made.id'),
      3,
    );
    // A trigger that drops the row: there is none to tell of.
    await db.statement(
      'CREATE TRIGGER no_row BEFORE INSERT ON made '
      "WHEN new.name = 'no' BEGIN SELECT RAISE(IGNORE); END",
    );
    expect(await db.table('made').insertGetId({'name': 'no'}), isNull);
  });

  test(
    'insertGetId on SQLite does not give the name of a missing column',
    () async {
      final db = sqliteInMemory();
      addTearDown(db.closeAll);
      await db.statement(
        'CREATE TABLE odd (uid INTEGER PRIMARY KEY, name TEXT)',
      );
      await db.statement(
        'CREATE TABLE keyed (code TEXT PRIMARY KEY, name TEXT)',
      );
      // The number of the row, as `lastInsertRowId` gave it.
      expect(await db.table('odd').insertGetId({'name': 'a'}), 1);
      expect(await db.table('main.odd').insertGetId({'name': 'b'}), 2);
      await db.transaction(() async {
        expect(await db.table('odd').insertGetId({'name': 'c'}), 3);
        unawaited(db.table('odd').insertGetId({'name': 'd'}));
      });
      expect(await db.table('odd').orderBy('uid').pluck('name'), [
        'a',
        'b',
        'c',
        'd',
      ]);
      // This one has no such key, and no such column.
      await expectLater(
        db.table('keyed').insertGetId({'name': 'x'}),
        throwsA(
          isA<QueryException>().having(
            (error) => '${error.previous}',
            'previous',
            contains('no such column'),
          ),
        ),
      );
      expect(await db.table('keyed').count(), 0);
      expect(await db.table('odd').count(), 4);
    },
  );

  test('insertGetId on SQLite inserts once, whatever a trigger says', () async {
    final db = sqliteInMemory();
    addTearDown(db.closeAll);
    await db.statement(
      'CREATE TABLE odd (uid INTEGER PRIMARY KEY, id TEXT, name TEXT)',
    );
    // FAIL keeps the row that is there by then.
    await db.statement(
      'CREATE TRIGGER told AFTER INSERT ON odd WHEN new.uid = 1 '
      "BEGIN SELECT RAISE(FAIL, 'no such column'); END",
    );
    await expectLater(
      db.table('odd').insertGetId({'name': 'a'}),
      throwsA(isA<QueryException>()),
    );
    expect(await db.table('odd').pluck('name'), ['a']);
  });

  test('insertGetId on SQLite inserts what it was called with', () async {
    final db = sqliteInMemory();
    addTearDown(db.closeAll);
    for (final table in ['one', 'other']) {
      await db.statement(
        'CREATE TABLE $table (uid INTEGER PRIMARY KEY, name TEXT)',
      );
    }
    final row = <String, Object?>{'name': 'a'};
    final query = db.table('one');
    final id = query.insertGetId(row);
    query.from('other');
    row['name'] = 'b';
    expect(await id, 1);
    expect(await db.table('one').pluck('name'), ['a']);
    expect(await db.table('other').count(), 0);
  });

  test(
    'insertGetId on SQLite: a key that is not the number of the row',
    () async {
      final db = sqliteInMemory();
      addTearDown(db.closeAll);
      await db.statement(
        'CREATE TABLE no_rowid (uid INTEGER PRIMARY KEY, name TEXT) '
        'WITHOUT ROWID',
      );
      await db.statement(
        'CREATE TABLE down (uid INTEGER PRIMARY KEY DESC, name TEXT)',
      );
      for (final table in ['no_rowid', 'down', 'main.down']) {
        await expectLater(
          db.table(table).insertGetId({'uid': 7, 'name': 'a'}),
          throwsA(
            isA<QueryException>().having(
              (error) => '${error.previous}',
              'previous',
              contains('no such column'),
            ),
          ),
          reason: table,
        );
        expect(await db.table(table).count(), 0);
      }
    },
  );

  test('a binding behind a text is found as each database reads '
      'the text', () {
    List<Object?> expand(
      String sql,
      Object bindings, [
      SqlDialect dialect = SqlDialect.mysql,
    ]) {
      final (text, values) = SqlBindings.expand(
        sql,
        bindings,
        (_) => '?',
        dialect: dialect,
      );
      return [text, ...values];
    }

    for (final sql in [
      r"SELECT 'it\'s' AS a, ? AS b",
      r'SELECT "a \" ?" AS a, ? AS b',
      "SELECT 1 AS a # it's ?\n, ? AS b",
      "SELECT 5--?, 'it''s ?' AS a",
      "SELECT /*!50000 ? AS b, */ 'a?'",
    ]) {
      expect(expand(sql, [1]), [sql, 1], reason: sql);
      expect(expand(sql, [1], SqlDialect.mariadb), [sql, 1], reason: sql);
      expect(() => expand(sql, [1, 2]), throwsArgumentError, reason: sql);
    }
    expect(expand(r"SELECT 'it\'s :b' AS a, :b AS b", {'b': 1}), [
      r"SELECT 'it\'s :b' AS a, ? AS b",
      1,
    ]);
    // Under NO_BACKSLASH_ESCAPES, which nothing here knows.
    expect(expand(r"SELECT 'C:\' AS a, ? AS b, 'x'", [1]), [
      r"SELECT 'C:\' AS a, ? AS b, 'x'",
      1,
    ]);
    expect(expand(r"SELECT 'C:\' AS a, :b AS b, 'x'", {'b': 1}), [
      r"SELECT 'C:\' AS a, ? AS b, 'x'",
      1,
    ]);
    expect(expand("SELECT [it's ?], ? AS b", [1], SqlDialect.sqlite), [
      "SELECT [it's ?], ? AS b",
      1,
    ]);
  });

  test('a name in brackets with an apostrophe leaves the bindings behind it '
      'alone on SQLite', () async {
    final db = sqliteInMemory();
    addTearDown(db.closeAll);
    expect(await db.select("SELECT 1 AS [it's], ? AS b", [2]), [
      {"it's": 1, 'b': 2},
    ]);
    expect(await db.select("SELECT 1 AS [it's], :b AS b", {'b': 2}), [
      {"it's": 1, 'b': 2},
    ]);
  });

  test('insertGetId on a table with an alias', () async {
    final db = sqliteInMemory();
    addTearDown(db.closeAll);
    await db.statement(
      'CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)',
    );
    await db.statement('CREATE TABLE odd (uid INTEGER PRIMARY KEY, name TEXT)');
    expect(await db.table('items as i').insertGetId({'name': 'a'}), 1);
    expect(await db.table('main.items AS i').insertGetId({'name': 'b'}), 2);
    expect(await db.table('odd as o').insertGetId({'name': 'a'}), 1);
    expect(await db.table('main.odd as o').insertGetId({'name': 'b'}), 2);
    expect(
      await db.table('items').from('items', alias: 'i').insertGetId({
        'name': 'c',
      }),
      3,
    );
  });

  test(
    'insertGetId gives a column named with the alias of the table',
    () async {
      final db = sqliteInMemory();
      addTearDown(db.closeAll);
      await db.statement(
        'CREATE TABLE items (uid INTEGER PRIMARY KEY, '
        "token TEXT DEFAULT 'abc', name TEXT)",
      );
      Future<Object?> insert(String table, String idColumn, {String? alias}) =>
          db.table(table).from(table, alias: alias).insertGetId({
            'name': 'x',
          }, idColumn: idColumn);
      expect(await insert('items as i', 'i.token'), 'abc');
      expect(await insert('main.items as i', 'i.token'), 'abc');
      expect(await insert('items as i', 'items.token'), 'abc');
      expect(await insert('items', 'i.token', alias: 'i'), 'abc');
      expect(await insert('main.items', 'main.items.token'), 'abc');
      // The column of another table is refused, not given as the key of this.
      for (final table in ['items', 'items as i']) {
        await expectLater(
          insert(table, 'other.token'),
          throwsA(isA<QueryException>()),
        );
      }
      expect(await db.table('items').count(), 5);
      // One that is not there at all gives the number of the row, as ever.
      expect(await insert('items as i', 'i.id'), 6);
      expect(await insert('items as i', 'id'), 7);
    },
  );

  group('what a value holds is what it held at the call:', () {
    late DatabaseManager db;
    setUp(() {
      db = sqliteInMemory();
      addTearDown(db.closeAll);
    });
    Future<void> create(String key) => db.statement(
      'CREATE TABLE items ($key INTEGER PRIMARY KEY, '
      'map TEXT, list TEXT, bytes BLOB, name TEXT)',
    );

    /// A row, and what changes everything in it.
    (Map<String, Object?>, void Function()) row() {
      final inner = <String, Object?>{'a': 1};
      final list = <Object?>[
        1,
        <int>[2],
        <String, int>{'b': 3},
      ];
      final bytes = Uint8List.fromList([1, 2]);
      return (
        {
          'map': {'inner': inner},
          'list': list,
          'bytes': bytes,
        },
        () {
          inner['a'] = 'changed';
          (list[1]! as List<int>).add(9);
          (list[2]! as Map<String, int>)['b'] = 9;
          list.add('changed');
          bytes[0] = 9;
        },
      );
    }

    Future<void> expectRow() async {
      final row = (await db.table('items').first())!;
      expect(row['map'], '{"inner":{"a":1}}');
      expect(row['list'], '[1,[2],{"b":3}]');
      expect(row['bytes'], [1, 2]);
    }

    for (final (name, key) in [('at once', 'id'), ('as a second try', 'uid')]) {
      test('insertGetId, $name', () async {
        await create(key);
        final (values, change) = row();
        final id = db.table('items').insertGetId(values);
        change();
        expect(await id, 1);
        await expectRow();
      });
    }

    test('insertGetId that opens the connection', () async {
      final dir = Directory.systemTemp.createTempSync('values_');
      addTearDown(() => dir.delete(recursive: true));
      DatabaseManager open() => DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(
              driver: 'sqlite',
              database: '${dir.path}/db.sqlite',
            ),
          },
        ),
      );
      db = open();
      await create('id');
      await db.closeAll();
      db = open();
      addTearDown(db.closeAll);
      final (values, change) = row();
      final id = db.table('items').insertGetId(values);
      change();
      expect(await id, 1);
      await expectRow();
    });

    for (final found in [false, true]) {
      test('updateOrInsert that ${found ? 'updates' : 'inserts'}', () async {
        await create('id');
        if (found) {
          await db.table('items').insert({'name': 'x'});
        }
        final (values, change) = row();
        final done = db.table('items').updateOrInsert({'name': 'x'}, values);
        change();
        await done;
        expect(await db.table('items').count(), 1);
        await expectRow();
      });
    }

    test('updateOrInsert, in what it looks for', () async {
      await create('id');
      final (attributes, change) = row();
      final done = db.table('items').updateOrInsert(attributes);
      change();
      await done;
      await expectRow();
    });
  });

  group('a statement at which SQLite ends the transaction', () {
    late DatabaseManager db;
    setUp(() async {
      db = sqliteInMemory();
      addTearDown(db.closeAll);
      await db.statement('CREATE TABLE items (id INTEGER PRIMARY KEY)');
    });
    Future<void> insert(int id) => db.table('items').insert({'id': id});
    Future<void> fails() => expectLater(
      db.statement('INSERT OR ROLLBACK INTO items (id) VALUES (1)'),
      throwsA(isA<UniqueConstraintViolationException>()),
    );

    for (final nested in [false, true]) {
      test('what follows is not kept, nested: $nested', () async {
        await expectLater(
          db.transaction(() async {
            await insert(1);
            Future<void> body() async {
              await fails();
              await expectLater(insert(2), throwsA(isA<QueryException>()));
              await expectLater(
                db.unprepared('INSERT INTO items (id) VALUES (3)'),
                throwsA(isA<QueryException>()),
              );
              await expectLater(
                db.table('items').get(),
                throwsA(isA<QueryException>()),
              );
            }

            await (nested ? db.transaction(body) : body());
          }),
          throwsA(isA<Exception>()),
        );
        expect(await db.table('items').count(), 0);
        await insert(4);
        await db.transaction(() => insert(5));
        expect(await db.table('items').pluck('id'), [4, 5]);
      });
    }

    final ways = <String, Future<void> Function()>{
      'by itself': fails,
      'also through a savepoint': () => db.transaction(fails),
      'also through two': () => db.transaction(() => db.transaction(fails)),
      'also when a later statement fails for it': () async {
        await fails();
        await insert(2);
      },
    };
    for (final MapEntry(key: name, value: body) in ways.entries) {
      test('its error is that of the transaction, $name', () async {
        await expectLater(
          db.transaction(() async {
            await insert(1);
            await body();
          }),
          throwsA(
            isA<SqliteException>()
                .having((error) => error.resultCode, 'code', 19)
                .having(
                  (error) => error.message,
                  'message',
                  startsWith('UNIQUE'),
                ),
          ),
        );
        expect(await db.table('items').count(), 0);
      });
    }

    test('it is named when the body catches that of the savepoint', () async {
      await expectLater(
        db.transaction(() async {
          await insert(1);
          await expectLater(
            db.transaction(fails),
            throwsA(isA<QueryException>()),
          );
        }),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('UNIQUE constraint failed: items.id'),
          ),
        ),
      );
    });

    test('an error of the body itself stays the error', () async {
      await expectLater(
        db.transaction(() async {
          await insert(1);
          await db.transaction(fails).then((_) {}, onError: (_) {});
          throw const FormatException('the body');
        }),
        throwsFormatException,
      );
    });
  });

  test('also on a SQLite that takes a quoted name for a string', () {
    // As the libraries of most systems are built; that of the package is not.
    final raw = sqlite3.openInMemory();
    addTearDown(raw.close);
    raw
      ..config.doubleQuotedStringLiterals = true
      ..execute('CREATE TABLE odd (uid INTEGER PRIMARY KEY, name TEXT)');
    final bare = raw.select(
      'INSERT INTO "odd" ("name") VALUES (\'a\') RETURNING "id"',
    );
    expect(bare.single.values, ['id']);
    final insert = const SqliteQueryGrammar().compileInsertGetId('odd', {
      'name': 'b',
    }, 'id');
    expect(
      () => raw.select(insert.sql, insert.bindings),
      throwsA(
        isA<SqliteException>().having(
          (error) => error.message,
          'message',
          contains('no such column'),
        ),
      ),
    );
  });
}
