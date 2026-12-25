@Tags(['integration', 'resilience'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support/cutting_proxy.dart';
import 'support/store_server.dart';

/// Random transactions, each cut at every message, on PostgreSQL with each
/// client: a `503` is answered only when the database is as it was before,
/// also when a PgBouncer says that it has lost its server.
///
/// `DARAVEL_TEST_CUTS` is how many cuts each server gets, and
/// `DARAVEL_TEST_SEED` repeats a run: a failure names its seed.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('cut transactions (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  for (final client in ['daravel', 'package']) {
    group(
      'PostgreSQL, client $client',
      () => transactionCutTests(
        StoreServer.postgres(url, 'cuts_$client'),
        options: {'client': client},
      ),
    );
  }
}

/// The test, for each server; [options] are those of `DB_URL`.
/// `daravel_mysql/test/database_stores_test.dart` runs it on MySQL and
/// MariaDB.
void transactionCutTests(
  StoreServer server, {
  Map<String, String> options = const {},
  bool hidesTransaction = false,
}) {
  server.prepare();
  final environment = Platform.environment;
  final cuts = int.parse(environment['DARAVEL_TEST_CUTS'] ?? '400');
  final seed =
      int.tryParse(environment['DARAVEL_TEST_SEED'] ?? '') ??
      Random().nextInt(1 << 32);

  test('a 503 only when nothing is saved (seed $seed)', () async {
    final bench = await _Bench.boot(server, options);
    bench.proxy.hidesTransaction = hidesTransaction;
    final random = Random(seed);
    var done = 0, unavailable = 0, inDoubt = 0, needless = 0, programs = 0;
    var atCommit = 0;
    while (done < cuts) {
      final program = _Program.random(random, isPostgres: bench.isPostgres);
      programs++;
      final whole = await bench.run(program, null, Cut.before);
      final messages = bench.proxy.sent;
      for (var at = 0; at < messages; at++) {
        for (final how in bench.isPostgres ? Cut.values : Cut.plain) {
          final result = await bench.run(program, at, how);
          if (!result.wasCut) {
            continue; // Two at once need not go in the same order.
          }
          done++;
          final what =
              'seed $seed, program $programs, cut ${how.name} at message $at '
              'of $messages: $program\n${result.status} ${result.error}';
          expect(result.retryAfter, result.status == 503, reason: what);
          if (result.status == 200 && !'$program'.contains('other')) {
            // Without its connection nothing is told as done but what is: all
            // of it, behind the last answer.
            expect(result.after, whole.after, reason: what);
          }
          if (result.status == 503) {
            unavailable++;
            expect(result.after, result.before, reason: what);
          } else if (result.status == 500 && result.isInDoubt) {
            inDoubt++;
            if (result.after == result.before) {
              needless++;
              if (result.error is UnknownCommitException) {
                atCommit++;
              }
            }
          }
        }
      }
    }
    printOnFailure('seed $seed');
    // For whoever weighs the 500 that need not have been.
    // ignore: avoid_print
    print(
      '$done cuts of $programs transactions, seed $seed: $unavailable '
      'answered 503, $inDoubt a 500 for a write that may have happened, '
      '$needless of those with nothing saved ($atCommit at the COMMIT of '
      'DB.transaction, whose answer nobody has)',
    );
    expect(unavailable, greaterThan(0));
    expect(inDoubt, greaterThan(0));
  }, timeout: const Timeout(Duration(minutes: 3)));
}

typedef _Result = ({
  int status,
  bool retryAfter,
  bool wasCut,
  bool isInDoubt,
  Object? error,
  String before,
  String after,
});

/// An application with two connections through one proxy, and one more to look
/// at the server.
final class _Bench {
  _Bench._(this.proxy, this._app, this._admin, this.isPostgres);

  final CuttingProxy proxy;
  final Application _app;
  final Application _admin;
  final bool isPostgres;
  late final TestClient _client = TestClient(_app);
  late _Program _program;
  Object? _error;

  static Future<_Bench> boot(
    StoreServer server,
    Map<String, String> options,
  ) async {
    final address = Uri.parse(server.address);
    final isPostgres = server.connection == 'pgsql';
    final proxy = await CuttingProxy.start(
      address.host,
      address.hasPort ? address.port : (isPostgres ? 5432 : 3306),
    );
    final url = address.replace(
      host: '127.0.0.1',
      port: proxy.port,
      queryParameters: {...address.queryParameters, ...options, 'pool': '1'},
    );
    late final _Bench bench;
    final app = await server.boot(
      env: {'DB_URL': '$url'},
      build: (builder) => builder
          .withDatabaseConnection(
            'other',
            (_) => ConnectionConfig.fromUrl('$url'),
          )
          .withRouting(
            web: (router) => router
              ..get('/sessions', (_) async {
                final id = isPostgres
                    ? 'SELECT pg_backend_pid() AS id'
                    : 'SELECT CONNECTION_ID() AS id';
                return [
                  for (final name in [null, 'other'])
                    (await DB.manager.select(id, const [], name)).single['id'],
                ].join(',');
              })
              ..get('/run', (_) async {
                try {
                  await bench._program.run();
                } on Object catch (error) {
                  bench._error = error;
                  rethrow;
                }
                return 'done';
              }),
          ),
    );
    final admin = await server.boot();
    await admin.run(() async {
      await DB.unprepared('DROP TABLE IF EXISTS others');
      await DB.unprepared('DROP TABLE IF EXISTS scrap');
      await DB.unprepared('CREATE TABLE others (item VARCHAR(20))');
      await DB.unprepared('CREATE TABLE scrap (item VARCHAR(20))');
      if (!isPostgres) {
        await DB.unprepared('DROP PROCEDURE IF EXISTS cut_quiet');
        await DB.unprepared('DROP PROCEDURE IF EXISTS cut_commits');
        await DB.unprepared('CREATE PROCEDURE cut_quiet() SELECT 1');
        await DB.unprepared(
          'CREATE PROCEDURE cut_commits() '
          'BEGIN COMMIT; START TRANSACTION; END',
        );
      }
    });
    addTearDown(
      () => admin.run(() async {
        await DB.unprepared('DROP TABLE IF EXISTS others');
        await DB.unprepared('DROP TABLE IF EXISTS scrap');
        if (!isPostgres) {
          await DB.unprepared('DROP PROCEDURE IF EXISTS cut_quiet');
          await DB.unprepared('DROP PROCEDURE IF EXISTS cut_commits');
        }
      }),
    );
    return bench = _Bench._(proxy, app, admin, isPostgres);
  }

  /// What the server has, once the sessions of the application are gone, or
  /// have nothing left to do.
  Future<String> _state(String? sessions) => _admin.run(() async {
    if (sessions != null) {
      final sql = isPostgres
          ? 'SELECT count(*) AS n FROM pg_stat_activity '
                "WHERE state <> 'idle' AND pid IN "
          : 'SELECT count(*) AS n FROM information_schema.processlist '
                'WHERE id IN ';
      final since = Stopwatch()..start();
      while (true) {
        expect(
          since.elapsed,
          lessThan(const Duration(seconds: 15)),
          reason: 'the server does not end a session: $_program',
        );
        final left = await DB.select('$sql($sessions)');
        if (left.single['n'] == 0) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }
    final schema = isPostgres ? "'public'" : 'DATABASE()';
    final rows = {
      'orders': 'SELECT item FROM orders',
      'others': 'SELECT item FROM others',
      'table':
          'SELECT table_name AS item FROM information_schema.tables '
          "WHERE table_name LIKE 'extra%' AND table_schema = $schema",
    };
    return ([
      for (final MapEntry(key: kind, value: sql) in rows.entries)
        for (final row in await DB.select(sql)) '$kind ${row['item']}',
    ]..sort()).join(', ');
  });

  Future<_Result> run(_Program program, int? at, Cut how) async {
    _program = program;
    await _admin.run(() async {
      await DB.unprepared(
        'DELETE FROM orders; DELETE FROM others; '
        'DROP TABLE IF EXISTS extra0, extra1, extra2; '
        "INSERT INTO orders (item) VALUES ('first')",
      );
    });
    // The pool may still have to notice that a connection is gone.
    var sessions = await _client.get('/sessions');
    for (var i = 0; sessions.status != 200; i++) {
      expect(i, lessThan(20), reason: 'the application does not come back');
      await Future<void>.delayed(const Duration(milliseconds: 2));
      sessions = await _client.get('/sessions');
    }
    final before = await _state(null);
    _error = null;
    proxy.arm(at, how);
    final answer = await _client
        .get('/run')
        .timeout(
          const Duration(seconds: 15),
          onTimeout: () =>
              fail('no answer within 15 s, cut $how at $at: $program'),
        );
    final wasCut = proxy.isDone;
    final sent = proxy.sent;
    // With autocommit off a connection keeps its locks. On PostgreSQL a login
    // takes longer than all the rest.
    if (!isPostgres) {
      proxy.cutAll();
    }
    final after = await _state(sessions.body);
    final error = _error;
    proxy.sent = sent;
    return (
      status: answer.status,
      retryAfter: answer.headers['retry-after'] != null,
      wasCut: wasCut,
      isInDoubt:
          DatabaseManager.isUnknownCommit(error) ||
          error is DatabaseUnreachableException,
      error: error,
      before: before,
      after: after,
    );
  }
}

/// A statement, or a transaction with its steps, in the body of one.
sealed class _Step {
  const _Step({required this.isCaught});

  /// Whether the body goes on after an error of it.
  final bool isCaught;

  Future<void> act();

  Future<void> run() async {
    if (!isCaught) {
      return act();
    }
    try {
      await act();
    } on Exception {
      // The body does without it.
    }
  }
}

final class _Statement extends _Step {
  const _Statement(this.sql, this.isScript, {required super.isCaught});

  final String sql;
  final bool isScript;

  @override
  Future<void> act() =>
      isScript ? DB.unprepared(sql) : DB.statement(sql).then<void>((_) {});

  @override
  String toString() =>
      '${isCaught ? 'try ' : ''}${isScript ? 'script' : 'one'}($sql)';
}

final class _Insert extends _Step {
  const _Insert(this.table, this.item, {required super.isCaught});

  final String table;
  final String item;

  @override
  Future<void> act() => DB
      .table(table, connection: table == 'others' ? 'other' : null)
      .insert({'item': item})
      .then<void>((_) {});

  @override
  String toString() => '${isCaught ? 'try ' : ''}insert($table, $item)';
}

final class _Both extends _Step {
  const _Both(this.steps, {required super.isCaught});

  final List<_Step> steps;

  @override
  Future<void> act() =>
      Future.wait([for (final step in steps) step.run()]).then<void>((_) {});

  @override
  String toString() => '${isCaught ? 'try ' : ''}both${steps.join(' & ')}';
}

final class _Transaction extends _Step {
  const _Transaction(
    this.steps,
    this.connection, {
    required this.fails,
    required super.isCaught,
  });

  final List<_Step> steps;
  final String? connection;

  /// Whether the body ends with an error of its own.
  final bool fails;

  @override
  Future<void> act() => DB.transaction(() async {
    for (final step in steps) {
      await step.run();
    }
    if (fails) {
      throw const FormatException('of the body');
    }
  }, connection: connection);

  @override
  String toString() =>
      '${isCaught ? 'try ' : ''}transaction(${connection ?? 'default'}: '
      '${steps.join('; ')}${fails ? '; throw' : ''})';
}

final class _Program {
  const _Program(this.transaction);

  factory _Program.random(Random random, {required bool isPostgres}) {
    var item = 0;
    bool oneIn(int n) => random.nextInt(n) == 0;
    T any<T>(List<T> from) => from[random.nextInt(from.length)];
    _Step insert(bool isCaught) => _Insert(
      oneIn(6) ? 'others' : 'orders',
      'i${item++}',
      isCaught: isCaught,
    );

    _Step step(int depth) {
      final isCaught = !oneIn(3);
      return switch (random.nextInt(depth < 3 ? 14 : 11)) {
        < 3 => insert(isCaught),
        4 => _Statement(
          any([
            "INSERT INTO orders (item) VALUES ('i${item++}')",
            'SELECT count(*) FROM orders',
            "UPDATE orders SET item = 'changed' WHERE item = 'first'",
            'DELETE FROM orders',
          ]),
          oneIn(2),
          isCaught: isCaught,
        ),
        // Another schema, which commits on MySQL, also when it fails.
        5 || 6 => _Statement(
          any([
            'CREATE TABLE extra${random.nextInt(3)} (id INT)',
            'CREATE TABLE orders (id INT)',
            'TRUNCATE TABLE scrap',
            'CREATE TEMPORARY TABLE extra${random.nextInt(3)} (id INT)',
          ]),
          oneIn(2),
          isCaught: isCaught,
        ),
        // It ends the transaction.
        3 || 7 => _Statement(
          any([
            'COMMIT',
            'COMMIT AND CHAIN',
            'COMMIT; BEGIN',
            'ROLLBACK',
            'ROLLBACK AND CHAIN',
            "INSERT INTO orders (item) VALUES ('i${item++}'); COMMIT",
            'BEGIN',
            if (isPostgres)
              'END;'
            else ...[
              'CALL cut_commits()',
              'SET autocommit = 1',
            ],
          ]),
          true,
          isCaught: isCaught,
        ),
        8 => _Statement(
          any([
            "UPDATE orders SET item = 'a; commit' WHERE id = 0; SELECT 1",
            "INSERT INTO orders (item) VALUES ('i${item++}'); SELECT 1",
            'SAVEPOINT mine; ROLLBACK TO SAVEPOINT mine',
            if (isPostgres)
              r'DO $$ BEGIN PERFORM 1; END; $$'
            else
              'CALL cut_quiet()',
          ]),
          true,
          isCaught: isCaught,
        ),
        9 => _Statement('SELECT no_such_column', oneIn(2), isCaught: true),
        10 => _Both([insert(false), insert(oneIn(2))], isCaught: isCaught),
        _ => _Transaction(
          [for (var i = random.nextInt(3); i >= 0; i--) step(depth + 1)],
          oneIn(3) ? 'other' : null,
          fails: oneIn(6),
          isCaught: isCaught,
        ),
      };
    }

    return _Program(
      _Transaction(
        [insert(false), for (var i = random.nextInt(4); i >= 0; i--) step(1)],
        null,
        fails: false,
        isCaught: false,
      ),
    );
  }

  final _Transaction transaction;

  Future<void> run() => transaction.run();

  @override
  String toString() => '$transaction';
}
