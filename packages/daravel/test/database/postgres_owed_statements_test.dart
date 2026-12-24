import 'dart:async';
import 'dart:math' as math;

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_connection.dart';
import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:daravel/src/database/query_executor.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// BEGIN, SAVEPOINT and RELEASE go with the statement that comes next. For
/// each way that can fail: who gets the error, what the server is sent after
/// it, and that the transaction has everything or nothing.
void main() {
  late FakeTransactions server;
  late Map<String, FutureOr<List<int>?> Function()> errors;
  late Completer<void> cancelled;

  setUp(() {
    errors = {};
    cancelled = Completer<void>();
  });

  Future<PgWireConnection> open({
    int keptStatements = 0,
    Duration queryTimeout = const Duration(seconds: 5),
    bool Function(FakeSession session)? before,
  }) async {
    server = FakeTransactions(errors: errors);
    final fake = await FakePostgres.start(
      onBatch: (session, last) => last == ''
          ? session.send(Reply.trusted)
          : before?.call(session) ?? true
          ? server.answer(session, last)
          : null,
      onCancel: (_) => cancelled.complete(),
    );
    addTearDown(fake.stop);
    final connection = PgWireConnection(
      PgSettings(
        endpoint: pg.Endpoint(
          host: '127.0.0.1',
          port: fake.port,
          database: 'd',
          username: 'u',
        ),
        sslMode: pg.SslMode.disable,
        securityContext: null,
        connectTimeout: const Duration(seconds: 2),
        queryTimeout: queryTimeout,
        applicationName: 'test',
        maxConnections: 1,
        keptStatements: keptStatements,
        onOpen: (_) async {},
      ),
      PgStatements(),
    );
    await connection.connect();
    addTearDown(() => connection.close(force: true));
    return connection;
  }

  Matcher code(String code) =>
      throwsA(isA<pg.ServerException>().having((e) => e.code, 'code', code));

  FutureOr<List<int>?> Function() error(String code) =>
      () => Reply.error(code, code);

  /// The connection takes the next statement, outside any transaction.
  Future<void> isAsNew(PgWireConnection connection) async {
    expect(connection.isIdle, isTrue);
    expect(connection.isBusy, isFalse);
    await connection.execute('next', const []);
    expect(server.seen.last, 'I next');
  }

  /// What `DB.transaction()` does inside another.
  Future<void> nested(
    PgSession tx,
    String name,
    Future<void> Function() body,
  ) async {
    final savepoints = tx as PgSavepoints;
    await savepoints.savepoint(name);
    try {
      await body();
      await savepoints.release(name);
    } catch (_) {
      await savepoints.rollbackTo(name, isDone: true);
      rethrow;
    }
  }

  group('What is sent:', () {
    test('BEGIN with the first statement', () async {
      final connection = await open();
      await connection.transaction((tx) async {
        await pumpEventQueue();
        expect(server.batches, isEmpty);
        await tx.execute('one', const []);
        await tx.execute('two', const []);
      });
      expect(server.batches, [
        ['BEGIN', 'one'],
        ['two'],
        ['COMMIT'],
      ]);
      await isAsNew(connection);
    });

    test('a COMMIT that the server answered has committed, though the session '
        'ends in the same breath', () async {
      final connection = await open();
      server.after['COMMIT'] = Reply.error(
        '57P01',
        'shutting down',
        severity: 'FATAL',
      );
      final result = await connection.transaction((tx) async {
        await tx.execute('INSERT 1', const []);
        return 'kept';
      });
      expect(result, 'kept');
      expect(server.committed, [1]);
      expect(connection.isOpen, isFalse);

      // Nor does it need the word that the server is ready again.
      final cut = await open(
        before: (session) {
          if (session.messages.last.$1 != 'Q') {
            return true;
          }
          session
            ..send(Reply.done('COMMIT'))
            ..socket.close().ignore();
          return false;
        },
      );
      expect(
        await cut.transaction((tx) => tx.execute('INSERT 1', const [])),
        isA<int>(),
      );

      // An answer before it is no COMMIT.
      final other = await open();
      server.after['INSERT 1'] = Reply.error(
        '57P01',
        'shutting down',
        severity: 'FATAL',
      );
      await expectLater(
        other.transaction((tx) => tx.execute('INSERT 1', const [])),
        code('57P01'),
      );
      expect(server.committed, isEmpty);
    });

    test('nothing for a transaction without a statement', () async {
      final connection = await open();
      expect(await connection.transaction((tx) async => 5), 5);
      await connection.transaction(
        (tx) => nested(tx, 'a', () => nested(tx, 'b', () async {})),
      );
      await expectLater(
        connection.transaction<void>((tx) => throw StateError('mine')),
        throwsStateError,
      );
      await expectLater(
        connection.transaction<void>(
          (tx) => nested(tx, 'a', () => throw StateError('mine')),
        ),
        throwsStateError,
      );
      expect(server.batches, isEmpty);
      await isAsNew(connection);
    });

    test('savepoints with the statement after them', () async {
      final connection = await open();
      await connection.transaction((tx) async {
        await nested(tx, 'a', () async {
          await nested(tx, 'b', () => tx.execute('one', const []));
          await nested(tx, 'c', () async {});
          await tx.execute('two', const []);
        });
        await nested(tx, 'd', () => tx.execute('three', const []));
      });
      expect(server.batches, [
        ['BEGIN', 'SAVEPOINT a', 'SAVEPOINT b', 'one'],
        ['RELEASE SAVEPOINT b', 'two'],
        ['RELEASE SAVEPOINT a', 'SAVEPOINT d', 'three'],
        // It ends every savepoint.
        ['COMMIT'],
      ]);
    });

    test('a savepoint that was not sent is not gone back to', () async {
      final connection = await open();
      await connection.transaction((tx) async {
        await tx.execute('one', const []);
        await nested(
          tx,
          'a',
          () => throw StateError('mine'),
        ).catchError((_) {}, test: (error) => error is StateError);
        await tx.execute('two', const []);
        await nested(tx, 'b', () async {
          await nested(tx, 'c', () => tx.execute('three', const []));
          throw StateError('mine');
        }).catchError((_) {}, test: (error) => error is StateError);
        await tx.execute('four', const []);
      });
      expect(server.batches, [
        ['BEGIN', 'one'],
        ['two'],
        ['SAVEPOINT b', 'SAVEPOINT c', 'three'],
        // With the RELEASE of c: its name may be that of an older one.
        ['RELEASE SAVEPOINT c', 'ROLLBACK TO SAVEPOINT b'],
        ['four'],
        ['COMMIT'],
      ]);
    });

    test('a script after what is owed, not with it', () async {
      final connection = await open();
      await connection.transaction((tx) async {
        final script = tx.script('one; two');
        final behind = tx.execute('three', const []);
        await script;
        await behind;
      });
      expect(server.batches, [
        ['BEGIN'],
        ['one', 'two'],
        ['three'],
        ['COMMIT'],
      ]);
    });

    test('a savepoint in its turn, behind what still runs', () async {
      final connection = await open();
      await connection.transaction((tx) async {
        await tx.execute('zero', const []);
        final one = tx.execute('one', const []);
        final two = tx.execute('two', const []);
        await nested(tx, 'a', () => tx.execute('three', const []));
        await one;
        await two;
      });
      expect(server.seen, [
        'I BEGIN',
        'T zero',
        'T one',
        'T two',
        'T SAVEPOINT a',
        'T three',
        'T COMMIT',
      ]);
    });
  });

  group('BEGIN is refused:', () {
    final sends = <String, Future<void> Function(PgSession tx)>{
      'a statement': (tx) => tx.execute('one', const []),
      'a query': (tx) => tx.select('one', const []),
      'a script': (tx) => tx.script('one; two'),
      'a statement in a savepoint': (tx) async {
        await (tx as PgSavepoints).savepoint('a');
        await tx.execute('one', const []);
      },
    };
    for (final MapEntry(key: name, value: send) in sends.entries) {
      test('$name gets its error, and nothing runs', () async {
        errors['BEGIN'] = error('53300');
        final connection = await open();
        await expectLater(
          connection.transaction((tx) async {
            await expectLater(send(tx), code('53300'));
            // The body goes on: alone, each of these would be committed.
            await expectLater(tx.execute('three', const []), code('53300'));
            await expectLater(tx.script('four'), code('53300'));
            await expectLater(
              (tx as PgSavepoints).rollbackTo('a'),
              code('53300'),
            );
            await expectLater(tx.select('five', const []), code('53300'));
          }),
          code('53300'),
        );
        expect(server.seen, ['I BEGIN']);
        errors.clear();
        server.errors.clear();
        await isAsNew(connection);
      });
    }

    test('those that wait behind it get it too', () async {
      errors['BEGIN'] = error('53300');
      final connection = await open();
      await expectLater(
        connection.transaction(
          (tx) => Future.wait([
            expectLater(tx.execute('one', const []), code('53300')),
            expectLater(tx.execute('two', const []), code('53300')),
            expectLater(tx.script('three'), code('53300')),
          ]),
        ),
        code('53300'),
      );
      expect(server.seen, ['I BEGIN']);
      await isAsNew(connection);
    });

    test('and nobody waited: what is behind it is never sent', () async {
      errors['BEGIN'] = error('53300');
      final connection = await open();
      final never = throwsA(
        isA<pg.PgException>().having(
          (e) => e.message,
          'message',
          contains('was never sent'),
        ),
      );
      final all = <Future<void>>[];
      await expectLater(
        connection.transaction((tx) async {
          all.addAll([
            expectLater(tx.execute('one', const []), code('53300')),
            expectLater(tx.execute('two', const []), never),
            expectLater(tx.script('three'), never),
          ]);
        }),
        code('53300'),
      );
      await Future.wait(all);
      expect(server.seen, ['I BEGIN']);
      await isAsNew(connection);
    });

    test('a body that throws at once does not close the connection', () async {
      errors['BEGIN'] = () async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return Reply.error('53300', 'full');
      };
      final connection = await open();
      late Future<void> one;
      await expectLater(
        connection.transaction<void>((tx) async {
          one = expectLater(tx.execute('one', const []), code('53300'));
          throw StateError('mine');
        }),
        throwsStateError,
      );
      await one;
      expect(server.seen, ['I BEGIN', 'I ROLLBACK']);
      expect(connection.isOpen, isTrue);
    });

    test('a kept statement behind it is not run again', () async {
      final connection = await open(keptStatements: 5);
      connection.backendIs(4711);
      for (var i = 0; i < 4; i++) {
        await connection.execute('one', const []);
      }
      // The code of a statement that went stale.
      server
        ..errors['BEGIN'] = error('26000')
        ..seen.clear();
      await expectLater(
        connection.transaction((tx) => tx.execute('one', const [])),
        code('26000'),
      );
      expect(server.seen, ['I BEGIN']);
      server.errors.clear();
      await connection.transaction((tx) => tx.execute('one', const []));
    });

    test('a kept statement that is stale behind it is prepared again the '
        'next time', () async {
      final connection = await open(keptStatements: 5);
      connection.backendIs(4711);
      for (var i = 0; i < 4; i++) {
        await connection.execute('one', const []);
      }
      final before = server.parsed['one']!;
      expect(before, lessThan(4));
      server.errors['one'] = error('26000');
      // BEGIN has been taken, so the error is of the statement, and ends it.
      await expectLater(
        connection.transaction((tx) => tx.execute('one', const [])),
        code('26000'),
      );
      server.errors.clear();
      await connection.transaction((tx) => tx.execute('one', const []));
      expect(server.parsed['one'], before + 1);
    });

    test('or not answered: a script without a limit does not wait for ever '
        'for it', () async {
      errors['BEGIN'] = () async {
        await cancelled.future;
        return Reply.error('57014', 'canceled');
      };
      final connection = await open(
        queryTimeout: const Duration(milliseconds: 100),
      );
      await expectLater(
        connection
            .transaction((tx) => tx.script('one; two'))
            .timeout(const Duration(seconds: 5)),
        throwsA(isA<pg.PgException>()),
      );
      expect(server.seen, ['I BEGIN']);
      await isAsNew(connection);
    });

    test('or too late to be sent: neither is the script', () async {
      final connection = await open(queryTimeout: Duration.zero);
      await connection.transaction((tx) async {
        await expectLater(tx.script('one'), throwsA(isA<pg.PgException>()));
      });
      expect(server.seen, isEmpty);
    });

    test('by a cancel', () async {
      errors['BEGIN'] = () async {
        await cancelled.future;
        return Reply.error('57014', 'canceled');
      };
      final connection = await open(
        queryTimeout: const Duration(milliseconds: 100),
      );
      await expectLater(
        connection.transaction((tx) async {
          await expectLater(
            tx.execute('one', const []),
            throwsA(isA<Exception>()),
          );
          await expectLater(
            tx.execute('two', const []),
            throwsA(isA<Exception>()),
          );
        }),
        throwsA(isA<Exception>()),
      );
      expect(server.seen, ['I BEGIN']);
      await isAsNew(connection);
    });
  });

  group('SAVEPOINT', () {
    test('refused: the statement gets its error, and nothing goes back to an '
        'older one of that name', () async {
      final connection = await open();
      await expectLater(
        connection.transaction((tx) async {
          await expectLater(
            nested(tx, 'a', () async {
              await tx.execute('INSERT 1', const []);
              throw StateError('mine');
            }),
            throwsStateError,
          );
          // Its savepoint is still there.
          await tx.execute('INSERT 2', const []);
          server.errors['SAVEPOINT a'] = error('57014');
          final savepoints = tx as PgSavepoints;
          await savepoints.savepoint('a');
          await expectLater(tx.execute('INSERT 3', const []), code('57014'));
          await expectLater(savepoints.rollbackTo('a'), code('57014'));
          await expectLater(tx.execute('INSERT 4', const []), code('57014'));
        }),
        code('57014'),
      );
      expect(server.seen.skip(4), [
        'T INSERT 2',
        'T SAVEPOINT a',
        'E ROLLBACK',
      ]);
      expect(server.committed, isEmpty);
      await isAsNew(connection);
    });

    test('refused in front of a script: the script gets its error', () async {
      errors['SAVEPOINT a'] = error('53200');
      final connection = await open();
      await expectLater(
        connection.transaction((tx) async {
          await (tx as PgSavepoints).savepoint('a');
          await tx.script('one; two');
        }),
        code('53200'),
      );
      expect(server.seen, ['I BEGIN', 'T SAVEPOINT a', 'E ROLLBACK']);
      await isAsNew(connection);
    });

    test('in a transaction that has failed is sent at once', () async {
      errors['bad'] = error('23505');
      final connection = await open();
      await expectLater(
        connection.transaction((tx) async {
          await expectLater(tx.execute('bad', const []), code('23505'));
          await expectLater((tx as PgSavepoints).savepoint('a'), code('25P02'));
        }),
        code('25P02'),
      );
      expect(server.seen, ['I BEGIN', 'T bad', 'E SAVEPOINT a', 'E ROLLBACK']);
    });

    test('is there when the statement with it fails', () async {
      errors['bad'] = error('23505');
      final connection = await open();
      await connection.transaction((tx) async {
        await expectLater(
          nested(tx, 'a', () => tx.execute('bad', const [])),
          code('23505'),
        );
        await tx.execute('two', const []);
      });
      expect(server.seen, [
        'I BEGIN',
        'T SAVEPOINT a',
        'T bad',
        'E ROLLBACK TO SAVEPOINT a',
        'T two',
        'T COMMIT',
      ]);
    });
  });

  group('RELEASE', () {
    test('refused: the next statement gets its error, and nothing is '
        'committed', () async {
      errors['RELEASE SAVEPOINT a'] = error('53200');
      final connection = await open();
      await expectLater(
        connection.transaction((tx) async {
          await nested(tx, 'a', () => tx.execute('one', const []));
          await expectLater(tx.execute('two', const []), code('53200'));
        }),
        code('53200'),
      );
      expect(server.seen, [
        'I BEGIN',
        'T SAVEPOINT a',
        'T one',
        'T RELEASE SAVEPOINT a',
        'E ROLLBACK',
      ]);
      await isAsNew(connection);
    });

    test('refused in front of the savepoint of a sibling: that does not go '
        'back to the first', () async {
      errors['RELEASE SAVEPOINT a'] = error('57014');
      final connection = await open();
      await expectLater(
        connection.transaction((tx) async {
          await nested(tx, 'a', () => tx.execute('INSERT 1', const []));
          await expectLater(
            nested(tx, 'a', () => tx.execute('INSERT 2', const [])),
            code('57014'),
          );
        }),
        code('57014'),
      );
      expect(server.seen.last, 'E ROLLBACK');
      expect(server.seen, isNot(contains(contains('ROLLBACK TO'))));
      expect(server.committed, isEmpty);
      await isAsNew(connection);
    });

    test('of a savepoint that has failed is sent at once', () async {
      errors['bad'] = error('23505');
      final connection = await open();
      await connection.transaction((tx) async {
        await expectLater(
          nested(tx, 'a', () async {
            await expectLater(tx.execute('bad', const []), code('23505'));
          }),
          code('25P02'),
        );
        await tx.execute('two', const []);
      });
      expect(server.seen, [
        'I BEGIN',
        'T SAVEPOINT a',
        'T bad',
        'E RELEASE SAVEPOINT a',
        'E ROLLBACK TO SAVEPOINT a',
        'T two',
        'T COMMIT',
      ]);
    });
  });

  group('A statement that is never sent leaves what is owed for the next:', () {
    final fails = <String, Future<void> Function(PgSession tx)>{
      'a value that cannot be sent': (tx) => tx.execute('bad', [_Unsendable()]),
      'a deadline that has passed': (tx) =>
          tx.execute('bad', const [], timeout: Duration.zero),
      'a script whose deadline has passed': (tx) =>
          tx.script('bad', timeout: Duration.zero),
    };
    for (final MapEntry(key: name, value: fail) in fails.entries) {
      for (final kept in [0, 5]) {
        test('$name${kept == 0 ? '' : ', of a kept one'}', () async {
          final connection = await open(keptStatements: kept);
          connection.backendIs(4711);
          for (var i = 0; i < 3 && kept > 0; i++) {
            await connection.execute('bad', const []);
          }
          server.batches.clear();
          await connection.transaction((tx) async {
            await expectLater(fail(tx), throwsA(anything));
            await (tx as PgSavepoints).savepoint('a');
            await expectLater(fail(tx), throwsA(anything));
            await tx.execute('one', const []);
          });
          expect(server.batches, [
            ['BEGIN', 'SAVEPOINT a', 'one'],
            ['COMMIT'],
          ]);
          await isAsNew(connection);
        });
      }
    }
  });

  group('The connection is lost', () {
    test('with BEGIN on its way: every statement is told, and so is the '
        'transaction', () async {
      final connection = await open(
        before: (session) {
          session.socket.destroy();
          return false;
        },
      );
      await expectLater(
        connection.transaction((tx) async {
          await expectLater(
            tx.execute('one', const []),
            throwsA(isA<pg.PgException>()),
          );
          await expectLater(
            tx.execute('two', const []),
            throwsA(isA<pg.PgException>()),
          );
          await expectLater(
            (tx as PgSavepoints).savepoint('a'),
            throwsA(isA<pg.PgException>()),
          );
        }),
        throwsA(isA<pg.PgException>()),
      );
      expect(connection.isOpen, isFalse);
    });

    test('before anything was sent: also a transaction that sends nothing '
        'has failed', () async {
      final connection = await open();
      await expectLater(
        connection.transaction((tx) async {
          await connection.close(force: true);
        }),
        throwsA(isA<pg.PgException>()),
      );
      expect(server.batches, isEmpty);
    });
  });

  /// The real DatabaseManager on [server].
  Future<DatabaseManager> manager() async {
    final fake = await FakePostgres.start(
      onBatch: (session, last) => last == ''
          ? session.send(Reply.trusted)
          : server.answer(session, last),
    );
    addTearDown(fake.stop);
    server = FakeTransactions();
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            host: '127.0.0.1',
            port: fake.port,
            database: 'd',
            username: 'u',
            options: const {'pool': 1, 'sslmode': 'disable'},
          ),
        },
      ),
    );
    addTearDown(db.closeAll);
    return db;
  }

  test('a SAVEPOINT that is refused is the reason the transaction is gone: '
      'one that may be retried is', () async {
    final db = await manager();
    // Beside another statement, so that it goes by itself.
    Future<void> body() async {
      final beside = db.statement('INSERT 1');
      try {
        await db.transaction(() => db.statement('INSERT 2'));
      } on QueryException {
        // The body goes on as if nothing were wrong.
      }
      await beside;
    }

    for (final (code, attempts, kept) in [
      ('40P01', 2, [1, 2]),
      ('40P01', 1, <int>[]),
      ('54000', 2, <int>[]),
    ]) {
      server.committed.clear();
      var refusals = 0;
      server.errors['SAVEPOINT daravel_sp_2'] = () =>
          refusals++ == 0 ? Reply.error(code, code) : null;
      final work = db.transaction(body, attempts: attempts);
      await (kept.isEmpty
          ? expectLater(
              work,
              throwsA(
                isA<LostTransaction>().having(
                  (e) => '$e',
                  'text',
                  contains('creating savepoint'),
                ),
              ),
            )
          : work);
      expect(server.committed, kept, reason: '$code, $attempts attempts');
    }
  });

  test('a COMMIT that ends the connection may have been done: the body does '
      'not run again, and everybody is told', () async {
    final db = await manager();
    final events = <TransactionEvent>[];
    db.listenTransactions(events.add);
    // Of a kind that is worth another attempt when the server is sure.
    for (final (severity, runs) in [('ERROR', 2), ('FATAL', 1)]) {
      events.clear();
      final ran = <String>[];
      var refusals = 0;
      server.errors['COMMIT'] = () => refusals++ == 0
          ? Reply.error('40001', 'conflict', severity: severity)
          : null;
      Object? told;
      try {
        await db.transaction(() async {
          ran.add('body');
          unawaited(db.afterCommit(() => ran.add('afterCommit')));
          db.afterRollback(() => ran.add('afterRollback'));
          await db.statement('INSERT 1');
        }, attempts: 3);
      } catch (error) {
        told = error;
      }
      expect(ran.where((what) => what == 'body'), hasLength(runs));
      if (runs == 2) {
        expect(told, isNull);
        continue;
      }
      expect(ran, ['body', 'afterRollback']);
      expect(
        told,
        allOf(
          isA<UnknownCommitException>(),
          isA<pg.ServerException>().having((e) => e.code, 'code', '40001'),
        ),
      );
      expect(events, [
        isA<DbTransactionBeginning>(),
        isA<DbTransactionRolledBack>().having((e) => e.error, 'error', told),
      ]);
    }
  });

  // Bodies made at random, on the real DatabaseManager, with an error at each
  // statement in turn. The server keeps what the callers were told.
  test('a success has everything and a failure nothing, wherever the server '
      'fails', () async {
    final db = await manager();
    await db.statement('one');

    var failed = 0;
    var healed = 0;
    for (var seed = 0; seed < 60; seed++) {
      for (var at = 1; ; at++) {
        final random = math.Random(seed);
        var row = 0;
        final before = server.seen.length;
        server.committed.clear();
        server
          ..ran = 0
          ..failAt = at;

        Future<void> body(List<int> written, int depth) async {
          for (var i = random.nextInt(4); i >= 0; i--) {
            // Drawn before anything can fail, so that each run has the same.
            final kind = random.nextInt(depth < 4 ? 8 : 4);
            final catches = random.nextBool();
            final throws = random.nextInt(4) == 0;
            try {
              switch (kind) {
                case 0 || 1 || 2:
                  final n = ++row;
                  await db.statement('INSERT $n');
                  written.add(n);
                case 3:
                  await Future.wait([
                    for (var j = 0; j < 2; j++)
                      () async {
                        final n = ++row;
                        await db.statement('INSERT $n');
                        written.add(n);
                      }(),
                  ]);
                default:
                  final inner = <int>[];
                  await db.transaction(() async {
                    await body(inner, depth + 1);
                    if (throws) {
                      throw StateError('mine');
                    }
                  });
                  written.addAll(inner);
              }
            } on Exception {
              if (!catches) {
                rethrow;
              }
              healed++;
            } on StateError {
              if (!catches) {
                rethrow;
              }
            }
          }
        }

        final told = <int>[];
        try {
          await db.transaction(() => body(told, 1));
        } on Object {
          told.clear();
          failed++;
        }
        expect(
          server.committed,
          unorderedEquals(told),
          reason: 'seed $seed, error at $at: ${server.seen.skip(before)}',
        );
        expect(server.status, 'I');
        if (server.ran < at) {
          break;
        }
      }
    }
    expect(failed, greaterThan(100));
    expect(healed, greaterThan(100));
  });

  test('what a statement leaves in the session is seen behind BEGIN', () async {
    final connection = await open();
    await connection.transaction((tx) => tx.execute('SET LOCAL a = 1', []));
    expect(connection.isDirty, isFalse);
    // Taken back with the transaction.
    await expectLater(
      connection.transaction<void>((tx) async {
        await tx.execute('SET a = 1', const []);
        throw StateError('mine');
      }),
      throwsStateError,
    );
    expect(connection.isDirty, isFalse);
    await connection.transaction((tx) => tx.execute('SET a = 1', const []));
    expect(connection.isDirty, isTrue);
  });
}

/// No codec knows it.
final class _Unsendable {}
