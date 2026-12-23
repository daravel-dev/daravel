import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

void main() {
  for (final embedded in [false, true]) {
    test('a job of ${embedded ? 'an embedded worker' : 'the compute pool'} '
        'that cancels its only timer does not delay the timer of another '
        'isolate', () async {
      final dir = Directory.systemTemp.createTempSync('daravel_late_timer');
      addTearDown(() => deleteTempDirectory(dir));
      // In a process of its own: the timers of the suites beside this one
      // would change the order.
      final result = await Process.run(Platform.resolvedExecutable, [
        p.join('test', 'concurrency', 'fixtures', 'late_timer.dart'),
        if (embedded) ...['embedded', dir.path],
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final after = int.parse('${result.stdout}'.split('\n').first);
      expect(after, inInclusiveRange(1999, 5000), reason: 'a timer of 2 s');
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
