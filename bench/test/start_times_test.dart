import 'dart:io';

import 'package:daravel_bench/start_times.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('the harness does not load the framework it measures: that made each '
      'start it timed longer, the more the larger the framework grew', () {
    final reached = <String>{};
    final open = [
      p.join('bin', 'bench.dart'),
      // Starts the servers for it.
      p.join('bin', 'baseline.dart'),
    ];
    while (open.isNotEmpty) {
      final file = open.removeLast();
      final uris = RegExp(
        r"^(?:import|export)\s+'([^']+)'",
        multiLine: true,
      ).allMatches(File(file).readAsStringSync()).map((m) => m.group(1)!);
      for (final uri in uris.where(reached.add)) {
        if (uri.startsWith('package:daravel_bench/')) {
          open.add(p.join('lib', uri.split('/').skip(1).join('/')));
        }
      }
    }
    expect(
      reached.where(
        (uri) => RegExp('package:(daravel|dartisan_cli)').hasMatch(uri),
      ),
      everyElement(startsWith('package:daravel_bench/')),
    );
  });

  group('a server that is measured', () {
    late HttpServer other;
    setUp(() async {
      other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => other.close(force: true));
    });

    test('is not another one that has the port already', () async {
      other.listen((request) => request.response.close());
      await expectLater(
        measureStarts(Platform.resolvedExecutable, const {}, other.port),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('answers on port ${other.port} already'),
          ),
        ),
      );
    });

    test('and never answers is given up', () async {
      // Takes the connection and says nothing.
      other.listen((_) {});
      await expectLater(
        measureStarts(
          Platform.resolvedExecutable,
          Platform.environment,
          other.port,
          patience: const Duration(seconds: 1),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('did not become ready'),
          ),
        ),
      );
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  test('the median and the quartiles of the starts, in milliseconds', () {
    final times = [
      for (final ms in [9, 12, 8, 40, 10]) Duration(milliseconds: ms),
    ];
    expect(startTimesJson(times), {
      'startup_ms': 10.0,
      'startup_quartiles_ms': [9.0, 12.0],
      'starts': 5,
    });
  });
}
