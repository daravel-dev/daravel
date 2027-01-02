import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// What a query that fails tells, and that its connection is back after it.
void main() {
  for (final (what, shares, limit) in [
    ('without shared reads', false, const Duration(seconds: 30)),
    ('with shared reads', true, const Duration(seconds: 30)),
    ('without a time limit', false, null),
  ]) {
    group(what, () {
      late FakeMySql server;
      late DatabaseManager db;

      setUp(() async {
        server = await FakeMySql.start();
        addTearDown(server.close);
        server.other = (_, text) => text.contains('no_such_table')
            ? MySqlReply.error(1146, "Table 'd.no_such_table' doesn't exist")
            : null;
        db = DatabaseManager(
          DatabaseConfig(
            defaultConnection: 'mysql',
            connections: {
              'mysql': ConnectionConfig(driver: 'mysql', database: 'd'),
            },
          ),
          drivers: {
            'mysql': (name, _) => MySqlDriver(
              name: name,
              host: '127.0.0.1',
              port: server.port,
              database: 'd',
              username: 'u',
              password: 'p',
              maxConnections: 2,
              statementTimeoutMode: StatementTimeoutMode.client,
              sharedReads: shares ? 4 : 0,
              queryTimeout: limit,
            ),
          },
        );
        addTearDown(db.closeAll);
        await db.select('SELECT 1');
      });

      Future<StackTrace> traceOf(Future<Object?> Function() run) async {
        try {
          await run();
        } on QueryException catch (_, stack) {
          return stack;
        }
        fail('no error');
      }

      Future<Object?> askedByTheReport() async =>
          await db.select('SELECT x FROM no_such_table');

      Future<Object?> changedByTheReport() async =>
          await db.statement('UPDATE no_such_table SET x = 1');

      // An error of the server comes in a callback of the socket, without a
      // trace: the one that the caller gets names their code all the same.
      test('a read that fails names the code that ran it', () async {
        for (var i = 0; i < 3; i++) {
          expect('${await traceOf(askedByTheReport)}', contains('askedByThe'));
        }
      });

      test('a write that fails names the code that ran it', () async {
        for (var i = 0; i < 3; i++) {
          expect(
            '${await traceOf(changedByTheReport)}',
            contains('changedByThe'),
          );
        }
      });

      test('an answer that cannot be read gives its connection back', () async {
        server.other = (_, text) => text == 'SELECT n FROM t'
            ? [
                ...MySqlReply.packet(1, [1]),
                // Said to be a BIGINT.
                ...MySqlReply.column(2, 'n', 8),
                ...MySqlReply.eof(3),
                ...MySqlReply.packet(4, [1, 0x78]),
                ...MySqlReply.eof(5),
              ]
            : null;
        // More than the pool has.
        for (var i = 0; i < 4; i++) {
          await expectLater(
            db.select('SELECT n FROM t'),
            throwsA(
              isA<QueryException>().having(
                (it) => it.previous,
                'previous',
                isFormatException,
              ),
            ),
          ).timeout(const Duration(seconds: 5));
        }
        // Each time the row was sent.
        expect(
          server.texts.where((text) => text == 'SELECT n FROM t'),
          hasLength(4),
        );
        await db.select('SELECT 1').timeout(const Duration(seconds: 5));
      });
    });
  }
}
