// What a query, a script, a transaction or a shared read does when its work is
// cancelled while it waits for a connection, with both PostgreSQL clients: the
// server hears nothing of it, and the counts say so at once.
import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// How [work] ended.
Future<Object?> _end(Future<Object?> work) =>
    work.then<Object?>((value) => value, onError: (Object error) => error);

/// Counts what the door of the server and `HTTP_MAX_CONCURRENCY=auto` hear.
final class _Door implements ConnectionWaits {
  int open = 0;
  int given = 0;

  @override
  void Function({required bool connected}) begin(Object pool, int connections) {
    open++;
    var waits = true;
    return ({required connected}) {
      if (waits) {
        waits = false;
        open--;
        given += connected ? 1 : 0;
      }
    };
  }
}

void main() {
  final uses = <String, Future<Object?> Function(PostgresDriver db)>{
    'a read': (db) => db.select('SELECT 7'),
    'a write': (db) => db.execute('UPDATE t SET n = 7'),
    'a script': (db) => db.unprepared('UPDATE t SET n = 7'),
    'a transaction': (db) => db.transaction((tx) => tx.select('SELECT 7')),
  };
  for (final (client, sharedReads) in [
    (PostgresClient.daravel, 0),
    (PostgresClient.daravel, 8),
    (PostgresClient.package, 0),
  ]) {
    for (final MapEntry(key: what, value: use) in uses.entries) {
      test('${client.name}, sharing $sharedReads: $what that waits ends with '
          'its token', () async {
        final heard = <String>[];
        final server = await FakePostgres.start(
          onBatch: (session, last) {
            if (last == '') {
              session.send(Reply.trusted);
              return;
            }
            final reply = <int>[];
            for (final (type, body) in session.messages) {
              final text = String.fromCharCodes(body);
              switch (type) {
                case 'P' || 'Q':
                  heard.add(text);
                  status[session] = text.contains('BEGIN')
                      ? 'T'
                      : text.contains('COMMIT') || text.contains('ROLLBACK')
                      ? 'I'
                      : status[session] ?? 'I';
                  reply.addAll(
                    type == 'P' ? Reply.message('1') : Reply.done('OK'),
                  );
                case 'B':
                  reply.addAll(Reply.message('2'));
                case 'D' when body.first == 0x53:
                  reply
                    ..addAll(Reply.parameters(const []))
                    ..addAll(Reply.message('n'));
                case 'D':
                  reply.addAll(Reply.message('n'));
                case 'E':
                  reply.addAll(Reply.done('SELECT 0'));
                case 'C':
                  reply.addAll(Reply.message('3'));
              }
            }
            session.messages.clear();
            session.send([...reply, ...Reply.ready(status[session] ?? 'I')]);
          },
        );
        addTearDown(server.stop);
        final db = PostgresDriver(
          host: '127.0.0.1',
          port: server.port,
          database: 'd',
          username: 'u',
          client: client,
          sharedReads: sharedReads,
          maxConnections: 1,
          connectTimeout: const Duration(seconds: 5),
        )..poolWaits = (_) {};
        await db.connect();
        addTearDown(db.close);
        // Known to be short, so that it may be shared.
        for (var i = 0; i < 3; i++) {
          await db.select('SELECT 7');
        }

        final leave = Completer<void>();
        final isIn = Completer<void>();
        final holding = db.transaction((_) {
          isIn.complete();
          return leave.future;
        });
        addTearDown(() => leave.isCompleted ? null : leave.complete());
        await isIn.future;
        heard.clear();

        final door = _Door();
        final token = CancellationToken();
        final b = ConnectionWaits.run(
          door,
          () => token.run(() => _end(use(db))),
        );
        final c = _end(db.select('SELECT 8'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(db.poolUsage()!.waiting, 2);
        expect(door.open, 1);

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
        expect(db.poolUsage()!.waiting, 1, reason: 'C still waits');
        expect((door.open, door.given), (0, 0));
        expect(token.listenerCount, 0);

        leave.complete();
        await holding;
        expect(await c, isEmpty);
        expect(heard, isNot(contains(contains('7'))));
        expect(heard, isNot(contains(contains('BEGIN'))));
        expect(db.poolUsage()!.waiting, 0);
        expect(db.poolUsage()!.inUse, 0);
      });
    }
  }
}

/// The state of the transaction of each session.
final Expando<String> status = Expando<String>();
