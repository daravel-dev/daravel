import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/saved_apart.dart';
import 'package:test/test.dart';

/// What counts as saved on another connection within a transaction, here with
/// SQLite there; the servers are in `unknown_outcome_test.dart`.
void main() {
  late Application app;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': 'memory',
          'LOG_CHANNEL': 'null',
        })
        .withDatabaseConnection(
          'other',
          (_) => const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      final other = await DB.manager.executor('other');
      await const CreateCacheTable().up(SchemaBuilder(other));
      await other.execute('create table notes (body text, at text)');
    });
  });

  Future<bool> saves(Future<Object?> Function() work) => app.run(() async {
    await DB.transaction(work);
    return SavedApart.of(Scope.current)?.isSaved ?? false;
  });

  QueryBuilder notes() => DB.table('notes', connection: 'other');

  test('reads and the cache do not', () async {
    final store = DatabaseStore(DB.manager, connection: 'other');
    for (final (name, work) in <(String, Future<Object?> Function())>[
      ('a date', () => notes().whereDate('at', '2026-01-02').get()),
      ('a year', () => notes().whereYear('at', 2026).count()),
      ('JSON', () => notes().where('body->a', 'b').get()),
      ('put', () => store.put('a', 'b')),
      ('increment', () => store.increment('c')),
      ('increment again', () => store.increment('c')),
      ('forget', () => store.forget('a')),
      (
        'a savepoint',
        () => DB.transaction(
          () => DB.transaction(() => notes().get(), connection: 'other'),
          connection: 'other',
        ),
      ),
    ]) {
      expect(await saves(work), isFalse, reason: name);
    }
  });

  Future<void> fails(String sql) => expectLater(
    DB.manager.unprepared(sql, 'other'),
    throwsA(isA<QueryException>()),
  );

  test('one statement that fails does not', () async {
    for (final sql in [
      "insert into missing (body) values ('a')",
      "insert into notes (missing) values ('a')",
      'create table notes (body text)',
      'select * from missing; ',
    ]) {
      expect(await saves(() => fails(sql)), isFalse, reason: sql);
    }
  });

  test('a script that fails behind a write does', () async {
    const written = "insert into notes (body) values ('a')";
    const index = 'create unique index one on notes (body)';
    for (final (name, work) in <(String, Future<Object?> Function())>[
      ('at a unique key', () => fails('$written; $index; $written')),
      (
        'alone',
        () =>
            fails("insert into notes values ('c', ''); select * from missing"),
      ),
      (
        'in a transaction there that commits',
        () => DB.transaction(
          () => fails("insert into notes values ('b', ''); $written"),
          connection: 'other',
        ),
      ),
    ]) {
      expect(await saves(work), isTrue, reason: name);
    }
  });

  test(
    'a statement that keeps the rows before the one that failed does',
    () async {
      const written = "insert into notes (body) values ('a')";
      await app.run(
        () => DB.manager.statement(
          'create unique index one on notes (body)',
          const [],
          'other',
        ),
      );
      expect(
        await saves(
          () => fails("insert or fail into notes (body) values ('a'), ('a')"),
        ),
        isTrue,
      );
      expect(await app.run(() => notes().count()), 1);
      expect(await saves(() => fails(written)), isFalse);
    },
  );

  test('a write does', () async {
    for (final work in <Future<Object?> Function()>[
      () => notes().insert({'body': 'a'}),
      () => DB.transaction(
        () => DB.transaction(
          () => notes().insert({'body': 'a'}),
          connection: 'other',
        ),
        connection: 'other',
      ),
      () => DB.manager.unprepared(
        "delete from cache where 1 = 0; insert into notes (body) values ('a')",
        'other',
      ),
    ]) {
      expect(await saves(work), isTrue);
    }
  });

  test('a write that the factory of a singleton leaves running does', () async {
    app.container.singleton<Future<int>>((_) async {
      await Future<void>.delayed(Duration.zero);
      expect(Scope.current, isNull);
      await notes().insert({'body': 'a'});
      return notes().count();
    });
    expect(await saves(() => app.container.make<Future<int>>()), isTrue);
  });

  test('a write whose listener throws does', () async {
    expect(
      await saves(() async {
        final remove = DB.listen((_) => throw const FormatException('metrics'));
        try {
          await expectLater(
            notes().insert({'body': 'a'}),
            throwsFormatException,
          );
        } finally {
          remove();
        }
        return null;
      }),
      isTrue,
    );
  });
}
