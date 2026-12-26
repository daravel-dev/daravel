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
    final [{'p': isOn, 'v': version}] = await asking.select(
      'SELECT @@performance_schema AS p, VERSION() AS v',
    );
    final isMariaDb = '$version'.contains('MariaDB');
    if ('$isOn' != '1') {
      markTestSkipped('performance_schema is off');
      return;
    }
    // Most are off on MariaDB, where nobody has asked for them.
    await asking.statement(
      'UPDATE performance_schema.setup_consumers SET ENABLED = ? '
      'WHERE NAME IN (?, ?, ?, ?, ?)',
      [
        'YES',
        'global_instrumentation',
        'thread_instrumentation',
        'statements_digest',
        'events_statements_current',
        'events_statements_history',
      ],
    );
    final db = _open(url);
    addTearDown(db.closeAll);
    await noiseOnAServer(
      db,
      scripts: 300, // Each writes to the disk several times.
      hears: (script) async {
        final [{'id': id}] = await db.select('SELECT CONNECTION_ID() AS id');
        final from = await _lastOn(asking, id);
        await script();
        return _ranOn(asking, id, from, isMariaDb: isMariaDb);
      },
    );
  }, timeout: Timeout(Duration(seconds: (seconds ?? 0) * 2 + 120)));
}

/// The number of what the connection with [id] has run last.
Future<int> _lastOn(DatabaseManager asking, Object? id) async {
  while (true) {
    final rows = await asking.select(
      'SELECT c.EVENT_ID AS last FROM performance_schema.threads AS t '
      'JOIN performance_schema.events_statements_current AS c '
      'ON c.THREAD_ID = t.THREAD_ID WHERE t.PROCESSLIST_ID = ? '
      'ORDER BY c.EVENT_ID DESC LIMIT 1',
      [id],
    );
    // The server leaves out a row that it is writing.
    if (rows case [{'last': final last}]) {
      return int.parse('$last');
    }
  }
}

/// What the connection with [id] has run behind the number [from].
Future<Ran> _ranOn(
  DatabaseManager asking,
  Object? id,
  int from, {
  required bool isMariaDb,
}) async {
  final watch = Stopwatch()..start();
  while (true) {
    final all = [
      for (final row in await asking.select(
        'SELECT e.EVENT_ID AS id, e.EVENT_NAME AS name, e.DIGEST_TEXT AS words, '
        'e.SQL_TEXT AS text, e.MYSQL_ERRNO AS error, c.EVENT_ID AS last '
        'FROM performance_schema.threads AS t '
        'JOIN performance_schema.events_statements_current AS c '
        'ON c.THREAD_ID = t.THREAD_ID '
        'JOIN performance_schema.events_statements_history AS e '
        'ON e.THREAD_ID = t.THREAD_ID '
        'WHERE t.PROCESSLIST_ID = ? ORDER BY e.EVENT_ID',
        [id],
      ))
        (
          id: int.parse('${row['id']}'),
          name: '${row['name']}',
          words: '${row['words']}',
          text: '${row['text']}'.toLowerCase(),
          isRefused: '${row['error']}' != '0',
          isLast: '${row['id']}' == '${row['last']}',
        ),
    ];
    // The client has the answer to the last one before it is noted.
    if (all.isNotEmpty && all.last.isLast) {
      if (all.length >= 10 && all.first.id > from) {
        return const Ran.unheard(); // It keeps ten: there may have been more.
      }
      final ran = [
        for (final one in all)
          // Not what the client closes meanwhile.
          if (one.id > from && one.name.startsWith(_sql))
            (
              name: one.name.substring(_sql.length),
              words: one.words,
              text: one.text,
              isRefused: one.isRefused,
            ),
      ];
      if (isMariaDb &&
          ran
              .skip(1)
              .any(
                (one) =>
                    (one.name == 'commit' || one.name == 'rollback') &&
                    one.text.contains('chain'),
              )) {
        // It has the words of the first for all, so not whether that chains.
        return const Ran.unheard();
      }
      return Ran(
        [
          for (final (i, one) in ran.indexed)
            if (!one.isRefused)
              _kindOf(one.name, isMariaDb && i > 0 ? '' : one.words),
        ],
        hasFailed: ran.any((one) => one.isRefused),
        writes: ran.any(
          (one) => !one.isRefused && !_harmless.contains(one.name),
        ),
        empty: ran.where((one) => one.name == 'empty_query').length,
      );
    }
    if (watch.elapsed.inSeconds > 10) {
      fail('The performance schema does not tell what has run: $all');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

const _sql = 'statement/sql/';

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
