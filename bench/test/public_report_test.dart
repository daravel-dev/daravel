import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The columns of the reports: what a results file says of its server.
void main() {
  late Directory out;

  setUp(() => out = Directory.systemTemp.createTempSync('public_report'));
  tearDown(() => out.deleteSync(recursive: true));

  void write(String directory, String file, int rps, {String? target}) {
    File(p.join(out.path, directory, file))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'results': [
            {
              'scenario': '1-ping',
              'target': ?target,
              'isolates': 4,
              'connections': 64,
              'rps': rps,
              'p50_us': 1,
              'p99_us': 2,
              'requests': rps,
              'errors': 0,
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
      write('runs/1', 'daravel.json', 100);
      write('runs/1', 'daravel-native.json', 300, target: 'daravel-native');
      write('runs/1', 'daravel-1.27.15-4.json', 50, target: 'daravel-1.27.15');
      write('runs/1', 'laravel-octane-4.json', 10, target: 'laravel-octane');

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
    write('runs/1', 'daravel.json', 100);
    write('runs/1', 'laravel-octane-4.json', 10, target: 'laravel-octane');

    final public = await report('public_report.dart', [out.path]);
    expect(
      public,
      contains('| Scenario | Daravel, dart:io | Laravel Octane |'),
    );
    expect(public, contains('10.0×'));
  });
}
