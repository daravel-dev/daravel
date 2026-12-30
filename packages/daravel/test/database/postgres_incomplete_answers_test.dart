import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_connection.dart';
import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// `DB_PGSQL_CLIENT=daravel`: a server, or what stands in front of it, that
/// says it is ready without having said that a statement is done. Nobody knows
/// then whether it is.
void main() {
  Future<PgWireConnection> open(Map<String, List<int>> replies) async {
    final server = FakeTransactions(replies: replies);
    final fake = await FakePostgres.start(
      onBatch: (session, last) => last == ''
          ? session.send(Reply.trusted)
          : server.answer(session, last),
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
        queryTimeout: const Duration(seconds: 5),
        applicationName: 'test',
        maxConnections: 1,
        onOpen: (_) async {},
      ),
      PgStatements(),
    );
    await connection.connect();
    addTearDown(() => connection.close(force: true));
    return connection;
  }

  for (final (what, reply) in [
    ('nothing', const <int>[]),
    ('that it was empty', Reply.message('I')),
    ('another tag', Reply.done('SELECT 1')),
  ]) {
    test('a COMMIT answered with $what is not known to be done', () async {
      final connection = await open({'COMMIT': reply});
      await expectLater(
        connection.transaction((tx) => tx.execute('INSERT 1', const [])),
        throwsA(isA<UnknownCommitException>()),
      );
      expect(connection.isOpen, isFalse);
    });
  }

  final row = [
    ...Reply.columns(const {'id': 23}),
    ...Reply.row([Reply.int32(7)]),
  ];
  for (final (what, reply, run) in [
    (
      'a write',
      Reply.message('n'),
      (PgWireConnection c) => c.execute('UPDATE 1', const []),
    ),
    (
      'a read in the middle of its rows',
      row,
      (PgWireConnection c) => c.select('UPDATE 1', const []),
    ),
    ('a script', const <int>[], (PgWireConnection c) => c.script('UPDATE 1')),
  ]) {
    test('$what without the word that it is done has failed', () async {
      final connection = await open({'UPDATE 1': reply});
      await expectLater(run(connection), throwsA(isA<pg.PgException>()));
      expect(connection.isOpen, isFalse);
    });
  }

  test('an empty statement is done', () async {
    final connection = await open({'EMPTY': Reply.message('I')});
    expect(await connection.execute('EMPTY', const []), 0);
    await connection.script('EMPTY');
    expect(connection.isOpen, isTrue);
  });

  test('a write that is not known to be done is told so, and a read is that of '
      'a server that is gone', () {
    final driver = PostgresDriver(host: 'db', database: 'd');
    final error = pg.PgException('$pgNoAnswer; the connection was closed.');
    final executor = QueryExceptionExecutor(
      driver,
      'pgsql',
      driver,
      unreachable: driver,
    );
    expect(
      executor.explain('UPDATE a SET b = 1', const [], error),
      isA<UnknownWriteException>(),
    );
    expect(
      executor.explain('SELECT 1', const [], error),
      isA<DatabaseUnreachableException>(),
    );
  });
}
