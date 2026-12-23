import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart' show ownPostgresDatabase;

final class Sync extends Job {
  const Sync(this.number, this.of);

  final int number;
  final String of;

  @override
  String get jobName => 'sync';
  @override
  Duration get debounceFor => const Duration(seconds: 30);
  @override
  String get debounceId => of;
  @override
  Map<String, Object?> toJson() => {'number': number, 'of': of};
  @override
  Future<void> handle(JobContext ctx) async => _ran.add(number);
}

final List<int> _ran = [];

void main() {
  group('sqlite', () {
    debounceLockTests(
      () => {'DB_CONNECTION': 'sqlite', 'DB_DATABASE': ':memory:'},
      atOnce: false,
    );
  });
  test('with the cache table on a connection of its own, a transaction there '
      'takes the name back when it fails', () async {
    _ran.clear();
    final app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'memory',
          'QUEUE_UNIQUE_LOCK_STORE': 'locks',
        })
        .withDatabaseConnection(
          'locks',
          (_) => const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        )
        .withCacheStore(
          'locks',
          (c) => DatabaseStore(c.make<DatabaseManager>(), connection: 'locks'),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await const CreateCacheTable().up(await Schema.builder('locks'));
      Future<String?> owner() => Queue.manager.processor.debounceStore!()!
          .get<String>(JobProcessor.debounceKey(const Sync(0, 'a')));
      Future<void> dispatch(int number) =>
          Queue.manager.push(Sync(number, 'a'), afterCommit: false);

      await dispatch(1);
      final first = await owner();
      expect(first, isNotNull);
      await DB.transaction(() async {
        await dispatch(2);
        // The transaction of the default connection knows nothing of it.
        expect(await owner(), isNot(first));
      }, connection: 'locks');
      final second = await owner();
      expect(second, isNot(first));
      await expectLater(
        DB.transaction(() async {
          await dispatch(3);
          expect(await owner(), isNot(second));
          throw const FormatException('rolled back');
        }, connection: 'locks'),
        throwsFormatException,
      );
      expect(await owner(), second);

      // The name cannot be written: the transaction hears of it, a dispatch
      // outside one does not fail.
      final locks = await app.container.make<DatabaseManager>().executor(
        'locks',
      );
      await locks.execute(
        'CREATE TRIGGER refused BEFORE UPDATE ON cache '
        "WHEN NEW.key LIKE '%laravel_debounced_job:%' "
        "BEGIN SELECT RAISE(ABORT, 'refused'); END",
      );
      await expectLater(
        DB.transaction(() => dispatch(4), connection: 'locks'),
        throwsA(isA<QueryException>()),
      );
      await dispatch(5);
      expect(await owner(), second);
    });
  });

  for (final outside in [true, false]) {
    test('the newest runs although the COMMIT of its transaction had no '
        'answer, and so does the one before (dispatched '
        '${outside ? 'outside' : 'inside'} a transaction)', () async {
      _ran.clear();
      Clock.fake(DateTime.utc(2026, 12, 22, 8));
      addTearDown(Clock.restore);
      late _LosingSqlite driver;
      final app = Application.configure(basePath: '.')
          .withEnv({
            'APP_ENV': 'testing',
            'LOG_CHANNEL': 'null',
            'DB_CONNECTION': 'sqlite',
            'DB_DATABASE': ':memory:',
            'QUEUE_CONNECTION': 'database',
            'CACHE_STORE': 'database',
          })
          .withDatabaseDriver(
            'sqlite',
            (name, config) =>
                driver = _LosingSqlite(SqliteDriver.fromConfig(name, config)),
          )
          .withJobs([
            JobDefinition(
              'sync',
              (json) => Sync(json['number']! as int, json['of']! as String),
            ),
          ])
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        await const CreateCacheTable().up(await Schema.builder());
        await const CreateJobsTable().up(await Schema.builder());
        Future<void> dispatch(int number) =>
            Queue.manager.push(Sync(number, 'a'), afterCommit: false);
        Future<String?> owner() => Queue.manager.processor.debounceStore!()!
            .get<String>(JobProcessor.debounceKey(const Sync(0, 'a')));

        outside ? await dispatch(1) : await DB.transaction(() => dispatch(1));
        final first = await owner();
        await expectLater(
          DB.transaction(() async {
            await dispatch(2);
            driver.loses = true;
          }),
          throwsA(isA<UnknownCommitException>()),
        );
        expect(await DB.table('jobs').count(), 2);
        // The older one keeps the name, and is not newer for that.
        expect(await owner(), first);
        Clock.travel(const Duration(minutes: 1));
        await QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true));
        expect(_ran, [1, 2]);

        // The next one goes on above it.
        await dispatch(3);
        await dispatch(4);
        Clock.travel(const Duration(minutes: 1));
        await QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true));
        expect(_ran, [1, 2, 4]);
      });
    });
  }

  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    group('pgsql', () {
      late String own;
      setUpAll(() async {
        own = await ownPostgresDatabase(url, 'debounce_lock');
      });
      debounceLockTests(() => databaseEnvironment('pgsql', own));
    }, tags: 'integration');
  }
}

/// The settings of the database at [url].
Map<String, String> databaseEnvironment(String connection, String url) {
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  return {
    'DB_CONNECTION': connection,
    'DB_HOST': uri.host,
    'DB_PORT': '${uri.port}',
    'DB_DATABASE': uri.path.replaceFirst('/', ''),
    'DB_USERNAME': user.first,
    'DB_PASSWORD': user.length > 1 ? Uri.decodeComponent(user[1]) : '',
    'DB_SSLMODE': 'disable',
    'DB_POOL_SIZE': '20',
  };
}

/// Debounced dispatches with their owner in the `cache` table of
/// [environment]: transactions that dispatch one job at once wait for each
/// other and none fails, and of all of them one job runs. Not [atOnce] on a
/// database that has one connection. `daravel_mysql` runs these on MySQL and
/// MariaDB.
void debounceLockTests(
  Map<String, String> Function() environment, {
  bool atOnce = true,
  ApplicationBuilder Function(ApplicationBuilder builder)? configure,
}) {
  const tables = ['cache', 'cache_locks', 'jobs', 'job_batches', 'failed_jobs'];
  late Application app;

  Future<void> drop() => app.run(() async {
    for (final table in tables) {
      await (await Schema.builder()).dropIfExists(table);
    }
  });

  setUp(() async {
    _ran.clear();
    Clock.fake(DateTime.utc(2026, 12, 22, 8));
    final builder = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'database',
          'CACHE_STORE': 'database',
          ...environment(),
        })
        .withJobs([
          JobDefinition(
            'sync',
            (json) => Sync(json['number']! as int, json['of']! as String),
          ),
        ]);
    app = (configure?.call(builder) ?? builder).create();
    await app.boot();
    await drop();
    await app.run(() async {
      await const CreateCacheTable().up(await Schema.builder());
      await const CreateJobsTable().up(await Schema.builder());
    });
  });
  tearDown(() async {
    Clock.restore();
    await drop();
    await app.shutdown();
  });

  Future<void> push(int number, String of) =>
      app.run(() => Queue.push(Sync(number, of)));
  Future<void> pushInside(int number, String of) => app.run(
    () => DB.transaction(
      () => Queue.manager.push(Sync(number, of), afterCommit: false),
    ),
  );
  Future<void> work() async {
    Clock.travel(const Duration(minutes: 1));
    await app.run(
      () =>
          QueueWorker(Queue.manager)
              .run(const WorkerOptions(stopWhenEmpty: true)),
    );
  }

  Future<bool> refusesOldReads() async {
    if (environment()['DB_CONNECTION'] != 'mysql') {
      return false;
    }
    final setting = await DB.select(
      "SHOW VARIABLES LIKE 'innodb_snapshot_isolation'",
    );
    return setting.isNotEmpty && setting.single.values.last == 'ON';
  }

  Future<List<Map<String, Object?>>> counters() => app.run(
    () => DB.table('cache').where('key', 'like', '%debounced_job_order%').get(),
  );

  test('the newest runs, inside a transaction and outside', () async {
    await push(1, 'a');
    await pushInside(2, 'a');
    await pushInside(3, 'a');
    await push(4, 'a');
    await work();
    expect(_ran, [4]);
    // One counter, whatever the id.
    expect(await counters(), hasLength(1));
  });

  test('an id whose key fills the column is taken', () async {
    final prefix = app.config.section<CacheConfig>().prefix;
    final id =
        'x' *
        (255 - '$prefix${JobProcessor.debounceKey(const Sync(0, ''))}'.length);
    expect('$prefix${JobProcessor.debounceKey(Sync(0, id))}', hasLength(255));
    await push(1, id);
    await push(2, id);
    await work();
    expect(_ran, [2]);
  });

  test('a counter that expired, or that the store lost behind the owner it '
      'still has, goes on above it', () async {
    final key = JobProcessor.debounceKey(const Sync(0, 'a'));
    await push(1, 'a');
    await app.run(
      () => DB
          .table('cache')
          .where('key', 'like', '%debounced_job_order%')
          .update({'expiration': 1}),
    );
    await push(2, 'a');
    final keys = await app.run(
      () async => Queue.manager.processor.debounceStore!()!,
    );
    // From a machine whose clock is a day ahead.
    final ahead = DateTime.now()
        .add(const Duration(days: 1))
        .microsecondsSinceEpoch;
    await keys.put(key, '$ahead:random');
    await push(3, 'a');
    final owner = (await keys.get<String>(key))!;
    expect(int.parse(owner.split(':').first), greaterThan(ahead));
    await work();
    expect(_ran, [3]);
  });

  test('an owner that this framework cannot read, such as one of Laravel, is '
      'replaced', () async {
    final key = JobProcessor.debounceKey(const Sync(0, 'a'));
    final prefix = app.config.section<CacheConfig>().prefix;
    await app.run(
      () => DB.table('cache').insert({
        'key': '$prefix$key',
        'value': 's:5:"owner";',
        'expiration': DatabaseStore.foreverExpiration,
      }),
    );
    await push(1, 'a');
    final keys = await app.run(
      () async => Queue.manager.processor.debounceStore!()!,
    );
    expect(await keys.get<String>(key), isNotNull);
    await push(2, 'a');
    await work();
    expect(_ran, [2]);
  });

  test('on a queue outside the database the newest is noted once the '
      'transaction has committed, not inside', () async {
    final key = JobProcessor.debounceKey(const Sync(0, 'a'));
    Future<String?> owner() =>
        Queue.manager.processor.debounceStore!()!.get<String>(key);
    Future<void> dispatch(int number, {bool fail = false}) => app.run(
      () => DB.transaction(() async {
        final before = await owner();
        await Queue.manager.push(
          Sync(number, 'a'),
          connection: 'memory',
          afterCommit: false,
        );
        // An error of that statement would end the transaction, and nobody
        // would hear of it.
        expect(await owner(), before);
        if (fail) {
          throw const FormatException('rolled back');
        }
      }),
    );
    await dispatch(1);
    final first = await app.run(owner);
    expect(first, isNotNull);
    await dispatch(2);
    final second = await app.run(owner);
    expect(second, isNot(first));
    await expectLater(dispatch(3, fail: true), throwsFormatException);
    expect(await app.run(owner), second);
  });

  test('a cache table named with its schema counts too', () async {
    final settings = environment();
    final schema = switch (settings['DB_CONNECTION']) {
      'sqlite' => 'main',
      'pgsql' => 'public',
      _ => settings['DB_DATABASE'],
    };
    const ttl = Duration(hours: 1);
    await app.run(() async {
      final store = DatabaseStore(
        app.container.make<DatabaseManager>(),
        table: '$schema.cache',
      );
      expect(await store.raise('count', 100, ttl: ttl), 100);
      expect(await store.raise('count', 5, ttl: ttl), 101);
      expect(await store.raise('count', 500, ttl: ttl), 500);
      final inside = await DB.transaction(
        () => store.raise('count', 1, ttl: ttl),
      );
      expect(inside, 501);
    });
  });

  if (!atOnce) {
    return;
  }

  for (final (counter, prepare) in <(String, Future<void> Function())>[
    ('missing', () async {}),
    ('there', () => push(0, 'a')),
    (
      'expired',
      () async {
        await push(0, 'a');
        await app.run(() => DB.table('cache').update({'expiration': 1}));
      },
    ),
  ]) {
    test('transactions that dispatch one job at once all commit (the counter '
        'is $counter)', () async {
      await prepare();
      await Future.wait([for (var i = 1; i <= 20; i++) pushInside(i, 'a')]);
      await work();
      expect(_ran, hasLength(1));
    });

    test('two such transactions, again and again (the counter is '
        '$counter)', () async {
      for (var round = 0; round < 15; round++) {
        await prepare();
        await Future.wait([pushInside(1, 'a'), pushInside(2, 'a')]);
      }
      await work();
      expect(_ran, hasLength(1));
    });
  }

  // MariaDB 11.6 and later refuse to write a row that changed since the
  // transaction first read (error 1020), here the counter, and undo the whole
  // transaction.
  for (final attempts in [1, 2]) {
    test('a transaction that read before another one dispatched the job can '
        'dispatch it too, on MariaDB at its next attempt '
        '(attempts: $attempts)', () async {
      await push(0, 'a');
      final outside = Zone.current;
      var tried = 0;
      Object? refused;
      await app.run(() async {
        try {
          await DB.transaction(() async {
            await DB.table('cache').count();
            if (++tried == 1) {
              await outside.run(() => push(1, 'a'));
            }
            await Queue.manager.push(const Sync(2, 'a'), afterCommit: false);
          }, attempts: attempts);
        } on QueryException catch (error) {
          refused = error;
        }
      });
      final refuses = await app.run(refusesOldReads);
      expect(tried, refuses ? attempts : 1);
      expect(
        refused,
        refuses && attempts == 1
            ? isA<QueryException>().having(
                (e) => '$e',
                'message',
                contains('1020'),
              )
            : isNull,
      );
      await work();
      expect(_ran, [refused == null ? 2 : 1]);
    });
  }

  test('of a burst outside a transaction one job runs', () async {
    for (var round = 0; round < 5; round++) {
      _ran.clear();
      await Future.wait([for (var i = 0; i < 50; i++) push(i, 'b$round')]);
      await work();
      expect(_ran, hasLength(1), reason: 'round $round');
    }
  });
}

final class _Lost implements UnknownCommitException {
  const _Lost();

  @override
  Object get cause => 'the network';
}

/// SQLite whose next COMMIT is done and has no answer, once [loses] is set.
final class _LosingSqlite implements DatabaseDriver {
  _LosingSqlite(this._inner);

  final SqliteDriver _inner;
  bool loses = false;

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    final result = await _inner.transaction(body);
    if (loses) {
      loses = false;
      throw const _Lost();
    }
    return result;
  }

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.select(sql, bindings);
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
}
