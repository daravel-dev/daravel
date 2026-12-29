// Work that is cancelled while it waits for a connection leaves the queue,
// against a server that the test writes. The same on real servers:
// pool_queue_cancel_test.dart.
import 'dart:async';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// How [work] ended.
Future<Object?> _end(Future<Object?> work) =>
    work.then<Object?>((value) => value, onError: (Object error) => error);

void main() {
  late FakeMySql server;

  Future<MySqlDriver> open({int pool = 1, int sharedReads = 0}) async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    final db = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: pool,
      sharedReads: sharedReads,
      connectTimeout: const Duration(seconds: 5),
      statementTimeoutMode: StatementTimeoutMode.client,
      onWarning: (_) {},
    );
    addTearDown(db.close);
    await db.connect();
    return db;
  }

  /// Holds a connection of [db] until the function returned is called.
  Future<Future<void> Function()> hold(MySqlDriver db) async {
    final leave = Completer<void>();
    final isIn = Completer<void>();
    final holding = db.transaction((_) {
      isIn.complete();
      return leave.future;
    });
    await isIn.future;
    Future<void> letGo() {
      if (!leave.isCompleted) {
        leave.complete();
      }
      return holding;
    }

    addTearDown(letGo); // Else a test that fails waits for it at the end.
    return letGo;
  }

  final uses = <String, Future<Object?> Function(MySqlDriver db)>{
    'a read': (db) => db.select('SELECT ? AS n', [7]),
    'a write': (db) => db.execute('UPDATE t SET n = ?', [7]),
    'a script': (db) => db.unprepared('UPDATE t SET n = 7'),
    'a transaction': (db) =>
        db.transaction((tx) => tx.select('SELECT ? AS n', [7])),
  };
  for (final sharedReads in [0, 8]) {
    for (final MapEntry(key: what, value: use) in uses.entries) {
      test('$what, sharing $sharedReads: ends with its token, and the server '
          'hears nothing of it', () async {
        final db = await open(sharedReads: sharedReads);
        // Known to be short, so that it may be shared.
        for (var i = 0; i < 3; i++) {
          await db.select('SELECT ? AS n', [1]);
        }
        final leave = await hold(db);
        final asked = server.asked.length;
        final texts = server.texts.length;
        final token = CancellationToken();
        final b = token.run(() => _end(use(db)));
        final c = _end(db.select('SELECT ? AS n', [8]));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(db.inFlight, 3);

        token.cancel('the caller is gone');
        expect(
          await b.timeout(
            const Duration(seconds: 1),
            onTimeout: () => 'still in the queue',
          ),
          isA<OperationCancelledException>().having(
            (error) => error.reason,
            'reason',
            'the caller is gone',
          ),
        );
        expect(db.inFlight, 2, reason: 'the holder, and C that waits');
        expect(token.listenerCount, 0);

        await leave();
        expect(await c, [
          {'n': 8},
        ]);
        expect(server.asked.skip(asked).whereType<int>(), [8]);
        expect(
          server.texts.skip(texts),
          everyElement(isNot(anyOf(contains('UPDATE'), contains('START')))),
        );
      });
    }
  }

  test('a token that is not cancelled forgets the wait', () async {
    final db = await open();
    final leave = await hold(db);
    final token = CancellationToken();
    final b = token.run(() => db.select('SELECT ? AS n', [7]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await leave();
    expect(await b, hasLength(1));
    expect(token.listenerCount, 0);
  });

  for (final pool in [1, 3]) {
    test('$pool connection(s), random timings: nobody waits for ever, and no '
        'connection is lost', () async {
      final db = await open(pool: pool);
      for (var seed = 0; seed < 100; seed++) {
        final random = Random(seed);
        final served = <int>[];
        final cancelled = <int>{};
        final waiting = <int, CancellationToken>{};
        var lent = 0;
        void cancelOne() {
          if (waiting.isNotEmpty) {
            final id = waiting.keys.first;
            cancelled.add(id);
            waiting.remove(id)!.cancel(id);
          }
        }

        void afterMicrotasks(int count, void Function() run) => count == 0
            ? run()
            : scheduleMicrotask(() => afterMicrotasks(count - 1, run));

        final work = <Future<Object?>>[];
        for (var id = 0; id < 12; id++) {
          final token = random.nextInt(4) == 0 ? null : CancellationToken();
          if (token != null) {
            waiting[id] = token;
          }
          Future<Object?> ask() => db.transaction((_) async {
            waiting.remove(id);
            served.add(id);
            expect(++lent, lessThanOrEqualTo(pool), reason: 'seed $seed');
            for (var i = random.nextInt(3); i > 0; i--) {
              afterMicrotasks(random.nextInt(12), cancelOne);
            }
            if (random.nextBool()) {
              Timer(Duration(milliseconds: random.nextInt(3)), cancelOne);
            }
            await Future<void>.delayed(Duration.zero);
            lent--;
            return id;
          });
          work.add(_end(token == null ? ask() : token.run(ask)));
        }
        final ends = await Future.wait(work).timeout(
          const Duration(seconds: 3),
          onTimeout: () => fail('seed $seed: somebody waits for ever'),
        );
        for (final (id, end) in ends.indexed) {
          // Cancelled in the turn in which its BEGIN goes out, it may run.
          expect(
            end,
            cancelled.contains(id)
                ? anyOf(isA<OperationCancelledException>(), id)
                : id,
            reason: 'seed $seed: $id',
          );
        }
        if (pool == 1) {
          expect(served, [...served]..sort(), reason: 'seed $seed: the order');
        }
        expect(db.inFlight, 0, reason: 'seed $seed');
      }
      expect(server.open, lessThanOrEqualTo(pool));
      final leaves = [for (var i = 0; i < pool; i++) await hold(db)];
      await Future.wait([for (final leave in leaves) leave()]);
    });
  }
}
