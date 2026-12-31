import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

void main() {
  test('a worker that is killed while it lists a folder does not end the '
      'process', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_listing');
    addTearDown(() => deleteTempDirectory(dir));
    final result = await Process.run(Platform.resolvedExecutable, [
      p.join('test', 'foundation', 'fixtures', 'listing_killed.dart'),
      dir.path,
    ]);
    expect(
      (result.exitCode, '${result.stdout}'.trim()),
      (0, 'alive'),
      reason: '${result.stderr}'.split('\n').take(20).join('\n'),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}
