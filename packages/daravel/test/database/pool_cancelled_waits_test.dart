// Who gets a connection of the pool, and that everybody who waits for one has
// an end: work that is cancelled meanwhile leaves the queue, and an opening
// that fails takes nobody else's turn away. Both PostgreSQL clients, against a
// server that only lets in, or refuses.
import 'dart:async';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_pool.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

typedef _MakePool = PgPool Function(PgSettings settings);

final Map<String, _MakePool> _clients = {
  'daravel': PgWirePool.new,
  'package': (settings) => PackagePool(settings, (date, _) => '$date'),
};

PgSettings _settings(FakePostgres server, int connections) => PgSettings(
  endpoint: pg.Endpoint(
    host: '127.0.0.1',
    port: server.port,
    database: 'd',
    username: 'u',
  ),
  sslMode: pg.SslMode.disable,
  securityContext: null,
  connectTimeout: const Duration(seconds: 5),
  queryTimeout: const Duration(seconds: 5),
  applicationName: 'test',
  maxConnections: connections,
  onOpen: (_) async {},
);

/// Lets everything run that needs no timer and no socket.
Future<void> _turns([int count = 5]) async {
  for (var i = 0; i < count; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// How [work] ended.
Future<Object?> _end(Future<Object?> work) =>
    work.then<Object?>((value) => value, onError: (Object error) => error);

/// How [work] ended, run as the server runs a request: in an error zone of its
/// own. An error that nothing catches in it fails the test.
Future<Object?> _request(Future<Object?> Function() work) =>
    runZonedGuarded(() => _end(work()), Zone.current.handleUncaughtError)!;

void main() {
  for (final MapEntry(key: client, value: make) in _clients.entries) {
    group('DB_PGSQL_CLIENT=$client:', () {
      /// Waited for before a connection is let in; an error refuses it.
      late Future<void> Function() door;

      /// Those that were let in.
      late List<FakeSession> letIn;
      late FakePostgres server;

      Future<PgPool> open(int connections) async {
        door = () async {};
        letIn = [];
        server = await FakePostgres.start(
          onBatch: (session, last) async {
            if (last != '') {
              session.send(Reply.ready());
              return;
            }
            try {
              await door();
            } on _Refused {
              session.send(_Refused.reply);
              await session.socket.close();
              return;
            }
            letIn.add(session);
            session.send(Reply.trusted);
          },
        );
        addTearDown(server.stop);
        final pool = make(_settings(server, connections));
        addTearDown(() => pool.close(force: true));
        return pool;
      }

      /// Takes every connection of [pool]; the function gives them back.
      Future<void Function()> takeAll(PgPool pool, int connections) async {
        final leave = Completer<void>();
        final taken = [for (var i = 0; i < connections; i++) Completer<void>()];
        for (final one in taken) {
          pool.withConnection((_) {
            one.complete();
            return leave.future;
          }).ignore();
        }
        await Future.wait([for (final one in taken) one.future]);
        void letGo() {
          if (!leave.isCompleted) {
            leave.complete();
          }
        }

        addTearDown(letGo); // Else a test that fails waits for it at the end.
        return letGo;
      }

      test(
        'a wait ends with its token, and the next one has its turn',
        () async {
          final pool = await open(1);
          final leave = await takeAll(pool, 1);
          final served = <String>[];
          Future<Object?> ask(String name) => _end(
            pool.withConnection((_) async {
              served.add(name);
              return name;
            }),
          );
          final token = CancellationToken();
          final b = token.run(() => ask('B'));
          final c = ask('C');
          await _turns();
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
          expect(served, isEmpty);
          leave();
          expect(await c, 'C');
          expect(await ask('D'), 'D');
          expect(served, ['C', 'D']);
          expect(token.listenerCount, 0);
        },
      );

      test('those that have left take no turn before the next one', () async {
        /// How many microtasks the next one waits for behind [others].
        Future<int> steps(int others) async {
          final pool = await open(1);
          (await takeAll(pool, 1))();
          await _turns();
          final leave = await takeAll(pool, 1);
          final token = CancellationToken();
          final gone = [
            for (var i = 0; i < others; i++)
              token.run(() => _end(pool.withConnection((_) async => i))),
          ];
          var isServed = false;
          final next = pool.withConnection((_) async => isServed = true);
          await _turns();
          token.cancel();
          await Future.wait(gone);
          leave();
          var count = 0;
          while (!isServed && count < 100000) {
            await Future<void>.microtask(() {});
            count++;
          }
          await next;
          return count;
        }

        expect(await steps(200), await steps(0));
      });

      test('a token cancelled before is refused without a wait', () async {
        final pool = await open(1);
        final leave = await takeAll(pool, 1);
        final token = CancellationToken()..cancel('late');
        expect(
          await token
              .run(() => _end(pool.withConnection((_) async => 'served')))
              .timeout(const Duration(seconds: 1), onTimeout: () => 'waits'),
          isA<OperationCancelledException>(),
        );
        leave();
      });

      test('a token that is not cancelled forgets the wait', () async {
        final pool = await open(1);
        final leave = await takeAll(pool, 1);
        final token = CancellationToken();
        final waits = token.run(
          () => _end(pool.withConnection((_) async => 'served')),
        );
        await _turns();
        leave();
        expect(await waits, 'served');
        expect(token.listenerCount, 0);
      });

      test('one that gets what another request queued for hears of the error '
          'of its own work', () async {
        final pool = await open(1);
        final leave = await takeAll(pool, 1);
        final token = CancellationToken();
        final gone = _request(
          () => token.run(() => pool.withConnection((_) async => 'first')),
        );
        final next = _request(
          () => pool.withConnection((_) async => throw StateError('its own')),
        );
        await _turns();
        token.cancel();
        expect(await gone, isA<OperationCancelledException>());
        leave();
        expect(
          await next.timeout(
            const Duration(seconds: 1),
            onTimeout: () => 'waits for ever',
          ),
          isStateError,
        );
        expect(await pool.withConnection((_) async => 'served'), 'served');
      });

      test(
        'the connection that was being opened for it goes to the next',
        () async {
          final pool = await open(1);
          final knock = Completer<void>();
          final answer = Completer<void>();
          door = () {
            knock.complete();
            return answer.future;
          };
          final token = CancellationToken();
          final first = token.run(
            () => _end(pool.withConnection((_) async => 'first')),
          );
          final second = _end(pool.withConnection((_) async => 'second'));
          await knock.future;
          token.cancel();
          expect(
            await first.timeout(
              const Duration(seconds: 1),
              onTimeout: () => 'waits until it is open',
            ),
            isA<OperationCancelledException>(),
          );
          answer.complete();
          expect(await second, 'second');
          expect(server.sessions, 1);
        },
      );

      test('the connection that was being opened for it stays in the pool, '
          'when nobody else waits', () async {
        final pool = await open(1);
        final knock = Completer<void>();
        final answer = Completer<void>();
        door = () {
          knock.complete();
          return answer.future;
        };
        final token = CancellationToken();
        final first = token.run(
          () => _end(pool.withConnection((_) async => 'first')),
        );
        await knock.future;
        token.cancel();
        expect(await first, isA<OperationCancelledException>());
        answer.complete();
        await _turns(20);
        expect(await pool.withConnection((_) async => 'second'), 'second');
        expect(server.sessions, 1);
      });

      test('a connection that becomes free is for the one that waits for it, '
          'not for the one that opens its own', () async {
        final pool = await open(2);
        final leave = await takeAll(pool, 1);
        final knock = Completer<void>();
        final answer = Completer<void>();
        door = () {
          knock.complete();
          return answer.future;
        };
        final opens = _request(() => pool.withConnection((_) async => 'opens'));
        await knock.future;
        final waits = _request(() => pool.withConnection((_) async => 'waits'));
        await _turns();
        leave();
        expect(
          await waits.timeout(
            const Duration(seconds: 1),
            onTimeout: () => 'still in the queue',
          ),
          'waits',
        );
        answer.completeError(const _Refused());
        expect(
          await opens.timeout(
            const Duration(seconds: 1),
            onTimeout: () => 'waits for ever',
          ),
          isA<pg.PgException>(),
        );
      });

      test('openings that fail and sessions that end, random timings: '
          'everybody has an end, and the pool stays whole', () async {
        const connections = 3;
        final pool = await open(connections);
        for (var seed = 0; seed < 30; seed++) {
          final random = Random(seed);
          Future<void> pause(int milliseconds) => Future<void>.delayed(
            Duration(milliseconds: random.nextInt(milliseconds)),
          );
          door = () async {
            await pause(8);
            if (random.nextInt(3) == 0) {
              throw const _Refused();
            }
          };
          final work = <Future<Object?>>[];
          for (var i = 0; i < 20; i++) {
            final token = random.nextInt(4) == 0 ? CancellationToken() : null;
            Future<Object?> ask() => pool.withConnection((_) async {
              await pause(4);
              if (letIn.isNotEmpty && random.nextInt(3) == 0) {
                // The pool has to open another.
                letIn.removeAt(random.nextInt(letIn.length)).socket.destroy();
              }
              return i;
            });
            work.add(_request(() => token == null ? ask() : token.run(ask)));
            if (token != null) {
              Timer(Duration(milliseconds: random.nextInt(12)), token.cancel);
            }
            if (random.nextBool()) {
              await pause(4);
            }
          }
          final ends = await Future.wait(work).timeout(
            const Duration(seconds: 3),
            onTimeout: () => fail('seed $seed: somebody waits for ever'),
          );
          for (final (i, end) in ends.indexed) {
            expect(
              end,
              anyOf(
                i,
                isA<pg.PgException>(),
                isA<OperationCancelledException>(),
              ),
              reason: 'seed $seed: $i',
            );
          }
        }
        door = () async {};
        final leave = await takeAll(
          pool,
          connections,
        ).timeout(const Duration(seconds: 3));
        leave();
      });

      // The end of the token and the hand-over meet in every way: before it,
      // in the same turn of the event loop at any depth, after it.
      for (final connections in [1, 3]) {
        test(
          '$connections connection(s), random timings: each loan comes back, '
          'nobody waits for ever, and the order stays',
          () async {
            final pool = await open(connections);
            (await takeAll(pool, connections))();
            await _turns();
            for (var seed = 0; seed < 150; seed++) {
              await _randomRound(pool, connections, Random(seed), 'seed $seed');
            }
            // None was lost, and none is there twice.
            final leave = await takeAll(
              pool,
              connections,
            ).timeout(const Duration(seconds: 2));
            var extra = false;
            final next = pool.withConnection((_) async => extra = true);
            await _turns();
            expect(extra, isFalse, reason: 'one connection too many');
            leave();
            await next;
            expect(server.sessions, connections);
          },
        );
      }
    });
  }
}

/// Why the server lets a connection not in: any reason but that it has too
/// many, for which a pool goes on with those it has.
final class _Refused implements Exception {
  const _Refused();

  static final List<int> reply = Reply.error(
    '57P03',
    'the database system is starting up',
    severity: 'FATAL',
  );
}

Future<void> _randomRound(
  PgPool pool,
  int connections,
  Random random,
  String reason,
) async {
  final inUse = <Object>{};
  final served = <int>[];
  final cancelled = <int>{};
  final waiting = <int, CancellationToken>{};
  final work = <Future<Object?>>[];

  void cancelOne() {
    if (waiting.isEmpty) {
      return;
    }
    // Mostly the first, whose turn is next.
    final keys = waiting.keys.toList();
    final id = random.nextInt(3) > 0
        ? keys.first
        : keys[random.nextInt(keys.length)];
    cancelled.add(id);
    waiting.remove(id)!.cancel(id);
  }

  void afterMicrotasks(int count, void Function() run) => count == 0
      ? run()
      : scheduleMicrotask(() => afterMicrotasks(count - 1, run));

  for (var id = 0; id < 14; id++) {
    final token = random.nextInt(4) == 0 ? null : CancellationToken();
    if (token != null) {
      waiting[id] = token;
    }
    Future<Object?> ask() => pool.withConnection((connection) async {
      expect(cancelled, isNot(contains(id)), reason: '$reason: lent to $id');
      waiting.remove(id);
      served.add(id);
      expect(inUse.add(connection.identity), isTrue, reason: reason);
      expect(inUse.length, lessThanOrEqualTo(connections), reason: reason);
      if (random.nextBool()) {
        await Future<void>.delayed(Duration(milliseconds: random.nextInt(2)));
      }
      inUse.remove(connection.identity);
      // Around the moment at which it goes to the next one.
      for (var i = random.nextInt(3); i > 0; i--) {
        afterMicrotasks(random.nextInt(16), cancelOne);
      }
      if (random.nextInt(6) == 0) {
        throw StateError('of the body');
      }
      return id;
    });
    work.add(_request(() => token == null ? ask() : token.run(ask)));
  }
  final ends = await Future.wait(work).timeout(
    const Duration(seconds: 3),
    onTimeout: () => fail('$reason: somebody waits for ever'),
  );
  for (final (id, end) in ends.indexed) {
    expect(
      end,
      cancelled.contains(id)
          ? isA<OperationCancelledException>()
          : anyOf(id, isStateError),
      reason: '$reason: $id',
    );
  }
  expect(served, [...served]..sort(), reason: '$reason: the order');
  expect(served.length + cancelled.length, ends.length, reason: reason);
}
