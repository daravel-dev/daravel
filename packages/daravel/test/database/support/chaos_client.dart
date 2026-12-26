import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:postgres/postgres.dart' as pg;

/// The test's side of `chaos_proxy.dart`: starts it, and sends it commands.
final class ChaosProxy {
  ChaosProxy._(this._process, this._lines, this.port);

  final Process _process;
  final StreamIterator<String> _lines;

  /// Where the client under test connects to: on this machine, also when the
  /// server behind it is somewhere else.
  String get host => '127.0.0.1';
  final int port;

  /// Commands wait for the answer of the one before.
  Future<void> _last = Future<void>.value();

  /// In front of the server at [host] and [port]; it listens on [at], else on a
  /// free port.
  static Future<ChaosProxy> start(String host, int port, {int? at}) async {
    final directory = Directory.current.path;
    final process = await Process.start(Platform.resolvedExecutable, [
      p.join(directory, 'test', 'database', 'support', 'chaos_proxy.dart'),
      host,
      '$port',
      if (at != null) '$at',
    ]);
    unawaited(process.stderr.forEach(stderr.add));
    final lines = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    if (!await lines.moveNext()) {
      throw StateError('The proxy did not start.');
    }
    final hello = jsonDecode(lines.current) as Map<String, Object?>;
    return ChaosProxy._(process, lines, hello['port']! as int);
  }

  Future<Map<String, Object?>> _tell(Map<String, Object?> command) {
    final answer = _last.then((_) async {
      _process.stdin.writeln(jsonEncode(command));
      if (!await _lines.moveNext()) {
        throw StateError('The proxy has ended.');
      }
      return jsonDecode(_lines.current) as Map<String, Object?>;
    });
    _last = answer.then<void>((_) {}, onError: (_) {});
    return answer;
  }

  Future<void> arm(Chaos chaos, {bool trace = false}) =>
      _tell({'do': 'arm', ...chaos.toJson(), 'trace': trace});
  Future<Map<String, Object?>> heal() => _tell({'do': 'heal'});
  Future<void> drop() => _tell({'do': 'drop'});

  /// Lets no new connection open until [heal].
  Future<void> shut() => _tell({'do': 'shut'});
  Future<Map<String, Object?>> stats() => _tell({'do': 'stats'});

  Future<void> stop() async {
    await _process.stdin.close();
    await _process.exitCode;
    await _lines.cancel();
  }
}

/// What the proxy does to one step.
final class Chaos {
  const Chaos({
    this.act,
    this.dir = 'down',
    this.at = 0,
    this.ms = 0,
    this.kind = 'session',
    this.mode = 'whole',
    this.cancel = 'pass',
    this.cancelMs = 0,
    this.seed = 0,
    this.more,
  });

  /// `_Rule.act`; none without one.
  final String? act;
  final String dir;
  final int at;
  final int ms;
  final String kind;
  final String mode;
  final String cancel;
  final int cancelMs;
  final int seed;

  /// A second fault.
  final Chaos? more;

  Map<String, Object?> get _rule => {
    'act': act,
    'dir': dir,
    'at': at,
    'ms': ms,
    'kind': kind,
  };

  Map<String, Object?> toJson() => {
    'rules': [if (act != null) _rule, if (more?.act != null) more!._rule],
    'mode': mode,
    'cancel': cancel,
    'cancelMs': cancelMs,
    'seed': seed,
  };

  @override
  String toString() => jsonEncode(toJson());
}

/// What the application was told of one unit of work.
enum Told {
  /// It succeeded: the database has all of it.
  success,

  /// It failed, by the server's word or because it was never sent: the
  /// database has nothing of it.
  failure,

  /// Its connection was lost: the database has all of it or nothing.
  lost,
}

/// The driver's error inside [error].
Object rootOf(Object error) =>
    error is QueryException ? rootOf(error.previous) : error;

Told toldBy(Object error) {
  final root = rootOf(error);
  if (root is pg.ServerException) {
    return root.severity == pg.Severity.error ? Told.failure : Told.lost;
  }
  final text = '$root';
  if (root is PoolExhaustedException ||
      root is SocketException ||
      root is OperationCancelledException ||
      root is Undone ||
      text.contains('was never sent') ||
      text.contains('while waiting for the connection to become available') ||
      text.contains('has been rolled back')) {
    return Told.failure;
  }
  return Told.lost;
}

/// Whether [error] says that nobody knows what became of a COMMIT.
bool saysUnknown(Object error) => RegExp(
  r'unknown|may (still )?have (been )?commit|whether',
  caseSensitive: false,
).hasMatch('$error ${rootOf(error).runtimeType}');

/// What a transaction's body throws on purpose.
final class Undone implements Exception {
  @override
  String toString() => 'Undone on purpose';
}

/// Something that must never happen; [toString] is the report.
final class Violation {
  Violation(this.rule, this.what);

  /// The number of the rule in the task: 1 the truth of what was told, 2 an
  /// answer of another statement, 3 a connection that is not clean, 4 a wait
  /// without end, 5 a socket or a session left behind.
  final int rule;
  final String what;

  @override
  String toString() => '($rule) $what';
}

/// One application behind the proxy, and an eye on the server beside it.
final class ChaosWorld {
  ChaosWorld._(
    this.url,
    this.proxy,
    this.eye,
    this.client,
    this.pool,
    this.connectTimeout,
    this.queryTimeout,
    this.schema,
    this.tls,
    this.sharedReads,
  );

  final Uri url;
  final ChaosProxy proxy;

  /// A connection past the proxy, of `package:postgres`.
  final pg.Connection eye;
  final PostgresClient client;
  final int pool;
  final Duration connectTimeout;
  final Duration queryTimeout;
  final String schema;
  final bool tls;

  /// How many short reads may share a connection.
  final int sharedReads;

  static int _worlds = 0;
  late final String app = 'chaos-$pid-${_worlds++}-';

  late PostgresDriver driver;
  late DatabaseManager db;

  /// The column of `shape` that a step has added, and what steps choose by.
  String shape = '';
  Random random = Random(0);

  /// Whether the fault of this step ends a connection.
  bool _isCut = false;

  /// Broken rules since [step] began.
  final List<Violation> violations = [];

  /// What was told, for the summary.
  final Map<String, int> tally = SplayTreeMap();

  static final Random _names = Random.secure();
  static int _marks = 0;

  /// A number no other unit of work in this process has.
  int mark() => ++_marks;

  static Future<ChaosWorld> open(
    String url, {
    PostgresClient client = PostgresClient.daravel,
    int pool = 2,
    Duration connectTimeout = const Duration(seconds: 3),
    Duration queryTimeout = const Duration(seconds: 3),
    bool tls = false,
    int sharedReads = 8,
  }) async {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    final eye = await pg.Connection.open(
      pg.Endpoint(
        host: uri.host,
        port: uri.port,
        database: uri.path.substring(1),
        username: user.first,
        password: Uri.decodeComponent(user.last),
      ),
      settings: const pg.ConnectionSettings(
        sslMode: pg.SslMode.disable,
        queryTimeout: Duration(seconds: 60),
      ),
    );
    final schema = 'chaos_${pid}_${_names.nextInt(1 << 32)}';
    final world = ChaosWorld._(
      uri,
      await ChaosProxy.start(uri.host, uri.port),
      eye,
      client,
      pool,
      connectTimeout,
      queryTimeout,
      schema,
      tls,
      sharedReads,
    );
    await world.see('CREATE SCHEMA $schema');
    await world.see(
      'CREATE TABLE $schema.work (mark bigint, n int, body text)',
    );
    await world.see('CREATE INDEX ON $schema.work (mark)');
    await world.see('CREATE TABLE $schema.shape (id int, name text)');
    await world.see("INSERT INTO $schema.shape VALUES (1, 'one'), (2, 'two')");
    await world.start();
    return world;
  }

  PostgresDriver newDriver({Duration? queryTimeout, int? pool}) {
    final user = url.userInfo.split(':');
    return PostgresDriver(
      host: '127.0.0.1',
      port: proxy.port,
      database: url.path.substring(1),
      username: user.first,
      password: Uri.decodeComponent(user.last),
      maxConnections: pool ?? this.pool,
      sslMode: tls ? PostgresSslMode.require : PostgresSslMode.disable,
      connectTimeout: connectTimeout,
      queryTimeout: queryTimeout ?? this.queryTimeout,
      applicationName: app,
      searchPath: [schema],
      client: client,
      sharedReads: sharedReads,
    )..poolWaits = (_) {}; // So that poolUsage() counts.
  }

  Future<void> start() async {
    driver = newDriver();
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(driver: 'pgsql', database: 'chaos'),
        },
      ),
      drivers: {'pgsql': (_, _) => driver},
    );
    // Opens the driver. Nothing is hurt yet: a failure is the machine's.
    for (var attempt = 1; ; attempt++) {
      try {
        await db.connection();
        return;
      } on Exception {
        if (attempt == 3) rethrow;
      }
    }
  }

  Future<void> close() async {
    await proxy.heal();
    await within('close()', db.closeAll());
    await _until(
      () async =>
          (await proxy.stats())['clients'] == 0 && (await sessions()).isEmpty,
      () async => violations.add(
        Violation(
          5,
          'after close(): ${await proxy.stats()}, sessions '
          '${await sessions()}',
        ),
      ),
    );
    await proxy.stop();
    await see('DROP SCHEMA $schema CASCADE');
    await eye.close();
  }

  /// Runs [sql] past the proxy.
  Future<List<Map<String, Object?>>> see(String sql) async => [
    for (final row in await eye.execute(sql)) row.toColumnMap(),
  ];

  /// The server sessions of the application, by pid.
  Future<Map<int, String>> sessions() async => {
    for (final row in await see(
      'SELECT pid, state, left(query, 60) AS query FROM pg_stat_activity '
      "WHERE application_name LIKE '$app%'",
    ))
      row['pid']! as int: '${row['state']}: ${row['query']}',
  };

  /// The rows of [mark] in the database.
  Future<List<int>> rowsOf(int mark) async => [
    for (final row in await see(
      'SELECT n FROM $schema.work WHERE mark = $mark ORDER BY n',
    ))
      row['n']! as int,
  ];

  /// How long anything may take: the wait for a connection, opening it, the
  /// statement, its cancel, and the end of the transaction, with room for a
  /// busy machine.
  Duration get limit =>
      connectTimeout * 5 + queryTimeout * 3 + const Duration(seconds: 5);

  /// [work], or a [Violation] of rule 4 when it does not end.
  Future<T?> within<T>(String what, Future<T> work) async {
    var isLate = false;
    final watched = work
        .then<T?>((value) => value)
        .timeout(
          limit,
          onTimeout: () {
            isLate = true;
            return null;
          },
        );
    final value = await watched;
    if (isLate) {
      violations.add(Violation(4, '$what did not end within $limit'));
    }
    return value;
  }

  static Future<void> _until(
    Future<bool> Function() done,
    Future<void> Function() late, {
    Duration limit = const Duration(seconds: 8),
  }) async {
    final watch = Stopwatch()..start();
    var wait = 1;
    while (!await done()) {
      if (watch.elapsed > limit) {
        await late();
        return;
      }
      await Future<void>.delayed(Duration(milliseconds: wait));
      wait = min(wait * 2, 50);
    }
  }

  static String _shown(Object error) {
    final root = rootOf(error);
    final code = root is pg.ServerException ? root.code : root.runtimeType;
    return '${toldBy(error).name}, $code';
  }

  void count(String what) => tally[what] = (tally[what] ?? 0) + 1;

  /// Work whose rows are checked once the step is over.
  final List<(String, int, List<int>, Told, Object?, bool?)> _claims = [];

  /// Runs [work], which leaves the rows [rows] of [mark] when it succeeds.
  /// [atCommit] says whether a transaction had come to its COMMIT when it
  /// ended.
  Future<void> claim(
    String what,
    int mark,
    List<int> rows,
    Future<void> Function() work, {
    bool Function()? atCommit,
    Duration? limit,
  }) async {
    Told told;
    Object? why;
    final watch = Stopwatch()..start();
    try {
      final ended = await within(what, work().then((_) => true));
      if (ended == null) {
        return;
      }
      told = Told.success;
    } catch (error) {
      if (error is Violation) {
        violations.add(error);
        return;
      }
      told = toldBy(error);
      why = error;
      _isDeserved(what, error, watch, limit);
    }
    _claims.add((what, mark, rows, told, why, atCommit?.call()));
  }

  /// The server refuses none of the statements of a step: its only word is
  /// that one was cancelled, and only when the statement's own [limit] has
  /// passed. Before that the cancel was somebody else's.
  void _isDeserved(
    String what,
    Object error,
    Stopwatch watch,
    Duration? limit,
  ) {
    final root = rootOf(error);
    if (root is! pg.ServerException || root.severity != pg.Severity.error) {
      return;
    }
    if (root.code == '0A000' && _isCut) {
      // A kept statement is old, and the connection ended before the client
      // could prepare it again: nothing has run.
      count('$what: failure, 0A000 of a connection that was cut');
    } else if (root.code != '57014') {
      violations.add(
        Violation(1, '$what failed after ${watch.elapsed} with $root'),
      );
    } else if (watch.elapsed < (limit ?? queryTimeout)) {
      violations.add(
        Violation(2, '$what was cancelled after ${watch.elapsed}: $root'),
      );
    }
  }

  /// Reads with [read], whose answer [check] knows; an error is the
  /// network's.
  Future<void> reading(
    String what,
    Future<List<Map<String, Object?>>> Function() read,
    String? Function(List<Map<String, Object?>> rows) check,
  ) async {
    final watch = Stopwatch()..start();
    try {
      final rows = await within(what, read());
      if (rows == null) {
        return;
      }
      count('$what: answered');
      if (check(rows) case final wrong?) {
        violations.add(Violation(2, '$what: $wrong'));
      }
    } catch (error) {
      if (error is Violation) {
        violations.add(error);
        return;
      }
      _isDeserved(what, error, watch, null);
      count('$what: ${_shown(error)}');
    }
  }

  /// Runs [step] with [chaos], heals the network, and looks at what is left.
  /// Gives the proxy's numbers.
  Future<Map<String, Object?>> run(
    Chaos chaos,
    Future<void> Function(ChaosWorld world) step, {
    bool trace = false,
  }) async {
    violations.clear();
    _claims.clear();
    random = Random(chaos.seed);
    _isCut = const {
      'cut',
      'glue',
      'reset',
      'half',
      'orphan',
    }.contains(chaos.act);
    await proxy.arm(chaos, trace: trace);
    await step(this);
    final stats = await proxy.stats();
    await proxy.heal();
    await _settled();
    for (final (what, mark, rows, told, why, atCommit) in _claims) {
      final held = await rowsOf(mark);
      final all = '$held' == '$rows';
      count(
        '$what: ${told.name}${told == Told.lost
            ? all
                  ? ' (it is there)'
                  : ' (nothing is there)'
            : ''}',
      );
      final right = switch (told) {
        Told.success => all,
        Told.failure => held.isEmpty,
        // Before its COMMIT a transaction is not one that anybody has.
        Told.lost => held.isEmpty || all && (atCommit ?? true),
      };
      // Nobody else knows: neither a transaction that is there, nor one that
      // had not come to its COMMIT.
      if (client == PostgresClient.daravel &&
          atCommit != null &&
          (why is UnknownCommitException ? !atCommit : told == .lost && all)) {
        violations.add(
          Violation(1, '$what, at COMMIT: $atCommit, was told $why'),
        );
      }
      if (!right) {
        violations.add(
          Violation(
            1,
            '$what was told ${told.name} (${why ?? 'no error'}), and the '
            'database has $held of $rows',
          ),
        );
      }
    }
    await _probe();
    final usage = driver.poolUsage();
    if (usage != null && (usage.inUse != 0 || usage.waiting != 0)) {
      violations.add(
        Violation(
          5,
          'nobody uses the pool, and it counts ${usage.inUse} in use and '
          '${usage.waiting} waiting',
        ),
      );
    }
    await _until(
      () async => (await sessions()).length <= pool,
      () async => violations.add(
        Violation(5, 'more sessions than the pool: ${await sessions()}'),
      ),
    );
    if (stats['fired'] case final List<Object?> fired when fired.isNotEmpty) {
      count('faults that struck');
    }
    return stats;
  }

  /// Waits until nothing runs any more: no session is busy, or holds a
  /// transaction.
  Future<void> _settled() => _until(
    () async => (await sessions()).values.every((s) => s.startsWith('idle:')),
    () async => violations.add(
      Violation(3, 'a session is not idle: ${await sessions()}'),
    ),
  );

  /// The next users of the pool, as many at once as it has connections: each
  /// must find a connection that answers it, commits what it does, and has
  /// nothing of anybody else.
  Future<void> _probe() async {
    await Future.wait([for (var i = 0; i < pool; i++) _probeOne()]);
  }

  Future<void> _probeOne() async {
    for (var attempt = 1; ; attempt++) {
      final mine = mark();
      try {
        final rows = await within(
          'the next user',
          driver.select(
            'WITH added AS (INSERT INTO work VALUES (\$1::bigint, 0) '
            'RETURNING mark) SELECT mark, '
            "current_setting('chaos.left', true) AS left_behind, "
            'pg_sleep(0.002)::text AS waited, '
            'pg_backend_pid() AS pid FROM added',
            [mine],
          ),
        );
        if (rows == null) {
          return;
        }
        final row = rows.singleOrNull;
        if (row?['mark'] != mine) {
          violations.add(Violation(2, 'the next user, $mine, got $rows'));
        } else if ('${row!['left_behind'] ?? ''}' != '') {
          violations.add(Violation(3, 'the next user finds a setting: $row'));
        }
        if ((await rowsOf(mine)).isEmpty) {
          violations.add(
            Violation(
              3,
              'what the next user did is not committed: ${await sessions()}',
            ),
          );
        }
        return;
      } catch (error) {
        // A connection of the pool may still be on its way out.
        if (attempt > pool + 1 || toldBy(error) == Told.failure) {
          violations.add(Violation(3, 'the next user fails: $error'));
          return;
        }
        count('the next user met a dead connection');
      }
    }
  }
}
