import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `lib/fix_data.yaml` changes the code of `test_fixes/*.dart` into the
/// `.expect` file beside each, as `dart fix` does in an application.
void main() {
  test('dart fix rewrites the APIs a minor release removed', () async {
    final directory = p.join(Directory.current.path, 'test_fixes');
    final goldens = Directory(directory)
        .listSync()
        .where((file) => file.path.endsWith('.dart.expect'))
        .length;
    expect(goldens, isPositive);
    final result = await Process.run(Platform.resolvedExecutable, [
      'fix',
      '--compare-to-golden',
    ], workingDirectory: directory);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(result.stdout, contains('Passed: $goldens, Failed: 0'));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
