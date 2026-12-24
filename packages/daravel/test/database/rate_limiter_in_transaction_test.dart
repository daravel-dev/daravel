import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// `CACHE_LIMITER=database` in a `DB.transaction` on the same connection: an
/// error that ends the transaction, or for which `attempts:` starts it again,
/// is thrown; on PostgreSQL that is every error of a query. After any other,
/// and outside a transaction, the limiter counts by itself.
///
/// On SQLite, and with `DARAVEL_TEST_PG` on PostgreSQL. MySQL and MariaDB:
/// `packages/daravel_mysql/test/limiter_in_transaction_test.dart`.
void main() {
  group('SQLite', () => _tests(null));
  final url = Platform.environment['DARAVEL_TEST_PG'];
  group(
    'PostgreSQL',
    () => _tests(url),
    skip: url == null ? 'no PostgreSQL server given' : false,
  );
}

const _decay = Duration(minutes: 1);

final _calls = <String, Future<Object?> Function(RateLimiter limiter)>{
  'attempt': (limiter) => limiter.attempt('ann', 5, _decay),
  'attempt, failing closed': (limiter) =>
      limiter.attempt('ann', 5, _decay, failClosed: true),
  'attempts': (limiter) => limiter.attempts('ann', _decay),
  'tooManyAttempts': (limiter) => limiter.tooManyAttempts('ann', 5, _decay),
  'availableIn': (limiter) => limiter.availableIn('ann', 5, _decay),
  'clear': (limiter) async => limiter.clear('ann'),
};

void _tests(String? postgres) {
  late Directory dir;
  late Application app;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_limiter_tx_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'CACHE_STORE': 'database',
          'CACHE_LIMITER': 'database',
          if (postgres == null)
            'DB_DATABASE': '${dir.path}/app.sqlite'
          else ...{
            'DB_CONNECTION': 'pgsql',
            'DB_URL': postgres,
          },
        })
        .withDatabaseConnection(
          'other',
          (_) => ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}/other.sqlite',
          ),
        )
        .create();
    await app.boot();
    await app.run(() async {
      final schema = await Schema.builder();
      for (final table in ['cache', 'cache_locks', 'limited', 'locked']) {
        await schema.dropIfExists(table);
      }
      await schema.create('limited', (table) => table.string('name'));
      await schema.create('locked', (table) => table.integer('n'));
      await DB.table('locked').insert({'n': 0});
    });
  });
  tearDown(() async {
    await app.shutdown();
    Container.setRoot(null);
    await deleteTempDirectory(dir);
  });

  RateLimiter limiter() => app.container.make<RateLimiter>();
  Future<void> add() => DB.table('limited').insert({'name': 'a'});
  Future<int> added() => DB.table('limited').count();

  // The `cache` table is missing: no call reaches the store.
  final cause = throwsA(
    isA<QueryException>().having((e) => '$e', 'text', contains('cache')),
  );

  for (final MapEntry(key: name, value: call) in _calls.entries) {
    if (postgres == null) {
      test('$name: the transaction goes on, and the limiter counts by '
          'itself', () async {
        await app.run(() async {
          await DB.transaction(() async {
            await add();
            await call(limiter());
            await DB.transaction(() => call(limiter()));
            await add();
          });
          expect(await added(), 2);
        });
      });
    } else {
      test('$name: its error is the one of the transaction', () async {
        await app.run(() async {
          await expectLater(
            DB.transaction(() async {
              await add();
              await call(limiter());
              await add();
            }),
            cause,
          );
          expect(await added(), 0);
        });
      });

      test('$name: a savepoint around it keeps the transaction', () async {
        await app.run(() async {
          await DB.transaction(() async {
            await add();
            await expectLater(DB.transaction(() => call(limiter())), cause);
            await add();
          });
          expect(await added(), 2);
        });
      });
    }

    test('$name: no error without a transaction on the connection', () async {
      await app.run(() async {
        await call(limiter());
        await DB.transaction(() => call(limiter()), connection: 'other');
        // Inside the one on `other`, the limiter's query is part of the outer
        // transaction, whose connection it is on.
        if (postgres != null) {
          await expectLater(
            DB.transaction(() async {
              await add();
              await DB.transaction(() => call(limiter()), connection: 'other');
            }),
            cause,
          );
          expect(await added(), 0);
        }
        // Work that a committed transaction left behind is not part of it.
        await DB.transaction(() => DB.afterCommit(() async => call(limiter())));
      });
    });
  }

  test('a damaged entry is no error of the transaction', () async {
    await app.run(() async {
      await const CreateCacheTable().up(await Schema.builder());
      await limiter().attempt('ann', 5, _decay);
      await DB.table('cache').update({'value': '{'});
      await DB.transaction(() async {
        await limiter().attempts('ann', _decay);
        await limiter().clear('ann');
        await add();
      });
      expect(await added(), 1);
    });
  });

  test('an error at which SQLite rolls back itself is thrown', () async {
    await app.run(() async {
      await const CreateCacheTable().up(await Schema.builder());
      await limiter().attempt('ann', 5, _decay);
      // As at a disk error: no transaction is open after it.
      for (final event in ['INSERT', 'UPDATE', 'DELETE']) {
        await DB.statement(
          'CREATE TRIGGER gone_$event BEFORE $event ON cache '
          "BEGIN SELECT RAISE(ROLLBACK, 'taken back'); END",
        );
      }
      for (final call in <Future<void> Function()>[
        () => limiter().attempt('ann', 5, _decay),
        () => limiter().clear('ann'),
      ]) {
        await expectLater(
          DB.transaction(() async {
            await add();
            await call();
            await add();
          }),
          throwsA(
            predicate<Object>((e) => '$e'.contains('taken back'), 'the error'),
          ),
        );
      }
      expect(await added(), 0);
    });
  }, skip: postgres != null ? 'of SQLite' : false);

  test('clear: a deadlock is tried again', () async {
    await app.run(() async {
      await const CreateCacheTable().up(await Schema.builder());
      await limiter().attempt('ann', 5, _decay);
      final (theirs, ours) = (Completer<void>(), Completer<void>());
      final other = DB.transaction(() async {
        await DB.statement('SELECT * FROM cache FOR UPDATE');
        theirs.complete();
        await ours.future;
        // Later than the delete, which is the one the server gives up then.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await DB.statement('UPDATE locked SET n = n + 1');
      });
      await theirs.future;
      var tries = 0;
      await DB.transaction(() async {
        tries++;
        await DB.statement('UPDATE locked SET n = n + 10');
        if (!ours.isCompleted) {
          ours.complete();
        }
        await limiter().clear('ann');
        await add();
      }, attempts: 3);
      await other;
      expect(tries, 2);
      expect(await added(), 1);
      expect(await limiter().attempts('ann', _decay), 0);
    });
  }, skip: postgres == null ? 'one connection' : false);
}
