// The model of test_models/pool on PgWirePool as it is, and with faults put in.
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../test_models/pool/make.dart';

void main() {
  late final Directory built;

  setUpAll(() => built = Directory.systemTemp.createTempSync('pool_model'));
  tearDownAll(() => built.deleteSync(recursive: true));

  /// What the model says of the pool, without the line of [fault], for every
  /// order of so many [events].
  Future<ProcessResult> run(int events, {String? fault}) {
    final to = p.join(built.path, fault ?? 'as-it-is');
    make('lib/src/database/postgres', 'test_models/pool', to, fault: fault);
    return Process.run(Platform.resolvedExecutable, [
      '--enable-asserts',
      p.join(to, 'main.dart'),
      'all',
      '$events',
    ]);
  }

  test('no order of 7 events breaks the pool', () async {
    final result = await run(7);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect('${result.stdout}', isNot(contains('stopped by the time')));
    expect('events, '.allMatches('${result.stdout}'), hasLength(11));
  }, timeout: const Timeout(Duration(minutes: 5)));

  for (final fault in faults.keys) {
    test('the model finds a pool with the fault $fault', () async {
      final result = await run(5, fault: fault);
      expect(
        '${result.stdout}',
        contains('FOUND after'),
        reason: '${result.stderr}',
      );
      expect(result.exitCode, 1);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
