import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// Which errors say that a database server is gone, without one.
void main() {
  bool socket(Object error, {bool wasReached = false}) =>
      UnreachableErrors.ofSocket(error, wasReached: wasReached);
  SocketException os(int code) =>
      SocketException('x', osError: OSError('y', code));

  test('refused, reset, no route and timed out are the server', () {
    for (final code in [111, 104, 113, 110, 32, 10061]) {
      expect(socket(os(code)), isTrue, reason: '$code');
    }
    expect(socket(const SocketException('Connection timed out')), isTrue);
    expect(
      socket(
        const HandshakeException('Connection terminated during handshake'),
      ),
      isTrue,
    );
  });

  test('what the process itself lacks, and a certificate, are not', () {
    for (final code in [1, 13, 23, 24, 10013, 10024]) {
      expect(socket(os(code), wasReached: true), isFalse, reason: '$code');
    }
    expect(
      socket(const HandshakeException('CERTIFICATE_VERIFY_FAILED')),
      isFalse,
    );
    expect(socket(const FormatException('x'), wasReached: true), isFalse);
  });

  test('a name that does not resolve, a socket file that is not there: a '
      'mistake, until they were right once', () {
    for (final error in [
      const SocketException("Failed host lookup: 'db'"),
      os(2),
    ]) {
      expect(socket(error), isFalse);
      expect(socket(error, wasReached: true), isTrue);
    }
  });

  test("PostgreSQL's own words", () {
    final driver = PostgresDriver(host: 'db', database: 'd');
    for (final text in [
      'Connection is closing down',
      'Socket error: SocketException: Broken pipe',
      'The underlying socket to Postgres has been closed unexpectedly.',
    ]) {
      expect(driver.isUnreachable(pg.PgException(text)), isTrue, reason: text);
    }
    for (final text in [
      'Server does not support SSL, but it was required.',
      'Query timed out while waiting for the connection to become available.',
      'The pool is closing, cannot open a connection.',
    ]) {
      expect(driver.isUnreachable(pg.PgException(text)), isFalse, reason: text);
    }
    expect(
      driver.isUnreachable(TimeoutException('Failed to acquire connection.')),
      isTrue,
    );
    expect(driver.isUnreachable(TimeoutException('Query timed out')), isFalse);
  });

  for (final client in PostgresClient.values) {
    test('a login refused with 57P01, 57P02, 57P03 or 53300 is the server, '
        'one with 28P01 or 3D000 is not (client ${client.name})', () async {
      for (final (code, gone) in [
        ('57P01', true),
        ('57P02', true),
        ('57P03', true),
        ('53300', true),
        ('28P01', false),
        ('3D000', false),
      ]) {
        final server = await FakePostgres.start(
          onBatch: (session, _) async {
            session.send(Reply.error(code, 'no', severity: 'FATAL'));
            await session.socket.close();
          },
        );
        final driver = PostgresDriver(
          host: '127.0.0.1',
          port: server.port,
          database: 'd',
          username: 'u',
          connectTimeout: const Duration(seconds: 5),
          client: client,
        );
        await expectLater(
          driver.connect(),
          throwsA(
            predicate((Object e) => driver.isUnreachable(e) == gone, code),
          ),
        );
        await server.stop();
      }
    });
  }

  group('a statement that may have committed is no outage:', () {
    Object explained(String sql) => QueryExceptionExecutor(
      _Nothing(),
      'main',
      null,
      unreachable: _Always(),
    ).explain(sql, const [], const SocketException('Connection reset'));

    for (final sql in [
      'COMMIT',
      'begin; insert into a values (1); commit',
      'INSERT INTO a VALUES (1);\n END',
      'COMMIT PREPARED \'x\'',
      '/* last */ commit',
    ]) {
      test(sql, () {
        expect(explained(sql), isA<QueryException>());
        expect(explained(sql), isNot(isA<DatabaseUnreachableException>()));
      });
    }

    test('others are', () {
      for (final sql in [
        'select 1',
        'select case when a then 1 end from commit_log',
        'rollback',
      ]) {
        expect(
          explained(sql),
          isA<DatabaseUnreachableException>(),
          reason: sql,
        );
      }
    });
  });
}

final class _Always implements UnreachableErrors {
  @override
  bool isUnreachable(Object error) => true;
}

final class _Nothing implements QueryExecutor {
  @override
  Object? noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
