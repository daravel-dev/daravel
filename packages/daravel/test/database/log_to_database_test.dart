@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`;
/// SQLite alone without it.
final String? _url = Platform.environment['DARAVEL_TEST_PG'];

/// The log closes last, so a handler that writes its lines to the database
/// opens a connection once those of the application are closed.
void main() {
  group('SQLite', () => _tests(postgres: false));
  group(
    'PostgreSQL',
    () => _tests(postgres: true),
    skip: _url == null ? 'DARAVEL_TEST_PG not set' : false,
  );
}

void _tests({required bool postgres}) {
  late Map<String, String> env;
  late Application other;

  setUp(() async {
    final dir = Directory.systemTemp.createTempSync('daravel_log_to_database');
    addTearDown(() => dir.deleteSync(recursive: true));
    env = postgres
        ? {'DB_CONNECTION': 'pgsql', 'DB_URL': _url!}
        : {
            'DB_CONNECTION': 'sqlite',
            'DB_DATABASE': p.join(dir.path, 'log.sqlite'),
          };
    other = Application.configure(basePath: dir.path)
        .withEnv({'APP_ENV': 'testing', 'LOG_CHANNEL': 'null', ...env})
        .create();
    await other.boot();
    addTearDown(other.shutdown);
    addTearDown(
      () => other.run(
        () async => (await Schema.builder()).dropIfExists('log_lines'),
      ),
    );
    await other.run(() async {
      final schema = await Schema.builder();
      await schema.dropIfExists('log_lines');
      await schema.create('log_lines', (table) => table.string('line'));
    });
  });

  /// How the shutdown of the application ended, in a process that ended too.
  Future<({String outcome, int after})> run({
    String then = '',
    String provider = '',
    String timeout = '30s',
  }) async {
    final process = await Process.start(Platform.resolvedExecutable, [
      p.join('test', 'database', 'fixtures', 'log_to_database.dart'),
      jsonEncode({...env, 'SHUTDOWN_TIMEOUT': timeout}),
      then,
      provider,
    ]);
    final out = process.stdout.transform(utf8.decoder).join();
    final err = process.stderr.transform(utf8.decoder).join();
    var ended = true;
    final code = await process.exitCode.timeout(
      const Duration(seconds: 25),
      onTimeout: () {
        ended = false;
        process.kill(ProcessSignal.sigkill);
        return process.exitCode;
      },
    );
    final said = 'stdout: ${await out}\nstderr: ${await err}';
    expect(ended, isTrue, reason: 'the process still ran.\n$said');
    expect(code, 0, reason: said);
    final result = jsonDecode(await out) as Map<String, Object?>;
    return (
      outcome: result['outcome']! as String,
      after: result['after']! as int,
    );
  }

  Future<List<Object?>> lines() => other.run(
    () async => [
      for (final row in await DB.table('log_lines').get()) row['line'],
    ],
  );

  test('a log handler writes its last lines to the database', () async {
    expect((await run()).outcome, 'ended');
    expect(await lines(), ['the last line']);
  });

  test('one that fails afterwards is the failure of the shutdown', () async {
    final (:outcome, after: _) = await run(then: 'fails');
    expect(outcome, contains('the log handler failed'));
    expect(await lines(), ['the last line']);
  });

  test('one that fails does not hide what failed before', () async {
    final (:outcome, after: _) = await run(then: 'fails', provider: 'fails');
    expect(outcome, contains('the provider failed'));
    expect(await lines(), contains('the last line'));
  });

  for (final then in ['hangs', if (postgres) 'waits for a query']) {
    test('one that never ends ($then) has SHUTDOWN_TIMEOUT', () async {
      final (:outcome, :after) = await run(then: then, timeout: '1s');
      expect(outcome, contains('TimeoutException'));
      expect(outcome, contains('the logger'));
      expect(after, inInclusiveRange(900, 5000));
      expect(await lines(), ['the last line']);
    });
  }

  test('nor does one that never ends hide what failed before', () async {
    final (:outcome, after: _) = await run(
      then: 'hangs',
      provider: 'fails',
      timeout: '1s',
    );
    expect(outcome, contains('the provider failed'));
    expect(await lines(), contains('the last line'));
  });
}
