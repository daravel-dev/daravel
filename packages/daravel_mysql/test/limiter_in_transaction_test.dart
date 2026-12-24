@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

const _decay = Duration(minutes: 1);

/// `CACHE_LIMITER=database` in a `DB.transaction` on the same connection: only
/// an error for which `attempts:` starts the transaction again is thrown.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group('the limiter in a transaction', skip: skip, () {
    late Directory dir;
    late Application app;

    Future<void> clean() async {
      final schema = await Schema.builder();
      for (final table in ['cache', 'cache_locks', 'limited', 'locked']) {
        await schema.dropIfExists(table);
      }
    }

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('daravel_limiter_tx_');
      app = Application.configure(basePath: dir.path)
          .withEnv({
            'APP_ENV': 'testing',
            'LOG_CHANNEL': 'null',
            'CACHE_STORE': 'database',
            'CACHE_LIMITER': 'database',
            'DB_CONNECTION': 'mysql',
            'DB_URL': _url!,
          })
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .create();
      await app.boot();
      await app.run(() async {
        await clean();
        final schema = await Schema.builder();
        await schema.create('limited', (table) => table.string('name'));
        await schema.create('locked', (table) => table.integer('n'));
        await DB.table('locked').insert({'n': 0});
      });
    });
    tearDown(() async {
      await app.run(clean);
      await app.shutdown();
      Container.setRoot(null);
      await deleteTempDirectory(dir);
    });

    RateLimiter limiter() => app.container.make<RateLimiter>();
    Future<void> add() => DB.table('limited').insert({'name': 'a'});
    Future<int> added() => DB.table('limited').count();

    test('counts by itself without the table', () async {
      await app.run(() async {
        await DB.transaction(() async {
          await add();
          expect((await limiter().attempt('ann', 5, _decay)).degraded, isTrue);
          expect(await limiter().attempts('ann', _decay), 1);
          await limiter().availableIn('ann', 5, _decay);
          await limiter().clear('ann');
          await add();
        });
        expect(await added(), 2);
      });
    });

    test('counts by itself for a counter that is no number', () async {
      await app.run(() async {
        await const CreateCacheTable().up(await Schema.builder());
        await limiter().attempt('ann', 5, _decay);
        await DB.table('cache').update({'value': '"text"'});
        await DB.transaction(() async {
          await add();
          expect((await limiter().attempt('ann', 5, _decay)).degraded, isTrue);
          await add();
        });
        expect(await added(), 2);
      });
    });

    for (final (name, call) in <(String, Future<void> Function())>[
      ('attempt', () => limiter().attempt('ann', 5, _decay)),
      ('clear', () => limiter().clear('ann')),
    ]) {
      test('$name: a deadlock is tried again', () async {
        await app.run(() async {
          await const CreateCacheTable().up(await Schema.builder());
          await limiter().attempt('ann', 5, _decay);
          final (theirs, ours) = (Completer<void>(), Completer<void>());
          final other = DB.transaction(() async {
            // More changes than the other one: the server gives that one up.
            for (var i = 0; i < 50; i++) {
              await DB.table('limited').insert({'name': 'theirs'});
            }
            await DB.statement('SELECT * FROM cache FOR UPDATE');
            theirs.complete();
            await ours.future;
            await Future<void>.delayed(const Duration(milliseconds: 300));
            await DB.statement('UPDATE locked SET n = n + 1');
          });
          await theirs.future;
          var tries = 0;
          Object? inside;
          await DB.transaction(() async {
            tries++;
            await DB.statement('UPDATE locked SET n = n + 10');
            if (!ours.isCompleted) {
              ours.complete();
            }
            try {
              await call();
            } on Object catch (error) {
              inside = error;
              rethrow;
            }
          }, attempts: 3);
          await other;
          expect(tries, 2);
          expect('$inside', contains('1213'), reason: 'thrown by the limiter');
        });
      });
    }
  });
}
