import 'dart:convert';
import 'dart:io';

import 'package:daravel_bench/chirper_summary.dart';
import 'package:path/path.dart' as p;

/// Summarizes the runs of `bench/chirper-run/run.sh` with the metrics of
/// Laravel's Chirper benchmark (see `lib/chirper_summary.dart`):
///
/// ```bash
/// dart run bin/chirper_summary.dart <out> [--json=<file>] [--lock=<file>] [--smoke] [--recompute]
/// ```
///
/// `<out>` holds `runs/<round>/<profile>/<app>/` (or `smoke/<app>/` with
/// `--smoke`), each with k6's `samples.json.gz` (or its summary already
/// computed, `metrics.json`), `start-utc.txt`, `end-utc.txt` and the cgroup
/// samples `stats-{app,mysql,proxy,k6}.csv[.gz]`. A run's metrics are written to
/// its `metrics.json`, so the samples can be removed afterwards; a run that
/// has one is read from it, unless `--recompute` is given and the samples
/// are there. Prints the
/// two tables of the post (the median of the runs and their range) and the
/// runs one by one, in Markdown.
///
/// The version of Daravel is that of `bench/chirper/pubspec.lock`; `--lock`
/// names another lock file, for runs of an earlier version. With `--smoke`
/// the exit code is 1 when a request failed, since a smoke run only asks
/// whether every application answers.
Future<void> main(List<String> args) async {
  final positional = args.where((a) => !a.startsWith('--')).toList();
  if (positional.length != 1) {
    stderr.writeln(
      'usage: chirper_summary.dart <out> [--json=<file>] [--lock=<file>] '
      '[--smoke] [--recompute]',
    );
    exitCode = 64;
    return;
  }
  final out = Directory(positional.single);
  final smoke = args.contains('--smoke');
  final recompute = args.contains('--recompute');
  String? option(String name) {
    for (final arg in args) {
      if (arg.startsWith('--$name=')) {
        return arg.substring('--$name='.length);
      }
    }
    return null;
  }

  final jsonPath = option('json');
  final version = lockedVersion(
    File(
      option('lock') ??
          Platform.script.resolve('../chirper/pubspec.lock').toFilePath(),
    ).readAsStringSync(),
    'daravel',
  );

  final runs = <Map<String, Object?>>[];
  final dirs = <Directory>[];
  final root = Directory('${out.path}/${smoke ? 'smoke' : 'runs'}');
  if (!root.existsSync()) {
    stderr.writeln('no ${root.path}');
    exitCode = 1;
    return;
  }
  await for (final entity in root.list(recursive: true)) {
    if (entity is File && p.basename(entity.path) == 'start-utc.txt') {
      dirs.add(entity.parent);
    }
  }
  dirs.sort((a, b) => a.path.compareTo(b.path));
  for (final dir in dirs) {
    final parts = p.split(p.relative(dir.path, from: root.path));
    final app = parts.last;
    final profile = smoke ? 'steady' : parts[1];
    final round = smoke ? 0 : int.parse(parts[0]);
    final metrics = await _runMetrics(dir, profile, recompute: recompute);
    if (metrics == null) {
      stderr.writeln('${dir.path}: no samples, skipped');
      continue;
    }
    runs.add({'app': app, 'profile': profile, 'round': round, ...metrics});
  }

  final summary = <String, Object?>{
    'daravel': version,
    'runs': runs,
    'medians': _medians(runs),
  };
  if (jsonPath != null) {
    File(jsonPath).writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert(summary)}\n',
    );
  }
  stdout.write(
    _markdown(
      runs,
      summary['medians'] as Map<String, Object?>,
      chirperNames(version),
    ),
  );
  final problems = smoke ? smokeProblems(runs) : const <String>[];
  if (problems.isNotEmpty) {
    problems.forEach(stderr.writeln);
    exitCode = 1;
  }
}

Future<Map<String, Object?>?> _runMetrics(
  Directory dir,
  String profile, {
  required bool recompute,
}) async {
  final cached = File('${dir.path}/metrics.json');
  final samples = File('${dir.path}/samples.json.gz');
  if (cached.existsSync() && (!recompute || !samples.existsSync())) {
    return jsonDecode(cached.readAsStringSync()) as Map<String, Object?>;
  }
  if (!samples.existsSync()) {
    return null;
  }
  final start = DateTime.parse(
    File('${dir.path}/start-utc.txt').readAsStringSync().trim(),
  );
  final end = DateTime.parse(
    File('${dir.path}/end-utc.txt').readAsStringSync().trim(),
  );
  final read = await ChirperSamples.readFile(samples, start: start, end: end);
  final window = profile == 'ramp'
      ? read.bestRampWindow()
      : read.busiestWindow();
  final resources = <String, Object?>{};
  final windowCpu = <String, Object?>{};
  for (final name in ['app', 'mysql', 'proxy', 'k6']) {
    final csv = _readMaybeGzip('${dir.path}/stats-$name.csv');
    if (csv != null) {
      resources[name] = ResourcePeaks.fromCsv(
        csv,
        start: start,
        end: end,
      ).toJson();
      if (window != null) {
        final from = start.add(Duration(seconds: window.startSecond));
        windowCpu[name] = ResourcePeaks.fromCsv(
          csv,
          start: from,
          end: from.add(chirperWindow),
        ).meanCpuPercent;
      }
    }
  }
  final metrics = <String, Object?>{
    'start': start.toUtc().toIso8601String(),
    'end': end.toUtc().toIso8601String(),
    'window': window?.toJson(includeFailures: profile != 'ramp'),
    if (profile != 'ramp' && window != null)
      'window_successful_only': window.toJson(includeFailures: false),
    'totals': read.totalsJson(),
    'resources': resources,
    'window_cpu_percent': windowCpu,
  };
  cached.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(metrics)}\n',
  );
  return metrics;
}

String? _readMaybeGzip(String path) {
  final plain = File(path);
  if (plain.existsSync()) {
    return plain.readAsStringSync();
  }
  final zipped = File('$path.gz');
  if (zipped.existsSync()) {
    return utf8.decode(gzip.decode(zipped.readAsBytesSync()));
  }
  return null;
}

/// The value of [path] (`window.p50_ms`) in one run.
double? _value(Map<String, Object?> run, String path) {
  Object? node = run;
  for (final key in path.split('.')) {
    if (node is! Map<String, Object?>) {
      return null;
    }
    node = node[key];
  }
  return node is num ? node.toDouble() : null;
}

const Map<String, String> _columns = {
  'rps': 'window.successful_rps',
  'p50': 'window.p50_ms',
  'p95': 'window.p95_ms',
  'p99': 'window.p99_ms',
  'cpu': 'resources.app.max_cpu_percent',
  'cpu_mean': 'resources.app.mean_cpu_percent',
  'ram': 'resources.app.max_memory_mib',
  'rss': 'resources.app.max_anon_mib',
  'mysql_cpu': 'resources.mysql.max_cpu_percent',
  'k6_cpu': 'resources.k6.max_cpu_percent',
  'window_app_cpu': 'window_cpu_percent.app',
  'window_mysql_cpu': 'window_cpu_percent.mysql',
  'window_proxy_cpu': 'window_cpu_percent.proxy',
  'window_k6_cpu': 'window_cpu_percent.k6',
  'window_start_s': 'window.start_s',
  'window_dropped': 'window.dropped_iterations',
  'window_failed_checks': 'window.failed_checks',
  'http_failures': 'totals.http_failures',
  'dropped': 'totals.dropped_iterations',
  'failed_checks': 'totals.failed_checks',
};

Map<String, Object?> _medians(List<Map<String, Object?>> runs) {
  final groups = <String, List<Map<String, Object?>>>{};
  for (final run in runs) {
    groups.putIfAbsent('${run['profile']}/${run['app']}', () => []).add(run);
  }
  return {
    for (final MapEntry(:key, :value) in groups.entries)
      key: {
        'runs': value.length,
        for (final MapEntry(key: column, value: path) in _columns.entries)
          column: () {
            final values = [for (final run in value) ?_value(run, path)];
            values.sort();
            return {
              'median': median(values),
              'min': values.isEmpty ? null : values.first,
              'max': values.isEmpty ? null : values.last,
            };
          }(),
      },
  };
}

String _markdown(
  List<Map<String, Object?>> runs,
  Map<String, Object?> medians,
  Map<String, String> names,
) {
  final out = StringBuffer();
  final apps = <String>[];
  for (final run in runs) {
    if (!apps.contains(run['app'])) {
      apps.add(run['app'] as String);
    }
  }
  String cell(String profile, String app, String column, {int digits = 0}) {
    final stats =
        (medians['$profile/$app'] as Map<String, Object?>?)?[column]
            as Map<String, Object?>?;
    final mid = stats?['median'] as double?;
    if (mid == null) {
      return 'n/a';
    }
    String f(double v) => v.toStringAsFixed(digits);
    final runsOf = (medians['$profile/$app'] as Map<String, Object?>)['runs'];
    if (runsOf == 1) {
      return f(mid);
    }
    return '${f(mid)} [${f(stats!['min'] as double)}–${f(stats['max'] as double)}]';
  }

  for (final profile in ['ramp', 'steady']) {
    if (!runs.any((r) => r['profile'] == profile)) {
      continue;
    }
    out.writeln(
      profile == 'ramp'
          ? '\n### Ramp: best full 10 s window without HTTP failures\n\n'
                'Median of the runs [lowest–highest]. RPS: successful requests '
                'per second; p50/p95/p99 in ms; RAM: the app\'s highest memory '
                'in MiB during the run.\n\n'
                '| App | RPS | p50 | p95 | p99 | RAM |\n'
                '| --- | --: | --: | --: | --: | --: |'
          : '\n### Steady 50 RPS: busiest full 10 s window\n\n'
                'Median of the runs [lowest–highest]. p50/p95/p99 in ms; CPU: '
                'the app\'s highest CPU in % of its one core; RAM: its highest '
                'memory in MiB during the run.\n\n'
                '| App | p50 | p95 | p99 | CPU | RAM |\n'
                '| --- | --: | --: | --: | --: | --: |',
    );
    for (final app in apps) {
      if (!medians.containsKey('$profile/$app')) {
        continue;
      }
      final cells = profile == 'ramp'
          ? [
              cell(profile, app, 'rps'),
              cell(profile, app, 'p50'),
              cell(profile, app, 'p95'),
              cell(profile, app, 'p99'),
              cell(profile, app, 'ram'),
            ]
          : [
              cell(profile, app, 'p50'),
              cell(profile, app, 'p95'),
              cell(profile, app, 'p99'),
              cell(profile, app, 'cpu', digits: 1),
              cell(profile, app, 'ram'),
            ];
      out.writeln('| ${names[app] ?? app} | ${cells.join(' | ')} |');
    }
  }

  // Runs from before 2026-12-31 have no such numbers.
  if (runs.any((run) => _value(run, 'window_cpu_percent.app') != null)) {
    out.writeln(
      '\n### CPU in the window that counts\n\n'
      'Median of the runs [lowest–highest], in % of one core. The app has a '
      'core that nothing else uses; which cores MySQL, the proxy and k6 have, '
      'and whether they share them, is in environment.txt. Where one of the '
      'three, or all of them on shared cores, is at the end of what it has '
      'and the app is not, the number above is theirs and the app can do '
      'more.\n\n'
      '| Profile | App | App | MySQL | Proxy | k6 |\n'
      '| --- | --- | --: | --: | --: | --: |',
    );
    for (final profile in ['ramp', 'steady']) {
      for (final app in apps) {
        if (medians.containsKey('$profile/$app')) {
          final cells = [
            for (final name in ['app', 'mysql', 'proxy', 'k6'])
              cell(profile, app, 'window_${name}_cpu'),
          ];
          out.writeln(
            '| $profile | ${names[app] ?? app} | ${cells.join(' | ')} |',
          );
        }
      }
    }
  }

  out.writeln(
    '\n### Every run\n\n'
    '| Profile | App | Round | Window start | RPS | Dropped (window) '
    '| Failed checks (window) | p50 | p95 | p99 | CPU % '
    '| mean CPU % | RAM MiB | RSS MiB | MySQL CPU % | k6 CPU % | HTTP failures (run) '
    '| Dropped (run) | Failed checks (run) |\n'
    '| --- | --- | --: | --: | --: | --: | --: | --: | --: | --: | --: '
    '| --: | --: | --: | --: | --: | --: | --: | --: |',
  );
  String v(Map<String, Object?> run, String column, [int digits = 0]) {
    final value = _value(run, _columns[column]!);
    return value == null ? 'n/a' : value.toStringAsFixed(digits);
  }

  for (final run in runs) {
    out.writeln(
      '| ${run['profile']} | ${names[run['app']] ?? run['app']} '
      '| ${run['round']} | ${v(run, 'window_start_s')} s | ${v(run, 'rps', 1)} '
      '| ${v(run, 'window_dropped')} | ${v(run, 'window_failed_checks')} '
      '| ${v(run, 'p50', 1)} | ${v(run, 'p95', 1)} | ${v(run, 'p99', 1)} '
      '| ${v(run, 'cpu', 1)} | ${v(run, 'cpu_mean', 1)} | ${v(run, 'ram')} | ${v(run, 'rss')} '
      '| ${v(run, 'mysql_cpu', 1)} | ${v(run, 'k6_cpu', 1)} '
      '| ${v(run, 'http_failures')} | ${v(run, 'dropped')} '
      '| ${v(run, 'failed_checks')} |',
    );
  }
  return out.toString();
}
