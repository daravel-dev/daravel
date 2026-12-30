import 'dart:io';

import 'package:daravel_bench/start_times.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('the harness does not load the framework it measures: that made each '
      'start it timed longer, the more the larger the framework grew', () {
    final reached = <String>{};
    final open = [p.join('bin', 'bench.dart')];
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
