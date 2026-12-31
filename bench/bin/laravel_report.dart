import 'dart:convert';
import 'dart:io';

/// Prints the Daravel vs Laravel table (Markdown) from the JSON files that
/// `bench/laravel/compare.sh` writes into [directory]:
///
/// ```bash
/// dart run bin/laravel_report.dart ~/daravel-bench/data
/// ```
///
/// One table per worker count, and per connection count when the run
/// measured several (`CONNECTIONS=16,64,256`).
void main(List<String> args) {
  final directory = Directory(args.isEmpty ? '.' : args.first);
  // (target, scenario, workers, connections) → result
  final results = <(String, String, int, int), Map<String, Object?>>{};
  for (final file in directory.listSync().whereType<File>()) {
    if (!file.path.endsWith('.json')) {
      continue;
    }
    final report = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    for (final result
        in (report['results']! as List<Object?>).cast<Map<String, Object?>>()) {
      final scenario = result['scenario']! as String;
      final target =
          result['target'] as String? ??
          (scenario.startsWith('0-') ? 'dart:io' : 'daravel');
      // Runs from before `--connections` took a list used 64.
      final connections = result['connections'] as int? ?? 64;
      results[(target, scenario, result['isolates']! as int, connections)] =
          result;
    }
  }
  // A run that did not measure a server (`CONTENDERS=`, or files from
  // before Laravel Go and Laravel Rust were added) has no column for it.
  final names = {
    'daravel-native': 'Daravel, native engine',
    'daravel': 'Daravel, dart:io',
    // An earlier version (`BEFORE=<tag>` of `compare.sh`).
    for (final (target, _, _, _) in results.keys)
      if (target.startsWith('daravel-') && target != 'daravel-native')
        target: 'Daravel ${target.substring('daravel-'.length)}',
    'laravel-octane': 'Laravel Octane',
    'laravel-classic': 'Laravel classic',
    'laravel-go': 'Laravel Go',
    'laravel-rust': 'Laravel Rust',
  };
  final targets = [
    for (final t in names.keys)
      if (results.keys.any((key) => key.$1 == t)) t,
  ];
  // dart:io is Daravel's default engine, so the ratio is of that column.
  final daravelAt = targets.indexOf('daravel');
  final octaneAt = targets.indexOf('laravel-octane');
  final scenarios = {
    '1-ping': 'GET /ping',
    '2-show-json-query': 'JSON + one query',
    '3-store-validate-insert': 'validation + insert',
    '4-eager-loading': 'eager loading (20 posts)',
    '5-throttled': 'rate limited route',
    '14-token-throttle-cache': 'token + rate limit + cache',
    '6-login-hash': 'login (bcrypt)',
  };
  final workers = {for (final key in results.keys) key.$3}.toList()..sort();
  final connections = {for (final key in results.keys) key.$4}.toList()..sort();

  String cell(Map<String, Object?>? r) => r == null
      ? '–'
      : '${r['rps']} req/s, p99 ${_ms(r['p99_us']! as int)}'
            '${(r['errors']! as int) > 0 ? ', ${r['errors']} errors' : ''}'
            // Cores the server kept busy, where the run measured them.
            '${switch (r['server_cores']) {
              final num cores => ', ${cores.toStringAsFixed(1)} cores',
              _ => '',
            }}';

  for (final w in workers) {
    for (final c in connections) {
      final heading = connections.length == 1
          ? '$w worker${w == 1 ? '' : 's'}'
          : '$w worker${w == 1 ? '' : 's'}, $c connections';
      final rows = <String>[];
      for (final MapEntry(key: id, value: label) in scenarios.entries) {
        final row = [for (final t in targets) results[(t, id, w, c)]];
        if (row.every((r) => r == null)) {
          continue;
        }
        final daravel = daravelAt < 0 ? null : row[daravelAt];
        final octane = octaneAt < 0 ? null : row[octaneAt];
        final ratio = daravel == null || octane == null
            ? '–'
            : '${((daravel['rps']! as int) / (octane['rps']! as int)).toStringAsFixed(1)}×';
        rows.add('| $label | ${row.map(cell).join(' | ')} | $ratio |');
      }
      if (rows.isEmpty) {
        continue;
      }
      stdout
        ..writeln('\n### $heading\n')
        ..writeln(
          '| Scenario | ${[for (final t in targets) names[t]].join(' | ')} | '
          'Daravel ÷ Octane |',
        )
        ..writeln(
          '| :-- | ${[for (final _ in targets) '--:'].join(' | ')} | --: |',
        );
      rows.forEach(stdout.writeln);
    }
  }
}

String _ms(int us) => us < 1000
    ? '$us µs'
    : '${(us / 1000).toStringAsFixed(us < 10000 ? 1 : 0)} ms';
