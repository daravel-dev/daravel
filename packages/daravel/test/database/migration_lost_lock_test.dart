import 'dart:async';

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What a migrator does once its lock is another process's, and what one
/// does beside a migration that outlived its lock. The lock and the other
/// process are played here; `postgres_migration_lock_test.dart` has the
/// server's.
void main() {
  late _Lock lock;
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    lock = _Lock();
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'played',
        connections: {
          'played': ConnectionConfig(driver: 'played', database: ':memory:'),
        },
      ),
      drivers: {
        'played': (name, connection) =>
            _Driver(SqliteDriver(path: ':memory:', name: name), lock),
      },
    );
    schema = SchemaBuilder(await db.executor());
  });
  tearDown(() => db.closeAll());

  Matcher lockError(Object message) => throwsA(
    isA<MigrationLockException>().having((e) => e.message, 'message', message),
  );

  Future<List<Object?>> recorded() async => [
    for (final row in await db.table('migrations').orderBy('id').get())
      row['migration'],
  ];

  test('fresh() drops nothing once the lock is lost', () async {
    await schema.create('customers', (t) => t.id());
    final migrator = Migrator(db, const [_Table('users')]);
    await expectLater(
      migrator.locked(() {
        lock.held = false;
        return migrator.fresh();
      }),
      lockError(contains('lost')),
    );
    expect(await schema.getTables(), ['customers']);
  });

  group('a migration recorded while a rollback waits for it', () {
    late Migrator migrator;

    setUp(() async {
      migrator = Migrator(db, const [_Table('users'), _Table('orders')]);
      await Migrator(db, const [_Table('users')]).run();
      // Another process has lost its lock in the middle of `orders`, and
      // commits it while this one waits.
      lock.beforeJoin = () async {
        await schema.create('orders', (t) => t.id());
        await db.table('migrations').insert({
          'migration': 'orders',
          'batch': 2,
        });
      };
    });

    for (final (name, undo) in <(String, Future<List<String>> Function())>[
      ('rollback()', () => migrator.rollback()),
      ('reset()', () => migrator.reset()),
    ]) {
      test('stops $name before an older one', () async {
        await expectLater(
          undo(),
          lockError(allOf(contains('[orders]'), contains('[users]'))),
        );
        expect(await recorded(), ['users', 'orders']);
        expect(await schema.hasTable('users'), isTrue);

        // Again, it finds the last batch.
        expect((await undo()).first, 'orders');
        expect(await schema.hasTable('orders'), isFalse);
      });
    }
  });

  test("a migration that is not listed, Laravel's say, is passed over and "
      'told', () async {
    final migrator = Migrator(db, const [_Table('users'), _Table('orders')]);
    await Migrator(db, const [_Table('users')]).run();
    await db.table('migrations').insert({'migration': 'theirs', 'batch': 1});
    await migrator.run();
    await db.table('migrations').insert({'migration': 'zuletzt', 'batch': 2});
    final told = StringBuffer();
    await IOOverrides.runZoned(() async {
      expect(await migrator.rollback(migrations: 1), isEmpty);
      expect(await migrator.rollback(), ['orders']);
      expect(await migrator.reset(), ['users']);
      expect(await migrator.rollback(), isEmpty);
    }, stderr: () => _Told(told));
    expect(await recorded(), ['theirs', 'zuletzt']);
    expect('$told', allOf(contains('[theirs]'), contains('[zuletzt]')));
  });

  test('--step takes the last names of a batch, as Laravel does, and looks '
      'again in that order', () async {
    final migrator = Migrator(db, const [_Table('b'), _Table('a')]);
    // Out of the order of their names: by hand, or with a package's after the
    // app's own.
    expect(await migrator.run(), ['b', 'a']);
    expect(await migrator.rollback(migrations: 1), ['b']);
    expect(await recorded(), ['a']);
    expect(await schema.hasTable('a'), isTrue);
  });

  test('a run forward asks for no order of what is recorded', () async {
    final sent = <String>[];
    addTearDown(db.listen((event) => sent.add(event.sql.toLowerCase())));
    await Migrator(db, const [_Table('a'), _Table('b')]).run();
    expect(sent, contains(contains('from "migrations"')));
    expect(sent, everyElement(isNot(contains('order by'))));
  });

  test('whole batches go back from the last that ran', () async {
    final migrator = Migrator(db, const [_Table('b'), _Table('a')]);
    await migrator.run();
    expect(await migrator.rollback(), ['a', 'b']);
  });

  test('a rollback records only what it took back, whatever the collation '
      'of the table takes for one', () async {
    // As the utf8mb4_unicode_ci of MySQL does.
    await db.statement(
      'CREATE TABLE migrations (id INTEGER PRIMARY KEY AUTOINCREMENT, '
      'migration VARCHAR COLLATE NOCASE NOT NULL, batch INTEGER NOT NULL)',
    );
    await Migrator(db, const [_Table('users', 'create_A')]).run();
    final both = Migrator(db, const [
      _Table('users', 'create_A'),
      _Table('orders', 'create_a'),
    ]);
    expect(await both.run(), ['create_a']);
    expect(await both.rollback(), ['create_a']);
    expect(await recorded(), ['create_A']);
    expect(await schema.hasTable('users'), isTrue);
  });

  test('a migration that is recorded twice is no longer recorded once it is '
      'taken back, as in Laravel', () async {
    final migrator = Migrator(db, const [_Table('users')]);
    await migrator.run();
    await db.table('migrations').insert({'migration': 'users', 'batch': 2});
    expect(await migrator.rollback(migrations: 1), ['users']);
    expect(await recorded(), isEmpty);
    // With a row left, this would make nothing.
    expect(await migrator.run(), ['users']);
    expect(await schema.hasTable('users'), isTrue);
  });

  for (final option in [null, 'off']) {
    test('--step=2 takes two migrations back where one is recorded twice '
        '(lock: ${option ?? 'on'})', () async {
      final own = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'played',
          connections: {
            'played': ConnectionConfig(
              driver: 'played',
              database: ':memory:',
              options: {'migration_lock_timeout': ?option},
            ),
          },
        ),
        drivers: {
          'played': (name, connection) =>
              _Driver(SqliteDriver(path: ':memory:', name: name), lock),
        },
      );
      addTearDown(own.closeAll);
      final migrator = Migrator(own, const [_Table('b'), _Table('a')]);
      for (final again in [
        () => migrator.rollback(migrations: 2),
        migrator.rollback,
        migrator.reset,
      ]) {
        await migrator.run();
        await own.table('migrations').insert({'migration': 'b', 'batch': 1});
        expect(await again(), unorderedEquals(['a', 'b']));
        expect(await own.table('migrations').count(), 0);
      }
    });
  }

  test('--step goes by the last id where the collation takes two names for '
      'one', () async {
    await db.statement(
      'CREATE TABLE migrations (id INTEGER PRIMARY KEY AUTOINCREMENT, '
      'migration VARCHAR COLLATE NOCASE NOT NULL, batch INTEGER NOT NULL)',
    );
    final migrator = Migrator(db, const [
      _Table('users', 'create_A'),
      _Table('orders', 'create_a'),
    ]);
    await migrator.run();
    expect(await migrator.rollback(migrations: 1), ['create_a']);
    expect(await recorded(), ['create_A']);
  });
}

final class _Table extends Migration {
  const _Table(this.table, [String? name]) : name = name ?? table;

  final String table;

  @override
  final String name;

  @override
  Future<void> up(SchemaBuilder schema) => schema.create(table, (t) => t.id());

  @override
  Future<void> down(SchemaBuilder schema) => schema.drop(table);
}

/// The lock of [_Driver], as a test wants it.
final class _Lock {
  bool held = true;

  /// What another process does to its end while the first transaction of a
  /// migration waits for it; once.
  Future<void> Function()? beforeJoin;
}

/// SQLite with a lock that can be lost.
final class _Driver implements AdvisoryLockingDriver {
  _Driver(this._inner, this._lock);

  final SqliteDriver _inner;
  final _Lock _lock;

  @override
  Future<AdvisoryLock?> advisoryLock(
    String name, {
    required Duration wait,
    void Function()? onWait,
  }) async => AdvisoryLock(
    check: () async => _lock.held,
    release: () async {},
    join: (tx) async {
      final other = _lock.beforeJoin;
      _lock.beforeJoin = null;
      if (other == null) {
        return true;
      }
      // Once this transaction has ended, whose turn it is.
      unawaited(Zone.root.run(() => Future(other)));
      return false;
    },
    keepAlive: null,
  );

  @override
  String get name => _inner.name;

  @override
  SqlDialect get dialect => _inner.dialect;

  @override
  bool get isConnected => _inner.isConnected;

  @override
  Future<void> connect() => _inner.connect();

  @override
  Future<void> close() => _inner.close();

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction(body);

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.execute(sql, bindings);

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.select(sql, bindings);
}

final class _Told implements Stdout {
  _Told(this._text);

  final StringBuffer _text;

  @override
  void writeln([Object? object = '']) => _text.writeln(object);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
