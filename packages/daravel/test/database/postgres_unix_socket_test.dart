@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_PG_SOCKET=/tmp/postgres`: the directory with the socket of
/// the server of `DARAVEL_TEST_PG`; skipped without both.
final String? _directory = Platform.environment['DARAVEL_TEST_PG_SOCKET'];
final String? _url = Platform.environment['DARAVEL_TEST_PG'];

void main() {
  PostgresDriver of(
    String host, {
    String? url,
    Map<String, Object?> options = const {},
  }) {
    final config = ConnectionConfig.fromUrl(url ?? 'postgres://app@db/app');
    final driver = PostgresDriver.fromConfig(
      'pgsql',
      ConnectionConfig(
        driver: 'pgsql',
        database: config.database,
        host: host,
        port: 5432,
        username: config.username,
        password: config.password,
        options: options,
      ),
    );
    addTearDown(driver.close);
    return driver;
  }

  test('no socket at the path: the error names it', () async {
    await expectLater(
      of('/nowhere').connect(),
      throwsA(
        isA<SocketException>().having(
          (e) => '$e',
          'text',
          allOf(
            contains('No such file or directory'),
            contains('/nowhere/.s.PGSQL.5432'),
          ),
        ),
      ),
    );
  }, testOn: '!windows');

  final skip = (_url ?? '').isEmpty || (_directory ?? '').isEmpty
      ? 'DARAVEL_TEST_PG or DARAVEL_TEST_PG_SOCKET is not set'
      : null;
  group('live', skip: skip, () {
    late PostgresDriver driver;

    PostgresDriver open([Map<String, Object?> options = const {'pool': 2}]) =>
        of(_directory!, url: _url, options: options);

    setUp(() async => await (driver = open()).connect());

    Future<Object?> one(
      String sql, [
      List<Object?> bindings = const [],
    ]) async => (await driver.select(sql, bindings)).single.values.single;

    test('the server sees a local connection', () async {
      expect(await one('select inet_client_addr()::text as a'), isNull);
    });

    test('statements, a transaction, and values longer than the system takes '
        'at once', () async {
      expect(await one(r'select cast($1 as int) + 1 as n', [41]), 42);
      final body = 'x' * (3 << 20);
      expect(await one(r'select cast($1 as text) as body', [body]), body);
      await driver.transaction((tx) async {
        expect((await tx.select('select 1 as n')).single['n'], 1);
      });
    });

    test('a statement over its time is cancelled at the server, over a second '
        'connection', () async {
      final short = open({'pool': 1, 'query_timeout': 1});
      await short.connect();
      final watch = Stopwatch()..start();
      await expectLater(
        short.select('select pg_sleep(20) as unix_sleep'),
        throwsA(anything),
      );
      Future<Object?> running() => one(
        "select count(*) as n from pg_stat_activity where state = 'active' "
        "and query like 'select pg_sleep(20) as unix_sleep%'",
      );
      while (await running() != 0) {
        expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    });

    test('a session that the server ends: the pool opens another', () async {
      final other = open({'pool': 1});
      await other.connect();
      Future<Object?> id() async =>
          (await other.select('select pg_backend_pid() as id')).single['id'];
      final before = await id();
      await driver.select('select pg_terminate_backend($before)');
      Object? after;
      for (var i = 0; i < 20 && after == null; i++) {
        // The statement that meets the end may fail; no later one.
        after = await id().then<Object?>((id) => id, onError: (_) => null);
      }
      expect(after, allOf(isNotNull, isNot(before)));
    });
  });
}
