import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// SQLite whose `StateError('deadlock')` counts as retryable, so
/// `transaction(attempts:)` retries.
final class _RetryingSqlite implements DatabaseDriver, RetryableErrors {
  _RetryingSqlite(this._inner);

  final SqliteDriver _inner;
  Future<void> Function()? beforeRollback;

  @override
  bool isRetryableError(Object error) =>
      error is StateError && error.message == 'deadlock';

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
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction((tx) async {
        try {
          return await body(tx);
        } on Object {
          await beforeRollback?.call();
          rethrow;
        }
      });
}

/// `afterRollback` (G1.5): callbacks of the level that rolls back run, a
/// released savepoint passes its own to the level around it, a retry runs
/// them before the body runs again, and a failing one never hides the
/// error that caused the rollback. After-commit callbacks all run even
/// when one throws.
void main() {
  late Directory dir;
  late DatabaseManager db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('after_rollback_');
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(
            driver: 'retrying',
            database: p.join(dir.path, 'main.sqlite'),
          ),
        },
      ),
      drivers: {
        'retrying': (name, connection) =>
            _RetryingSqlite(SqliteDriver.fromConfig(name, connection)),
      },
    );
    await (await db.executor()).execute('CREATE TABLE items (name TEXT)');
  });

  tearDown(() async {
    await db.closeAll();
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });

  const limit = Duration(seconds: 2);

  /// Whether this runs in the zone of [caller], and the rows it sees there.
  /// A callback of a [savepoint] has a zone of its own, right inside the
  /// caller's and in the same transaction level.
  Future<(bool, int)> observe(Zone caller, {bool savepoint = false}) async {
    final rows = await db
        .table('items')
        .count()
        .timeout(limit, onTimeout: () => -1);
    const level = DatabaseManager.transactionKey;
    final zone = Zone.current;
    return (
      savepoint
          ? identical(zone.parent, caller) &&
                identical(zone[level], caller[level])
          : identical(zone, caller),
      rows,
    );
  }

  for (final timeout in [false, true]) {
    test('a savepoint that ${timeout ? 'times out' : 'fails'} lets its '
        'rollback callback query the parent', () async {
      await db
          .transaction(() async {
            final caller = Zone.current;
            final seen = <(bool, int)>[];
            final resume = Completer<void>();
            final failure = StateError('abort');
            await expectLater(
              db.transaction<void>(() async {
                await db.statement("INSERT INTO items VALUES ('lost')");
                db.afterRollback(() async {
                  seen.add(await observe(caller, savepoint: true));
                });
                if (timeout) await resume.future;
                throw failure;
              }, timeout: timeout ? const Duration(milliseconds: 100) : null),
              throwsA(
                timeout ? isA<TransactionTimeoutException>() : same(failure),
              ),
            );
            resume.complete();
            expect(seen, [(true, 0)]);
          })
          .timeout(const Duration(seconds: 4));
    });
  }

  for (final baseline in [false, true]) {
    for (final timeout in [false, true]) {
      test(
        'a suspended grandchild cleans up after its parent '
        '${timeout ? 'times out' : 'returns'} (baseline: $baseline)',
        () async {
          Future<void> outer() async {
            final caller = Zone.current;
            final ready = Completer<void>();
            final resume = Completer<void>();
            final seen = <(bool, int)>[];
            late Future<void> child;
            final parent = db.transaction(() async {
              child = db.transaction(() async {
                await db.statement("INSERT INTO items VALUES ('child')");
                db.afterRollback(() async {
                  seen.add(await observe(caller, savepoint: true));
                });
                await db.afterCommit(() => fail('abandoned child dispatched'));
                ready.complete();
                await resume.future;
              });
              await ready.future;
              if (timeout) await child;
            }, timeout: timeout ? const Duration(milliseconds: 100) : null);
            await expectLater(
              parent,
              timeout
                  ? throwsA(isA<TransactionTimeoutException>())
                  : throwsStateError,
            );
            resume.complete();
            await expectLater(
              child,
              timeout
                  ? throwsA(isA<TransactionTimeoutException>())
                  : throwsStateError,
            );
            expect(seen, [(true, 0)]);
          }

          await (baseline ? db.rollbackAfter(outer) : db.transaction(outer))
              .timeout(const Duration(seconds: 4));
          expect(await db.select('SELECT * FROM items'), isEmpty);
        },
      );
    }
  }

  for (final path in ['return', 'retry', 'baseline', 'baseline failure']) {
    test('abandoned cleanup queries in the caller after $path', () async {
      final caller = Zone.current;
      final ready = Completer<void>();
      final resume = Completer<void>();
      final seen = <(bool, int)>[];
      late Future<void> child;
      Future<void> body() async {
        if (ready.isCompleted) {
          expect(seen, [(true, 0)], reason: 'cleanup precedes retry');
          return;
        }
        child = db.transaction(() async {
          await db.statement("INSERT INTO items VALUES ('child')");
          db.afterRollback(() async {
            seen.add(await observe(caller));
          });
          ready.complete();
          await resume.future;
        });
        await ready.future;
        if (path == 'retry' || path == 'baseline failure') {
          throw StateError('deadlock');
        }
      }

      final result = path.startsWith('baseline')
          ? db.rollbackAfter(body)
          : db.transaction(body, attempts: 2);
      if (path == 'return' || path == 'baseline failure') {
        await expectLater(result.timeout(limit), throwsStateError);
      } else {
        await result.timeout(limit);
      }
      resume.complete();
      await expectLater(child, throwsStateError);
      expect(seen, [(true, 0)]);
    });
  }

  test(
    'an abandoned child registering during ROLLBACK waits for the driver',
    () async {
      final driver = await db.connection() as _RetryingSqlite;
      final caller = Zone.current;
      final ready = Completer<void>();
      final resume = Completer<void>();
      final seen = <(bool, int)>[];
      late Future<void> child;
      late Zone abandoned;
      final failure = StateError('abort');
      var started = false;
      driver.beforeRollback = () async {
        abandoned.run(() {
          db.afterRollback(() async {
            started = true;
            seen.add(await observe(caller));
          });
        });
        await Future<void>.delayed(Duration.zero);
        expect(started, isFalse);
      };
      await expectLater(
        db
            .transaction(() async {
              child = db.transaction(() async {
                abandoned = Zone.current;
                await db.statement("INSERT INTO items VALUES ('lost')");
                ready.complete();
                await resume.future;
              });
              await ready.future;
              throw failure;
            })
            .timeout(limit),
        throwsA(same(failure)),
      );
      expect(seen, [(true, 0)]);
      resume.complete();
      await expectLater(child, throwsStateError);
      final lateQuery = Completer<int>();
      abandoned.run(() {
        db.afterRollback(() async {
          lateQuery.complete(await db.table('items').count());
        });
      });
      expect(await lateQuery.future.timeout(limit), 0);
    },
    timeout: const Timeout(Duration(seconds: 6)),
  );

  test(
    'a commit callback of a savepoint can await late work that queries',
    () async {
      final counts = <int>[];
      await db
          .rollbackAfter(() async {
            final resume = Completer<void>();
            late Future<void> lateWork;
            await db.transaction(() async {
              await db.statement("INSERT INTO items VALUES ('kept')");
              lateWork = resume.future.then(
                (_) => db.afterCommit(() async {
                  counts.add(await db.table('items').count());
                }),
              );
              await db.afterCommit(() async {
                resume.complete();
                await lateWork.timeout(limit, onTimeout: () => counts.add(-1));
              });
            });
          })
          .timeout(const Duration(seconds: 4));
      expect(counts, [1]);
    },
  );

  test(
    'two that an abandoned child registers during ROLLBACK both run',
    () async {
      final driver = await db.connection() as _RetryingSqlite;
      final ready = Completer<void>(), resume = Completer<void>();
      final ran = <String>[];
      late Future<void> child;
      late Zone abandoned;
      driver.beforeRollback = () async => abandoned.run(() {
        db
          ..afterRollback(() => ran.add('first'))
          ..afterRollback(() => ran.add('second'));
      });
      await expectLater(
        db.transaction(() async {
          child = db.transaction(() async {
            abandoned = Zone.current;
            ready.complete();
            await resume.future;
          });
          await ready.future;
          throw StateError('abort');
        }),
        throwsStateError,
      );
      driver.beforeRollback = null;
      expect(ran, ['first', 'second']);
      resume.complete();
      await expectLater(child, throwsStateError);
    },
  );

  test('late rollback callbacks can query after rollback', () async {
    final resume = Completer<void>();
    final count = Completer<int>();
    late Future<void> lateWork;
    await expectLater(
      db.transaction(() async {
        lateWork = resume.future.then((_) {
          db.afterRollback(() async {
            count.complete((await db.select('SELECT * FROM items')).length);
          });
        });
        throw StateError('abort');
      }),
      throwsStateError,
    );
    resume.complete();
    await lateWork;
    expect(await count.future.timeout(limit), 0);
  });

  test('a rollback runs the callbacks; a commit drops them', () async {
    final ran = <String>[];
    await expectLater(
      db.transaction(() async {
        db.afterRollback(() => ran.add('rolled back'));
        throw StateError('boom');
      }),
      throwsStateError,
    );
    expect(ran, ['rolled back']);
    await db.transaction(() async {
      db.afterRollback(() => ran.add('never'));
    });
    expect(ran, ['rolled back']);
  });

  test('outside a transaction it does nothing', () async {
    var ran = false;
    db.afterRollback(() => ran = true);
    await db.statement("INSERT INTO items VALUES ('a')");
    expect(ran, isFalse);
  });

  test('a savepoint rolled back runs only its own; the outer level that '
      'commits keeps nothing', () async {
    final ran = <String>[];
    await db.transaction(() async {
      db.afterRollback(() => ran.add('outer'));
      await expectLater(
        db.transaction(() async {
          db.afterRollback(() => ran.add('inner'));
          throw StateError('inner fails');
        }),
        throwsStateError,
      );
    });
    expect(ran, ['inner']);
  });

  test(
    'a savepoint released, then its parent rolled back: its callbacks '
    'still run (Laravel drops them; Daravel keeps them on purpose)',
    () async {
      final ran = <String>[];
      await expectLater(
        db.transaction(() async {
          await db.transaction(() async {
            db.afterRollback(() => ran.add('released savepoint'));
          });
          db.afterRollback(() => ran.add('outer'));
          throw StateError('outer fails');
        }),
        throwsStateError,
      );
      expect(ran, unorderedEquals(['released savepoint', 'outer']));
    },
  );

  test(
    'late work from a failed attempt stays rolled back after retry',
    () async {
      final resume = Completer<void>();
      final events = <String>[];
      late Future<void> first;
      var attempts = 0;
      await db.transaction(() async {
        if (++attempts == 1) {
          first = resume.future.then((_) async {
            db.afterRollback(() => events.add('undo first'));
            await db.afterCommit(() => events.add('push first'));
          });
          throw StateError('deadlock');
        }
        await db.afterCommit(() => events.add('push second'));
      }, attempts: 2);
      resume.complete();
      await first;
      expect(events, ['push second', 'undo first']);
    },
  );

  test('a retried transaction runs them before the body runs again', () async {
    final events = <String>[];
    var attempt = 0;
    await db.transaction(() async {
      attempt++;
      events.add('body $attempt');
      db.afterRollback(() => events.add('undo $attempt'));
      if (attempt == 1) {
        throw StateError('deadlock');
      }
    }, attempts: 3);
    expect(events, ['body 1', 'undo 1', 'body 2']);
  });

  test('a failing rollback callback is logged; the others run and the '
      'caller gets the error that caused the rollback', () async {
    final ran = <String>[];
    await expectLater(
      db.transaction(() async {
        db
          ..afterRollback(() => throw StateError('undo fails'))
          ..afterRollback(() => ran.add('second'));
        throw ArgumentError('the cause');
      }),
      throwsArgumentError,
    );
    expect(ran, ['second']);
  });

  test('after-commit callbacks all run when one throws; the caller gets the '
      'first error', () async {
    final ran = <String>[];
    await expectLater(
      db.transaction(() async {
        await db.afterCommit(() => throw StateError('first push fails'));
        await db.afterCommit(() => ran.add('second push'));
        await db.afterCommit(() => throw StateError('third push fails'));
      }),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'first push fails',
        ),
      ),
    );
    expect(ran, ['second push']);
  });

  test('inside a test baseline, an application transaction that commits '
      'drops its rollback callbacks with it', () async {
    final ran = <String>[];
    await db.rollbackAfter(() async {
      await db.transaction(() async {
        db.afterRollback(() => ran.add('app transaction'));
      });
    });
    expect(ran, isEmpty);
  });

  // The callbacks ran while the level around still waited for the savepoint,
  // so a query of theirs waited for itself. The limit turns that into a
  // failure.
  Future<void> limited(Future<void> Function() body) =>
      body().timeout(const Duration(seconds: 5));

  Future<List<Object?>> items() async => [
    for (final row in await db.select('SELECT name FROM items ORDER BY rowid'))
      row['name'],
  ];

  test('an after-commit callback inside a test baseline can query and open a '
      'transaction', () async {
    await limited(
      () => db.rollbackAfter(() async {
        await db.transaction(() async {
          await db.statement("INSERT INTO items VALUES ('body')");
          await db.afterCommit(() async {
            expect(db.inApplicationTransaction, isFalse);
            await db.statement("INSERT INTO items VALUES ('query')");
            await db.transaction(
              () => db.statement("INSERT INTO items VALUES ('transaction')"),
            );
          });
        });
        // The caller has the transaction back once they have run.
        expect(await items(), ['body', 'query', 'transaction']);
      }),
    );
    expect(await items(), isEmpty);
  });

  test('and wait for work of the transaction that registers one of its own '
      'late', () async {
    await limited(
      () => db.rollbackAfter(() async {
        final committed = Completer<void>();
        await db.transaction(() async {
          await db.statement("INSERT INTO items VALUES ('body')");
          Future<void> work() async {
            await committed.future;
            await db.afterCommit(() async {
              await db.statement("INSERT INTO items VALUES ('late query')");
              await db.transaction(
                () => db.statement("INSERT INTO items VALUES ('late')"),
              );
            });
          }

          final late = work();
          await db.afterCommit(() {
            committed.complete();
            return late;
          });
        });
        expect(await items(), ['body', 'late query', 'late']);
      }),
    );
    expect(await items(), isEmpty);
  });

  test('an after-commit callback that throws inside a test baseline leaves '
      'the committed rows and the baseline usable', () async {
    await limited(
      () => db.rollbackAfter(() async {
        await expectLater(
          db.transaction(() async {
            await db.statement("INSERT INTO items VALUES ('body')");
            await db.afterCommit(() => throw StateError('push fails'));
          }),
          throwsA(
            isA<StateError>().having((e) => e.message, 'message', 'push fails'),
          ),
        );
        expect(await items(), ['body']);
      }),
    );
  });

  test('a rollback callback of a savepoint can query', () async {
    await limited(
      () => db.transaction(() async {
        await expectLater(
          db.transaction(() async {
            await db.statement("INSERT INTO items VALUES ('undone')");
            db.afterRollback(
              () => db.statement("INSERT INTO items VALUES ('undo')"),
            );
            throw ArgumentError('the cause');
          }),
          throwsArgumentError,
        );
        expect(await items(), ['undo']);
      }),
    );
    expect(await items(), ['undo']);
  });

  test('a retried transaction runs the callbacks of its savepoints for each attempt, '
      'before the next savepoint', () async {
    final events = <String>[];
    var attempt = 0;
    await db
        .transaction(() async {
          attempt++;
          final a = db
              .transaction<void>(() async {
                db.afterRollback(() async {
                  await db.statement(
                    "INSERT INTO items VALUES ('undo $attempt')",
                  );
                  events.add('undo $attempt');
                });
                throw ArgumentError('no');
              })
              .onError<ArgumentError>((_, _) {});
          await Future.wait([
            a,
            db.transaction(() async => events.add('sibling $attempt')),
          ]);
          if (attempt == 1) {
            throw StateError('deadlock');
          }
        }, attempts: 2)
        .timeout(limit);
    expect(events, ['undo 1', 'sibling 1', 'undo 2', 'sibling 2']);
    expect(await db.select('SELECT name FROM items'), [
      {'name': 'undo 2'},
    ]);
  });
}
