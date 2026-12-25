// The switch of the native engine, marked experimental like it.
// ignore_for_file: experimental_member_use
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A server that is gone, and a system that says so only after a while: on
/// Windows a closed port refuses after two seconds.
void main() {
  late FakeMySql server;

  /// How long a refusal takes; null while the server is there.
  Duration? refusedAfter;

  setUp(() async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    refusedAfter = null;
    ClientSockets.use((host, port, {timeout}) async {
      if (refusedAfter case final delay?) {
        await Future<void>.delayed(delay);
        throw const SocketException('Connection refused');
      }
      return RawSocket.connect(host, port, timeout: timeout);
    });
    addTearDown(() => ClientSockets.use(null));
  });

  Future<MySqlDriver> open({int pool = 1}) async {
    final db = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: pool,
      connectTimeout: const Duration(seconds: 1),
      statementTimeoutMode: StatementTimeoutMode.client,
      onWarning: (_) {},
    );
    addTearDown(db.close);
    await db.connect();
    return db;
  }

  Future<List<Object?>> ask(MySqlDriver db, int count) => Future.wait([
    for (var i = 0; i < count; i++)
      db
          .select('SELECT ? AS n', [i])
          .then<Object?>((_) => null, onError: (Object error) => error),
  ]);

  /// That all of [errors] say that the server is gone. On a machine that is late
  /// a statement can still go out on each of the [connections] that were open,
  /// before their end is seen: the driver passes on what it hears then.
  void expectGone(List<Object?> errors, {int connections = 1}) {
    bool isLate(Object? error) =>
        error is SocketException || error is MySQLClientException;
    expect(
      errors.where(isLate).length,
      lessThanOrEqualTo(connections),
      reason: '$errors',
    );
    expect(
      errors.where((error) => !isLate(error)),
      everyElement(isA<DatabaseUnreachableException>()),
    );
  }

  // Within the connect timeout, just as it ends, and never: behind a firewall
  // that drops what comes.
  for (final ms in [700, 1000, 5000]) {
    test('those that wait hear that the server is gone, and not that the pool '
        'is too small: refused after $ms ms', () async {
      final db = await open();
      refusedAfter = Duration(milliseconds: ms);
      server.drop();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expectGone(await ask(db, 4));
    });
  }

  for (final ms in [700, 5000]) {
    test('they hear it as well when the server was full before it was gone: '
        'refused after $ms ms', () async {
      final db = await open(pool: 3);
      server.room = 1;
      final asked = db.transaction((tx) async {
        await tx.select('SELECT ? AS n', [1]);
        // Another connection is refused for want of room.
        expect(await ask(db, 1), [isA<PoolExhaustedException>()]);
      });
      await asked;
      expect(server.refused, greaterThan(0));
      refusedAfter = Duration(milliseconds: ms);
      server.drop();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expectGone(await ask(db, 6));
    });
  }

  test('a pool that was refused a connection opens one later', () async {
    final db = await open();
    refusedAfter = Duration.zero;
    server.drop();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expectGone(await ask(db, 4));
    refusedAfter = null;
    expect(await ask(db, 4), everyElement(isNull));
  });

  test('those that wait for a connection in use, and then for the one in its '
      'place, hear that none became free', () async {
    final db = await open();
    final leave = Completer<void>();
    final holder = db
        .transaction((tx) async {
          await tx.select('SELECT ? AS n', [1]);
          await leave.future;
        })
        .then<Object?>((_) => null, onError: (Object error) => error);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final waiting = ask(db, 1);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    refusedAfter = const Duration(milliseconds: 5000);
    server.drop();
    leave.complete();
    await holder;
    expect(await waiting, [isA<PoolExhaustedException>()]);
  });

  test('those that wait for a connection in use hear that, though the pool was '
      'refused another', () async {
    final db = await open(pool: 2);
    refusedAfter = const Duration(milliseconds: 700);
    final leave = Completer<void>();
    final holder = db.transaction((tx) async {
      await tx.select('SELECT ? AS n', [1]);
      await leave.future;
    });
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final errors = await ask(db, 4);
    expect(errors.first, isA<DatabaseUnreachableException>());
    expect(errors.last, isA<PoolExhaustedException>());
    leave.complete();
    await holder;
  });
}
