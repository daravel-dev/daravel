@Tags(['integration'])
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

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
    addTearDown(() => deleteTempDirectory(dir));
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

  /// Ends the sessions named [name], and waits until the server has none.
  /// A query of a process that ended runs on there, and its session keeps
  /// its locks: the tests after this one would wait for them.
  Future<void> endSessions(String name) => other.run(() async {
    final waited = Stopwatch()..start();
    while ((await DB.select(
      'select pg_terminate_backend(pid) from pg_stat_activity '
      'where application_name = ?',
      [name],
    )).isNotEmpty) {
      if (waited.elapsed > const Duration(seconds: 10)) {
        fail('the server still has the session "$name"');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  });

  /// How the shutdown of the application ended, in a process that ended too.
  Future<String> run({
    String then = '',
    String provider = '',
    String how = '',
    String timeout = '30s',
  }) async {
    final session = 'log_to_database ${Random.secure().nextInt(1 << 32)}';
    final process = await Process.start(Platform.resolvedExecutable, [
      p.join('test', 'database', 'fixtures', 'log_to_database.dart'),
      jsonEncode({...env, 'SHUTDOWN_TIMEOUT': timeout}),
      then,
      provider,
      how,
      session,
    ]);
    // Also when the test failed or timed out, with the process still there.
    addTearDown(() async {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      if (postgres) {
        await endSessions(session);
      }
    });
    final begun = Completer<void>();
    final printed = StringBuffer();
    final out = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((line) {
          if (line == 'begun' && !begun.isCompleted) {
            begun.complete();
          } else {
            printed.writeln(line);
          }
        });
    final err = process.stderr.transform(utf8.decoder).join();
    // It runs from source (a kernel file has no SQLite library), and
    // compiling that takes some 11 seconds of processor time, many times as
    // long on a busy machine. The time it has to end counts from its first
    // line.
    var ended = true;
    Future<int> kill() {
      ended = false;
      process.kill(ProcessSignal.sigkill);
      return process.exitCode;
    }

    await Future.any([begun.future, process.exitCode])
        .timeout(const Duration(minutes: 2), onTimeout: kill);
    final code = await process.exitCode.timeout(
      const Duration(seconds: 25),
      onTimeout: kill,
    );
    await out;
    final said =
        'begun: ${begun.isCompleted}\nstdout: $printed\nstderr: ${await err}';
    expect(ended, isTrue, reason: 'the process still ran.\n$said');
    expect(code, 0, reason: said);
    return '$printed'.trim();
  }

  Future<List<Object?>> lines() => other.run(
    () async => [
      for (final row in await DB.table('log_lines').get()) row['line'],
    ],
  );

  for (final how in ['', 'served']) {
    test('a log handler writes its last lines to the '
        'database${how.isEmpty ? '' : ' of a server that stops'}', () async {
      expect(await run(how: how), 'ended');
      expect(await lines(), contains('the last line'));
    }, testOn: how.isEmpty ? null : '!windows'); // No SIGTERM there.
  }

  test('one that fails afterwards is the failure of the shutdown', () async {
    expect(await run(then: 'fails'), contains('the log handler failed'));
    expect(await lines(), contains('the last line'));
  });

  test('one that fails does not hide what failed before', () async {
    expect(
      await run(then: 'fails', provider: 'fails'),
      contains('the provider failed'),
    );
    expect(await lines(), contains('the last line'));
  });

  // The handler itself has no limit of its own: the process has.
  for (final then in ['hangs', if (postgres) 'waits for a query']) {
    test('one that never ends ($then) does not keep a server that was told '
        'to stop', () async {
      await run(then: then, how: 'served', timeout: '1s');
      expect(await lines(), contains('the last line'));
    }, testOn: '!windows'); // No SIGTERM there.
  }
}
