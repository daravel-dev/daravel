import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The reports: which servers have a column, and what a cell says.
void main() {
  late Directory out;

  setUp(() => out = Directory.systemTemp.createTempSync('public_report'));
  tearDown(() => out.deleteSync(recursive: true));

  void write(
    String directory,
    String file,
    Map<String, int> rps, {
    String? target,
    String? engine,
    double? serverCores,
    double? clientCores,
    int clientLimit = 8,
    int workers = 4,
  }) {
    File(p.join(out.path, directory, file))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'meta': {'engine': ?engine},
          'results': [
            for (final MapEntry(key: scenario, :value) in rps.entries)
              {
                'scenario': scenario,
                if (scenario != '0-dartio-ping') 'target': ?target,
                'isolates': workers,
                'connections': 64,
                'rps': value,
                'p50_us': 1,
                'p99_us': 2,
                'requests': value,
                'errors': 0,
                'server_cores': ?serverCores,
                if (clientCores != null) ...{
                  'client_cores': clientCores,
                  'client_limit': clientLimit,
                },
              },
          ],
        }),
      );
  }

  Future<String> report(String script, List<String> arguments) async {
    final result = await Process.run(Platform.resolvedExecutable, [
      p.join('bin', script),
      ...arguments,
    ], stdoutEncoding: utf8);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return result.stdout as String;
  }

  test(
    'both engines and an earlier version have columns of their own',
    () async {
      write('runs/1', 'daravel.json', {'1-ping': 100});
      write('runs/1', 'daravel-native.json', {
        '1-ping': 300,
      }, target: 'daravel-native');
      write('runs/1', 'daravel-1.27.15-4.json', {
        '1-ping': 50,
      }, target: 'daravel-1.27.15');
      write('runs/1', 'laravel-octane-4.json', {
        '1-ping': 10,
      }, target: 'laravel-octane');

      final public = await report('public_report.dart', [out.path]);
      expect(
        public,
        contains(
          '| Scenario | Daravel, native engine | Daravel, dart:io '
          '| Daravel 1.27.15 | Laravel Octane |',
        ),
      );
      expect(public, contains('| GET /ping | 300 req/s'));
      // The ratio is that of the default engine, not of the faster one.
      expect(public, contains('| 10.0× |'));
      expect(public, isNot(contains('30.0×')));

      final one = await report('laravel_report.dart', [
        p.join(out.path, 'runs', '1'),
      ]);
      expect(one, contains('Daravel, native engine | Daravel, dart:io'));
      expect(one, contains('300 req/s'));
    },
  );

  test('a run of one engine keeps the column it had', () async {
    write('runs/1', 'daravel.json', {'1-ping': 100});
    write('runs/1', 'laravel-octane-4.json', {
      '1-ping': 10,
    }, target: 'laravel-octane');

    final public = await report('public_report.dart', [out.path]);
    expect(
      public,
      contains('| Scenario | Daravel, dart:io | Laravel Octane |'),
    );
    expect(public, contains('10.0×'));
  });

  test('a number of the generator is no number of the server', () async {
    // Every core of the generator is busy, and the server has some left.
    write(
      'runs/1',
      'daravel-native.json',
      {'1-ping': 300},
      target: 'daravel-native',
      serverCores: 2.1,
      clientCores: 7.8,
    );
    // The generator is busy as well, but the server is full.
    write(
      'runs/1',
      'daravel.json',
      {'1-ping': 100},
      serverCores: 3.9,
      clientCores: 7.8,
    );
    // Neither is full: something else holds the server up.
    write(
      'runs/1',
      'laravel-go-4.json',
      {'1-ping': 90},
      target: 'laravel-go',
      serverCores: 2.1,
      clientCores: 3,
    );
    final public = await report('public_report.dart', [out.path]);
    expect(public, contains('| GET /ping | ≥ 300 req/s'));
    expect(public, contains('| 100 req/s'));
    expect(public, contains('| 90 req/s'));
    expect(public, contains('the load generator'));

    final summary = jsonDecode(
      await report('public_report.dart', [out.path, '--json']),
    ) as Map<String, Object?>;
    final rows = (summary['throughput']! as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(
      {for (final row in rows) row['target']: row['client_limited']},
      {'daravel-native': true, 'daravel': null, 'laravel-go': null},
    );
  });

  test(
    "dart:io's reference is that of the default engine's run, or the only one",
    () async {
      write(
        'curve',
        'daravel-native.json',
        {'0-dartio-ping': 70, '1-ping': 300},
        target: 'daravel-native',
        engine: 'native',
      );
      expect(
        await report('public_report.dart', [out.path]),
        contains('| 64 | 70 req/s'),
      );
      write('curve', 'daravel.json', {
        '0-dartio-ping': 80,
        '1-ping': 60,
      }, engine: 'io');
      expect(
        await report('public_report.dart', [out.path]),
        contains('| 64 | 80 req/s'),
      );
    },
  );

  test('says how far two measurements of the same server differ', () async {
    for (final (run, first, last) in [
      (1, 100, 90),
      (2, 100, 101),
      (3, 100, 98),
    ]) {
      write('runs/$run', 'daravel.json', {'1-ping': 100});
      write('runs/$run/control', 'first.json', {'1-ping': first});
      write('runs/$run/control', 'last.json', {'1-ping': last});
    }
    final public = await report('public_report.dart', [out.path]);
    expect(public, contains('## Noise'));
    expect(
      public,
      contains('| GET /ping, 4 workers | −2.0% | −10.0% to +1.0% |'),
    );
  });

  test('an overload shows what a server does that nobody has set', () async {
    write('runs/1', 'daravel.json', {'1-ping': 100});
    write('overload/1', 'daravel.json', {
      '12-open-loop-unlimited': 90,
      '12-open-loop-default': 80,
      '12-open-loop-in-flight': 70,
    });
    final public = await report('public_report.dart', [out.path]);
    // Behind the server without a limit, before those with a limit set.
    expect(
      public,
      matches(
        RegExp(
          r'\| no limit \| 90 req/s .*\n'
          r'\| none set: the default in production \| 80 req/s .*\n'
          r'\| `HTTP_MAX_IN_FLIGHT` \| 70 req/s ',
        ),
      ),
    );
    // What a run does not have, an older one, is no row.
    write('overload/1', 'daravel.json', {'12-open-loop-unlimited': 90});
    expect(
      await report('public_report.dart', [out.path]),
      isNot(contains('none set')),
    );
  });

  test('one worker is one worker', () async {
    write('runs/1', 'daravel.json', {'1-ping': 100}, workers: 1);
    write('runs/1/control', 'first.json', {'1-ping': 100}, workers: 1);
    write('runs/1/control', 'last.json', {'1-ping': 100}, workers: 1);
    File(p.join(out.path, 'oha', 'daravel_w1_c64_1-ping.json'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'metrics': {
            'requests_per_sec': 100.0,
            'latency_ms': {'p99': 1.0},
          },
          'statusCodeDistribution': {'200': 100},
        }),
      );
    final public = await report('public_report.dart', [out.path]);
    expect(public, contains('| GET /ping, 1 worker |'));
    expect(public, contains('| Daravel, dart:io, 1 worker, 64 connections |'));
    expect(public, isNot(contains('1 workers')));
  });
}
