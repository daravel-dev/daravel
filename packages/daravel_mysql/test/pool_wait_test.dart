@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// The calls that wait for a connection share one timer.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group('a pool whose only connection is taken', skip: skip, () {
    late MySqlDriver db;
    late Completer<void> release;
    late Future<void> holding;

    setUp(() async {
      final uri = Uri.parse(_url!);
      final user = uri.userInfo.split(':');
      db = MySqlDriver(
        host: uri.host,
        port: uri.hasPort ? uri.port : 3306,
        database: uri.path.replaceFirst('/', ''),
        username: user.first,
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
        maxConnections: 1,
        connectTimeout: const Duration(seconds: 1),
      );
      await db.connect();
      addTearDown(db.close);
      release = Completer<void>();
      final taken = Completer<void>();
      holding = db.transaction((tx) async {
        await tx.select('SELECT 1');
        taken.complete();
        await release.future;
      });
      await taken.future;
      addTearDown(() async {
        if (!release.isCompleted) {
          release.complete();
        }
        await holding;
      });
    });

    test('lets each call wait its own time, and serves the next', () async {
      final watch = Stopwatch()..start();
      Future<int> waited() async {
        final began = watch.elapsedMilliseconds;
        await expectLater(
          db.select('SELECT 1'),
          throwsA(isA<PoolExhaustedException>()),
        );
        return watch.elapsedMilliseconds - began;
      }

      final first = waited();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final second = waited();
      expect(await first, greaterThanOrEqualTo(1000));
      expect(await second, greaterThanOrEqualTo(1000));

      // A call after the timer has nothing to wait for any more.
      final third = db.select('SELECT 3 AS n');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      release.complete();
      expect(await third, [
        {'n': 3},
      ]);
      // What gave up gave its place in the queue back.
      expect(await db.select('SELECT 4 AS n'), [
        {'n': 4},
      ]);
    });

    test('is not asked for a connection by work that was given up', () async {
      final token = CancellationToken()..cancel('given up');
      await expectLater(
        token.run(() => db.select('SELECT 1')),
        throwsA(isA<OperationCancelledException>()),
      );
      expect(db.inFlight, 1, reason: 'the one that holds it');
    });
  });
}
