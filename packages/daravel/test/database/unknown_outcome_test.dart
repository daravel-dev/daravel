@Tags(['integration', 'resilience'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/store_server.dart';

/// What is saved, or may be, although a transaction around it rolls back: it
/// is not written again by `attempts:`, by a client told `503`, or by a repeat
/// of an idempotent request.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('unknown outcomes (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  for (final client in ['daravel', 'package']) {
    group(
      'PostgreSQL, client $client',
      () => unknownOutcomeTests(
        StoreServer.postgres(url, 'outcome_$client'),
        env: {'DB_PGSQL_CLIENT': client},
      ),
    );
  }
}

/// An error of the application that says nothing of what caused it.
final class Busy implements Exception {
  Busy();
}

/// The suite, for each server. `daravel_mysql/test/database_stores_test.dart`
/// runs it on MySQL and MariaDB.
void unknownOutcomeTests(
  StoreServer server, {
  Map<String, String> env = const {},
}) {
  server.prepare();
  final isPostgres = server.connection == 'pgsql';
  late int runs;
  late ServerProxy proxy;
  late ServerProxy otherProxy;
  late Future<void> Function() body;

  /// What the client is told when [body] throws no error.
  late int status;
  late Future<Response> Function(Future<Response> Function() route) around;

  /// [options] are those of the other connection.
  Future<Application> boot({Map<String, String> options = const {}}) async {
    runs = 0;
    status = 200;
    around = (route) => route();
    proxy = await server.proxy();
    otherProxy = await server.proxy();
    return server.boot(
      proxy: proxy,
      env: {...env, 'DB_POOL_SIZE': '2'},
      build: (builder) => builder
          .withDatabaseConnection('other', (_) {
            final at = ConnectionConfig.fromUrl(
              '${Uri.parse(server.address).replace(host: '127.0.0.1', port: otherProxy.port)}',
            );
            return ConnectionConfig(
              driver: at.driver,
              host: at.host,
              port: at.port,
              database: at.database,
              username: at.username,
              password: at.password,
              options: {...at.options, ...options},
            );
          })
          .withExceptions((handler) => handler.unavailable<Busy>())
          .withRouting(
            apiPrefix: '',
            api: (router) => router
                .post('/run', (_) {
                  runs++;
                  return body().then(
                    (_) => Response.json(const {}, status: status),
                  );
                })
                .middleware([
                  FunctionalMiddleware(
                    (request, next) => around(() => next(request)),
                  ),
                ])
                .idempotent(),
          ),
    );
  }

  Future<Response> send(Application app, {String key = 'key-1'}) => app.handle(
    Request.fake(
      method: 'POST',
      path: '/run',
      json: const {'a': 1},
      headers: {'accept': 'application/json', 'idempotency-key': key},
    ),
  );

  Future<void> insert(String item, [String? connection]) async {
    await DB.table('orders', connection: connection).insert({'item': item});
  }

  /// An insert on the other connection whose answer never comes.
  Future<void> lostInsert() {
    otherProxy.cutAfter = 'charge';
    return insert('charge', 'other');
  }

  /// The orders of [item]; with [atLeast] they have ten seconds to be that many,
  /// for the server may still be at a statement whose client has gone.
  Future<int> count(String item, {int atLeast = 0}) async {
    final admin = await server.boot();
    final waited = Stopwatch()..start();
    var counted = 0;
    do {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      counted = await admin.run(
        () => DB.table('orders').where('item', item).count(),
      );
    } while (counted < atLeast && waited.elapsed < const Duration(seconds: 10));
    return counted;
  }

  /// Fails as a deadlock does, which `attempts:` tries again after.
  Future<void> deadlock() => DB.unprepared(
    isPostgres
        ? r"DO $$ BEGIN RAISE EXCEPTION 'x' USING ERRCODE = '40001'; END $$"
        : "SIGNAL SQLSTATE '40001' SET MYSQL_ERRNO = 1213",
  );

  test('a deadlock is tried again', () async {
    final app = await boot();
    await app.run(
      () => DB.transaction(() async {
        await insert('desk');
        if (++runs == 1) {
          await deadlock();
        }
      }, attempts: 3),
    );
    expect(runs, 2);
    expect(await count('desk', atLeast: 1), 1);
  });

  /// Two transactions that meet in their first try, of which the server lets
  /// one go on: [work] does what brings that about, and calls `meet` between.
  Future<void> collide(
    Future<void> Function(int one, Future<void> Function() meet) work,
  ) async {
    final app = await boot();
    final met = Completer<void>();
    var waiting = 0, committed = 0;
    Future<void> meet() {
      if (++waiting == 2) {
        met.complete();
      }
      return met.future;
    }

    await app.run(() async {
      await insert('first');
      await insert('second');
      await Future.wait([
        for (final one in [0, 1])
          DB.transaction(() async {
            runs++;
            await DB.afterCommit(() => committed++);
            await insert('charge', 'other');
            await work(one, meet);
            await insert('desk');
          }, attempts: 5),
      ]);
    });
    expect(runs, greaterThan(2));
    expect(committed, 2);
    expect(await count('desk', atLeast: 2), 2);
    // As the guide says: what the other connection has confirmed is there once
    // for each try.
    expect(await count('charge', atLeast: runs), runs);
  }

  test('a deadlock of two is tried again as a whole', () async {
    await collide((one, meet) async {
      final rows = ['first', 'second'];
      for (final item in one == 0 ? rows : rows.reversed) {
        await DB.table('orders').where('id', item == 'first' ? 1 : 2).update({
          'item': item,
        });
        await meet();
      }
    });
  });

  if (isPostgres) {
    test('so is a serialization failure of two', () async {
      await collide((one, meet) async {
        await DB.statement('SET TRANSACTION ISOLATION LEVEL SERIALIZABLE');
        await DB.table('orders').where('item', 'desk').count();
        await meet();
      });
    });
  }

  test('a body whose last statement is a COMMIT has committed', () async {
    final app = await boot();
    final heard = <String>[];
    await app.run(
      () => DB.transaction(() async {
        runs++;
        await DB.afterCommit(() => heard.add('commit'));
        DB.afterRollback(() => heard.add('rollback'));
        await insert('desk');
        await DB.unprepared('COMMIT');
      }, attempts: 3),
    );
    expect(runs, 1);
    expect(heard, ['commit']);
    expect(await count('desk', atLeast: 1), 1);
  });

  Matcher saysItMayBeLost(String what) => throwsA(
    isA<StateError>().having(
      (error) => error.message,
      'message',
      allOf(
        contains('with $what, so its work may be lost'),
        contains('throw in it'),
      ),
    ),
  );

  group('a body that rolls its transaction back with SQL is no success:', () {
    /// A transaction with [work] behind an insert, tried up to three times.
    Future<void> refused(
      Future<void> Function() work,
      String statement, {
      int charges = 0,
    }) async {
      final app = await boot();
      final heard = <String>[];
      final events = <TransactionEvent>[];
      await app.run(() async {
        DB.manager.listenTransactions(events.add);
        await expectLater(
          DB.transaction(() async {
            runs++;
            await DB.afterCommit(() => heard.add('commit'));
            DB.afterRollback(() => heard.add('rollback'));
            await insert('desk');
            await work();
          }, attempts: 3),
          saysItMayBeLost('$statement as SQL'),
        );
      });
      expect(runs, 1);
      expect(heard, ['rollback']);
      expect(events.last, isA<DbTransactionRolledBack>());
      expect(await count('desk'), 0);
      expect(await count('charge', atLeast: charges), charges);
      // The next to use the connection has a clean one.
      await app.run(() => DB.transaction(() => insert('stool')));
      expect(await count('stool', atLeast: 1), 1);
    }

    for (final (text, statement) in [
      ('ROLLBACK', 'ROLLBACK'),
      ('  /* it */ rollback work;', 'ROLLBACK WORK'),
      ('ROLLBACK; SELECT 1', 'ROLLBACK'),
      ('SELECT 1; ROLLBACK', 'ROLLBACK'),
      if (isPostgres) ...[('ABORT', 'ABORT'), ('ROLLBACK; BEGIN', 'ROLLBACK')],
      ('ROLLBACK AND CHAIN', 'ROLLBACK AND CHAIN'),
    ]) {
      test(text, () => refused(() => DB.unprepared(text), statement));
    }

    test('as one statement', () {
      return refused(() => DB.statement('ROLLBACK'), 'ROLLBACK');
    });

    test('and what it writes after AND CHAIN goes too', () {
      return refused(() async {
        await DB.unprepared('ROLLBACK AND CHAIN');
        await insert('charge');
      }, 'ROLLBACK AND CHAIN');
    });

    test('nobody waits for it', () {
      return refused(
        () async => unawaited(DB.unprepared('ROLLBACK')),
        'ROLLBACK',
      );
    });

    test('in one inside another, which goes on', () async {
      final app = await boot();
      await app.run(
        () => DB.transaction(() async {
          await insert('desk');
          await expectLater(
            DB.transaction(() async {
              await insert('charge', 'other');
              await DB.manager.statement('ROLLBACK', const [], 'other');
            }, connection: 'other'),
            saysItMayBeLost('ROLLBACK as SQL'),
          );
        }),
      );
      expect(await count('desk', atLeast: 1), 1);
      expect(await count('charge'), 0);
    });

    if (!isPostgres) {
      test('and what it writes after a START TRANSACTION goes too', () {
        return refused(() async {
          await DB.unprepared('ROLLBACK');
          await DB.unprepared('START TRANSACTION');
          await insert('charge');
        }, 'ROLLBACK');
      });
    }

    test('a script that fails after it, which the body catches', () {
      return refused(() async {
        await expectLater(
          DB.unprepared('ROLLBACK; SELECT * FROM missing'),
          throwsA(isA<QueryException>()),
        );
      }, 'ROLLBACK');
    });

    test('nor is it tried again for a deadlock in the same script', () async {
      final app = await boot();
      final deadlock = isPostgres
          ? r"DO $$ BEGIN RAISE EXCEPTION 'x' USING ERRCODE = '40001'; END $$"
          : "SIGNAL SQLSTATE '40001' SET MYSQL_ERRNO = 1213";
      await app.run(
        () => expectLater(
          DB.transaction(() async {
            runs++;
            await insert('desk');
            await DB.unprepared('ROLLBACK AND CHAIN; $deadlock');
          }, attempts: 3),
          throwsA(isA<QueryException>()),
        ),
      );
      expect(runs, 1);
    });

    test('nor is it tried again for a deadlock after it', () async {
      final app = await boot();
      await app.run(
        () => expectLater(
          DB.transaction(() async {
            runs++;
            await insert('desk');
            await DB.unprepared('ROLLBACK AND CHAIN');
            await deadlock();
          }, attempts: 3),
          throwsA(isA<QueryException>()),
        ),
      );
      expect(runs, 1);
    });
  });

  group('no end of the transaction is', () {
    for (final (name, work) in <(String, Future<void> Function())>[
      (
        'a ROLLBACK TO a savepoint of its own',
        () async {
          await DB.unprepared('SAVEPOINT mine');
          await insert('charge');
          await DB.unprepared('ROLLBACK TO SAVEPOINT mine');
        },
      ),
      (
        'one in a script',
        () => DB.unprepared(
          "SAVEPOINT mine; INSERT INTO orders (item) VALUES ('charge'); "
          'ROLLBACK TO mine; SELECT 1',
        ),
      ),
      ('the word in a text', () async => DB.select("SELECT '; ROLLBACK' AS a")),
      (
        'a savepoint that fails, which the body catches',
        () async {
          try {
            await DB.transaction(() async {
              await insert('charge');
              throw Busy();
            });
          } on Busy {
            // The body goes on.
          }
        },
      ),
    ]) {
      test(name, () async {
        final app = await boot();
        var committed = 0;
        await app.run(
          () => DB.transaction(() async {
            await DB.afterCommit(() => committed++);
            await insert('desk');
            await work();
          }),
        );
        expect(committed, 1);
        expect(await count('desk', atLeast: 1), 1);
        expect(await count('charge'), 0);
      });
    }

    for (final (script, tells) in [
      // What is open behind it is still the first: nothing in it begins another.
      ('SELECT * FROM missing; ROLLBACK', true),
      (
        'SELECT * FROM missing; ROLLBACK; BEGIN; SELECT 1',
        env['DB_PGSQL_CLIENT'] != 'package',
      ),
    ]) {
      test(
        'a script that fails before its ROLLBACK, where '
        '${tells ? 'somebody' : 'nobody'} tells how far it came: $script',
        () async {
          final app = await boot();
          final done = app.run(
            () => DB.transaction(() async {
              await insert('desk');
              await DB.unprepared('SAVEPOINT mine');
              await expectLater(
                DB.unprepared(script),
                throwsA(isA<QueryException>()),
              );
              await DB.unprepared('ROLLBACK TO SAVEPOINT mine');
            }),
          );
          tells
              ? await done
              : await expectLater(done, throwsA(isA<StateError>()));
          expect(await count('desk', atLeast: tells ? 1 : 0), tells ? 1 : 0);
        },
      );
    }
  });

  test('a migration may roll back what it runs in, and goes on', () async {
    final app = await boot();
    await app.run(() async {
      final schema = SchemaBuilder(await DB.manager.executor());
      await schema.dropIfExists('migrations');
      addTearDown(
        () => app.run(() async {
          await SchemaBuilder(await DB.manager.executor())
              .dropIfExists('migrations');
        }),
      );
      final ran = await Migrator(DB.manager, [
        _Migration(() async {
          await insert('desk');
          await DB.unprepared('ROLLBACK AND CHAIN');
          await insert('chair');
        }),
      ]).run();
      expect(ran, ['a_migration']);
      expect(await DB.table('migrations').count(), 1);
    });
    expect(await count('desk'), 0);
    expect(await count('chair', atLeast: 1), 1);
  });

  group('of several ends the last one counts:', () {
    final begin = isPostgres ? 'BEGIN' : 'START TRANSACTION';
    const charge = "INSERT INTO orders (item) VALUES ('charge')";
    Future<void> caught(Future<void> Function() work) =>
        expectLater(work(), throwsA(isA<QueryException>()));

    for (final (name, work, saved, rows)
        in <(String, Future<void> Function(), bool, List<String>)>[
          (
            'a script that commits what came after its ROLLBACK',
            () => DB.unprepared('ROLLBACK; $begin; $charge; COMMIT'),
            true,
            ['charge'],
          ),
          (
            'work that runs alone after a ROLLBACK',
            () => DB.unprepared('ROLLBACK; $charge'),
            false,
            ['charge'],
          ),
          (
            'a ROLLBACK after a COMMIT',
            () async {
              await DB.unprepared('COMMIT AND CHAIN');
              await insert('charge');
              await DB.unprepared('ROLLBACK');
            },
            false,
            ['desk'],
          ),
          (
            'a script that fails in the transaction it has begun',
            () => caught(
              () => DB.unprepared('ROLLBACK; $begin; SELECT * FROM missing'),
            ),
            false,
            [],
          ),
          (
            'a script that fails after a ROLLBACK that is not its first',
            () => caught(
              () => DB.unprepared('SELECT 1; ROLLBACK; SELECT * FROM missing'),
            ),
            false,
            [],
          ),
          if (isPostgres) ...[
            (
              'a column named event before a ROLLBACK',
              () => DB.unprepared(
                'CREATE TABLE audit (event TEXT); ROLLBACK; BEGIN',
              ),
              false,
              [],
            ),
            (
              'a ROLLBACK behind a comment in a comment',
              () => DB.unprepared('/* a /* b */ */ ROLLBACK'),
              false,
              [],
            ),
            for (final commit in [
              'COMMIT',
              'COMMIT AND CHAIN',
              'COMMIT; BEGIN',
            ])
              (
                'a $commit that the server refuses, for a statement had failed',
                () async {
                  await caught(() => DB.select('SELECT * FROM missing'));
                  await DB.unprepared(commit);
                },
                false,
                [],
              ),
            (
              'a ROLLBACK TO in a script with a COMMIT',
              () => DB.unprepared(
                'COMMIT; BEGIN; SAVEPOINT mine; ROLLBACK TO mine; SELECT 1',
              ),
              true,
              ['desk'],
            ),
          ] else ...[
            (
              'a ROLLBACK, a START TRANSACTION and a COMMIT, one by one',
              () async {
                await DB.statement('ROLLBACK');
                await DB.statement('START TRANSACTION');
                await insert('charge');
                await DB.statement('COMMIT');
              },
              true,
              ['charge'],
            ),
            (
              'a dump whose first comment is run',
              () => DB.unprepared(
                '/*!40101 SET NAMES utf8mb4 */; $charge; COMMIT',
              ),
              true,
              ['charge', 'desk'],
            ),
            (
              'a table that was there already, though CREATE commits',
              () => caught(() => DB.statement('CREATE TABLE orders (id INT)')),
              true,
              ['desk'],
            ),
          ],
        ]) {
      test(name, () async {
        final app = await boot();
        final heard = <String>[];
        final done = app.run(
          () => DB.transaction(() async {
            runs++;
            await DB.afterCommit(() => heard.add('commit'));
            DB.afterRollback(() => heard.add('rollback'));
            await insert('desk');
            await work();
          }, attempts: 3),
        );
        saved
            ? await done
            : await expectLater(done, throwsA(isNot(isA<TestFailure>())));
        expect(runs, 1);
        // They are those of the desk.
        final isThere = saved && rows.contains('desk');
        expect(heard, [isThere ? 'commit' : 'rollback']);
        expect([
          for (final item in ['charge', 'desk'])
            if (await count(item, atLeast: rows.contains(item) ? 1 : 0) == 1)
              item,
        ], rows);
      });
    }

    if (!isPostgres) {
      for (final (end, rows) in [('COMMIT', 1), ('ROLLBACK', 0)]) {
        test('a procedure with a $end: nobody says which it was', () async {
          final app = await boot();
          await app.run(() async {
            await DB.unprepared('DROP PROCEDURE IF EXISTS ends_it');
            await DB.unprepared('CREATE PROCEDURE ends_it() BEGIN $end; END');
            await expectLater(
              DB.transaction(() async {
                runs++;
                await insert('desk');
                await DB.unprepared('CALL ends_it()');
              }, attempts: 3),
              saysItMayBeLost(
                'CALL as SQL (it is not known whether that saved the work)',
              ),
            );
            await DB.unprepared('DROP PROCEDURE ends_it');
          });
          expect(runs, 1);
          expect(await count('desk', atLeast: rows), rows);
        });
      }
    }
  });

  for (final (verb, comment) in [
    ('ROLLBACK TO', ''),
    ('RELEASE', ''),
    // The text of the application, whatever it names.
    ('ROLLBACK TO', ' /* daravel_sp_2 */'),
    ('RELEASE', ' /* daravel_sp_2 */'),
  ]) {
    test('a savepoint that goes with a $verb one around it$comment is an '
        'error, and none of its callbacks after a commit run', () async {
      final app = await boot();
      final heard = <String>[];
      await app.run(
        () => expectLater(
          DB.transaction(() async {
            await insert('desk');
            await DB.statement('SAVEPOINT mine');
            await DB.transaction(() async {
              await DB.afterCommit(() => heard.add('commit'));
              await insert('charge');
              await DB.statement('$verb SAVEPOINT mine$comment');
            });
          }),
          throwsA(isA<QueryException>()),
        ),
      );
      expect(heard, isEmpty);
      expect(await count('desk'), 0);
      expect(await count('charge'), 0);
    });
  }

  for (final verb in ['ROLLBACK TO', 'RELEASE']) {
    test('a savepoint that goes with a $verb that of a DB.transaction around '
        'it, by its name, is an error too', () async {
      final app = await boot();
      final heard = <String>[];
      await app.run(() async {
        await expectLater(
          DB.transaction(() async {
            await insert('desk');
            await DB.transaction(() async {
              await insert('lamp');
              // Nothing is sent after it that would fail for another reason.
              await DB.transaction(() async {
                await DB.afterCommit(() => heard.add('commit'));
                await insert('charge');
                await DB.statement('$verb SAVEPOINT daravel_sp_2');
              });
            });
          }),
          throwsA(isA<QueryException>()),
        );
      });
      expect(heard, isEmpty);
      for (final item in ['desk', 'lamp', 'charge']) {
        expect(await count(item), 0, reason: item);
      }
    });
  }

  test('a savepoint after a ROLLBACK TO is as every other', () async {
    final app = await boot();
    await app.run(
      () => DB.transaction(() async {
        await DB.statement('SAVEPOINT mine');
        await insert('desk');
        await DB.statement('ROLLBACK TO SAVEPOINT mine');
        await DB.transaction(() => insert('charge'));
      }),
    );
    expect(await count('desk'), 0);
    expect(await count('charge', atLeast: 1), 1);
  });

  for (final end in ['COMMIT', 'ROLLBACK']) {
    test('$end AND CHAIN in a savepoint is an error', () async {
      final app = await boot();
      await app.run(
        () => expectLater(
          DB.transaction(() async {
            await insert('desk');
            await DB.transaction(() => DB.unprepared('$end AND CHAIN'));
          }),
          throwsA(isA<QueryException>()),
        ),
      );
      expect(
        await count('desk', atLeast: end == 'COMMIT' ? 1 : 0),
        end == 'COMMIT' ? 1 : 0,
      );
    });
  }

  test('not when a write in it may have happened, also one whose error the '
      'body caught', () async {
    final app = await boot();
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          runs++;
          try {
            await lostInsert();
          } on QueryException {
            // The body goes on.
          }
          await deadlock();
        }, attempts: 3),
        throwsA(isA<QueryException>()),
      );
    });
    expect(runs, 1);
    expect(await count('charge', atLeast: 1), 1);
  });

  test('nor when a COMMIT in it may have', () async {
    final app = await boot();
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          runs++;
          try {
            await DB.transaction(() async {
              await insert('charge', 'other');
              otherProxy.cutAfter = 'commit';
            }, connection: 'other');
          } on Exception {
            // The body goes on.
          }
          await deadlock();
        }, attempts: 3),
        throwsA(isA<QueryException>()),
      );
    });
    expect(runs, 1);
    expect(await count('charge', atLeast: 1), 1);
  });

  test('nor when the body has committed itself and begun another', () async {
    final app = await boot();
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          runs++;
          await insert('charge');
          await DB.unprepared('COMMIT AND CHAIN');
          await deadlock();
        }, attempts: 3),
        throwsA(isA<QueryException>()),
      );
    });
    expect(runs, 1);
    expect(await count('charge', atLeast: 1), 1);
  });

  test('nor when the error is of work after a commit in it', () async {
    final app = await boot();
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          runs++;
          await insert('desk');
          await DB.transaction(() async {
            await insert('charge', 'other');
            await DB.afterCommit(deadlock);
          }, connection: 'other');
        }, attempts: 3),
        throwsA(isA<QueryException>()),
      );
    });
    expect(runs, 1);
    expect(await count('charge', atLeast: 1), 1);
  });

  test('a loss with something saved on another connection is no 503', () async {
    final app = await boot();
    for (final (key, save) in [
      ('one', () => insert('charge', 'other')),
      (
        'two',
        () => DB.transaction(
          () => insert('charge', 'other'),
          connection: 'other',
        ),
      ),
      (
        'three', // A script that fails behind it.
        () => expectLater(
          DB.manager.unprepared(
            "INSERT INTO orders (item) VALUES ('charge'); COMMIT; "
                'INSERT INTO missing (item) VALUES (1)',
            'other',
          ),
          throwsA(isA<QueryException>()),
        ),
      ),
    ]) {
      body = () => DB.transaction(() async {
        await insert('desk');
        await save();
        proxy.cutAfter = 'stool';
        await insert('stool');
      });
      final answer = await send(app, key: key);
      expect(answer.status, 500, reason: key);
      expect(answer.headers['retry-after'], isNull);
      expect(proxy.cutAfter, isNull);
    }
    expect(await count('desk'), 0);
    expect(await count('charge', atLeast: 3), 3);
  });

  test('a loss with something kept in the cache there is one, or with nothing '
      'written there', () async {
    final app = await boot();
    for (final (key, work) in <(String, Future<void> Function())>[
      (
        'cache',
        () async {
          final store = DatabaseStore(DB.manager, connection: 'other');
          await store.put('a', 'b');
          await store.add('c', 'd', ttl: const Duration(minutes: 1));
          await store.increment('e');
          await store.increment('e');
          await store.forget('a');
        },
      ),
      (
        'reads',
        () => DB.transaction(() async {
          await DB.table('orders', connection: 'other').count();
          await DB.transaction(
            () => DB.table('orders', connection: 'other').get(),
            connection: 'other',
          );
        }, connection: 'other'),
      ),
      (
        'session',
        () => DB.manager.unprepared(
          isPostgres ? "SET lock_timeout = '9s'" : 'SET lock_wait_timeout = 9',
          'other',
        ),
      ),
    ]) {
      body = () => DB.transaction(() async {
        await work();
        proxy.cutAfter = 'stool';
        await insert('stool');
      });
      expect((await send(app, key: key)).status, 503, reason: key);
    }
  });

  test('but not with a script there that begins with the cache', () async {
    final app = await boot();
    body = () => DB.transaction(() async {
      await DB.manager.unprepared(
        "DELETE FROM cache WHERE 1 = 0; INSERT INTO orders (item) VALUES ('charge')",
        'other',
      );
      proxy.cutAfter = 'stool';
      await insert('stool');
    });
    expect((await send(app)).status, 500);
    expect(await count('charge', atLeast: 1), 1);
  });

  test(
    'a write that was given up without an answer may have happened',
    () async {
      final app = await boot(
        options: {'query_timeout': '1', 'connect_timeout': '1'},
      );
      Future<void> lateInsert() async {
        otherProxy.silentAfter = 'charge';
        await expectLater(
          insert('charge', 'other'),
          throwsA(isA<QueryException>()),
        );
        otherProxy.silent = false;
      }

      body = () => DB.transaction(() async {
        await lateInsert();
        proxy.cutAfter = 'stool';
        await insert('stool');
      });
      expect((await send(app)).status, 500);
      body = () async {
        await lateInsert();
        status = 422;
      };
      runs = 0;
      expect((await send(app, key: 'refused')).status, 422);
      expect((await send(app, key: 'refused')).status, 422);
      expect(runs, 1);
      expect(await count('charge', atLeast: 2), 2);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test('an error of the application around a write that may have happened is '
      'no 503, whether it tells its cause or not', () async {
    final app = await boot();
    for (final (key, wrapped) in [
      ('opaque', (Object _) => Busy()),
      (
        'deep',
        (Object error) {
          var around = error;
          for (var i = 0; i < 6; i++) {
            around = ServiceUnavailableHttpException('Busy', around);
          }
          return around;
        },
      ),
      ('plain', (Object _) => const ServiceUnavailableHttpException()),
    ]) {
      body = () async {
        try {
          await lostInsert();
        } on QueryException catch (error) {
          throw wrapped(error);
        }
      };
      final answer = await send(app, key: key);
      expect(answer.status, 500, reason: key);
      expect(answer.headers['retry-after'], isNull, reason: key);
    }
    body = () async => throw Busy();
    final answer = await send(app, key: 'nothing-lost');
    expect(answer.status, 503);
    expect(answer.headers['retry-after'], isNotNull);
  });

  test('nor is one around an error of work after a commit', () async {
    final app = await boot();
    for (final (key, wrapped) in [
      ('opaque', (Object _) => Busy()),
      (
        'around',
        (Object error) => ServiceUnavailableHttpException('Busy', error),
      ),
    ]) {
      body = () async {
        try {
          await DB.transaction(() async {
            await insert('charge');
            await DB.afterCommit(() => throw Busy());
          });
        } on Busy catch (error) {
          throw wrapped(error);
        }
      };
      final answer = await send(app, key: key);
      expect(answer.status, 500, reason: key);
      expect(answer.headers['retry-after'], isNull, reason: key);
    }
    body = () => DB.transaction(() async {
      await insert('charge');
      await DB.afterCommit(() => throw const ServiceUnavailableHttpException());
    });
    expect((await send(app, key: 'its-own')).status, 500);
  });

  test('a repeat does not run the handler again after a refusal that hides a '
      'write that may have happened', () async {
    final app = await boot();
    body = () async {
      try {
        await lostInsert();
      } on QueryException {
        status = 422;
      }
    };
    expect((await send(app)).status, 422);
    expect((await send(app)).status, 422);
    expect(runs, 1);
    expect(await count('charge', atLeast: 1), 1);
  });

  test('nor after a transaction around it rolled back, when something was '
      'saved on another connection', () async {
    final app = await boot();
    for (final (key, save) in [
      ('one', () => insert('charge', 'other')),
      (
        'two',
        () => DB.transaction(
          () => insert('charge', 'other'),
          connection: 'other',
        ),
      ),
    ]) {
      runs = 0;
      around = (route) => DB.transaction(() async {
        await route();
        throw const FormatException('of the middleware');
      });
      body = () async {
        await insert('desk');
        await save();
      };
      expect((await send(app, key: key)).status, 500);
      around = (route) => route();
      final repeat = await send(app, key: key);
      expect(repeat.status, 409, reason: key);
      expect(runs, 1);
    }
    expect(await count('desk'), 0);
    expect(await count('charge', atLeast: 2), 2);
  });

  test('a transaction around it that is tried again runs it again, also when '
      'something was saved on another connection', () async {
    final app = await boot();
    body = () async {
      await insert('desk');
      await insert('charge', 'other');
    };
    around = (route) => DB.transaction(() async {
      final answer = await route();
      if (runs == 1) {
        await deadlock();
      }
      return answer;
    }, attempts: 3);
    expect((await send(app)).status, 200);
    expect((await send(app)).headers['idempotency-replayed'], 'true');
    expect(runs, 2);
    expect(await count('desk', atLeast: 1), 1);

    // The try after it does not come to the handler.
    runs = 0;
    around = (route) => DB.transaction(() async {
      if (runs == 1) {
        throw const FormatException('of the middleware');
      }
      await route();
      await deadlock();
      return Response.noContent();
    }, attempts: 3);
    expect((await send(app, key: 'lost')).status, 500);
    around = (route) => route();
    expect((await send(app, key: 'lost')).status, 409);
    expect(runs, 1);
  });

  test('but it does when nothing was', () async {
    final app = await boot();
    around = (route) => DB.transaction(() async {
      await route();
      throw const FormatException('of the middleware');
    });
    body = () async {
      await insert('desk');
      await DB.select('SELECT 1');
    };
    expect((await send(app)).status, 500);
    around = (route) => route();
    expect((await send(app)).status, 200);
    expect(runs, 2);
    expect(await count('desk', atLeast: 1), 1);
  });
}

final class _Migration extends Migration {
  const _Migration(this._up);

  final Future<void> Function() _up;

  @override
  String get name => 'a_migration';

  @override
  Future<void> up(SchemaBuilder schema) => _up();

  @override
  Future<void> down(SchemaBuilder schema) async {}
}
