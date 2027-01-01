import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'judge.dart';
import 'services.dart';
import 'wire.dart';

const String usage = '''
chaos.dart --server=PROGRAM --programs="POSTGRES REDIS LIBRARIES" [options]

  --server=PROGRAM     the compiled application (app/server.dart)
  --programs=FOLDERS   what servers.sh prints
  --seed=N             of every choice (1)
  --seconds=N          how long the disturber works (60)
  --acts=all|none|A,B  which kinds of acts (all)
  --every=A-B          seconds from one act to the next (1-5)
  --settle             the next act waits until the clients notice nothing more:
                       how long each kind takes (see README.md)
  --store=redis|database   cache, locks and queue (redis)
  --redis-file         Redis keeps its append-only file
  --unique-key         a transfer keeps its key in a unique column
  --plant=FAULTS       breaks the application: not-idempotent, not-unique,
                       before-commit, no-forget
  --clients=N          (12)
  --out=FOLDER         history and logs of a run that fails: FOLDER/<seed>
  --keep               of one that does not fail too
''';

const int firstPort = 8100, accounts = 20, startBalance = 100000;
const int cacheTtl = 3000, requestTimeout = 10, reservedFor = 10;

int now() => DateTime.now().millisecondsSinceEpoch;

Future<void> main(List<String> arguments) async {
  final options = <String, String>{};
  for (final argument in arguments) {
    final match = RegExp(r'^--([a-z-]+)(?:=(.*))?$').firstMatch(argument);
    if (match == null) {
      stderr.write(usage);
      exit(64);
    }
    options[match[1]!] = match[2] ?? 'true';
  }
  if (options['server'] == null || options['programs'] == null) {
    stderr.write(usage);
    exit(64);
  }
  if (await takenPort([...Run.ports, ...Stores.ports]) case final port?) {
    stderr.writeln('chaos: another program listens on port $port');
    exit(2);
  }
  final run = Run(options);
  try {
    exitCode = await run.go() ? 0 : 1;
  } finally {
    await run.end();
  }
  exit(exitCode);
}

/// The acts of `--acts=`[wanted] out of [kinds]. `log-full` fills the file
/// system of the log folder, and only one that is as small as a container's
/// `/dev/shm` is this run's alone: on a larger one the act is left out.
({List<String> chosen, String? leftOut}) chooseActs(
  String wanted,
  Iterable<String> kinds, {
  required bool onRedis,
  required int logBytes,
}) {
  final chosen = switch (wanted) {
    'none' => const <String>[],
    'all' => [
      for (final kind in kinds)
        if (onRedis || !kind.startsWith('redis')) kind,
    ],
    _ => wanted.split(','),
  };
  if (logBytes < 256 << 20 || !chosen.contains('log-full')) {
    return (chosen: chosen, leftOut: null);
  }
  return (
    chosen: [...chosen]..remove('log-full'),
    leftOut:
        'log-full is left out: the file system of the log folder has '
        '${logBytes >> 20} MB, and is not this run\x27s alone',
  );
}

/// The size of the file system of [folder]; a very large one when nobody says.
int sizeOf(Directory folder) {
  final asked = Process.runSync('df', ['-B1', '--output=size', folder.path]);
  return int.tryParse('${asked.stdout}'.split('\n').elementAtOrNull(1) ?? '') ??
      1 << 62;
}

/// Fills the file system of the file `$0`, for `$1` seconds, and deletes the
/// file at its end, also when it is told to end before.
const String fillScript = r'''
trap 'kill $(jobs -p) 2>/dev/null; wait; rm -f "$0"' EXIT
trap 'exit 143' TERM INT
cat /dev/zero >"$0" 2>/dev/null & wait
sleep "$1" & wait
''';

final class Run {
  Run(this.options)
    : random = Random(int.parse(options['seed'] ?? '1')),
      folder = Directory.systemTemp.createTempSync('chaos'),
      logs = Directory('/dev/shm').createTempSync('chaos-logs');

  final Map<String, String> options;
  final Random random;
  final Directory folder;

  /// The daily log of the application: a small file system in memory, which an
  /// act can fill.
  final Directory logs;
  final List<Attempt> history = [];
  final List<Act> acts = [];
  final List<Service> services = [];
  late final Stores stores = Stores(
    options['programs']!.split(' '),
    folder.path,
    keepsFile: options.containsKey('redis-file'),
  );
  late final Service server, queue, schedulerA, schedulerB;
  late final Map<String, String> environment;
  bool clientsWork = true, clientsRepeat = true;
  int _keys = 0;
  Process? _filler;
  late final ({List<String> chosen, String? leftOut}) picked = chooseActs(
    options['acts'] ?? 'all',
    kinds.keys,
    onRedis: onRedis,
    logBytes: sizeOf(logs),
  );

  bool get onRedis => options['store'] != 'database';

  Future<bool> go() async {
    final seconds = int.parse(options['seconds'] ?? '60');
    if (picked.leftOut case final leftOut?) {
      stdout.writeln(leftOut);
    }
    await stores.create();
    await startApplication();
    final clients = [
      for (var i = 0; i < int.parse(options['clients'] ?? '12'); i++) client(i),
    ];
    await Future<void>.delayed(const Duration(seconds: 8));
    final before = await usage();
    final begun = now();
    await disturb(seconds);
    final quiet = now();
    final awake = await answers(quiet);
    await Future<void>.delayed(const Duration(seconds: 5));
    clientsWork = false;
    final patience = Timer(const Duration(seconds: 60), () {
      clientsRepeat = false;
    });
    await Future.wait(clients);
    patience.cancel();
    final waiting = await queueEnds();
    final after = await usage();
    final written = await tables(waiting);
    final findings = [
      ...judge(
        history,
        acts,
        written,
        Terms(
          startBalance: startBalance,
          cacheTtl: cacheTtl,
          timeout: requestTimeout * 1000 + 2000,
          redisForgets: onRedis && !stores.keepsFile,
          uniqueKey: options.containsKey('unique-key'),
          reservedFor: reservedFor * 1000,
        ),
      ),
      ...awake,
      ...judgeUsage(before, after),
      ...judgeLog(logLines()),
    ];
    return report(findings, written, begun, quiet, before, after);
  }

  Future<void> startApplication() async {
    final store = onRedis ? 'redis' : 'database';
    environment = {
      'APP_ENV': 'production',
      'APP_KEY':
          'base64:${base64.encode(List.generate(32, (i) => i * 37 % 251))}',
      'APP_HOST': '127.0.0.1',
      'APP_PORT': '$firstPort',
      'APP_PROCESSES': '2',
      'APP_ISOLATES': '2',
      'DB_CONNECTION': 'pgsql',
      'DB_URL':
          'postgres://daravel:secret@127.0.0.1:${Stores.postgresPort}/chaos',
      'DB_POOL_SIZE': '5',
      'REDIS_URL': 'redis://127.0.0.1:${Stores.redisPort}/0',
      'CACHE_STORE': store,
      'CACHE_LIMITER': store,
      'CACHE_PREFIX': 'chaos_cache_',
      'QUEUE_CONNECTION': store,
      'QUEUE_UNIQUE_LOCK_STORE': store,
      'QUEUE_RETRY_AFTER': '$reservedFor',
      'HTTP_REQUEST_TIMEOUT': '${requestTimeout}s',
      'SHUTDOWN_TIMEOUT': '10s',
      'LOG_STACK': 'json,daily',
      'LOG_LEVEL': 'info',
      'LOG_PATH': logs.path,
      'CHAOS_PLANT': options['plant'] ?? '',
      'CHAOS_UNIQUE_KEY': '${options.containsKey('unique-key')}',
    };
    for (final name in ['framework', 'logs']) {
      Directory('${folder.path}/storage/$name').createSync(recursive: true);
    }
    final program = options['server']!;
    final seeded = await Process.run(
      program,
      ['seed'],
      workingDirectory: folder.path,
      environment: environment,
    );
    if (seeded.exitCode != 0) {
      throw StateError('seed: ${seeded.stdout}${seeded.stderr}');
    }
    Service service(String name, List<String> arguments) {
      final service = Service(
        name,
        [program, ...arguments],
        folder: folder.path,
        environment: environment,
        log: '${folder.path}/$name.log',
      );
      services.add(service);
      return service;
    }

    server = service('server', const []);
    queue = service('queue', const ['dartisan', 'queue:work', '--sleep=1']);
    schedulerA = service('schedulerA', const ['dartisan', 'schedule:work']);
    schedulerB = service('schedulerB', const ['dartisan', 'schedule:work']);
    await Future.wait([for (final service in services) service.start()]);
    final wire = Wire(ports);
    final clock = Stopwatch()..start();
    while (true) {
      final reply = await wire.send(
        'GET',
        '/up/ready',
        timeout: const Duration(seconds: 5),
      );
      if (reply case (status: 200, headers: _, body: _)) {
        if (server.pid == null) {
          throw StateError('Another server answers on its ports.');
        }
        break;
      }
      if (clock.elapsed > const Duration(seconds: 40)) {
        throw StateError('The server does not start: $reply');
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    wire.close();
  }

  /// Both banks of the two processes.
  static final List<int> ports = [for (var i = 0; i < 4; i++) firstPort + i];

  // The clients.

  Future<void> client(int number) async {
    final random = Random(this.random.nextInt(1 << 30) + number);
    final wire = Wire(ports);
    while (clientsWork) {
      await Future<void>.delayed(
        Duration(milliseconds: 40 + random.nextInt(80)),
      );
      if (random.nextInt(20) == 0) {
        wire.turn(1 + random.nextInt(3));
      }
      await switch (random.nextInt(100)) {
        < 35 => write(wire, random, 'transfer'),
        < 45 => write(wire, random, 'order'),
        < 97 => read(wire, 1 + random.nextInt(accounts)),
        _ => up(wire),
      };
    }
    wire.close();
  }

  Future<Attempt> up(Wire wire) => ask(wire, 'up', 'GET', '/up');

  Future<Attempt> read(Wire wire, int account) =>
      ask(wire, 'account', 'GET', '/accounts/$account', account: account);

  /// Sends one write until somebody says what became of it, or [once], as a
  /// client that asks for nothing unusual.
  Future<Attempt> write(
    Wire wire,
    Random random,
    String op, {
    bool once = false,
  }) async {
    final key = '$op-${++_keys}';
    final source = 1 + random.nextInt(accounts);
    final undo = !once && op == 'order' && random.nextInt(10) == 0;
    final asked = op != 'transfer'
        ? null
        : (
            source: source,
            target: 1 + (source + random.nextInt(accounts - 1)) % accounts,
            amount: 1 + random.nextInt(50),
          );
    final body = asked == null
        ? {'undo': undo}
        : {
            'source': asked.source,
            'target': asked.target,
            'amount': asked.amount,
          };
    while (true) {
      final attempt = await ask(
        wire,
        op,
        'POST',
        '/${op}s',
        key: key,
        undo: undo,
        asked: asked,
        body: jsonEncode(body),
        leave: !once && random.nextInt(30) == 0
            ? Duration(milliseconds: random.nextInt(20))
            : null,
      );
      // A 5xx or a 409 that is the kept answer is the last one.
      final again =
          attempt.status == null ||
          (!attempt.replayed &&
              (attempt.status! >= 500 || attempt.status == 409));
      if (!again || once || !clientsRepeat) {
        return attempt;
      }
      await Future<void>.delayed(
        Duration(milliseconds: 200 + random.nextInt(300)),
      );
    }
  }

  Future<Attempt> ask(
    Wire wire,
    String op,
    String method,
    String path, {
    String? key,
    int? account,
    bool undo = false,
    Moved? asked,
    String body = '',
    Duration? leave,
  }) async {
    final begin = now();
    final clock = Stopwatch()..start();
    final reply = await wire.send(
      method,
      path,
      headers: {'Idempotency-Key': ?key},
      body: body,
      leave: leave,
      // Longer than the server may take, so that it is seen when it does.
      timeout: const Duration(seconds: requestTimeout + 5),
    );
    final took = clock.elapsedMilliseconds;
    int? status, id, version, balance;
    String? error;
    var versions = const <int, int>{};
    var replayed = false;
    if (reply is Reply) {
      status = reply.status;
      replayed = reply.headers['idempotency-replayed'] == 'true';
      if (status < 300 && op != 'up') {
        final json = jsonDecode(reply.body) as Map<String, Object?>;
        id = json['id'] as int?;
        version = json['version'] as int?;
        balance = json['balance'] as int?;
        if (json['versions'] case final Map<String, Object?> told) {
          versions = {
            for (final MapEntry(:key, :value) in told.entries)
              int.parse(key): value! as int,
          };
        }
      } else if (status >= 400) {
        error = reply.body.length > 200
            ? reply.body.substring(0, 200)
            : reply.body;
      }
    } else {
      error = '$reply';
    }
    final attempt = Attempt(
      op: op,
      begin: begin,
      end: now(),
      took: took,
      key: key,
      account: account,
      status: status,
      error: error,
      id: id,
      versions: versions,
      version: version,
      balance: balance,
      asked: asked,
      replayed: replayed,
      undo: undo,
    );
    history.add(attempt);
    return attempt;
  }

  // The disturber.

  Duration seconds(int from, int to) =>
      Duration(milliseconds: 1000 * from + random.nextInt(1000 * (to - from)));

  late final Map<String, Future<String> Function()> kinds = {
    'worker-kill': () async {
      final workers = childrenOf(server.pid ?? 0);
      if (workers.isEmpty) {
        return 'none';
      }
      final pid = workers[random.nextInt(workers.length)];
      Process.killPid(pid, ProcessSignal.sigkill);
      return '$pid';
    },
    'queue-kill': () => kill(queue),
    'scheduler-kill': () => kill(random.nextBool() ? schedulerA : schedulerB),
    'supervisor-kill': () => kill(server),
    'server-kill': () async {
      if (server.pid case final pid?) {
        await signalGroup(pid, 'KILL');
      }
      return '';
    },
    'server-term': () async {
      if (server.pid case final pid?) {
        await signalGroup(pid, 'TERM');
      }
      return '';
    },
    'queue-term': () async {
      if (queue.pid case final pid?) {
        await signalGroup(pid, 'TERM');
      }
      return '';
    },
    'swap': () async {
      final result = await Process.run(
        options['server']!,
        ['serve:swap'],
        workingDirectory: folder.path,
        environment: environment,
      );
      return '${result.exitCode} ${result.stdout}${result.stderr}'.trim();
    },
    'pg-kill': () async {
      await stores.killPostgres();
      await Future<void>.delayed(seconds(0, 3));
      await stores.startPostgres();
      return '';
    },
    'pg-restart': () async {
      await stores.stopPostgres();
      await stores.startPostgres();
      return '';
    },
    'pg-terminate': () async {
      final ended = await stores.sql(
        'select count(pg_terminate_backend(pid)) from pg_stat_activity '
        "where datname = 'chaos' and pid <> pg_backend_pid()",
      );
      return ended.first.first;
    },
    'pg-freeze': () async {
      stores.freezePostgres();
      await Future<void>.delayed(seconds(1, 8));
      stores.thawPostgres();
      return '';
    },
    'redis-kill': () async {
      await stores.killRedis();
      await Future<void>.delayed(seconds(0, 3));
      await stores.startRedis();
      return '';
    },
    'redis-clients': () => stores.redis(['client', 'kill', 'type', 'normal']),
    'redis-freeze': () async {
      stores.freezeRedis();
      await Future<void>.delayed(seconds(1, 8));
      stores.thawRedis();
      return '';
    },
    'log-full': () async {
      // Not here: the clients share this isolate.
      final filler = _filler = await Process.start('bash', [
        ...['-c', fillScript, '${logs.path}/ballast'],
        '${seconds(2, 6).inMilliseconds / 1000}',
      ]);
      await filler.exitCode;
      _filler = null;
      return '';
    },
  };

  Future<String> kill(Service service) async {
    if (service.pid case final pid?) {
      Process.killPid(pid, ProcessSignal.sigkill);
      return service.name;
    }
    return '${service.name} was not there';
  }

  Future<void> disturb(int length) async {
    final chosen = picked.chosen;
    final end = now() + length * 1000;
    final [from, to] = [
      for (final bound in (options['every'] ?? '1-5').split('-'))
        int.parse(bound),
    ];
    final settle = options.containsKey('settle');
    while (now() < end) {
      if (chosen.isEmpty) {
        await Future<void>.delayed(const Duration(seconds: 1));
        continue;
      }
      await Future<void>.delayed(seconds(from, to));
      final kind = chosen[random.nextInt(chosen.length)];
      final begin = now();
      String detail;
      try {
        detail = await kinds[kind]!();
      } on Object catch (error) {
        detail = 'failed: $error';
      }
      acts.add(Act(kind, begin, now(), detail));
      if (settle) {
        await settled(begin);
      }
    }
  }

  /// Until no client noticed anything for two seconds, a minute at most.
  Future<void> settled(int begin) async {
    final limit = now() + 60000;
    while (now() < limit) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final since = now() - 2000;
      final noticed = history.any(
        (attempt) =>
            attempt.end >= since && (attempt.failed || attempt.took > 500),
      );
      if (!noticed && since > acts.last.end && up0) {
        return;
      }
    }
  }

  bool get up0 => services.every((service) => service.pid != null);

  // What is asked after the last act.

  /// Ten seconds after the last act every endpoint answers within 200 ms.
  Future<List<Finding>> answers(int quiet) async {
    final rest = quiet + 10000 - now();
    await Future<void>.delayed(Duration(milliseconds: max(0, rest)));
    final wire = Wire(ports);
    final own = Random(1);
    final findings = await probe([
      (name: '/up', status: 200, ask: () => up(wire)),
      (name: '/accounts', status: 200, ask: () => read(wire, 1)),
      for (final op in ['transfer', 'order'])
        (
          name: '/${op}s',
          status: 201,
          ask: () => write(wire, own, op, once: true),
        ),
    ]);
    wire.close();
    return findings;
  }

  /// How many jobs still wait when nothing moves any more, after a minute at
  /// most.
  Future<int> queueEnds() async {
    final limit = now() + 60000;
    while (true) {
      final int waiting;
      if (onRedis) {
        final jobs = await stores.redis([
          'eval',
          "local n = 0 for _, k in ipairs(redis.call('keys', '*queue:{default}*')) do "
              "local t = redis.call('type', k).ok "
              "if t == 'zset' then n = n + redis.call('zcard', k) "
              "elseif t == 'list' and not string.find(k, ':notify') then n = n + redis.call('llen', k) end "
              'end return n',
          '0',
        ]);
        waiting = int.parse(jobs.trim());
      } else {
        waiting = int.parse(
          (await stores.sql('select count(*) from jobs')).first.first,
        );
      }
      final open = int.parse(
        (await stores.sql('select count(*) from orders where not booked'))
            .first
            .first,
      );
      if (waiting + open == 0 || now() > limit) {
        return waiting;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  Future<Tables> tables(int waiting) async {
    Future<List<List<int>>> numbers(String query) async => [
      for (final row in await stores.sql(query))
        [for (final column in row) int.parse(column)],
    ];
    Future<List<JobRow>> jobs(String table) async => [
      for (final row in await numbers('select order_id, at_ms from $table'))
        (order: row[0], at: row[1]),
    ];
    return Tables(
      balances: {
        for (final row in await numbers('select * from accounts'))
          row[0]: (row[1], row[2]),
      },
      transfers: [
        for (final row in await stores.sql('select * from transfers'))
          (
            id: int.parse(row[0]),
            key: row[1],
            source: int.parse(row[2]),
            target: int.parse(row[3]),
            amount: int.parse(row[4]),
          ),
      ],
      orders: [
        for (final row in await stores.sql('select id, key from orders'))
          (id: int.parse(row[0]), key: row[1]),
      ],
      bookings: await jobs('bookings'),
      runs: await jobs('booking_runs'),
      mails: await jobs('mails'),
      minutes: [
        for (final row in await numbers('select minute from minutes')) row[0],
      ],
      failed: [
        for (final row in await stores.sql(
          "select split_part(exception, E'\\n', 1) from failed_jobs",
        ))
          row[0],
      ],
      waiting: waiting,
    );
  }

  Future<Map<String, int>> usage() async => {
    for (final service in services)
      if (usageOf(service.processes) case final used) ...{
        '${service.name} MB': used.memory,
        '${service.name} files': used.files,
      },
    'PostgreSQL connections': int.parse(
      (await stores.sql(
        "select count(*) from pg_stat_activity where datname = 'chaos' "
        'and pid <> pg_backend_pid()',
      )).first.first,
    ),
  };

  List<Finding> judgeUsage(Map<String, int> before, Map<String, int> after) => [
    for (final MapEntry(key: what, :value) in before.entries)
      if (after[what]! > value * 1.5 + (what.endsWith('MB') ? 60 : 12))
        Finding(
          'no more is held than before',
          '$what: $value, then ${after[what]}',
        ),
  ];

  /// What the processes wrote to their output: JSON lines, and what came from
  /// somewhere else.
  Iterable<({String level, String text, bool trace})> logLines() sync* {
    for (final service in services) {
      for (final line in File(service.log).readAsLinesSync()) {
        if (!line.startsWith('{')) {
          final trace = RegExp(r'^#\d+ ').hasMatch(line);
          if (!line.startsWith('[chaos]')) {
            yield (level: 'bare', text: '${service.name}: $line', trace: trace);
          }
          continue;
        }
        final json = jsonDecode(line) as Map<String, Object?>;
        yield (
          level: '${json['level']}',
          text: '${service.name}: ${json['message']} ${json['error'] ?? ''}',
          trace: json['trace'] != null,
        );
      }
    }
  }

  // The end.

  bool report(
    List<Finding> findings,
    Tables written,
    int begun,
    int quiet,
    Map<String, int> before,
    Map<String, int> after,
  ) {
    final out = StringBuffer()
      ..writeln(
        'options ${options..removeWhere((k, _) => k == 'programs' || k == 'server')}',
      )
      ..writeln(
        '${history.length} requests, '
        '${history.where((a) => a.status == null).length} without an answer '
        '(${history.where((a) => a.error == Attempt.left).length} left), '
        '${history.where((a) => (a.status ?? 0) >= 500).length} 5xx, '
        '${history.where((a) => a.replayed).length} kept answers; '
        '${acts.length} acts in ${(quiet - begun) ~/ 1000} s',
      );
    if (picked.leftOut case final leftOut?) {
      out.writeln(leftOut);
    }
    for (final MapEntry(key: what, :value) in before.entries) {
      out.write('$what $value>${after[what]}  ');
    }
    out.writeln();
    final booked = [for (final row in written.bookings) row.at]..sort();
    String span(List<int> times) {
      times.sort();
      return '${times[times.length ~/ 2]} ms, at most ${times.last} ms';
    }

    for (final act in acts) {
      if (act.detail.startsWith('failed') ||
          act.kind == 'swap' && !act.detail.startsWith('0')) {
        out.writeln('  ${act.kind}: ${act.detail}');
      }
    }
    for (final kind in {for (final act in acts) act.kind}) {
      final times = <int>[], jobs = <int>[];
      for (final (i, act) in acts.indexed) {
        if (act.kind == kind) {
          final next = i + 1 < acts.length ? acts[i + 1].begin : quiet + 10000;
          times.add(noticed(history, act, next) ?? 0);
          // The first booking that is not one under way at that moment.
          final first = booked.where((at) => at > act.begin + 50).firstOrNull;
          jobs.add((first ?? quiet + 60000) - act.begin);
        }
      }
      out.writeln(
        '  $kind: ${times.length}, noticed for ${span(times)}; '
        'the next job after ${span(jobs)} $times',
      );
    }
    final errors = <String, int>{};
    for (final attempt in history.where((attempt) => attempt.failed)) {
      final act = acts.where((act) => act.begin <= attempt.end).lastOrNull;
      errors.update(
        '${act?.kind}: ${attempt.op} ${attempt.status ?? ''} '
        '${logShape(attempt.error ?? '')}',
        (n) => n + 1,
        ifAbsent: () => 1,
      );
    }
    final often = errors.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    for (final MapEntry(key: error, value: count) in often.take(12)) {
      out.writeln('  $count x after $error');
    }
    final unexplained = findings.where((f) => f.because == null).toList();
    final perRule = <String, int>{};
    for (final finding in [
      ...unexplained,
      ...findings.where((f) => f.because != null),
    ]) {
      final rule = '${finding.rule}${finding.because}';
      final count = perRule.update(rule, (n) => n + 1, ifAbsent: () => 1);
      if (count <= 6) {
        out.writeln('$finding');
      }
    }
    for (final MapEntry(key: rule, value: count) in perRule.entries) {
      if (count > 6) {
        out.writeln('  ($count times: $rule)');
      }
    }
    out.writeln(unexplained.isEmpty ? 'YES' : 'NO: ${unexplained.length}');
    stdout.write(out);
    if (options['out'] case final target?
        when unexplained.isNotEmpty || options.containsKey('keep')) {
      final kept = Directory(
        '$target/${options['seed'] ?? 1}-${DateTime.now().millisecondsSinceEpoch ~/ 1000}',
      )..createSync(recursive: true);
      final events = [
        for (final act in acts) (act.begin, act.toJson()),
        for (final attempt in history) (attempt.begin, attempt.toJson()),
      ]..sort((a, b) => a.$1.compareTo(b.$1));
      File('${kept.path}/history.jsonl').writeAsStringSync(
        [for (final event in events) '${jsonEncode(event.$2)}\n'].join(),
      );
      File('${kept.path}/report.txt').writeAsStringSync('$out');
      for (final file in [
        ...folder.listSync().whereType<File>(),
        ...logs.listSync().whereType<File>(),
      ]) {
        file.copySync('${kept.path}/${file.uri.pathSegments.last}');
      }
      stdout.writeln('kept in ${kept.path}');
    }
    return unexplained.isEmpty;
  }

  Future<void> end() async {
    _filler?.kill();
    await _filler?.exitCode;
    for (final service in services) {
      await service.stop('KILL');
    }
    await stores.stop();
    folder.deleteSync(recursive: true);
    logs.deleteSync(recursive: true);
  }
}
