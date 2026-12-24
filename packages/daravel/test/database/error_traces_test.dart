import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';
import 'fixtures/error_traces.dart';

/// The trace of a failed query names the code that ran it and who awaits that.
/// The error is thrown on without an `await`, so this depends on
/// `vm:awaiter-link`, which another SDK may treat in another way.
void main() {
  void namesTheCallers(Map<String, Object?> traces) {
    expect(traces, hasLength(2));
    for (final MapEntry(key: what, value: trace) in traces.entries) {
      expect(trace, contains('_whoRunsTheQuery'), reason: what);
      expect(trace, contains('_itsCaller'), reason: what);
    }
  }

  test('run from source', () async => namesTheCallers(await errorTraces()));

  test('in a native binary', () async {
    final directory = Directory.systemTemp.createTempSync('daravel_traces');
    addTearDown(() => deleteTempDirectory(directory));
    final binary = p.join(directory.path, 'error_traces.exe');
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      p.join('test', 'database', 'fixtures', 'error_traces.dart'),
      '-o',
      binary,
    ]);
    expect(
      compiled.exitCode,
      0,
      reason: '${compiled.stderr}${compiled.stdout}',
    );
    final run = await Process.run(
      binary,
      const [],
    ).timeout(const Duration(seconds: 30));
    expect(run.exitCode, 0, reason: '${run.stderr}');
    namesTheCallers(jsonDecode('${run.stdout}') as Map<String, Object?>);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
