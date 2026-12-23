@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'query_path_test.dart' show queryPathTests;

/// The way of a query while short reads may share a connection
/// (`DB_PGSQL_SHARED_READS`): the same promises. Runs when `DARAVEL_TEST_PG`
/// is set.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'query path with shared reads (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final [username, secret] = uri.userInfo.split(':');

  DatabaseManager open({int pool = 2}) => DatabaseManager(
    DatabaseConfig(
      defaultConnection: 'pgsql',
      connections: {
        'pgsql': ConnectionConfig(
          driver: 'pgsql',
          host: uri.host,
          port: uri.port,
          database: uri.path.substring(1),
          username: username,
          password: Uri.decodeComponent(secret),
          options: {'pool': pool, 'shared_reads': 8, 'client': 'daravel'},
        ),
      },
    ),
  );

  group('shared reads', () => queryPathTests(open));

  test('a read that shares a connection tells its wait, once', () async {
    final db = open(pool: 1);
    addTearDown(db.closeAll);
    const read = 'SELECT ? + 0 AS x';
    Future<Object?> ask(int n) async => (await db.select(read, [n]))[0]['x'];
    // Until it is known to be short.
    for (var i = 0; i < 5; i++) {
      await ask(i);
    }
    final waits = <Duration>[];
    db.listenPoolWaits(waits.add);
    // One connection for six: a read that did not share it would have waited.
    final turn = _Turn();
    final reads = ConnectionWaits.run(
      turn,
      () => [for (var i = 0; i < 6; i++) ask(i)],
    );
    expect(await Future.wait(reads), [0, 1, 2, 3, 4, 5]);
    expect(turn.ended, List.filled(6, true), reason: 'each had a connection');
    expect(waits, hasLength(6));
    expect(waits, everyElement(Duration.zero));
  });
}

/// How each wait for a connection ended.
final class _Turn implements ConnectionWaits {
  final List<bool> ended = [];

  @override
  void Function({required bool connected}) begin(Object pool, int connections) {
    var waits = true;
    return ({required connected}) {
      if (waits) {
        waits = false;
        ended.add(connected);
      }
    };
  }
}
