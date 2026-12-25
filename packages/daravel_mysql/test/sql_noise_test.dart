@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/query/sql_effect.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import '../../daravel/test/database/support/noise_on_a_server.dart';

/// `sql_noise_postgres_test.dart` on MySQL and MariaDB. Their performance schema
/// has a line for each statement of a script, with what it was, and its words as
/// the server has read them.
///
/// Runs when `DARAVEL_TEST_MYSQL_ROOT` is set, a user that may read it.
void main() {
  final environment = Platform.environment;
  final url = environment['DARAVEL_TEST_MYSQL_ROOT'];
  if (url == null || url.isEmpty) {
    test('MySQL (skipped: DARAVEL_TEST_MYSQL_ROOT not set)', () {}, skip: true);
    return;
  }
  final seconds = int.tryParse(environment['DARAVEL_SQL_NOISE_SECONDS'] ?? '');

  test('MySQL and the reader see the same statements in a script', () async {
    final asking = _open(url);
    addTearDown(asking.closeAll);
    final [{'p': isOn}] = await asking.select(
      'SELECT @@performance_schema AS p',
    );
    if ('$isOn' != '1') {
      markTestSkipped('performance_schema is off');
      return;
    }
    // Off by itself on MariaDB.
    await asking.statement(
      'UPDATE performance_schema.setup_consumers SET ENABLED = ? '
      'WHERE NAME = ?',
      ['YES', 'events_statements_history'],
    );
    final db = _open(url);
    addTearDown(db.closeAll);
    await noiseOnAServer(
      db,
      scripts: 300, // Each writes to the disk several times.
      hears: (script) async {
        final [{'id': id}] = await db.select('SELECT CONNECTION_ID() AS id');
        await script();
        return _ranOn(asking, id);
      },
    );
  }, timeout: Timeout(Duration(seconds: (seconds ?? 0) * 2 + 120)));
}

/// What the connection with [id] has run since it was asked for that.
Future<Ran> _ranOn(DatabaseManager asking, Object? id) async {
  final watch = Stopwatch()..start();
  while (true) {
    final all = await asking.select(
      'SELECT e.EVENT_ID AS id, e.EVENT_NAME AS name, e.DIGEST_TEXT AS words, '
      'e.MYSQL_ERRNO AS error, c.EVENT_ID AS last '
      'FROM performance_schema.threads AS t '
      'JOIN performance_schema.events_statements_current AS c '
      'ON c.THREAD_ID = t.THREAD_ID '
      'JOIN performance_schema.events_statements_history AS e '
      'ON e.THREAD_ID = t.THREAD_ID '
      'WHERE t.PROCESSLIST_ID = ? ORDER BY e.EVENT_ID',
      [id],
    );
    final from = all.lastIndexWhere(
      (one) => '${one['words']}'.contains('CONNECTION_ID'),
    );
    // The client has the answer to the last one before it is noted.
    if (from >= 0 && all.last['id'] == all.last['last']) {
      final ran = [
        for (final one in all.skip(from + 1))
          (
            name: '${one['name']}'.split('/').last,
            words: '${one['words']}',
            isRefused: '${one['error']}' != '0',
          ),
      ];
      return Ran(
        [
          for (final one in ran)
            if (!one.isRefused) _kindOf(one.name, one.words),
        ],
        hasFailed: ran.any((one) => one.isRefused),
        writes: ran.any(
          (one) => !one.isRefused && !_harmless.contains(one.name),
        ),
      );
    }
    if (watch.elapsed.inSeconds > 10) {
      fail('The performance schema does not tell what has run: $all');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

EndStepKind _kindOf(String name, String words) {
  final chains = words.contains('AND CHAIN');
  return switch (name) {
    'commit' => chains ? EndStepKind.savesAndBegins : EndStepKind.saves,
    'rollback' =>
      chains ? EndStepKind.rollsBackAndBegins : EndStepKind.rollsBack,
    'rollback_to_savepoint' => EndStepKind.goesBack,
    'begin' => EndStepKind.begins,
    'create_table' => EndStepKind.changesSchema,
    _ => EndStepKind.none,
  };
}

const _harmless = {
  'select', 'begin', 'commit', 'rollback', 'savepoint', //
  'release_savepoint', 'rollback_to_savepoint', 'empty_query',
};

DatabaseManager _open(String url) {
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  return DatabaseManager(
    DatabaseConfig(
      defaultConnection: 'mysql',
      connections: {
        'mysql': ConnectionConfig(
          driver: 'mysql',
          database: uri.path.substring(1),
          host: uri.host,
          port: uri.hasPort ? uri.port : 3306,
          username: user.first,
          password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
          options: const {'pool': 2},
        ),
      },
    ),
    drivers: const {'mysql': MySqlDriver.fromConfig},
  );
}
