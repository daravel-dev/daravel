// A start alone may take a minute on a busy machine.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';
import 'support/free_port.dart';

/// What `bin/server` says when it cannot start, with real processes: the
/// sentence on stderr and exit code 1, as `dartisan serve` does, and not
/// `Unhandled exception:`, a stack trace and 255.
void main() {
  late Directory directory;
  late String program;
  late int port;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('daravel_failed_start_');
    program = await compileProgram(
      p.join('test', 'server', 'fixtures', 'failed_start_server.dart'),
      directory,
    );
  });
  tearDownAll(() => deleteTempDirectory(directory));

  setUp(() async {
    Directory(p.join(directory.path, 'storage')).createSync();
    port = await freePort(2);
  });

  Future<Process> start(Map<String, String> settings) => Process.start(
    Platform.resolvedExecutable,
    [program],
    environment: {
      'SERVED_DIRECTORY': directory.path,
      'APP_HOST': '127.0.0.1',
      'APP_PORT': '$port',
      'APP_ISOLATES': '1',
      // Whoever runs the tests may have it on.
      'DARAVEL_DEBUG': 'false',
      ...settings,
    },
  );

  /// The stderr of a start with [settings] that has to end by itself with 1.
  Future<String> failed(Map<String, String> settings) async {
    final server = await start(settings);
    final said = server.stderr.transform(utf8.decoder).join();
    unawaited(server.stdout.drain<void>());
    final code = await server.exitCode.timeout(
      const Duration(seconds: 60),
      onTimeout: () {
        server.kill(ProcessSignal.sigkill);
        return fail('it started');
      },
    );
    expect(code, 1, reason: await said);
    return said;
  }

  Matcher saysOnly(String sentence) => allOf(
    startsWith('Error: '),
    contains(sentence),
    isNot(contains('Unhandled exception')),
    isNot(contains('#0 ')),
  );

  for (final isolates in [1, 2]) {
    test('the port is taken, with $isolates isolate(s)', () async {
      final other = await ServerSocket.bind('127.0.0.1', port);
      addTearDown(other.close);
      expect(
        await failed({'APP_ISOLATES': '$isolates'}),
        saysOnly('port = $port'),
      );
    });
  }

  test('a server of the application runs already', () async {
    const settings = {'SERVER_SWAP': 'true'};
    final first = await start(settings);
    addTearDown(() async {
      first.kill(ProcessSignal.sigkill);
      await first.exitCode;
    });
    unawaited(first.stderr.drain<void>());
    await first.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere((line) => line.contains('process listening on'));
    expect(
      await failed(settings),
      allOf(
        saysOnly('the server of this application with pid '),
        contains('serves on port $port'),
      ),
    );
  });

  test('a setting is wrong', () async {
    expect(await failed({'APP_ISOLATES': 'many'}), saysOnly('APP_ISOLATES'));
  });

  test('a provider asks a database that is not there', () async {
    expect(await failed({'ASKS_DATABASE': '1'}), saysOnly('pgsql'));
  });

  for (final call in ['serveWith', 'serve']) {
    test('a program that calls $call for another port then is not '
        'ended', () async {
      final other = await ServerSocket.bind('127.0.0.1', port);
      addTearDown(other.close);
      final server = await start({'THEN': call});
      addTearDown(() async {
        server.kill(ProcessSignal.sigkill);
        await server.exitCode;
      });
      unawaited(server.stdout.drain<void>());
      await server.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((said) => said.contains('port = $port'))
          .timeout(const Duration(seconds: 60));
      // The process had a second to end, and two more.
      final ended = await server.exitCode
          .then<int?>((code) => code)
          .timeout(const Duration(seconds: 5), onTimeout: () => null);
      expect(ended, isNull);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final request = await client.get('127.0.0.1', port + 1, '/api');
      expect((await request.close()).statusCode, 200);
    });
  }

  test('a program with other work after it is not ended', () async {
    final other = await ServerSocket.bind('127.0.0.1', port);
    addTearDown(other.close);
    final server = await start({'THEN': 'work'});
    unawaited(server.stderr.drain<void>());
    final said = server.stdout.transform(utf8.decoder).join();
    expect(await server.exitCode, 0);
    expect(await said, contains('went on after 1'));
  });

  test('DARAVEL_DEBUG=true keeps the stack trace', () async {
    expect(
      await failed({'APP_ISOLATES': 'many', 'DARAVEL_DEBUG': 'true'}),
      allOf(startsWith('Error: '), contains('#0 ')),
    );
  });
}
