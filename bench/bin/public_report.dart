import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// The report of a `bench/public.sh` run, from its results directory:
///
/// ```bash
/// dart run bin/public_report.dart results/2026-10-28-bench1          # Markdown
/// dart run bin/public_report.dart results/2026-10-28-bench1 --json   # summary
/// ```
///
/// The directory holds `environment.txt`, `runs/<n>/*.json` (repeated
/// `bench/laravel/compare.sh` runs), `curve/*.json` (one run at several
/// connection counts) and `oha/<server>_w<workers>_c<connections>_<scenario>.json`
/// (`oha --output-format json`). Throughput is the median of the runs with
/// their lowest and highest value, so one noisy run shows as spread instead
/// of moving the number.
void main(List<String> args) {
  final directory = args.firstWhere(
    (a) => !a.startsWith('--'),
    orElse: () => '.',
  );
  final runs = [
    for (final run in _directories(p.join(directory, 'runs'))) _load(run),
  ];
  final throughput = _summarise(runs);
  final pgRuns = [
    for (final run in _directories(p.join(directory, 'pgsql'))) _load(run),
  ];
  final pgsql = _summarise(pgRuns);
  final overloadRuns = [
    for (final run in _directories(p.join(directory, 'overload'))) _load(run),
  ];
  final overload = {
    for (final MapEntry(:key, :value) in _summarise(overloadRuns).entries)
      if (key.$2.startsWith('11-overload-') ||
          key.$2.startsWith('12-open-loop-'))
        key: value,
  };
  final curve = _summarise([
    if (Directory(p.join(directory, 'curve')).existsSync())
      _load(p.join(directory, 'curve')),
  ]);
  final oha = _oha(p.join(directory, 'oha'), throughput);

  if (args.contains('--json')) {
    stdout.writeln(
      const JsonEncoder.withIndent('  ').convert({
        'runs': runs.length,
        'throughput': [for (final s in throughput.values) s.toJson()],
        'pgsql_runs': pgRuns.length,
        'pgsql': [for (final s in pgsql.values) s.toJson()],
        'overload_runs': overloadRuns.length,
        'overload': [for (final s in overload.values) s.toJson()],
        'curve': [for (final s in curve.values) s.toJson()],
        'oha': oha,
      }),
    );
    return;
  }

  final environment = File(p.join(directory, 'environment.txt'));
  stdout.writeln('# Daravel and Laravel under load\n');
  if (environment.existsSync()) {
    stdout
      ..writeln('```text')
      ..write(environment.readAsStringSync())
      ..writeln('```');
  }
  // Laravel's frameworks for Go and Rust, when the run measured them.
  bool contenders(Map<_Key, _Summary> results) =>
      results.keys.any((k) => k.$1 == 'laravel-go' || k.$1 == 'laravel-rust');
  _throughputTables(
    'Throughput (SQLite)',
    'Every server reads one SQLite file on the same disk.'
        '${contenders(throughput) ? ' Laravel Go and Laravel Rust are '
                  'betas, at the versions the environment above names; '
                  'neither has a package like Sanctum, so the token check '
                  'of their token scenario is code of the benchmark '
                  'application.' : ''}',
    throughput,
    runs.length,
  );
  _throughputTables(
    'Throughput (PostgreSQL)',
    'The scenarios that query, against one PostgreSQL server on the '
        'servers\' cores, as a database on the same machine would be. '
        'Daravel keeps a pool of 4 connections per isolate; Octane one '
        'connection per worker; classic connects for every request.'
        '${contenders(pgsql) ? ' Laravel Go and Laravel Rust keep their '
                  'default pool, 10 connections for the process at any '
                  'worker count.' : ''}',
    pgsql,
    pgRuns.length,
  );
  for (final scenario in ['12-open-loop', '11-overload']) {
    _overloadTables(scenario, 'SQLite', overload, overloadRuns.length);
    _overloadTables(scenario, 'PostgreSQL', pgsql, pgRuns.length);
  }
  _curveTables(curve);
  _ohaTable(oha);
  _noiseTable(directory);
}

/// How far two measurements of the same server differ: `public.sh` measures
/// Daravel on `dart:io` first and last in every run
/// (`runs/<n>/control/{first,last}.json`).
void _noiseTable(String directory) {
  final differences = <(String scenario, int workers), List<double>>{};
  for (final run in _directories(p.join(directory, 'runs'))) {
    Map<_Key, Map<String, Object?>> control(String name) {
      final results = <_Key, Map<String, Object?>>{};
      final file = File(p.join(run, 'control', '$name.json'));
      if (file.existsSync()) {
        _addResults(file, results);
      }
      return results;
    }

    final last = control('last');
    for (final MapEntry(:key, :value) in control('first').entries) {
      if (last[key] case final again? when key.$1 == 'daravel') {
        (differences[(key.$2, key.$3)] ??= []).add(
          (again['rps']! as int) / (value['rps']! as int) * 100 - 100,
        );
      }
    }
  }
  if (differences.isEmpty) {
    return;
  }
  stdout
    ..writeln(
      '\n## Noise\n\nThe same build of Daravel on dart:io, measured first and '
      'last in every run, with every other server between: how much more or '
      'less the second measurement gave. What two servers differ by less '
      'than this says nothing.\n',
    )
    ..writeln('| Scenario | Median | Lowest to highest |')
    ..writeln('| :-- | --: | --: |');
  for (final MapEntry(:key, :value) in differences.entries) {
    value.sort();
    final middle = value.length ~/ 2;
    final median = value.length.isOdd
        ? value[middle]
        : (value[middle - 1] + value[middle]) / 2;
    stdout.writeln(
      '| ${_scenarios[key.$1] ?? key.$1}, ${_workers(key.$2)} | ${_percent(median)} '
      '| ${_percent(value.first)} to ${_percent(value.last)} |',
    );
  }
}

String _percent(double value) =>
    '${value < 0 ? '−' : '+'}${value.abs().toStringAsFixed(1)}%';

const _targets = {
  'dart:io': 'dart:io',
  'daravel-native': 'Daravel, native engine',
  'daravel': 'Daravel, dart:io',
  'laravel-octane': 'Laravel Octane',
  'laravel-classic': 'Laravel classic',
  'laravel-go': 'Laravel Go',
  'laravel-rust': 'Laravel Rust',
};

/// What a report calls [target]; `daravel-1.27.15` is an earlier version
/// measured beside the present one (`BEFORE=<tag>` of `compare.sh`).
String _title(String target) =>
    _targets[target] ??
    (target.startsWith('daravel-')
        ? 'Daravel ${target.substring('daravel-'.length)}'
        : target);

/// The servers among [found], in the order of their columns: the present
/// Daravel, an earlier one, the others. A run that did not measure one of
/// them (a results directory from before Laravel Go and Laravel Rust were
/// added, or `CONTENDERS=` in `compare.sh`) has no column for it.
List<String> _columns(Iterable<String> found) {
  final known = _targets.keys.toList();
  final last = known.indexOf('daravel');
  int place(String target) => switch (known.indexOf(target)) {
    -1 => last * 2 + 1,
    final at => at * 2,
  };
  return found.toSet().toList()..sort((a, b) => place(a) - place(b));
}

const _scenarios = {
  '1-ping': 'GET /ping',
  '2-show-json-query': 'JSON + one query',
  '3-store-validate-insert': 'validation + insert',
  '4-eager-loading': 'eager loading (20 posts)',
  '5-throttled': 'rate limited route',
  '14-token-throttle-cache': 'token + rate limit + cache',
  '6-login-hash': 'login (bcrypt)',
};

String _workers(int count) => '$count worker${count == 1 ? '' : 's'}';

typedef _Key = (String target, String scenario, int workers, int connections);

/// One cell: the same measurement over every run.
final class _Summary {
  _Summary(this.key, List<Map<String, Object?>> samples)
    : rps = [for (final s in samples) s['rps']! as int]..sort(),
      p99 = [for (final s in samples) s['p99_us']! as int]..sort(),
      errors = samples.fold(0, (sum, s) => sum + (s['errors']! as int)),
      requests = samples.fold(0, (sum, s) => sum + (s['requests']! as int)),
      shed = samples.fold(0, (sum, s) => sum + (s['shed'] as int? ?? 0)),
      cores = [
        for (final s in samples)
          if (s['server_cores'] case final num cores) cores.toDouble(),
      ]..sort(),
      offered = switch ([
        for (final s in samples)
          if (s['offered_rps'] case final int rate) rate,
      ]..sort()) {
        [] => null,
        final rates => _median(rates),
      },
      isClientLimited =
          2 * samples.where((s) => _isClientLimited(s, key.$3)).length >
          samples.length;

  /// Whether the load generator was full and the server was not: the number
  /// is then the generator's, and the server's is at least that.
  static bool _isClientLimited(Map<String, Object?> sample, int workers) =>
      switch (sample) {
        {
          'client_cores': final num client,
          'client_limit': final num limit,
          'server_cores': final num server,
        } =>
          client >= 0.9 * limit && server < 0.9 * workers,
        _ => false,
      };

  final _Key key;
  final List<int> rps;
  final List<int> p99;
  final int errors;
  final int requests;

  /// `503`s refused by load shedding, over every run (scenarios 11, 12).
  final int shed;

  /// The arrival rate offered to the server (scenario 12), median of runs.
  final int? offered;

  /// Cores the server kept busy in each run that measured it
  /// (`server_cores`), sorted.
  final List<double> cores;

  /// Whether most of the runs measured the load generator, not the server.
  final bool isClientLimited;

  /// The median of [cores], or null when no run measured it.
  double? get medianCores {
    if (cores.isEmpty) {
      return null;
    }
    final middle = cores.length ~/ 2;
    return cores.length.isOdd
        ? cores[middle]
        : (cores[middle - 1] + cores[middle]) / 2;
  }

  int get medianRps => _median(rps);
  int get medianP99 => _median(p99);

  Map<String, Object?> toJson() => {
    'target': key.$1,
    'scenario': key.$2,
    'workers': key.$3,
    'connections': key.$4,
    'runs': rps.length,
    'rps_median': medianRps,
    'rps_min': rps.first,
    'rps_max': rps.last,
    'p99_us_median': medianP99,
    'requests': requests,
    'errors': errors,
    if (shed > 0) 'shed': shed,
    'offered_rps': ?offered,
    if (medianCores case final cores?)
      'server_cores_median': double.parse(cores.toStringAsFixed(2)),
    if (isClientLimited) 'client_limited': true,
  };

  /// The median throughput as a cell says it.
  String get rate => '${isClientLimited ? '≥ ' : ''}${_count(medianRps)} req/s';
}

int _median(List<int> sorted) {
  final middle = sorted.length ~/ 2;
  return sorted.length.isOdd
      ? sorted[middle]
      : ((sorted[middle - 1] + sorted[middle]) / 2).round();
}

List<String> _directories(String path) {
  final directory = Directory(path);
  if (!directory.existsSync()) {
    return const [];
  }
  return [
    for (final entry in directory.listSync())
      if (entry is Directory) entry.path,
  ]..sort();
}

/// The results of one run directory, keyed like [_Key]. The dart:io
/// reference counts as `1-ping` of the target `dart:io`.
Map<_Key, Map<String, Object?>> _load(String directory) {
  final results = <_Key, Map<String, Object?>>{};
  for (final file in Directory(directory).listSync().whereType<File>()) {
    if (file.path.endsWith('.json')) {
      _addResults(file, results);
    }
  }
  return results;
}

void _addResults(File file, Map<_Key, Map<String, Object?>> results) {
  final report = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  final isNative = switch (report['meta']) {
    {'engine': 'native'} => true,
    _ => false,
  };
  for (final result
      in (report['results']! as List<Object?>).cast<Map<String, Object?>>()) {
    var scenario = result['scenario']! as String;
    var target = result['target'] as String? ?? 'daravel';
    final isReference = scenario == '0-dartio-ping';
    if (isReference) {
      (target, scenario) = ('dart:io', '1-ping');
    }
    final key = (
      target,
      scenario,
      result['isolates']! as int,
      result['connections'] as int? ?? 64,
    );
    // Each engine's file has a dart:io reference: that of the default
    // engine counts, or the only one.
    if (!isReference || !isNative || !results.containsKey(key)) {
      results[key] = result;
    }
  }
}

Map<_Key, _Summary> _summarise(List<Map<_Key, Map<String, Object?>>> runs) {
  final samples = <_Key, List<Map<String, Object?>>>{};
  for (final run in runs) {
    for (final MapEntry(:key, :value) in run.entries) {
      (samples[key] ??= []).add(value);
    }
  }
  return {
    for (final MapEntry(:key, :value) in samples.entries)
      key: _Summary(key, value),
  };
}

void _throughputTables(
  String title,
  String description,
  Map<_Key, _Summary> throughput,
  int runs,
) {
  if (throughput.isEmpty) {
    return;
  }
  final targets = _columns([
    for (final k in throughput.keys)
      if (k.$1 != 'dart:io') k.$1,
  ]);
  final daravel = targets.indexOf('daravel');
  final octane = targets.indexOf('laravel-octane');
  final workers = {for (final k in throughput.keys) k.$3}.toList()..sort();
  final connections = {for (final k in throughput.keys) k.$4}.toList()..sort();
  String cell(_Summary? s) {
    if (s == null) {
      return '–';
    }
    final spread = s.rps.length > 1
        ? ' (${_count(s.rps.first)}–${_count(s.rps.last)})'
        : '';
    final errors = s.errors > 0 ? ', ${_count(s.errors)} errors' : '';
    return '${s.rate}$spread, p99 ${_ms(s.medianP99)}$errors';
  }

  stdout.writeln(
    '\n## $title\n\n$description Median of $runs run${runs == 1 ? '' : 's'}, '
    'lowest–highest in brackets; p99 is the median of the runs\' p99. '
    'Errors, where there are any, are of all the runs together. '
    'The ratio is that of Daravel on dart:io, its default engine. '
    'Laravel classic boots the application for every request, as php-fpm '
    'does, and runs with the larger worker count only.',
  );
  for (final w in workers) {
    for (final c in connections) {
      final rows = <String>[];
      final cores = <String>[];
      for (final MapEntry(key: id, value: label) in _scenarios.entries) {
        final row = [for (final t in targets) throughput[(t, id, w, c)]];
        if (row.every((s) => s == null)) {
          continue;
        }
        if (row.any((s) => s?.medianCores != null)) {
          cores.add(
            '| $label | ${[for (final s in row) s?.medianCores?.toStringAsFixed(1) ?? '–'].join(' | ')} |',
          );
        }
        final ratio =
            daravel < 0 ||
                octane < 0 ||
                row[daravel] == null ||
                row[octane] == null
            ? '–'
            : '${(row[daravel]!.medianRps / row[octane]!.medianRps).toStringAsFixed(1)}×';
        rows.add('| $label | ${row.map(cell).join(' | ')} | $ratio |');
      }
      if (rows.isEmpty) {
        continue;
      }
      stdout
        ..writeln('\n### ${_workers(w)}, $c connections\n')
        ..writeln(
          '| Scenario | ${targets.map(_title).join(' | ')} | '
          'Daravel ÷ Octane |',
        )
        ..writeln(
          '| :-- | ${[for (final _ in targets) '--:'].join(' | ')} | --: |',
        );
      rows.forEach(stdout.writeln);
      if (rows.any((row) => row.contains('≥ '))) {
        stdout.writeln(
          '\n≥: the load generator used every core it was given and the '
          "server did not: the number is the generator's, and the server's "
          'is at least that.',
        );
      }
      if (cores.isNotEmpty) {
        stdout
          ..writeln(
            '\nCores each server kept busy in those runs (its CPU time over '
            'the time of the load, median of the runs). A server can use '
            'more cores than it has workers: work on threads outside them '
            '(password hashing, a database driver\'s threads) counts too.\n',
          )
          ..writeln('| Scenario | ${targets.map(_title).join(' | ')} |')
          ..writeln(
            '| :-- | ${[for (final _ in targets) '--:'].join(' | ')} |',
          );
        cores.forEach(stdout.writeln);
      }
    }
  }
}

/// Scenarios 11 (`11-overload`, closed loop) and 12 (`12-open-loop`): one
/// table per worker count, a row per server variant.
void _overloadTables(
  String scenario,
  String database,
  Map<_Key, _Summary> overload,
  int runs,
) {
  final variants = {
    '$scenario-unlimited': 'no limit',
    '$scenario-default': 'none set: the default in production',
    '$scenario-in-flight': '`HTTP_MAX_IN_FLIGHT`',
    '$scenario-queue-delay': '`HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY`',
  };
  if (!overload.keys.any((k) => variants.containsKey(k.$2))) {
    return;
  }
  const shedding =
      '[load shedding](https://github.com/daravel-dev/daravel/blob/main/'
      'docs/guide/deployment.md#load-shedding)';
  final openLoop = scenario.startsWith('12-');
  final runsNote = runs == 1
      ? 'One run.'
      : 'Goodput and p99 are the median of $runs runs; refused and errors '
            'are of all $runs runs together.';
  final median =
      '$runsNote Refused is the share of the requests answered with a '
      'success or a `503`: errors are not counted in it.';
  stdout.writeln(
    openLoop
        ? '\n## Overload, open loop (Daravel, $database)\n\nScenario 2\'s '
              'endpoint at a fixed arrival rate above its capacity, as from '
              'many independent users: the capacity is measured first, then '
              'a multiple of it is offered to each server, without a limit '
              'and with $shedding. A refused request is not retried. Latency '
              'is counted from when each request was due, so waiting for a '
              'connection or behind a slow server counts. Goodput counts '
              'successful responses only, p99 is of those. $median'
        : '\n## Overload, closed loop (Daravel, $database)\n\nScenario 2\'s '
              'endpoint flooded with far more keep-alive connections than '
              'the workers can serve, without a limit and with $shedding. '
              'Each client sends its next request as soon as one is '
              'answered, refused ones included, so the number waiting never '
              'falls: the worst case for shedding, which can only add the '
              'cost of its refusals here. Goodput counts successful '
              'responses only, p99 is of those. $median',
  );
  final tables = {
    for (final k in overload.keys)
      if (variants.containsKey(k.$2)) (k.$1, k.$3),
  }.toList()..sort((a, b) => a.$2 != b.$2 ? a.$2 - b.$2 : b.$1.compareTo(a.$1));
  for (final (target, w) in tables) {
    final rows = [
      for (final MapEntry(key: id, value: label) in variants.entries)
        for (final s in overload.values)
          if (s.key.$1 == target && s.key.$2 == id && s.key.$3 == w) (label, s),
    ];
    stdout
      ..writeln(
        '\n### ${_title(target)}, ${_workers(w)}, '
        '${rows.first.$2.key.$4} connections'
        '${rows.first.$2.offered == null ? '' : ', ${_count(rows.first.$2.offered!)} req/s offered'}'
        '\n',
      )
      ..writeln('| Limit | Goodput | p99 | Refused (503) | Errors |')
      ..writeln('| :-- | --: | --: | --: | --: |');
    for (final (label, s) in rows) {
      final attempts = s.requests + s.shed;
      final share = attempts == 0 ? 0 : s.shed * 100 / attempts;
      stdout.writeln(
        '| $label | ${_count(s.medianRps)} req/s | ${_ms(s.medianP99)} '
        '| ${share.toStringAsFixed(1)}% | ${_count(s.errors)} |',
      );
    }
  }
}

void _curveTables(Map<_Key, _Summary> curve) {
  if (curve.isEmpty) {
    return;
  }
  stdout.writeln(
    '\n## Saturation curve\n\nThe same scenario at a growing number of '
    'keep-alive connections. Throughput that stops growing while p99 '
    'climbs is the saturation point; errors are responses ≥ 400 and '
    'failed connections. One run at each number of connections.',
  );
  final workers = {for (final k in curve.keys) k.$3}.toList()..sort();
  for (final w in workers) {
    for (final MapEntry(key: id, value: label) in _scenarios.entries) {
      final keys = [
        for (final k in curve.keys)
          if (k.$2 == id && k.$3 == w) k,
      ];
      if (keys.isEmpty) {
        continue;
      }
      final targets = _columns([for (final k in keys) k.$1]);
      final connections = {for (final k in keys) k.$4}.toList()..sort();
      stdout
        ..writeln('\n### $label, ${_workers(w)}\n')
        ..writeln('| Connections | ${targets.map(_title).join(' | ')} |')
        ..writeln('| --: | ${[for (final _ in targets) '--:'].join(' | ')} |');
      for (final c in connections) {
        final cells = [
          for (final t in targets)
            switch (curve[(t, id, w, c)]) {
              null => '–',
              final s =>
                '${s.rate}, p99 ${_ms(s.medianP99)}'
                    '${s.errors > 0 ? ', ${_count(s.errors)} errors' : ''}',
            },
        ];
        stdout.writeln('| $c | ${cells.join(' | ')} |');
      }
    }
  }
}

/// The `oha` measurements next to the harness's median of the same server,
/// scenario, workers and connections.
List<Map<String, Object?>> _oha(
  String directory,
  Map<_Key, _Summary> throughput,
) {
  if (!Directory(directory).existsSync()) {
    return const [];
  }
  final name = RegExp(r'^(.+)_w(\d+)_c(\d+)_(.+)\.json$');
  final rows = <Map<String, Object?>>[];
  final files = Directory(directory).listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    final match = name.firstMatch(p.basename(file.path));
    if (match == null) {
      continue;
    }
    final key = (
      match[1]!,
      match[4]!,
      int.parse(match[2]!),
      int.parse(match[3]!),
    );
    final report = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    final metrics = report['metrics']! as Map<String, Object?>;
    final latency = metrics['latency_ms']! as Map<String, Object?>;
    final codes =
        (report['statusCodeDistribution'] as Map<String, Object?>? ?? const {})
            .map((code, count) => MapEntry(code, count! as int));
    // Requests cut off by the deadline are not the server's errors.
    final errors =
        (report['errorDistribution'] as Map<String, Object?>? ?? const {})
            .entries
            .where((e) => e.key != 'aborted due to deadline')
            .fold(0, (sum, e) => sum + (e.value! as int));
    final harness = throughput[key];
    final ohaRps = (metrics['requests_per_sec']! as num).round();
    rows.add({
      'target': key.$1,
      'scenario': key.$2,
      'workers': key.$3,
      'connections': key.$4,
      'oha_rps': ohaRps,
      'oha_p99_us': ((latency['p99']! as num) * 1000).round(),
      'oha_status_codes': codes,
      'oha_errors': errors,
      'harness_rps_median': harness?.medianRps,
      'harness_p99_us_median': harness?.medianP99,
      'oha_vs_harness': harness == null
          ? null
          : double.parse((ohaRps / harness.medianRps).toStringAsFixed(3)),
    });
  }
  return rows;
}

void _ohaTable(List<Map<String, Object?>> rows) {
  if (rows.isEmpty) {
    return;
  }
  stdout
    ..writeln(
      '\n## Cross-check with oha\n\nThe same servers measured by '
      '[oha](https://github.com/hatoo/oha), a load generator written in Rust, '
      'next to this harness\'s median. A ratio near 1.0 means the numbers '
      'above are not an artefact of the Dart load generator.\n',
    )
    ..writeln(
      '| Scenario | Server | Harness | oha | oha ÷ harness | '
      'p99 harness | p99 oha | Not 2xx |',
    )
    ..writeln('| :-- | :-- | --: | --: | --: | --: | --: | --: |');
  for (final r in rows) {
    final codes = r['oha_status_codes']! as Map<String, int>;
    final notOk =
        codes.entries
            .where((e) => !e.key.startsWith('2'))
            .fold(0, (sum, e) => sum + e.value) +
        (r['oha_errors']! as int);
    final harness = r['harness_rps_median'] as int?;
    final harnessP99 = r['harness_p99_us_median'] as int?;
    stdout.writeln(
      '| ${_scenarios[r['scenario']] ?? r['scenario']} '
      '| ${_title(r['target']! as String)}, ${_workers(r['workers']! as int)}, '
      '${r['connections']} connections '
      '| ${harness == null ? '–' : '${_count(harness)} req/s'} '
      '| ${_count(r['oha_rps']! as int)} req/s '
      '| ${r['oha_vs_harness'] ?? '–'} '
      '| ${harnessP99 == null ? '–' : _ms(harnessP99)} '
      '| ${_ms(r['oha_p99_us']! as int)} '
      '| ${_count(notOk)} |',
    );
  }
}

/// 12160 → `12 160`, as the guide writes numbers.
String _count(int n) {
  final digits = '${n.abs()}';
  final out = StringBuffer(n < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) {
      out.write(' ');
    }
    out.write(digits[i]);
  }
  return '$out';
}

String _ms(int us) => us < 1000
    ? '$us µs'
    : '${(us / 1000).toStringAsFixed(us < 10000 ? 1 : 0)} ms';
