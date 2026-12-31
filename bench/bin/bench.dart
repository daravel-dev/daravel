import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel_bench/bench_token.dart';
import 'package:daravel_bench/load.dart';
import 'package:path/path.dart' as p;

/// Benchmark harness (BLUEPRINT_V2 §10.2):
///
/// ```bash
/// dart run bin/bench.dart                         # all scenarios, isolates 1 and 4
/// dart run bin/bench.dart --duration=5 --isolates=1,4,8 --out=results.json
/// dart run bin/bench.dart --compare=baseline.json # fail on > 10% regression
/// ```
///
/// Builds `bin/server.dart` (Daravel) and `bin/baseline.dart` (plain
/// `dart:io`) with `dart build cli`, seeds a SQLite database, then measures
/// startup, idle RSS and each scenario. Throughput is also reported relative
/// to the `dart:io` baseline measured in the same run, which is what
/// `--compare` gates on: absolute numbers depend on the machine, ratios much
/// less.
///
/// `--external=laravel-octane:8000` measures the same scenarios against a
/// server that is already running (the Laravel comparison in
/// `bench/laravel/`) and nothing else. `--external-cpu=<file>` names the
/// `cpu.stat` of that server's cgroup, so each result also says how many
/// cores the server kept busy (`server_cores`), as Daravel's results do on
/// Linux.
///
/// `--engine=native` serves the Daravel servers with the native engine
/// (`daravel_native`, its own core) instead of `dart:io`; their results then
/// name the target `daravel-native`.
///
/// `--seed-only` builds the servers (not with `--skip-build`), makes the
/// database anew, and ends: what `bench/laravel/compare.sh` does before it
/// measures a server.
///
/// `--connections=16,64,256,1024` measures every scenario at each of those
/// connection counts (the saturation curve of `bench/public.sh`); each
/// result names its count.
///
/// `--serve --isolates=4 --port=18600` seeds and starts the Daravel server
/// and keeps it running until SIGINT or SIGTERM, for an external load
/// generator (`bench/public.sh` checks the harness against `oha` with it).
///
/// `--database=pgsql://user:secret@host:5432/db?pool=4` (or `--db-url`)
/// runs every selected scenario against PostgreSQL, seeded with the same
/// users, posts and comments; 2–4, 11 and 13 are the ones that query.
/// `mysql://` and `mariadb://` URLs run them against MySQL or MariaDB
/// (`daravel_mysql`). When nothing answers at that address the harness
/// prints "database scenarios skipped" and exits 0, so a run without the
/// server does not fail.
///
/// Scenario 13 returns 1 000 rows of a 40-column table per request; run it
/// at `--isolates=1,2,4,8` to see how row decoding and JSON encoding scale.
Future<void> main(List<String> args) async {
  final options = _Options.parse(args);
  if (options.external.isNotEmpty) {
    await _measureExternal(options);
    return;
  }
  if (options.dbUrl case final url?) {
    final address = await _postgresAddress(url);
    if (address != null) {
      stdout.writeln('database scenarios skipped: nothing answers at $address');
      return;
    }
  }
  final root = p.dirname(p.dirname(Platform.script.toFilePath()));
  final build = p.join(root, 'build');
  if (!options.skipBuild) {
    for (final target in ['server', 'baseline']) {
      await _run(Platform.resolvedExecutable, [
        'build',
        'cli',
        '-t',
        'bin/$target.dart',
        '-o',
        p.join(build, target),
      ], root);
    }
  }
  String exe(String target) => p.join(
    build,
    target,
    'bundle',
    'bin',
    Platform.isWindows ? '$target.exe' : target,
  );
  final database = options.database ?? p.join(build, 'bench.sqlite');
  final env = <String, String>{
    'APP_ENV': 'production',
    'APP_DEBUG': 'false',
    'APP_KEY': 'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
    'APP_HOST': '127.0.0.1',
    if (options.dbUrl case final url?) ...{
      'DB_CONNECTION': _driverOf(url),
      'DB_URL': url,
    } else
      'DB_DATABASE': database,
    'HASH_DRIVER': 'bcrypt',
    'BCRYPT_ROUNDS': '10',
    'LOG_LEVEL': 'error',
    'DB_POOL_SIZE': '4',
    // No load shedding, as before 1.29.0 made 500 ms the default in
    // production: the scenarios measure the server without it, and the
    // overload scenarios (11, 12) add their limits themselves.
    'HTTP_MAX_QUEUE_DELAY': '0',
    // Nor a handler limit, which a worker sets itself unless told not to.
    'HTTP_MAX_CONCURRENCY': '0',
    'DARAVEL_ENGINE': options.native ? 'native' : 'io',
    // Named, so that a build without the core fails instead of being
    // measured with another library.
    if (options.native) 'HTTP_NATIVE_BACKEND': 'core',
  };
  await _run(exe('server'), ['--seed'], root, environment: env);
  if (args.contains('--seed-only')) {
    return;
  }

  if (options.serve) {
    await _serve(exe('server'), env, options);
    return;
  }

  final results = <Map<String, Object?>>[];
  final startup = <Map<String, Object?>>[];
  final micro = jsonDecode(
    (await Process.run(exe('server'), ['--micro'], environment: env)).stdout
        as String,
  ) as Map<String, Object?>;
  stdout.writeln('zone microbenchmark: $micro');

  final processes = options.processes;
  for (final isolates in options.isolates) {
    // With --processes the server takes `processes` consecutive ports.
    final port = 18500 + isolates * (processes > 1 ? 16 : 1);
    final serverEnv = {
      ...env,
      'APP_PORT': '$port',
      'APP_ISOLATES': '$isolates',
    };
    final daravelEnv = {
      ...serverEnv,
      if (processes > 1) ...{
        'APP_PROCESSES': '$processes',
        // The bench measures throughput; per-process caches are fine.
        'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
      },
    };

    final baseline = await _Server.start(
      exe('baseline'),
      serverEnv,
      port,
      cpus: options.serverCpus,
    );
    // dart:io at every connection count, the reference of each point.
    final pings = <int, LoadResult>{};
    for (final connections in options.connections) {
      final ping = await _measure(
        options,
        port,
        const LoadSpec('GET', '/ping'),
        connections,
        serverCpu: () => _processCpuUs(baseline.process.pid),
      );
      pings[connections] = ping;
      results.add({
        'scenario': '0-dartio-ping',
        'isolates': isolates,
        'connections': connections,
        ...ping.toJson(),
      });
      _print('0-dartio-ping', isolates, connections, ping);
    }
    await baseline.stop();

    final starts = await Process.run(exe('baseline'), [
      '--starts',
      exe('server'),
      ?options.serverCpus,
    ], environment: daravelEnv);
    if (starts.exitCode != 0) {
      throw StateError('No start was measured: ${starts.stderr}');
    }
    final server = await _Server.start(
      exe('server'),
      daravelEnv,
      port,
      cpus: options.serverCpus,
    );
    for (var i = 1; i < processes; i++) {
      await _waitUp(port + i);
    }
    startup.add({
      'isolates': isolates,
      ...jsonDecode(starts.stdout as String) as Map<String, Object?>,
      'rss_idle_kb': await _rssKb(server.process.pid),
    });
    for (final (name, spec) in _scenarios) {
      if (!options.selects(name)) {
        continue;
      }
      for (final connections in options.connections) {
        final result = await _measure(
          options,
          port,
          spec,
          connections,
          ports: processes,
          // With APP_PROCESSES the servers are children of this one.
          serverCpu: processes == 1
              ? () => _processCpuUs(server.process.pid)
              : null,
        );
        final ping = pings[connections]!;
        results.add({
          'scenario': name,
          'isolates': isolates,
          if (processes > 1) 'processes': processes,
          'connections': connections,
          ...result.toJson(),
          'relative_to_dartio': double.parse(
            (result.rps / ping.rps).toStringAsFixed(4),
          ),
        });
        _print(name, isolates, connections, result, ping.rps);
      }
    }
    await server.stop();

    if (options.selects(_overloadScenario)) {
      results.addAll(
        await _measureOverload(
          options,
          exe('server'),
          serverEnv,
          port,
          isolates,
        ),
      );
    }
    if (options.selects(_openLoopScenario)) {
      results.addAll(
        await _measureOpenLoop(
          options,
          exe('server'),
          serverEnv,
          port,
          isolates,
        ),
      );
    }
  }

  if (options.native) {
    for (final result in results) {
      if (result['scenario'] != '0-dartio-ping') {
        result['target'] = 'daravel-native';
      }
    }
  }
  final report = {
    'meta': {
      'engine': options.native ? 'native' : 'io',
      'date': DateTime.now().toUtc().toIso8601String(),
      'dart': Platform.version.split(' ').first,
      'os': '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      'cpus': Platform.numberOfProcessors,
      'duration_s': options.duration.inSeconds,
      'connections': options.connections,
      'database': switch (options.dbUrl) {
        null => 'sqlite',
        final url => _driverOf(url),
      },
    },
    'startup': startup,
    'zone': micro,
    'results': results,
  };
  final targets = _targets([
    for (final r in results)
      if (r['connections'] == options.connections.first ||
          (r['scenario']! as String).startsWith(_overloadScenario) ||
          (r['scenario']! as String).startsWith(_openLoopScenario))
        r,
  ]);
  report['targets'] = targets;
  stdout.writeln('\nstartup: $startup\ntargets: $targets');
  if (options.out != null) {
    File(options.out!)
        .writeAsStringSync(const JsonEncoder.withIndent('  ').convert(report));
    stdout.writeln('Wrote ${options.out}.');
  }
  if (options.compare != null) {
    exitCode = _compare(results, options.compare!, options.threshold);
  }
}

/// Scenarios 1–8 of §10.2.
/// Scenario 11: the server under more concurrent connections than it can
/// serve, without a limit, with the limits it sets itself in production,
/// with `HTTP_MAX_IN_FLIGHT`, and with `HTTP_MAX_QUEUE_DELAY` added.
const String _overloadScenario = '11-overload';

/// Scenario 12: the same four servers under a fixed arrival rate above
/// their capacity (open loop), where refusing the excess can keep the
/// accepted requests fast; scenario 11's clients retry at once instead.
const String _openLoopScenario = '12-open-loop';

/// The endpoint of scenario 2, so its normal-load numbers are the reference.
const LoadSpec _overloadSpec = LoadSpec('GET', '/api/users/42');

final List<(String, LoadSpec)> _scenarios = [
  ('1-ping', const LoadSpec('GET', '/ping')),
  ('2-show-json-query', const LoadSpec('GET', '/api/users/42')),
  (
    '3-store-validate-insert',
    LoadSpec(
      'POST',
      '/api/users',
      json: (i) => {'name': 'Bench $i', 'email': 'bench$i@example.com'},
    ),
  ),
  ('4-eager-loading', const LoadSpec('GET', '/api/posts')),
  ('5-throttled', const LoadSpec('GET', '/api/throttled')),
  // Blueprint #141 K0: token, rate limit and cache per request.
  (
    '14-token-throttle-cache',
    const LoadSpec(
      'GET',
      '/api/session',
      headers: {'Authorization': 'Bearer $benchToken'},
    ),
  ),
  ('6-login-hash', const LoadSpec('POST', '/api/login')),
  ('7-multipart-upload', LoadSpec.upload('/api/upload')),
  ('8-sse-stream', const LoadSpec('GET', '/api/events')),
  // 1 000 rows x 40 columns: row decoding and JSON encoding per request,
  // the endpoint that scales worst from 1 to N isolates (Review #57).
  ('13-large-result-set', const LoadSpec('GET', '/api/wide')),
];

Future<LoadResult> _measure(
  _Options options,
  int port,
  LoadSpec spec,
  int connections, {
  int ports = 1,
  int? Function()? serverCpu,
}) => runLoad(
  port,
  spec,
  connections: connections,
  // At least one client isolate per server process.
  clientIsolates: max(ports, min(options.clientIsolates, connections)),
  duration: options.duration,
  ports: ports,
  serverCpu: serverCpu,
  clientCpu: () => _processCpuUs(pid),
  clientLimit: min(
    max(ports, min(options.clientIsolates, connections)),
    _allowedCpus(),
  ),
);

/// The CPUs this process may run on (`taskset`), which are what the load
/// generator has.
int _allowedCpus() {
  const name = 'Cpus_allowed:';
  try {
    final line = File('/proc/self/status')
        .readAsLinesSync()
        .firstWhere((line) => line.startsWith(name));
    // A bit for each CPU, as hexadecimal words with commas between.
    return line
        .substring(name.length)
        .trim()
        .replaceAll(',', '')
        .split('')
        .map((digit) => int.parse(digit, radix: 16))
        .fold(
          0,
          (sum, bits) => sum + bits.toRadixString(2).split('1').length - 1,
        );
  } on Object {
    return Platform.numberOfProcessors;
  }
}

/// The CPU time process [pid] has used with all its threads, in
/// microseconds: `utime` and `stime` of `/proc/<pid>/stat`, which Linux
/// gives in ticks of 10 ms. Null elsewhere.
int? _processCpuUs(int pid) {
  if (!Platform.isLinux) {
    return null;
  }
  try {
    final stat = File('/proc/$pid/stat').readAsStringSync();
    // The fields after the command name, which may hold spaces: the state
    // is field 3, utime 14 and stime 15.
    final fields = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
    return (int.parse(fields[11]) + int.parse(fields[12])) * 10000;
  } on Object {
    return null;
  }
}

/// The CPU time of a container: `usage_usec` of its cgroup's `cpu.stat`
/// (cgroup v2), the file `--external-cpu` names. Null when it is not there.
int? _cgroupCpuUs(String file) {
  try {
    for (final line in File(file).readAsLinesSync()) {
      if (line.startsWith('usage_usec ')) {
        return int.parse(line.substring('usage_usec '.length));
      }
    }
  } on Object {
    // No such file: the result has no `server_cores`.
  }
  return null;
}

/// Waits until `/up` answers on [port] (another process of `--processes`).
Future<void> _waitUp(int port) async {
  final deadline = DateTime.now().add(const Duration(seconds: 60));
  final client = HttpClient();
  try {
    while (true) {
      try {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/up'),
        );
        final response = await request.close();
        await response.drain<void>();
        if (response.statusCode == 200) {
          return;
        }
      } on SocketException {
        // Not listening yet.
      }
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('No server on port $port after 60 s.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  } finally {
    client.close(force: true);
  }
}

/// Scenario 11. Floods scenario 2's endpoint with `--overload-connections`
/// keep-alive connections (far above what the workers can serve at once)
/// against the four servers of [_limitVariants] in turn. Without a limit
/// every connection queues and p99 grows with the connection count. On SQLite
/// the in-flight limit alone changes little here: scenario 2's handler does
/// synchronous work and has ended before the next ones have their turn, so
/// nobody is over that limit. On PostgreSQL it waits for its reply, and who
/// has a turn meanwhile is refused. The queue-delay limit bounds the wait; the
/// rest is refused with 503. Latency percentiles are of the successful
/// requests only.
Future<List<Map<String, Object?>>> _measureOverload(
  _Options options,
  String executable,
  Map<String, String> env,
  int port,
  int isolates,
) async {
  final results = <Map<String, Object?>>[];
  final delay = options.maxQueueDelay;
  final connections = options.overloadConnections;
  for (final (suffix, extra) in _limitVariants(options)) {
    final server = await _Server.start(
      executable,
      {...env, ...extra},
      port,
      cpus: options.serverCpus,
    );
    final LoadResult result;
    try {
      result = await _measure(options, port, _overloadSpec, connections);
    } finally {
      await server.stop();
    }
    final name = '$_overloadScenario-$suffix';
    results.add({
      'scenario': name,
      'isolates': isolates,
      'connections': connections,
      ..._limitsJson(suffix, extra, delay),
      ...result.toJson(),
    });
    _print(name, isolates, connections, result);
  }
  return results;
}

/// The four servers of scenarios 11 and 12: without a limit, with none set,
/// which is what most applications run with, with
/// `HTTP_MAX_IN_FLIGHT=--max-in-flight`, and with
/// `HTTP_MAX_QUEUE_DELAY=--max-queue-delay` added.
List<(String, Map<String, String>)> _limitVariants(_Options options) => [
  ('unlimited', const <String, String>{'HTTP_MAX_IN_FLIGHT': '0'}),
  (
    // Empty is unset: the version that is measured decides, as it does in
    // production.
    'default',
    const <String, String>{
      'APP_ENV': 'production',
      'HTTP_MAX_IN_FLIGHT': '',
      'HTTP_MAX_QUEUE_DELAY': '',
      'HTTP_MAX_CONCURRENCY': '',
    },
  ),
  ('in-flight', {'HTTP_MAX_IN_FLIGHT': '${options.maxInFlight}'}),
  (
    'queue-delay',
    {
      'HTTP_MAX_IN_FLIGHT': '${options.maxInFlight}',
      'HTTP_MAX_QUEUE_DELAY': '${options.maxQueueDelay.inMilliseconds}ms',
    },
  ),
];

/// The limits of a server of [_limitVariants], for the results; the default
/// ones are not named, since only the server knows them.
Map<String, Object?> _limitsJson(
  String variant,
  Map<String, String> extra,
  Duration delay,
) => variant == 'default'
    ? const {}
    : {
        'max_in_flight': int.parse(extra['HTTP_MAX_IN_FLIGHT']!),
        'max_queue_delay_ms': extra.containsKey('HTTP_MAX_QUEUE_DELAY')
            ? delay.inMilliseconds
            : 0,
      };

/// Scenario 12. Measures the capacity of scenario 2's endpoint (closed
/// loop, 64 connections, on the server without a limit), then sends
/// `--open-loop-factor` (1.5) times that rate to each of the four servers
/// of [_limitVariants], with up to `--overload-connections`. Without a
/// limit the queue, and the latency, grow for as long as the overload
/// lasts; with load shedding the excess is refused and the accepted
/// requests should stay near the limit. Latency is counted from each
/// request's due time ([runOpenLoop]): once all connections are busy, those
/// that are due wait for one here, and the server does not see them.
Future<List<Map<String, Object?>>> _measureOpenLoop(
  _Options options,
  String executable,
  Map<String, String> env,
  int port,
  int isolates,
) async {
  final results = <Map<String, Object?>>[];
  final delay = options.maxQueueDelay;
  final connections = options.overloadConnections;
  int? capacity;
  for (final (suffix, extra) in _limitVariants(options)) {
    final server = await _Server.start(
      executable,
      {...env, ...extra},
      port,
      cpus: options.serverCpus,
    );
    final LoadResult result;
    try {
      capacity ??= (await _measure(
        options,
        port,
        _overloadSpec,
        64,
      )).rps.round();
      result = await runOpenLoop(
        port,
        _overloadSpec,
        rate: capacity * options.openLoopFactor,
        connections: connections,
        clientIsolates: options.clientIsolates,
        duration: options.duration,
      );
    } finally {
      await server.stop();
    }
    final name = '$_openLoopScenario-$suffix';
    final rate = (capacity * options.openLoopFactor).round();
    results.add({
      'scenario': name,
      'isolates': isolates,
      'connections': connections,
      'capacity_rps': capacity,
      'offered_rps': rate,
      ..._limitsJson(suffix, extra, delay),
      ...result.toJson(),
    });
    stdout.write('(offered $rate req/s, capacity $capacity) ');
    _print(name, isolates, connections, result);
  }
  return results;
}

void _print(
  String name,
  int isolates,
  int connections,
  LoadResult r, [
  double? baseline,
]) {
  final relative = baseline == null
      ? ''
      : '  (${(r.rps / baseline * 100).toStringAsFixed(1)}% of dart:io)';
  final shed = r.shed == 0
      ? ''
      : '  shed ${r.shed} (${(r.shedShare * 100).toStringAsFixed(1)}%)';
  stdout.writeln(
    '${name.padRight(26)} isolates=$isolates  c=$connections  '
    '${r.rps.toStringAsFixed(0).padLeft(7)} req/s  '
    'p50 ${r.percentile(50)} µs  p95 ${r.percentile(95)} µs  '
    'p99 ${r.percentile(99)} µs  errors ${r.errors}$shed$relative',
  );
}

/// Internal relative targets of §10.2 (reported, not enforced).
Map<String, Object?> _targets(List<Map<String, Object?>> results) {
  Map<String, Object?>? find(String scenario, int isolates) => results
      .where((r) => r['scenario'] == scenario && r['isolates'] == isolates)
      .firstOrNull;
  final out = <String, Object?>{};
  final ping1 = find('1-ping', 1);
  if (ping1 != null) {
    final overhead = 1 - (ping1['relative_to_dartio']! as double);
    out['ping_overhead_vs_dartio'] =
        '${(overhead * 100).toStringAsFixed(1)}% (target ≤ 25%)';
  }
  final throttled = find('5-throttled', 1);
  final ping = find('1-ping', 1);
  if (throttled != null && ping != null) {
    // Service time per request on one isolate (1 / throughput): latency
    // percentiles under concurrent load are dominated by queueing.
    final added =
        1e6 / (throttled['rps']! as int) - 1e6 / (ping['rps']! as int);
    out['throttle_added_us_per_request'] =
        '${added.toStringAsFixed(1)} (target ≤ 100; workers that lease hits '
        'from the coordinator in batches aim < 30)';
  }
  for (final isolates in {1, 4}) {
    final unlimited = find('$_overloadScenario-unlimited', isolates);
    final shed = find('$_overloadScenario-queue-delay', isolates);
    if (unlimited == null || shed == null) {
      continue;
    }
    final p99Before = unlimited['p99_us']! as int;
    final p99After = shed['p99_us']! as int;
    final goodput = (shed['rps']! as int) / max(1, unlimited['rps']! as int);
    out['overload_p99_isolates_$isolates'] =
        '$p99Before → $p99After µs with HTTP_MAX_QUEUE_DELAY='
        '${shed['max_queue_delay_ms']}ms (target ≤ 50% of unlimited; '
        'goodput ${(goodput * 100).toStringAsFixed(0)}%, target ≥ 90%)';
  }
  for (final isolates in {1, 4}) {
    final unlimited = find('$_openLoopScenario-unlimited', isolates);
    if (unlimited == null) {
      continue;
    }
    final p99Before = unlimited['p99_us']! as int;
    final parts = <String>[];
    for (final variant in ['default', 'in-flight', 'queue-delay']) {
      final limited = find('$_openLoopScenario-$variant', isolates);
      if (limited == null) {
        continue;
      }
      final goodput =
          (limited['rps']! as int) / max(1, unlimited['rps']! as int);
      parts.add(
        '$variant: p99 $p99Before → ${limited['p99_us']} µs, goodput '
        '${(goodput * 100).toStringAsFixed(0)}%',
      );
    }
    out['open_loop_isolates_$isolates'] =
        '${unlimited['offered_rps']} req/s offered '
        '(capacity ${unlimited['capacity_rps']}); ${parts.join('; ')} '
        '(targets: p99 ≤ 50% of unlimited, goodput ≥ 90%)';
  }
  final ping4 = find('1-ping', 4);
  if (ping1 != null && ping4 != null) {
    final scale = (ping4['rps']! as int) / max(1, ping1['rps']! as int);
    out['ping_scaling_4_vs_1'] =
        '${scale.toStringAsFixed(2)}x (target ≥ 3x on 4+ cores; '
        '${Platform.numberOfProcessors} cpus here)';
  }
  return out;
}

/// Fails (exit 1) when a scenario's throughput relative to `dart:io` fell
/// by more than [threshold] against [baselinePath].
int _compare(
  List<Map<String, Object?>> results,
  String baselinePath,
  double threshold,
) {
  final baseline =
      (jsonDecode(File(baselinePath).readAsStringSync())
              as Map<String, Object?>)['results']!
          as List<Object?>;
  var failed = 0;
  for (final current in results) {
    final relative = current['relative_to_dartio'] as double?;
    if (relative == null) {
      continue;
    }
    // Baselines written before `--connections` took a list ran at 64.
    final before = baseline.cast<Map<String, Object?>>().where(
      (b) =>
          b['scenario'] == current['scenario'] &&
          b['isolates'] == current['isolates'] &&
          (b['connections'] ?? 64) == current['connections'],
    );
    if (before.isEmpty) {
      continue;
    }
    final previous = (before.first['relative_to_dartio']! as num).toDouble();
    final change = (relative - previous) / previous;
    final label = '${current['scenario']} isolates=${current['isolates']}';
    if (change < -threshold) {
      failed++;
      stdout.writeln(
        'REGRESSION $label: ${(change * 100).toStringAsFixed(1)}% '
        '(relative ${previous.toStringAsFixed(3)} → ${relative.toStringAsFixed(3)})',
      );
    } else {
      stdout.writeln('ok $label: ${(change * 100).toStringAsFixed(1)}%');
    }
  }
  return failed == 0 ? 0 : 1;
}

final class _Server {
  _Server(this.process);

  final Process process;

  /// Starts [executable] and waits until `/up` answers.
  static Future<_Server> start(
    String executable,
    Map<String, String> env,
    int port, {
    String? cpus,
  }) async {
    // `--server-cpus` (Linux): the server gets its own cores, apart from
    // the load generator.
    final process = cpus == null
        ? await Process.start(executable, const [], environment: env)
        : await Process.start('taskset', [
            '-c',
            cpus,
            executable,
          ], environment: env);
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (true) {
      try {
        final response = await (await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/up'),
        )).close();
        await response.drain<void>();
        if (response.statusCode == 200) {
          break;
        }
      } on Object {
        if (DateTime.now().isAfter(deadline)) {
          process.kill();
          throw StateError('$executable did not become ready on port $port.');
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    client.close(force: true);
    return _Server(process);
  }

  Future<void> stop() async {
    process.kill();
    await process.exitCode;
  }
}

Future<int?> _rssKb(int pid) async {
  if (Platform.isLinux) {
    final status = File('/proc/$pid/status').readAsLinesSync();
    final line = status.firstWhere(
      (l) => l.startsWith('VmRSS:'),
      orElse: () => '',
    );
    return int.tryParse(line.replaceAll(RegExp(r'[^0-9]'), ''));
  }
  final result = Platform.isWindows
      ? await Process.run('powershell', [
          '-NoProfile',
          '-Command',
          '[int]((Get-Process -Id $pid).WorkingSet64 / 1KB)',
        ])
      : await Process.run('ps', ['-o', 'rss=', '-p', '$pid']);
  return int.tryParse((result.stdout as String).trim());
}

Future<void> _run(
  String executable,
  List<String> args,
  String workingDirectory, {
  Map<String, String>? environment,
}) async {
  final process = await Process.start(
    executable,
    args,
    workingDirectory: workingDirectory,
    environment: environment,
    mode: ProcessStartMode.inheritStdio,
  );
  final code = await process.exitCode;
  if (code != 0) {
    throw ProcessException(executable, args, 'exit code $code', code);
  }
}

final class _Options {
  _Options({
    required this.duration,
    required this.connections,
    required this.clientIsolates,
    required this.isolates,
    required this.processes,
    required this.scenarios,
    required this.skipBuild,
    required this.threshold,
    required this.external,
    required this.externalCpu,
    required this.serve,
    required this.port,
    required this.overloadConnections,
    required this.maxInFlight,
    required this.maxQueueDelay,
    required this.openLoopFactor,
    required this.native,
    this.out,
    this.compare,
    this.database,
    this.dbUrl,
    this.serverCpus,
  });

  factory _Options.parse(List<String> args) {
    String? value(String name) {
      final prefix = '--$name=';
      return args
          .where((a) => a.startsWith(prefix))
          .map((a) => a.substring(prefix.length))
          .firstOrNull;
    }

    return _Options(
      duration: Duration(seconds: int.parse(value('duration') ?? '10')),
      connections: (value('connections') ?? '64')
          .split(',')
          .map(int.parse)
          .toList(),
      clientIsolates: switch (value('client-isolates')) {
        final given? => int.parse(given),
        // One for each CPU this process is pinned to, or half of the
        // machine, which it shares with the server.
        null => switch (_allowedCpus()) {
          final allowed when allowed < Platform.numberOfProcessors => allowed,
          final all => max(2, all ~/ 2),
        },
      },
      isolates: (value('isolates') ?? '1,4').split(',').map(int.parse).toList(),
      processes: int.parse(value('processes') ?? '1'),
      scenarios: (value('scenarios') ?? '1,2,3,4,5,6,7,8,11,12,13').split(','),
      skipBuild: args.contains('--skip-build'),
      threshold: double.parse(value('threshold') ?? '0.10'),
      out: value('out'),
      compare: value('compare'),
      external: [
        for (final target in (value('external') ?? '').split(','))
          if (target.isNotEmpty)
            (
              target.substring(0, target.lastIndexOf(':')),
              int.parse(target.substring(target.lastIndexOf(':') + 1)),
            ),
      ],
      externalCpu: value('external-cpu'),
      // `--database` takes a SQLite path or, like `--db-url`, a PostgreSQL
      // URL.
      database: _isServerUrl(value('database')) ? null : value('database'),
      dbUrl:
          value('db-url') ??
          (_isServerUrl(value('database')) ? value('database') : null),
      serverCpus: value('server-cpus'),
      serve: args.contains('--serve'),
      port: int.parse(value('port') ?? '18600'),
      overloadConnections: int.parse(value('overload-connections') ?? '512'),
      maxInFlight: int.parse(value('max-in-flight') ?? '32'),
      maxQueueDelay: Duration(
        milliseconds: int.parse(value('max-queue-delay') ?? '50'),
      ),
      openLoopFactor: double.parse(value('open-loop-factor') ?? '1.5'),
      native: switch (value('engine') ?? 'io') {
        'io' => false,
        'native' => true,
        final other => throw FormatException('--engine=$other: io or native'),
      },
    );
  }

  /// Whether [scenario] (`<id>-<name>`) was selected with `--scenarios`:
  /// ids match exactly, so `1` selects `1-ping` and not `11-overload`.
  bool selects(String scenario) =>
      scenarios.any((id) => scenario.startsWith('$id-'));

  final Duration duration;

  /// `--engine=native`: the Daravel servers run on `daravel_native`.
  final bool native;

  /// Connection counts, each measured in turn (`--connections=16,64`).
  final List<int> connections;
  final int clientIsolates;
  final List<int> isolates;

  /// `--processes=N`: the Daravel server runs as N processes on
  /// consecutive ports (`APP_PROCESSES`, ADR-027), and the client isolates
  /// spread over them. The `dart:io` reference stays one process.
  final int processes;
  final List<String> scenarios;
  final bool skipBuild;
  final double threshold;
  final String? out;
  final String? compare;

  /// Servers already running, as (name, port): `--external=name:port,...`.
  final List<(String, int)> external;

  /// `--external-cpu=<file>`: the `cpu.stat` of the external server's
  /// cgroup, for the cores it uses under load.
  final String? externalCpu;

  /// The SQLite database (`--database`, default `build/bench.sqlite`).
  final String? database;

  /// `--db-url=pgsql://user:secret@host:port/db?pool=4`: PostgreSQL instead
  /// of the SQLite [database] (scenarios 2–4 then measure a network
  /// database, as most deployments have).
  final String? dbUrl;

  /// Cores for the servers (`--server-cpus=0-3`, Linux, via `taskset`).
  final String? serverCpus;

  /// Scenarios 11 and 12: keep-alive connections to flood the server with,
  /// or at most to open (`--overload-connections`, default 512).
  final int overloadConnections;

  /// Scenarios 11 and 12: `HTTP_MAX_IN_FLIGHT` of the limited servers
  /// (`--max-in-flight`, default 32, per worker).
  final int maxInFlight;

  /// Scenarios 11 and 12: `HTTP_MAX_QUEUE_DELAY` of the third server
  /// (`--max-queue-delay`, milliseconds, default 50).
  final Duration maxQueueDelay;

  /// Scenario 12: the offered rate as a multiple of the measured capacity
  /// (`--open-loop-factor`, default 1.5).
  final double openLoopFactor;

  /// `--serve`: run the server on [port] until stopped, measure nothing.
  final bool serve;
  final int port;
}

bool _isServerUrl(String? value) =>
    value != null &&
    RegExp(r'^(pgsql|postgres|postgresql|mysql|mariadb)://').hasMatch(value);

/// The driver of a database URL (`pgsql`, `mysql` or `mariadb`).
String _driverOf(String url) => switch (Uri.parse(url).scheme) {
  'mysql' => 'mysql',
  'mariadb' => 'mariadb',
  _ => 'pgsql',
};

/// `host:port` of [url] when nothing accepts a connection there (within
/// 3 s), else `null`. Only the address is printed, never the credentials.
Future<String?> _postgresAddress(String url) async {
  final uri = Uri.parse(url);
  final host = uri.host.isEmpty ? '127.0.0.1' : uri.host;
  final port = uri.hasPort
      ? uri.port
      : (_driverOf(url) == 'pgsql' ? 5432 : 3306);
  try {
    final socket = await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 3),
    );
    socket.destroy();
    return null;
  } on SocketException {
    return '$host:$port';
  }
}

/// `--serve`: the Daravel server with `--isolates` workers on `--port`,
/// until SIGINT or SIGTERM (or until it exits on its own).
Future<void> _serve(
  String executable,
  Map<String, String> env,
  _Options options,
) async {
  final server = await _Server.start(
    executable,
    {
      ...env,
      'APP_PORT': '${options.port}',
      'APP_ISOLATES': '${options.isolates.first}',
    },
    options.port,
    cpus: options.serverCpus,
  );
  stdout.writeln(
    'Daravel serving on 127.0.0.1:${options.port} '
    '(${options.isolates.first} isolates); stop with SIGINT or SIGTERM.',
  );
  await Future.any<Object?>([
    ProcessSignal.sigint.watch().first,
    if (!Platform.isWindows) ProcessSignal.sigterm.watch().first,
    server.process.exitCode,
  ]);
  await server.stop();
}

/// `--external`: scenarios 1–8 against servers that are already running.
/// `--isolates` names their worker count in the report.
Future<void> _measureExternal(_Options options) async {
  final results = <Map<String, Object?>>[];
  final workers = options.isolates.first;
  for (final (name, port) in options.external) {
    await _waitUntilUp(port);
    for (final (scenario, spec) in _scenarios) {
      if (!options.selects(scenario)) {
        continue;
      }
      for (final connections in options.connections) {
        final result = await _measure(
          options,
          port,
          spec,
          connections,
          serverCpu: switch (options.externalCpu) {
            null => null,
            final file => () => _cgroupCpuUs(file),
          },
        );
        results.add({
          'target': name,
          'scenario': scenario,
          'isolates': workers,
          'connections': connections,
          ...result.toJson(),
        });
        _print('$name $scenario', workers, connections, result);
      }
    }
  }
  if (options.out != null) {
    File(options.out!).writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert({
        'meta': {
          'date': DateTime.now().toUtc().toIso8601String(),
          'os':
              '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
          'cpus': Platform.numberOfProcessors,
          'duration_s': options.duration.inSeconds,
          'connections': options.connections,
        },
        'results': results,
      }),
    );
    stdout.writeln('Wrote ${options.out}.');
  }
}

Future<void> _waitUntilUp(int port) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
  final deadline = DateTime.now().add(const Duration(seconds: 60));
  try {
    while (true) {
      try {
        final response = await (await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/up'),
        )).close();
        await response.drain<void>();
        if (response.statusCode == 200) {
          return;
        }
      } on Object {
        // Not listening yet.
      }
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('Nothing answered /up on port $port.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  } finally {
    client.close(force: true);
  }
}
