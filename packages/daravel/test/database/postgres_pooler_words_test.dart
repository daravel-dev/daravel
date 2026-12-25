import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// What the caller of a statement is told when a PgBouncer says why it ends the
/// connection: some of its messages come after it has handed a statement on,
/// and then nobody knows whether it ran. The messages are those of its sources,
/// 1.7 to 1.26.
void main() {
  // Said while the client has a server connection.
  const inDoubt = [
    'server conn crashed?',
    'server connection closed',
    'query timeout',
    'transaction timeout',
    'database removed',
    'admin forced disconnect',
    'bad pkt header',
    'words of a version to come',
  ];
  // Said while it waits for one, or in place of handing the statement on.
  const before = [
    'query_timeout',
    'query_wait_timeout',
    'client_idle_timeout',
    'idle transaction timeout',
    'invalid server parameter',
    'server shutting down',
    'pause failed',
    'PQexec disallowed',
    'prepared statement did not exist',
    'prepared statement name is already in use',
    'transaction blocks not allowed in statement pooling mode',
    'pgbouncer cannot connect to server',
    'server login failed: wrong password type',
    'server login has been failing, try again later (server_login_retry)',
    'server login has been failing, cached error: server conn crashed? '
        '(server_login_retry)',
  ];

  for (final client in PostgresClient.values) {
    group('Client ${client.name}:', () {
      /// The error of [work] when the statement that contains [at] is answered
      /// with [answer] and the end of the connection.
      Future<Object?> told(
        Future<void> Function(DatabaseManager db) work,
        String at,
        List<int> answer,
      ) async {
        final transactions = FakeTransactions();
        final server = await FakePostgres.start(
          onBatch: (session, last) async {
            if (last == '') {
              return session.send(Reply.trusted);
            }
            final sent = [
              for (final (_, body) in session.messages)
                String.fromCharCodes(body),
            ].join();
            if (!sent.contains(at)) {
              return transactions.answer(session, last);
            }
            session.send(answer);
            await session.socket.close();
          },
        );
        final db = DatabaseManager(
          DatabaseConfig(
            defaultConnection: 'pgsql',
            connections: {
              'pgsql': ConnectionConfig(
                driver: 'pgsql',
                host: '127.0.0.1',
                port: server.port,
                database: 'd',
                username: 'u',
                options: {
                  'pool': 1,
                  'sslmode': 'disable',
                  'client': client.name,
                },
              ),
            },
          ),
        );
        try {
          await work(db);
          return null;
        } catch (error) {
          return error;
        } finally {
          await db.closeAll();
          await server.stop();
        }
      }

      Future<void> insert(DatabaseManager db) async {
        await db.unprepared("INSERT INTO w VALUES ('x')");
      }

      test('a write that may have been handed on is in doubt', () async {
        for (final text in inDoubt) {
          // Up to 1.12 with the severity ERROR, and then it hangs up too.
          for (final severity in ['FATAL', 'ERROR']) {
            final error = await told(
              insert,
              'INSERT',
              Reply.pooler(text, severity: severity),
            );
            expect(
              error,
              isA<UnknownWriteException>().having(
                (e) => '$e',
                'its words',
                contains(text),
              ),
              reason: '$severity $text',
            );
          }
        }
      });

      test('one that was not is refused, in the words of PgBouncer', () async {
        for (final text in before) {
          for (final severity in ['FATAL', 'ERROR']) {
            expect(
              await told(
                insert,
                'INSERT',
                Reply.pooler(text, severity: severity),
              ),
              isA<QueryException>()
                  .having((e) => e.runtimeType, 'class', QueryException)
                  .having(
                    (e) => (e.previous as pg.ServerException).message,
                    'its words',
                    text,
                  ),
              reason: '$severity $text',
            );
          }
        }
      });

      test(
        'a read, or a statement in a transaction, has done nothing',
        () async {
          final lost = Reply.pooler('server conn crashed?');
          expect(
            await told((db) => db.unprepared('SELECT 1 AS here'), 'here', lost),
            isA<DatabaseUnreachableException>(),
          );
          expect(
            await told(
              (db) => db.transaction(() => insert(db)),
              'INSERT',
              lost,
            ),
            isA<DatabaseUnreachableException>(),
          );
          expect(
            await told(
              (db) => db.transaction(() => insert(db)),
              'COMMIT',
              lost,
            ),
            isA<UnknownCommitException>(),
          );
        },
      );

      // `package:postgres` reads what comes then in a way of its own.
      if (client == PostgresClient.daravel) {
        test('its words in the middle of a reply, at any byte', () async {
          final reply = Reply.result(
            {'id': 20},
            [
              [Reply.int64(7)],
            ],
          );
          for (var at = 0; at <= reply.length; at++) {
            Object? id;
            final error = await told(
              (db) async => id = await db.table('w').insertGetId({'a': 'x'}),
              'INSERT',
              [...reply.take(at), ...Reply.pooler('server conn crashed?')],
            );
            if (at < reply.length) {
              expect(error, isA<UnknownWriteException>(), reason: '$at');
            } else {
              expect((error, id), (null, 7), reason: '$at');
            }
          }
        });
      }

      test('the same from PostgreSQL itself is its refusal', () async {
        final error = await told(
          insert,
          'INSERT',
          Reply.error(
            '08P01',
            'invalid message format',
            severity: 'FATAL',
            routine: 'pq_getmsgend',
          ),
        );
        expect(error.runtimeType, QueryException);
      });

      test('what refuses a login is no outage', () async {
        final server = await FakePostgres.start(
          onBatch: (session, _) async {
            session.send(Reply.pooler('no such database: d'));
            await session.socket.close();
          },
        );
        final driver = PostgresDriver(
          host: '127.0.0.1',
          port: server.port,
          database: 'd',
          username: 'u',
          client: client,
        );
        await expectLater(
          driver.connect(),
          throwsA(predicate((Object error) => !driver.isUnreachable(error))),
        );
        await server.stop();
      });
    });
  }
}
