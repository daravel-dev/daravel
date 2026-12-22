@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// PostgreSQL's failures carry the trace of the code that ran the
/// statement, although no trace is taken while statements succeed.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null) {
    test(
      'postgres failure traces (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final userInfo = uri.userInfo.split(':');
  late PostgresDriver driver;

  setUpAll(() async {
    driver = PostgresDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.replaceFirst('/', ''),
      username: userInfo.first,
      password: userInfo[1],
      queryTimeout: const Duration(seconds: 1),
    );
    await driver.connect();
    await driver.unprepared(
      'drop table if exists failure_trace; create table failure_trace '
      '(id int primary key, parent int references failure_trace (id) '
      'deferrable initially deferred)',
    );
  });
  tearDownAll(() async {
    await driver.unprepared('drop table if exists failure_trace');
    await driver.close();
  });

  // Its name must be in the trace: it ran the statement and awaits it.
  Future<String> ranByTheRepository(Future<void> Function() run) async {
    try {
      await run();
    } on Exception catch (_, stack) {
      return '$stack';
    }
    fail('nothing failed');
  }

  final failures = <String, Future<void> Function()>{
    'select': () => driver.select('select missing'),
    'execute': () => driver.execute('delete from missing'),
    'insertGetId': () => driver.insertGetId('insert into missing values (1)'),
    'unprepared': () => driver.unprepared('select missing'),
    'a timeout': () => driver.select('select pg_sleep(5)'),
    'a statement in a transaction': () =>
        driver.transaction((tx) => tx.select('select missing')),
    'a commit': () => driver.transaction(
      (tx) => tx.execute('insert into failure_trace values (1, 99)'),
    ),
  };
  for (final MapEntry(key: name, value: run) in failures.entries) {
    test(name, () async {
      expect(await ranByTheRepository(run), contains('ranByTheRepository'));
    });
  }
}
